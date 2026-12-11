package obolt

import "base:runtime"
import "core:mem"
import "core:slice"

// Cursor is an iterator that traverses all key/value pairs in a bucket in
// lexicographical order. Cursors see nested buckets with a nil value. Keys
// and values are only valid for the life of the transaction.
Cursor :: struct {
	bucket: ^Bucket,
	stack:  [dynamic]Elem_Ref,
}

// Elem_Ref is a reference to an element on a given page or node.
Elem_Ref :: struct {
	page:  ^Page,
	node:  ^Node,
	index: int,
}

// elem_ref_bucket returns the bucket of the cursor owning this ref set.
// Helper for is_leaf and count below.
elem_ref_is_leaf :: proc "contextless" (r: ^Elem_Ref) -> bool {
	if r.node != nil {
		return r.node.is_leaf
	}
	return page_is_leaf_page(r.page)
}

// elem_ref_count returns the number of inodes or page elements.
elem_ref_count :: proc "contextless" (r: ^Elem_Ref) -> int {
	if r.node != nil {
		return len(r.node.inodes)
	}
	return int(r.page.count)
}

// cursor_assert_open aborts when the cursor belongs to a closed transaction.
// bbolt asserts tx.db != nil at the head of First, Last, Next, Prev and Seek.
// Without this check a closed cursor reads freed memory.
cursor_assert_open :: #force_inline proc(c: ^Cursor) {
	if c == nil || c.bucket == nil || c.bucket.tx == nil || c.bucket.tx.db == nil {
		panic("tx closed")
	}
}

// cursor_bucket returns the bucket that this cursor was created from.
cursor_bucket :: #force_inline proc "contextless" (c: ^Cursor) -> ^Bucket {
	return c.bucket
}

// cursor_close releases the cursor stack and the cursor itself. The pointer
// is invalid after this call.
cursor_close :: proc(c: ^Cursor) {
	if c == nil {
		return
	}
	delete(c.stack)
	c.bucket = nil
	runtime.mem_free(rawptr(c), context.allocator)
}

// cursor_first moves the cursor to the first item and returns its key and
// value. Bucket entries return a nil value.
cursor_first :: proc(c: ^Cursor) -> (key: []u8, value: []u8) {
	k, v, flags := cursor_first_raw(c)
	if (flags & BUCKET_LEAF_FLAG) != 0 {
		return k, nil
	}
	return k, v
}

// cursor_first_raw moves to the first item and returns key, value and flags.
cursor_first_raw :: proc(c: ^Cursor) -> (key: []u8, value: []u8, flags: u32) {
	cursor_assert_open(c)
	for len(c.stack) > 0 {
		pop(&c.stack)
	}
	p, n := bucket_page_node(c.bucket, bucket_root_page(c.bucket))
	append(&c.stack, Elem_Ref{page = p, node = n, index = 0})
	cursor_go_to_first_element_on_stack(c)

	if elem_ref_count(&c.stack[len(c.stack) - 1]) == 0 {
		cursor_next_raw(c)
	}

	rk, rv, rflags := cursor_key_value(c)
	if (rflags & BUCKET_LEAF_FLAG) != 0 {
		return rk, nil, rflags
	}
	return rk, rv, rflags
}

// cursor_last moves the cursor to the last item and returns its key and
// value. Bucket entries return a nil value.
cursor_last :: proc(c: ^Cursor) -> (key: []u8, value: []u8) {
	k, v, flags := cursor_last_raw(c)
	if (flags & BUCKET_LEAF_FLAG) != 0 {
		return k, nil
	}
	return k, v
}

// cursor_last_raw moves to the last item and returns key, value and flags.
cursor_last_raw :: proc(c: ^Cursor) -> (key: []u8, value: []u8, flags: u32) {
	cursor_assert_open(c)
	for len(c.stack) > 0 {
		pop(&c.stack)
	}
	p, n := bucket_page_node(c.bucket, bucket_root_page(c.bucket))
	ref := Elem_Ref {
		page = p,
		node = n,
	}
	ref.index = elem_ref_count(&ref) - 1
	append(&c.stack, ref)
	cursor_last_internal(c)

	for len(c.stack) > 1 && elem_ref_count(&c.stack[len(c.stack) - 1]) == 0 {
		cursor_prev_raw(c)
	}

	if len(c.stack) == 0 {
		return nil, nil, 0
	}

	rk, rv, rflags := cursor_key_value(c)
	if (rflags & BUCKET_LEAF_FLAG) != 0 {
		return rk, nil, rflags
	}
	return rk, rv, rflags
}

// cursor_next moves the cursor to the next item.
cursor_next :: proc(c: ^Cursor) -> (key: []u8, value: []u8) {
	k, v, flags := cursor_next_raw(c)
	if (flags & BUCKET_LEAF_FLAG) != 0 {
		return k, nil
	}
	return k, v
}

