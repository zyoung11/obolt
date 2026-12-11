package obolt

import "base:runtime"
import "core:mem"
import "core:slice"

// Node is an in-memory deserialized page. Inode key and value slices borrow
// page memory until spill or dereference copies them. spill, rebalance,
// dereference and free land in milestone 3 together with tx.allocate and the
// bucket node cache they depend on.
Node :: struct {
	bucket:     ^Bucket,
	is_leaf:    bool,
	unbalanced: bool,
	spilled:    bool,
	key:        []u8,
	pgid:       Pgid,
	parent:     ^Node,
	children:   [dynamic]^Node,
	inodes:     [dynamic]Inode,
}

// compare_keys compares two keys and returns -1, 0 or 1, mirroring
// bbolt's compareKeys.
compare_keys :: proc "contextless" (left: []u8, right: []u8) -> int {
	return mem.compare(left, right)
}

// node_search_key returns the first index whose key is greater or equal to
// the target, mirroring the sort.Search calls in node.go.
node_search_key :: proc "contextless" (inodes: []Inode, key: []u8) -> int {
	lo, hi := 0, len(inodes)
	for lo < hi {
		mid := (lo + hi) >> 1
		if mem.compare(inodes[mid].key, key) < 0 {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	return lo
}

// node_root returns the top-level node this node is attached to.
node_root :: proc(n: ^Node) -> ^Node {
	if n.parent == nil {
		return n
	}
	return node_root(n.parent)
}

// node_min_keys returns the minimum number of inodes this node should have.
node_min_keys :: proc "contextless" (n: ^Node) -> int {
	if n.is_leaf {
		return 1
	}
	return 2
}

// node_page_element_size returns the element size implied by the node type.
node_page_element_size :: proc "contextless" (n: ^Node) -> int {
	if n.is_leaf {
		return LEAF_PAGE_ELEMENT_SIZE
	}
	return BRANCH_PAGE_ELEMENT_SIZE
}

// node_size returns the size of the node after serialization.
node_size :: proc "contextless" (n: ^Node) -> int {
	sz := PAGE_HEADER_SIZE
	elsz := node_page_element_size(n)
	for inode in n.inodes {
		sz += elsz + len(inode.key) + len(inode.value)
	}
	return sz
}

// node_size_less_than returns true if the node is less than a given size.
node_size_less_than :: proc "contextless" (n: ^Node, v: u64) -> bool {
	sz := PAGE_HEADER_SIZE
	elsz := node_page_element_size(n)
	for inode in n.inodes {
		sz += elsz + len(inode.key) + len(inode.value)
		if u64(sz) >= v {
			return false
		}
	}
	return true
}

// node_child_index returns the index of a given child node.
node_child_index :: proc "contextless" (n: ^Node, child: ^Node) -> int {
	return node_search_key(n.inodes[:], child.key)
}

// node_num_children returns the number of children.
node_num_children :: proc "contextless" (n: ^Node) -> int {
	return len(n.inodes)
}

// free_inode_payload releases the heap-owned key/value buffers of one inode
// and clears the ownership flags.
free_inode_payload :: proc(inode: ^Inode) {
	if inode.key_heap {
		delete(inode.key)
	}
	if inode.value_heap {
		delete(inode.value)
	}
	inode.key_heap = false
	inode.value_heap = false
}

// node_put inserts a key/value, mirroring bbolt's node.put. The node takes
// ownership of fresh heap copies of both key and value; the caller keeps
// ownership of the slices it passes in. The value copy preserves a nil
// input and gives zero-length input a non-nil data pointer.
node_put :: proc(
	n: ^Node,
	old_key: []u8,
	new_key: []u8,
	value: []u8,
	pgid: Pgid,
	flags: u32,
) -> Error {
	if pgid >= n.bucket.tx.meta.pgid {
		return .INTERNAL
	}
	if len(old_key) == 0 {
		return .INTERNAL
	}
	if len(new_key) == 0 {
		return .INTERNAL
	}
	index := node_search_key(n.inodes[:], old_key)
	exact: bool =
		len(n.inodes) > 0 && index < len(n.inodes) && slice.equal(n.inodes[index].key, old_key)
	if !exact {
		append(&n.inodes, Inode{})
		for i := len(n.inodes) - 1; i > index; i -= 1 {
			n.inodes[i] = n.inodes[i - 1]
		}
	}
	inode := &n.inodes[index]
	if exact {
		free_inode_payload(inode)
	}
	inode.flags = flags
	inode.key = clone_bytes(new_key)
	inode.key_heap = true
	inode.value = clone_bytes(value)
	inode.value_heap = raw_data(inode.value) != nil
	inode.pgid = pgid
	verify_assert(len(inode.key) > 0, "put: zero-length inode key")
	return .NONE
}

// node_del removes a key from the node and marks it unbalanced.
node_del :: proc(n: ^Node, key: []u8) {
	index := node_search_key(n.inodes[:], key)
	if index >= len(n.inodes) || !slice.equal(n.inodes[index].key, key) {
		return
	}
	free_inode_payload(&n.inodes[index])
	for i in index ..< (len(n.inodes) - 1) {
		n.inodes[i] = n.inodes[i + 1]
	}
	pop(&n.inodes)
	n.unbalanced = true
}

// node_read initializes the node from a page. Inode key and value slices
// borrow the page memory and carry no heap ownership.
node_read :: proc(n: ^Node, p: ^Page) -> Error {
	n.pgid = p.id
	n.is_leaf = page_is_leaf_page(p)
	inodes, err := read_inodes_from_page(p)
	if err != .NONE {
		return err
	}
	n.inodes = nil
	for inode in inodes {
		append(&n.inodes, inode)
	}
	delete(inodes)
	if len(n.inodes) > 0 {
		n.key = n.inodes[0].key
		verify_assert(len(n.key) > 0, "read: zero-length node key")
	} else {
		n.key = nil
	}
	return .NONE
}

// node_write writes the items onto one page. The page must have id and
// overflow set and the rest zeroed.
node_write :: proc(n: ^Node, p: ^Page) -> Error {
	if p.count != 0 || p.flags != 0 {
		return .INTERNAL
	}
	if n.is_leaf {
		p.flags = LEAF_PAGE_FLAG
	} else {
		p.flags = BRANCH_PAGE_FLAG
	}
	if len(n.inodes) >= 0xFFFF {
		return .INTERNAL
	}
	p.count = u16(len(n.inodes))
	if p.count == 0 {
		return .NONE
	}
	_, err := write_inodes_to_page(n.inodes[:], p)
	return err
}

// node_split breaks up a node into multiple smaller nodes, if appropriate.
// It mirrors bbolt's iterative split points: bbolt re-slices the inode array
// in place, which is O(1) in Go. Odin dynamic arrays cannot alias, so this
// implementation computes every cut point first and fills each node once,
// keeping the total work linear instead of quadratic.
node_split :: proc(n: ^Node, page_size: u64) -> (nodes: []^Node, err: Error) {
	out: [dynamic]^Node
	out.allocator = context.allocator
	if len(n.inodes) <= MIN_KEYS_PER_PAGE * 2 || node_size_less_than(n, page_size) {
		append(&out, n)
		return out[:], .NONE
	}
	fill := n.bucket.fill_percent
	if fill < MIN_FILL_PERCENT {
		fill = MIN_FILL_PERCENT
	} else if fill > MAX_FILL_PERCENT {
		fill = MAX_FILL_PERCENT
	}
	threshold := int(f64(page_size) * fill)
	if n.parent == nil {
		parent, aerr := new(Node)
		if aerr != nil {
			delete(out)
			return nil, .NO_MEMORY
		}
		parent.bucket = n.bucket
		append(&parent.children, n)
		n.parent = parent
	}
	cuts: [dynamic]int
	cuts.allocator = context.allocator
	start := 0
	for {
		seg_len := len(n.inodes) - start
		if seg_len <= MIN_KEYS_PER_PAGE * 2 ||
		   node_size_range_less_than(n, start, seg_len, page_size) {
			break
		}
		idx := node_split_index_range(n, start, seg_len, threshold)
		append(&cuts, start + idx)
		start = start + idx
		n.bucket.tx.stats.split = n.bucket.tx.stats.split + 1
	}
	append(&out, n)
	for ci in 0 ..< len(cuts) {
		next, aerr := new(Node)
		if aerr != nil {
			delete(out)
			delete(cuts)
			return nil, .NO_MEMORY
		}
		next.bucket = n.bucket
		next.is_leaf = n.is_leaf
		next.parent = n.parent
		append(&n.parent.children, next)
		seg_end := len(n.inodes)
		if ci + 1 < len(cuts) {
			seg_end = cuts[ci + 1]
		}
		for i in cuts[ci] ..< seg_end {
			append(&next.inodes, n.inodes[i])
		}
		append(&out, next)
	}
	for len(n.inodes) > cuts[0] {
		pop(&n.inodes)
	}
	delete(cuts)
	return out[:], .NONE
}

// node_size_range_less_than reports whether the inode range starting at
// start serializes to less than v bytes. It mirrors node_size_less_than.
node_size_range_less_than :: #force_inline proc "contextless" (
	n: ^Node,
	start: int,
	seg_len: int,
	v: u64,
) -> bool {
	sz := PAGE_HEADER_SIZE
	elsz := node_page_element_size(n)
	for i in 0 ..< seg_len {
		inode := &n.inodes[start + i]
		sz += elsz + len(inode.key) + len(inode.value)
		if u64(sz) >= v {
			return false
		}
	}
	return true
}

// node_split_index_range mirrors node_split_index for the inode range
// starting at start. It returns the relative cut index of the segment.
node_split_index_range :: proc "contextless" (
	n: ^Node,
	start: int,
	seg_len: int,
	threshold: int,
) -> int {
	sz: u64 = PAGE_HEADER_SIZE
	index := 0
	for i in 0 ..< (seg_len - MIN_KEYS_PER_PAGE) {
		index = i
		inode := &n.inodes[start + i]
		elsize := node_page_element_size(n) + len(inode.key) + len(inode.value)
		if index >= MIN_KEYS_PER_PAGE && sz + u64(elsize) > u64(threshold) {
			break
		}
		sz += u64(elsize)
	}
	return index
}

// node_split_index finds the position where a page will fill a given
// threshold. It returns the index as well as the size of the first page.
node_split_index :: proc "contextless" (n: ^Node, threshold: int) -> (index: int, sz: u64) {
	sz = PAGE_HEADER_SIZE
	index = 0
	for i in 0 ..< (len(n.inodes) - MIN_KEYS_PER_PAGE) {
		index = i
		inode := &n.inodes[i]
		elsize := node_page_element_size(n) + len(inode.key) + len(inode.value)
		if index >= MIN_KEYS_PER_PAGE && sz + u64(elsize) > u64(threshold) {
			break
		}
		sz += u64(elsize)
	}
	return index, sz
}

// node_remove_child removes a node from the list of in-memory children.
// This does not affect the inodes.
node_remove_child :: proc(n: ^Node, target: ^Node) {
	for child, i in n.children {
		if child == target {
			for j in i ..< (len(n.children) - 1) {
				n.children[j] = n.children[j + 1]
			}
			pop(&n.children)
			return
		}
	}
}

// node_child_at returns the child node at a given index.
node_child_at :: proc(n: ^Node, index: int) -> ^Node {
	verify_assert(!n.is_leaf, "invalid childAt on a leaf node")
	child, err := bucket_node(n.bucket, n.inodes[index].pgid, n)
	if err != .NONE {
		panic("node_child_at: bucket_node failed")
	}
	return child
}

// node_next_sibling returns the next node with the same parent.
node_next_sibling :: proc(n: ^Node) -> ^Node {
	if n.parent == nil {
		return nil
	}
	index := node_child_index(n.parent, n)
	if index >= node_num_children(n.parent) - 1 {
		return nil
	}
	return node_child_at(n.parent, index + 1)
}

// node_prev_sibling returns the previous node with the same parent.
node_prev_sibling :: proc(n: ^Node) -> ^Node {
	if n.parent == nil {
		return nil
	}
	index := node_child_index(n.parent, n)
	if index == 0 {
		return nil
	}
	return node_child_at(n.parent, index - 1)
}

// node_children_less orders children by the first inode key, mirroring
// the nodes sort interface in node.go.
node_children_less :: proc(i: ^Node, j: ^Node) -> bool {
	return mem.compare(i.inodes[0].key, j.inodes[0].key) < 0
}

// node_spill writes the nodes to dirty pages and splits nodes as it goes.
node_spill :: proc(n: ^Node) -> Error {
	tx := n.bucket.tx
	if n.spilled {
		return .NONE
	}

	slice.sort_by(n.children[:], node_children_less)
	for i in 0 ..< len(n.children) {
		err := node_spill(n.children[i])
		if err != .NONE {
			return err
		}
	}

	nodes, serr := node_split(n, u64(tx.db.page_size))
	if serr != .NONE {
		delete(nodes)
		return serr
	}
	for node in nodes {
		node_free(node)

		page_size := tx.db.page_size
		pages_count := int((u64(node_size(node)) + u64(page_size) - 1) / u64(page_size))
		p, aerr := tx_allocate(tx, pages_count)
		if aerr != .NONE {
			delete(nodes)
			return aerr
		}

		if p.id >= tx.meta.pgid {
			delete(nodes)
			return .INTERNAL
		}
		node.pgid = p.id
		werr := node_write(node, p)
		if werr != .NONE {
			delete(nodes)
			return werr
		}
		node.spilled = true

		if node.parent != nil {
			key := node.key
			if len(key) == 0 {
				key = node.inodes[0].key
			}
			perr := node_put(node.parent, key, node.inodes[0].key, nil, node.pgid, 0)
			if perr != .NONE {
				delete(nodes)
				return perr
			}
			node.key = node.inodes[0].key
			verify_assert(len(node.key) > 0, "spill: zero-length node key")
		}

		tx.stats.spill = tx.stats.spill + 1
	}
	delete(nodes)

	if n.parent != nil && n.parent.pgid == 0 {
		return node_spill(n.parent)
	}

	return .NONE
}

// node_rebalance attempts to combine the node with sibling nodes when the
// node fill size is below a threshold or there are not enough keys.
node_rebalance :: proc(n: ^Node) {
	if !n.unbalanced {
		return
	}
	n.unbalanced = false

	tx := n.bucket.tx
	tx.stats.rebalance = tx.stats.rebalance + 1

	threshold := int(f64(tx.db.page_size) * n.bucket.fill_percent) / 2
	if node_size(n) > threshold && len(n.inodes) > node_min_keys(n) {
		return
	}

	if n.parent == nil {
		if !n.is_leaf && len(n.inodes) == 1 {
			child, cerr := bucket_node(n.bucket, n.inodes[0].pgid, n)
			if cerr != .NONE {
				panic("node_rebalance: bucket_node failed")
			}
			n.is_leaf = child.is_leaf
			for i in 0 ..< len(n.inodes) {
				free_inode_payload(&n.inodes[i])
			}
			new_inodes: [dynamic]Inode
			for inode in child.inodes {
				append(&new_inodes, inode)
			}
			delete(n.inodes)
			n.inodes = new_inodes
			new_children: [dynamic]^Node
			for c in child.children {
				append(&new_children, c)
			}
			delete(n.children)
			n.children = new_children
			for inode in n.inodes {
				if ch, ok := n.bucket.nodes[inode.pgid]; ok {
					ch.parent = n
				}
			}
			child.parent = nil
			delete_key(&n.bucket.nodes, child.pgid)
			node_free(child)
			delete(child.inodes)
			delete(child.children)
			runtime.mem_free(rawptr(child), context.allocator)
		}
		return
	}

	parent := n.parent
	if node_num_children(n) == 0 {
		node_del(parent, n.key)
		node_remove_child(parent, n)
		delete_key(&n.bucket.nodes, n.pgid)
		node_free(n)
		delete(n.inodes)
		delete(n.children)
		runtime.mem_free(rawptr(n), context.allocator)
		node_rebalance(parent)
		return
	}

	verify_assert(node_num_children(n.parent) > 1, "parent must have at least 2 children")

	left: ^Node
	right: ^Node
	use_next_sibling := node_child_index(n.parent, n) == 0
	if use_next_sibling {
		left = n
		right = node_next_sibling(n)
	} else {
		left = node_prev_sibling(n)
		right = n
	}

	for inode in right.inodes {
		if child, ok := n.bucket.nodes[inode.pgid]; ok {
			node_remove_child(child.parent, child)
			child.parent = left
			append(&child.parent.children, child)
		}
	}

	for inode in right.inodes {
		append(&left.inodes, inode)
	}
	node_del(parent, right.key)
	node_remove_child(parent, right)
	delete_key(&n.bucket.nodes, right.pgid)
	node_free(right)
	delete(right.inodes)
	delete(right.children)
	runtime.mem_free(rawptr(right), context.allocator)

	node_rebalance(parent)
}

// node_dereference copies borrowed inode key/value references to heap memory
// so the dirty tree survives an mmap rotation. n.key stays an alias of the
// first inode key.
node_dereference :: proc(n: ^Node) {
	for i in 0 ..< len(n.inodes) {
		inode := &n.inodes[i]
		if !inode.key_heap && len(inode.key) > 0 {
			inode.key = clone_bytes(inode.key)
			inode.key_heap = true
		}
		verify_assert(
			inode.key_heap || len(inode.key) == 0,
			"dereference: zero-length node key on existing node",
		)
		if !inode.value_heap && raw_data(inode.value) != nil {
			inode.value = clone_bytes(inode.value)
			inode.value_heap = true
		}
		verify_assert(
			inode.value_heap || raw_data(inode.value) == nil,
			"dereference: borrowed inode value",
		)
	}
	if len(n.inodes) > 0 {
		n.key = n.inodes[0].key
	}

	for child in n.children {
		node_dereference(child)
	}

	n.bucket.tx.stats.node_deref = n.bucket.tx.stats.node_deref + 1
}

// node_free adds the node's underlying page to the freelist.
node_free :: proc(n: ^Node) {
	if n.pgid != 0 {
		tx := n.bucket.tx
		err := freelist_free(tx.db.freelist, tx.meta.txid, tx_page(tx, n.pgid))
		if err != .NONE {
			panic("node_free: freelist error")
		}
		n.pgid = 0
	}
}