// cursor_next_raw moves to the next leaf element and returns key, value and
// flags. At the last element it stays and returns nil.
cursor_next_raw :: proc(c: ^Cursor) -> (key: []u8, value: []u8, flags: u32) {
	cursor_assert_open(c)

	// Fast path: the top stack element is a leaf with a following entry.
	// This is the hot case of sequential iteration; it skips the stack
	// scan, the pop loop and the descent call of the general path.
	if len(c.stack) > 0 {
		ref := &c.stack[len(c.stack) - 1]
		if elem_ref_is_leaf(ref) && ref.index < elem_ref_count(ref) - 1 {
			ref.index = ref.index + 1
			if ref.node != nil {
				inode := &ref.node.inodes[ref.index]
				return inode.key, inode.value, inode.flags
			}
			elem := page_leaf_element(ref.page, u16(ref.index))
			return leaf_element_key(elem), leaf_element_value(elem), elem.flags
		}
	}

	for {
		i := len(c.stack) - 1
		found := false
		for ; i >= 0; i -= 1 {
			elem := &c.stack[i]
			if elem.index < elem_ref_count(elem) - 1 {
				elem.index = elem.index + 1
				found = true
				break
			}
		}

		if !found {
			return nil, nil, 0
		}

		for len(c.stack) > i + 1 {
			pop(&c.stack)
		}
		cursor_go_to_first_element_on_stack(c)

		if elem_ref_count(&c.stack[len(c.stack) - 1]) == 0 {
			continue
		}

		return cursor_key_value(c)
	}
}

// cursor_prev moves the cursor to the previous item.
cursor_prev :: proc(c: ^Cursor) -> (key: []u8, value: []u8) {
	k, v, flags := cursor_prev_raw(c)
	if (flags & BUCKET_LEAF_FLAG) != 0 {
		return k, nil
	}
	return k, v
}

// cursor_prev_raw moves to the previous leaf element and returns key, value
// and flags. At the beginning it stays on the first element.
cursor_prev_raw :: proc(c: ^Cursor) -> (key: []u8, value: []u8, flags: u32) {
	cursor_assert_open(c)

	// Fast path: the top stack element is a leaf with a preceding entry.
	// This mirrors the cursor_next_raw fast path and skips the scan, the
	// pop loop and the descent call of the general path.
	if len(c.stack) > 0 {
		ref := &c.stack[len(c.stack) - 1]
		if elem_ref_is_leaf(ref) && ref.index > 0 {
			ref.index = ref.index - 1
			if ref.node != nil {
				inode := &ref.node.inodes[ref.index]
				return inode.key, inode.value, inode.flags
			}
			elem := page_leaf_element(ref.page, u16(ref.index))
			return leaf_element_key(elem), leaf_element_value(elem), elem.flags
		}
	}

	for i := len(c.stack) - 1; i >= 0; i -= 1 {
		elem := &c.stack[i]
		if elem.index > 0 {
			elem.index = elem.index - 1
			break
		}
		if len(c.stack) == 1 {
			cursor_first_raw(c)
			return nil, nil, 0
		}
		for len(c.stack) > i {
			pop(&c.stack)
		}
	}

	if len(c.stack) == 0 {
		return nil, nil, 0
	}

	cursor_last_internal(c)
	return cursor_key_value(c)
}

// cursor_seek moves the cursor to a given key and returns its key and value.
cursor_seek :: proc(c: ^Cursor, seek: []u8) -> (key: []u8, value: []u8) {
	k, v, flags := cursor_seek_raw(c, seek)
	if ref := &c.stack[len(c.stack) - 1]; ref.index >= elem_ref_count(ref) {
		k, v, flags = cursor_next_raw(c)
	}
	if k == nil {
		return nil, nil
	}
	if (flags & BUCKET_LEAF_FLAG) != 0 {
		return k, nil
	}
	return k, v
}

// cursor_seek_raw moves the cursor to a given key and returns key, value and
// flags. If the key does not exist the next key is used.
cursor_seek_raw :: proc(c: ^Cursor, seek: []u8) -> (key: []u8, value: []u8, flags: u32) {
	cursor_assert_open(c)
	for len(c.stack) > 0 {
		pop(&c.stack)
	}
	cursor_search(c, seek, bucket_root_page(c.bucket))
	return cursor_key_value(c)
}

// cursor_delete removes the current key/value under the cursor.
cursor_delete :: proc(c: ^Cursor) -> Error {
	if c.bucket.tx.db == nil {
		return .TX_CLOSED
	}
	if !bucket_writable(c.bucket) {
		return .TX_NOT_WRITABLE
	}
	key, _, flags := cursor_key_value(c)
	if (flags & BUCKET_LEAF_FLAG) != 0 {
		return .INCOMPATIBLE_VALUE
	}
	node_del(cursor_node(c), key)
	return .NONE
}

// cursor_go_to_first_element_on_stack descends to the first leaf element.
cursor_go_to_first_element_on_stack :: proc(c: ^Cursor) {
	for {
		ref := &c.stack[len(c.stack) - 1]
		if elem_ref_is_leaf(ref) {
			break
		}
		pg_id: Pgid
		if ref.node != nil {
			pg_id = ref.node.inodes[ref.index].pgid
		} else {
			pg_id = page_branch_element(ref.page, u16(ref.index)).pgid
		}
		p, n := bucket_page_node(c.bucket, pg_id)
		append(&c.stack, Elem_Ref{page = p, node = n, index = 0})}
}

// cursor_last_internal descends to the last leaf element under the stack.
cursor_last_internal :: proc(c: ^Cursor) {
	for {
		ref := &c.stack[len(c.stack) - 1]
		if elem_ref_is_leaf(ref) {
			break
		}
		pg_id: Pgid
		if ref.node != nil {
			pg_id = ref.node.inodes[ref.index].pgid
		} else {
			pg_id = page_branch_element(ref.page, u16(ref.index)).pgid
		}
		p, n := bucket_page_node(c.bucket, pg_id)
		next_ref := Elem_Ref {
			page = p,
			node = n,
		}
		next_ref.index = elem_ref_count(&next_ref) - 1
		append(&c.stack, next_ref)
	}
}

// cursor_search recursively binary-searches toward a given key.
cursor_search :: proc(c: ^Cursor, key: []u8, pg_id: Pgid) {
	p, n := bucket_page_node(c.bucket, pg_id)
	if p != nil && !page_is_branch_page(p) && !page_is_leaf_page(p) {
		panic("invalid page type")
	}
	append(&c.stack, Elem_Ref{page = p, node = n})

	if elem_ref_is_leaf(&c.stack[len(c.stack) - 1]) {
		cursor_nsearch(c, key)
		return
	}

	if n != nil {
		cursor_search_node(c, key, n)
		return
	}
	cursor_search_page(c, key, p)
}

// cursor_search_node binary-searches a branch node's inodes.
cursor_search_node :: proc(c: ^Cursor, key: []u8, n: ^Node) {
	exact := false
	index := 0
	lo, hi := 0, len(n.inodes)
	for lo < hi {
		mid := (lo + hi) >> 1
		ret := mem.compare(n.inodes[mid].key, key)
		if ret == 0 {
			exact = true
		}
		if ret < 0 {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	index = lo
	if !exact && index > 0 {
		index = index - 1
	}
	c.stack[len(c.stack) - 1].index = index
	cursor_search(c, key, n.inodes[index].pgid)
}

// cursor_search_page binary-searches a branch page's elements.
cursor_search_page :: proc(c: ^Cursor, key: []u8, p: ^Page) {
	inodes := page_branch_elements(p)
	exact := false
	lo, hi := 0, int(p.count)
	for lo < hi {
		mid := (lo + hi) >> 1
		ret := mem.compare(branch_element_key(&inodes[mid]), key)
		if ret == 0 {
			exact = true
		}
		if ret < 0 {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	index := lo
	if !exact && index > 0 {
		index = index - 1
	}
	c.stack[len(c.stack) - 1].index = index
	cursor_search(c, key, inodes[index].pgid)
}

// cursor_nsearch searches the leaf node on the top of the stack for a key.
cursor_nsearch :: proc(c: ^Cursor, key: []u8) {
	e := &c.stack[len(c.stack) - 1]
	p, n := e.page, e.node

	if n != nil {
		lo, hi := 0, len(n.inodes)
		for lo < hi {
			mid := (lo + hi) >> 1
			if mem.compare(n.inodes[mid].key, key) < 0 {
				lo = mid + 1
			} else {
				hi = mid
			}
		}
		e.index = lo
		return
	}

	inodes := page_leaf_elements(p)
	lo, hi := 0, int(p.count)
	for lo < hi {
		mid := (lo + hi) >> 1
		if mem.compare(leaf_element_key(&inodes[mid]), key) < 0 {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	e.index = lo
}

// cursor_key_value returns the key and value of the current leaf element.
cursor_key_value :: proc "contextless" (c: ^Cursor) -> (key: []u8, value: []u8, flags: u32) {
	ref := &c.stack[len(c.stack) - 1]

	if elem_ref_count(ref) == 0 || ref.index >= elem_ref_count(ref) {
		return nil, nil, 0
	}

	if ref.node != nil {
		inode := &ref.node.inodes[ref.index]
		return inode.key, inode.value, inode.flags
	}

	elem := page_leaf_element(ref.page, u16(ref.index))
	return leaf_element_key(elem), leaf_element_value(elem), elem.flags
}

// cursor_node returns the node that the cursor is currently positioned on.
cursor_node :: proc(c: ^Cursor) -> ^Node {
	verify_assert(len(c.stack) > 0, "accessing a node with a zero-length cursor stack")

	if ref := &c.stack[len(c.stack) - 1]; ref.node != nil && elem_ref_is_leaf(ref) {
		return ref.node
	}

	n := c.stack[0].node
	if n == nil {
		n, _ = bucket_node(c.bucket, c.stack[0].page.id, nil)
	}
	for i in 0 ..< (len(c.stack) - 1) {
		verify_assert(!n.is_leaf, "expected branch node")
		n = node_child_at(n, c.stack[i].index)
	}
	verify_assert(n.is_leaf, "expected leaf node")
	return n
}
