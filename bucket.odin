package obolt

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:slice"

// MIN_FILL_PERCENT is the lower clamp for the bucket fill percent.
MIN_FILL_PERCENT :: 0.1

// MAX_FILL_PERCENT is the upper clamp for the bucket fill percent.
MAX_FILL_PERCENT :: 1.0

// DEFAULT_FILL_PERCENT is the percentage that split pages are filled with.
DEFAULT_FILL_PERCENT :: 0.5

// Bucket is a collection of key/value pairs inside the database. A Bucket
// holds mutable state shared by pointer across the transaction and must
// never be copied by value.
Bucket :: struct {
	in_bucket:       ^In_Bucket,
	in_bucket_owned: bool,
	tx:              ^Tx,
	buckets:         map[string]^Bucket,
	page:            ^Page,
	root_node:       ^Node,
	nodes:           map[Pgid]^Node,
	fill_percent:    f64,
}

// Bucket_Structure describes the recursive structure of a bucket.
Bucket_Structure :: struct {
	name:     string,
	key_n:    int,
	children: [dynamic]Bucket_Structure,
}

// Bucket_Stats records statistics about resources used by a bucket.
Bucket_Stats :: struct {
	branch_page_n:       int,
	branch_overflow_n:   int,
	leaf_page_n:         int,
	leaf_overflow_n:     int,
	key_n:               int,
	depth:               int,
	branch_alloc:        int,
	branch_inuse:        int,
	leaf_alloc:          int,
	leaf_inuse:          int,
	bucket_n:            int,
	inline_bucket_n:     int,
	inline_bucket_inuse: int,
}

// bucket_stats_add accumulates other into s, mirroring BucketStats.Add.
bucket_stats_add :: proc(s: ^Bucket_Stats, other: Bucket_Stats) {
	s.branch_page_n = s.branch_page_n + other.branch_page_n
	s.branch_overflow_n = s.branch_overflow_n + other.branch_overflow_n
	s.leaf_page_n = s.leaf_page_n + other.leaf_page_n
	s.leaf_overflow_n = s.leaf_overflow_n + other.leaf_overflow_n
	s.key_n = s.key_n + other.key_n
	if s.depth < other.depth {
		s.depth = other.depth
	}
	s.branch_alloc = s.branch_alloc + other.branch_alloc
	s.branch_inuse = s.branch_inuse + other.branch_inuse
	s.leaf_alloc = s.leaf_alloc + other.leaf_alloc
	s.leaf_inuse = s.leaf_inuse + other.leaf_inuse
	s.bucket_n = s.bucket_n + other.bucket_n
	s.inline_bucket_n = s.inline_bucket_n + other.inline_bucket_n
	s.inline_bucket_inuse = s.inline_bucket_inuse + other.inline_bucket_inuse
}

// clone_bytes returns a copy of a byte slice. The copy preserves a nil
// input and gives zero-length input a non-nil data pointer, mirroring Go's
// cloneBytes so a stored empty value stays distinct from a missing key.
clone_bytes :: proc(v: []u8) -> []u8 {
	if raw_data(v) == nil {
		return nil
	}
	n := len(v)
	if n == 0 {
		n = 1
	}
	out, aerr := make([]u8, n)
	if aerr != nil {
		panic("out of memory")
	}
	copy(out, v)
	return out[:len(v)]
}

// empty_value_byte backs the zero-length slice returned by empty_value.
empty_value_byte: u8

// empty_value returns a zero-length slice with a non-nil data pointer so a
// zero-length value is distinguishable from a missing key on every read path.
empty_value :: proc "contextless" () -> []u8 {
	return slice.bytes_from_ptr(&empty_value_byte, 0)
}

// bucket_root_page returns the root page id of the bucket.
bucket_root_page :: #force_inline proc "contextless" (b: ^Bucket) -> Pgid {
	return b.in_bucket.root
}

// bucket_set_root_page sets the root page id of the bucket.
bucket_set_root_page :: #force_inline proc "contextless" (b: ^Bucket, id: Pgid) {
	b.in_bucket.root = id
}

// bucket_writable reports whether the bucket is writable.
bucket_writable :: #force_inline proc "contextless" (b: ^Bucket) -> bool {
	return b.tx.writable
}

// bucket_tx returns the transaction of the bucket.
bucket_tx :: #force_inline proc "contextless" (b: ^Bucket) -> ^Tx {
	return b.tx
}

// new_bucket returns a new bucket associated with a transaction.
new_bucket :: proc(tx: ^Tx) -> (^Bucket, Error) {
	b, aerr := new(Bucket)
	if aerr != nil {
		return nil, .NO_MEMORY
	}
	ib, iberr := new(In_Bucket)
	if iberr != nil {
		runtime.mem_free(rawptr(b), context.allocator)
		return nil, .NO_MEMORY
	}
	b.in_bucket = ib
	b.in_bucket_owned = true
	b.tx = tx
	b.fill_percent = DEFAULT_FILL_PERCENT
	b.buckets = make(map[string]^Bucket, 16)
	if tx.writable {
		b.nodes = make(map[Pgid]^Node, 16)
	}
	return b, .NONE
}

// bucket_free_bucket_memory releases the Odin heap memory of one bucket
// without touching database pages.
bucket_free_bucket_memory :: proc(b: ^Bucket) {
	if b.in_bucket_owned && b.in_bucket != nil {
		runtime.mem_free(rawptr(b.in_bucket), context.allocator)
		b.in_bucket = nil
		b.in_bucket_owned = false
	}
	if b.nodes != nil {
		delete(b.nodes)
	}
	if b.root_node != nil {
		bucket_free_node(node_root(b.root_node))
		b.root_node = nil
	}
	if b.buckets != nil {
		for _, child in b.buckets {
			bucket_free_tree(child)
		}
		delete(b.buckets)
	}
}

// bucket_free_node recursively releases one node and everything below it,
// including heap-owned inode payloads.
bucket_free_node :: proc(n: ^Node) {
	if n == nil {
		return
	}
	for child in n.children {
		bucket_free_node(child)
	}
	for inode in n.inodes {
		if inode.key_heap {
			delete(inode.key)
		}
		if inode.value_heap {
			delete(inode.value)
		}
	}
	delete(n.inodes)
	delete(n.children)
	runtime.mem_free(rawptr(n), context.allocator)
}

// bucket_free_tree recursively releases the heap memory of a bucket tree.
bucket_free_tree :: proc(b: ^Bucket) {
	if b == nil {
		return
	}
	bucket_free_bucket_memory(b)
	runtime.mem_free(rawptr(b), context.allocator)
}

// bucket_cursor creates a cursor associated with the bucket.
bucket_cursor :: proc(b: ^Bucket) -> (^Cursor, Error) {
	if b == nil || b.tx == nil || b.tx.db == nil {
		return nil, .TX_CLOSED
	}
	b.tx.stats.cursor_count = b.tx.stats.cursor_count + 1
	c, aerr := new(Cursor)
	if aerr != nil {
		return nil, .NO_MEMORY
	}
	c.bucket = b
	return c, .NONE
}

// bucket_get_bucket retrieves a nested bucket by name, or nil.
bucket_get_bucket :: proc(b: ^Bucket, name: []u8) -> ^Bucket {
	if b.buckets != nil {
		if child := b.buckets[string(name)]; child != nil {
			return child
		}
	}

	c, cerr := bucket_cursor(b)
	if cerr != .NONE {
		panic("bucket_get_bucket: cursor allocation failed")
	}
	defer cursor_close(c)
	k, v, flags := cursor_seek_raw(c, name)

	if !slice.equal(name, k) || (flags & BUCKET_LEAF_FLAG) == 0 {
		return nil
	}

	child := bucket_open_bucket(b, v)
	if b.buckets != nil {
		b.buckets[string(name)] = child
	}
	return child
}

// bucket_open_bucket re-interprets a sub-bucket value as a Bucket.
bucket_open_bucket :: proc(b: ^Bucket, value: []u8) -> ^Bucket {
	child, err := new_bucket(b.tx)
	if err != .NONE {
		panic("bucket_open_bucket: allocation failed")
	}
	ierr := bucket_initialize_bucket(child, value)
	if ierr != .NONE {
		bucket_free_tree(child)
		panic("bucket_open_bucket: initialize failed")
	}
	return child
}

// bucket_initialize_bucket points the bucket header at a serialized value.
// Unaligned values are copied into a heap buffer that the bucket owns.
bucket_initialize_bucket :: proc(b: ^Bucket, value: []u8) -> Error {
	if len(value) < BUCKET_HEADER_SIZE {
		return .INTERNAL
	}
	unaligned := (cast(uintptr)(rawptr(&value[0]))) & 7 != 0
	buf := value
	cloned := false
	if unaligned {
		buf = clone_bytes(value)
		cloned = true
	}

	if b.tx.writable && !unaligned {
		ib, aerr := new(In_Bucket)
		if aerr != nil {
			if cloned {
				delete(buf)
			}
			return .NO_MEMORY
		}
		ib^ = (transmute(^In_Bucket)(rawptr(&buf[0])))^
		if b.in_bucket_owned {
			runtime.mem_free(rawptr(b.in_bucket), context.allocator)
		}
		b.in_bucket = ib
		b.in_bucket_owned = true
	} else {
		if b.in_bucket_owned {
			runtime.mem_free(rawptr(b.in_bucket), context.allocator)
		}
		b.in_bucket = transmute(^In_Bucket)(rawptr(&buf[0]))
		b.in_bucket_owned = cloned
	}

	if b.in_bucket.root == 0 {
		b.page = in_bucket_inline_page(buf)
	}
	return .NONE
}

// bucket_create creates a new bucket at the given key.
bucket_create :: proc(b: ^Bucket, key: []u8) -> (^Bucket, Error) {
	lg := db_logger(b.tx.db)
	if b.tx.db == nil {
		return nil, .TX_CLOSED
	}
	if !b.tx.writable {
		return nil, .TX_NOT_WRITABLE
	}
	if len(key) == 0 {
		return nil, .BUCKET_NAME_REQUIRED
	}


	c, cerr := bucket_cursor(b)
	if cerr != .NONE {
		return nil, cerr
	}
	defer cursor_close(c)
	k, _, flags := cursor_seek_raw(c, key)

	if slice.equal(key, k) {
		if (flags & BUCKET_LEAF_FLAG) != 0 {
			return nil, .BUCKET_EXISTS
		}
		return nil, .INCOMPATIBLE_VALUE
	}

	tmp, aerr := new(Bucket)
	if aerr != nil {
		return nil, .NO_MEMORY
	}
	ib, iberr := new(In_Bucket)
	if iberr != nil {
		runtime.mem_free(rawptr(tmp), context.allocator)
		return nil, .NO_MEMORY
	}
	tmp.in_bucket = ib
	tmp.in_bucket_owned = true
	tmp.tx = b.tx
	tmp.fill_percent = DEFAULT_FILL_PERCENT
	root_node, rerr := new(Node)
	if rerr != nil {
		runtime.mem_free(rawptr(ib), context.allocator)
		runtime.mem_free(rawptr(tmp), context.allocator)
		return nil, .NO_MEMORY
	}
	root_node.is_leaf = true
	tmp.root_node = root_node

	value, werr := bucket_write(tmp)
	if werr != .NONE {
		runtime.mem_free(rawptr(ib), context.allocator)
		runtime.mem_free(rawptr(tmp), context.allocator)
		runtime.mem_free(rawptr(root_node), context.allocator)
		return nil, werr
	}

	runtime.mem_free(rawptr(ib), context.allocator)
	runtime.mem_free(rawptr(tmp), context.allocator)
	runtime.mem_free(rawptr(root_node), context.allocator)

	perr := node_put(cursor_node(c), key, key, value, 0, BUCKET_LEAF_FLAG)
	delete(value)
	if perr != .NONE {
		return nil, perr
	}

	b.page = nil

	return bucket_get_bucket(b, key), .NONE
}

// bucket_create_if_not_exists creates a bucket when it is missing.
bucket_create_if_not_exists :: proc(b: ^Bucket, key: []u8) -> (^Bucket, Error) {
	if b.tx.db == nil {
		return nil, .TX_CLOSED
	}
	if !b.tx.writable {
		return nil, .TX_NOT_WRITABLE
	}
	if len(key) == 0 {
		return nil, .BUCKET_NAME_REQUIRED
	}


	if b.buckets != nil {
		if child := b.buckets[string(key)]; child != nil {
			return child, .NONE
		}
	}

	c, cerr := bucket_cursor(b)
	if cerr != .NONE {
		return nil, cerr
	}
	defer cursor_close(c)
	k, v, flags := cursor_seek_raw(c, key)

	if slice.equal(key, k) {
		if (flags & BUCKET_LEAF_FLAG) != 0 {
			child := bucket_open_bucket(b, v)
			if b.buckets != nil {
				b.buckets[string(key)] = child
			}
			return child, .NONE
		}
		return nil, .INCOMPATIBLE_VALUE
	}

	tmp, aerr := new(Bucket)
	if aerr != nil {
		return nil, .NO_MEMORY
	}
	ib, iberr := new(In_Bucket)
	if iberr != nil {
		runtime.mem_free(rawptr(tmp), context.allocator)
		return nil, .NO_MEMORY
	}
	tmp.in_bucket = ib
	tmp.in_bucket_owned = true
	tmp.tx = b.tx
	tmp.fill_percent = DEFAULT_FILL_PERCENT
	root_node, rerr := new(Node)
	if rerr != nil {
		runtime.mem_free(rawptr(ib), context.allocator)
		runtime.mem_free(rawptr(tmp), context.allocator)
		return nil, .NO_MEMORY
	}
	root_node.is_leaf = true
	tmp.root_node = root_node

	value, werr := bucket_write(tmp)
	if werr != .NONE {
		runtime.mem_free(rawptr(ib), context.allocator)
		runtime.mem_free(rawptr(tmp), context.allocator)
		runtime.mem_free(rawptr(root_node), context.allocator)
		return nil, werr
	}

	runtime.mem_free(rawptr(ib), context.allocator)
	runtime.mem_free(rawptr(tmp), context.allocator)
	runtime.mem_free(rawptr(root_node), context.allocator)

	perr := node_put(cursor_node(c), key, key, value, 0, BUCKET_LEAF_FLAG)
	delete(value)
	if perr != .NONE {
		return nil, perr
	}

	b.page = nil

	return bucket_get_bucket(b, key), .NONE
}

// bucket_free_node_map flat-frees every node struct in a detached nodes map
// without recursing into children. Mid-transaction trees contain no split
// nodes, so every node is a map entry.
bucket_free_node_map :: proc(nodes: map[Pgid]^Node) {
	if nodes == nil {
		return
	}
	for _, n in nodes {
		for inode in n.inodes {
			if inode.key_heap {
				delete(inode.key)
			}
			if inode.value_heap {
				delete(inode.value)
			}
		}
		delete(n.inodes)
		delete(n.children)
		runtime.mem_free(rawptr(n), context.allocator)
	}
	delete(nodes)
}

// bucket_delete_bucket deletes a bucket at the given key.
bucket_delete_bucket :: proc(b: ^Bucket, key: []u8) -> Error {
	if b.tx.db == nil {
		return .TX_CLOSED
	}
	if !bucket_writable(b) {
		return .TX_NOT_WRITABLE
	}

	c, cerr := bucket_cursor(b)
	if cerr != .NONE {
		return cerr
	}
	defer cursor_close(c)
	k, _, flags := cursor_seek_raw(c, key)

	if !slice.equal(key, k) {
		return .BUCKET_NOT_FOUND
	}
	if (flags & BUCKET_LEAF_FLAG) == 0 {
		return .INCOMPATIBLE_VALUE
	}

	child := bucket_get_bucket(b, key)
	ferr := bucket_foreach_bucket(child, delete_child_cb, rawptr(child))
	if ferr != .NONE {
		return ferr
	}

	if b.buckets != nil {
		delete_key(&b.buckets, string(key))
	}

	node_map := child.nodes
	child.nodes = nil
	child.root_node = nil
	bucket_free(child)
	bucket_free_node_map(node_map)

	node_del(cursor_node(c), key)

	return .NONE
}

// bucket_move_bucket moves a sub-bucket to the destination bucket.
bucket_move_bucket :: proc(b: ^Bucket, key: []u8, dst_bucket: ^Bucket) -> Error {
	if b.tx.db == nil || dst_bucket.tx.db == nil {
		return .TX_CLOSED
	}
	if !bucket_writable(b) || !bucket_writable(dst_bucket) {
		return .TX_NOT_WRITABLE
	}

	if db_path(b.tx.db) != db_path(dst_bucket.tx.db) || b.tx != dst_bucket.tx {
		return .DIFFERENT_DB
	}


	c, cerr := bucket_cursor(b)
	if cerr != .NONE {
		return cerr
	}
	defer cursor_close(c)
	k, v, flags := cursor_seek_raw(c, key)

	if !slice.equal(key, k) {
		return .BUCKET_NOT_FOUND
	}
	if (flags & BUCKET_LEAF_FLAG) == 0 {
		return .INCOMPATIBLE_VALUE
	}

	if b == dst_bucket ||
	   (bucket_root_page(b) == bucket_root_page(dst_bucket) && bucket_root_page(b) != 0) {
		return .SAME_BUCKETS
	}

	child_bucket := bucket_get_bucket(b, key)
	if bucket_contains_bucket(child_bucket, dst_bucket) {
		return .CYCLIC_BUCKET_MOVE
	}

	cur_dst, derr := bucket_cursor(dst_bucket)
	if derr != .NONE {
		return derr
	}
	defer cursor_close(cur_dst)
	k, _, flags = cursor_seek_raw(cur_dst, key)

	if slice.equal(key, k) {
		if (flags & BUCKET_LEAF_FLAG) != 0 {
			return .BUCKET_EXISTS
		}
		return .INCOMPATIBLE_VALUE
	}

	new_value := clone_bytes(v)

	if b.buckets != nil {
		delete_key(&b.buckets, string(key))
	}
	node_del(cursor_node(c), key)

	ib_dst := transmute(^In_Bucket)(rawptr(&new_value[0]))
	ib_dst^ = child_bucket.in_bucket^
	perr := node_put(cursor_node(cur_dst), key, key, new_value, 0, BUCKET_LEAF_FLAG)
	if perr != .NONE {
		bucket_free_tree(child_bucket)
		delete(new_value)
		return perr
	}

	ierr := bucket_initialize_bucket(child_bucket, new_value)
	delete(new_value)
	if ierr != .NONE {
		bucket_free_tree(child_bucket)
		return ierr
	}
	if dst_bucket.buckets != nil {
		dst_bucket.buckets[string(key)] = child_bucket
	}

	return .NONE
}

// Contains_State carries the arguments of the contains-bucket walk.
Contains_State :: struct {
	ancestor: ^Bucket,
	target:   ^Bucket,
	found:    bool,
}

// contains_bucket_cb recurses through sub-buckets looking for the target.
contains_bucket_cb :: proc(k: []u8, user_data: rawptr) -> Error {
	st := cast(^Contains_State)(user_data)
	if st.found {
		return .NONE
	}
	if child := bucket_get_bucket(st.ancestor, k);
	   child != nil && bucket_contains_bucket(child, st.target) {
		st.found = true
	}
	return .NONE
}

// bucket_contains_bucket reports whether target is the ancestor itself or
// nested anywhere within the ancestor's subtree.
bucket_contains_bucket :: proc(ancestor: ^Bucket, target: ^Bucket) -> bool {
	if ancestor == target ||
	   (bucket_root_page(ancestor) == bucket_root_page(target) &&
			   bucket_root_page(ancestor) != 0) {
		return true
	}

	st := Contains_State {
		ancestor = ancestor,
		target   = target,
	}
	_ = bucket_foreach_bucket(ancestor, contains_bucket_cb, rawptr(&st))
	return st.found
}

// bucket_inspect returns the structure of the bucket.
bucket_inspect :: proc(b: ^Bucket) -> Bucket_Structure {
	return bucket_recursively_inspect(b, str_to_bytes("root"))
}

// bucket_recursively_inspect recurses into child buckets.
bucket_recursively_inspect :: proc(b: ^Bucket, name: []u8) -> Bucket_Structure {
	bs := Bucket_Structure {
		name = string(name),
	}

	key_n := 0
	c, cerr := bucket_cursor(b)
	if cerr != .NONE {
		panic("bucket_recursively_inspect: cursor allocation failed")
	}
	defer cursor_close(c)
	for k, _, flags := cursor_first_raw(c); k != nil; k, _, flags = cursor_next_raw(c) {
		if (flags & BUCKET_LEAF_FLAG) != 0 {
			child_bucket := bucket_get_bucket(b, k)
			child_bs := bucket_recursively_inspect(child_bucket, k)
			append(&bs.children, child_bs)
			if b.buckets == nil {
				bucket_free_tree(child_bucket)
			}
		} else {
			key_n = key_n + 1
		}
	}
	bs.key_n = key_n

	return bs
}

// bucket_get retrieves the value for a key, or nil for buckets and misses.
// A stored zero-length value returns a non-nil empty slice.
bucket_get :: proc(b: ^Bucket, key: []u8) -> []u8 {
	c, cerr := bucket_cursor(b)
	if cerr != .NONE {
		panic("bucket_get: cursor allocation failed")
	}
	defer cursor_close(c)
	k, v, flags := cursor_seek_raw(c, key)

	if (flags & BUCKET_LEAF_FLAG) != 0 {
		return nil
	}
	if !slice.equal(key, k) {
		return nil
	}
	return v
}

// bucket_put sets the value for a key in the bucket. A zero-length value is
// stored as a zero-length value and reads back as a non-nil empty slice, so
// it stays distinct from a missing key.
bucket_put :: proc(b: ^Bucket, key: []u8, value: []u8) -> Error {
	if b.tx.db == nil {
		return .TX_CLOSED
	}
	if !bucket_writable(b) {
		return .TX_NOT_WRITABLE
	}
	if len(key) == 0 {
		return .KEY_REQUIRED
	}
	if len(key) > MAX_KEY_SIZE {
		return .KEY_TOO_LARGE
	}
	if i64(len(value)) > MAX_VALUE_SIZE {
		return .VALUE_TOO_LARGE
	}


	c, cerr := bucket_cursor(b)
	if cerr != .NONE {
		return cerr
	}
	defer cursor_close(c)
	k, _, flags := cursor_seek_raw(c, key)

	if slice.equal(key, k) && (flags & BUCKET_LEAF_FLAG) != 0 {
		return .INCOMPATIBLE_VALUE
	}

	stored := value
	if len(value) == 0 {
		stored = empty_value()
	}
	return node_put(cursor_node(c), key, key, stored, 0, 0)
}

// bucket_delete removes a key from the bucket.
bucket_delete :: proc(b: ^Bucket, key: []u8) -> Error {
	if b.tx.db == nil {
		return .TX_CLOSED
	}
	if !bucket_writable(b) {
		return .TX_NOT_WRITABLE
	}

	c, cerr := bucket_cursor(b)
	if cerr != .NONE {
		return cerr
	}
	defer cursor_close(c)
	k, _, flags := cursor_seek_raw(c, key)

	if !slice.equal(key, k) {
		return .NONE
	}
	if (flags & BUCKET_LEAF_FLAG) != 0 {
		return .INCOMPATIBLE_VALUE
	}

	node_del(cursor_node(c), key)
	return .NONE
}

// bucket_sequence returns the current sequence without incrementing.
bucket_sequence :: #force_inline proc "contextless" (b: ^Bucket) -> u64 {
	return b.in_bucket.sequence
}

// bucket_set_sequence updates the sequence number for the bucket.
bucket_set_sequence :: proc(b: ^Bucket, v: u64) -> Error {
	if b.tx.db == nil {
		return .TX_CLOSED
	}
	if !bucket_writable(b) {
		return .TX_NOT_WRITABLE
	}
	if b.root_node == nil {
		_, nerr := bucket_node(b, bucket_root_page(b), nil)
		if nerr != .NONE {
			return nerr
		}
	}
	b.in_bucket.sequence = v
	return .NONE
}

// bucket_next_sequence returns an autoincrementing integer for the bucket.
bucket_next_sequence :: proc(b: ^Bucket) -> (seq: u64, err: Error) {
	if b.tx.db == nil {
		return 0, .TX_CLOSED
	}
	if !bucket_writable(b) {
		return 0, .TX_NOT_WRITABLE
	}
	if b.root_node == nil {
		_, nerr := bucket_node(b, bucket_root_page(b), nil)
		if nerr != .NONE {
			return 0, nerr
		}
	}
	in_bucket_inc_sequence(b.in_bucket)
	return b.in_bucket.sequence, .NONE
}

// bucket_foreach executes fn for each key/value pair in the bucket.
bucket_foreach :: proc(
	b: ^Bucket,
	fn: proc(k: []u8, v: []u8, user_data: rawptr) -> Error,
	user_data: rawptr,
) -> Error {
	if b.tx.db == nil {
		return .TX_CLOSED
	}
	c, cerr := bucket_cursor(b)
	if cerr != .NONE {
		return cerr
	}
	defer cursor_close(c)
	for k, v := cursor_first(c); k != nil; k, v = cursor_next(c) {
		err := fn(k, v, user_data)
		if err != .NONE {
			return err
		}
	}
	return .NONE
}

// bucket_foreach_bucket executes fn for each sub-bucket key.
bucket_foreach_bucket :: proc(
	b: ^Bucket,
	fn: proc(k: []u8, user_data: rawptr) -> Error,
	user_data: rawptr,
) -> Error {
	if b.tx.db == nil {
		return .TX_CLOSED
	}
	c, cerr := bucket_cursor(b)
	if cerr != .NONE {
		return cerr
	}
	defer cursor_close(c)
	for k, _, flags := cursor_first_raw(c); k != nil; k, _, flags = cursor_next_raw(c) {
		if (flags & BUCKET_LEAF_FLAG) != 0 {
			err := fn(k, user_data)
			if err != .NONE {
				return err
			}
		}
	}
	return .NONE
}

// delete_child_cb deletes one child bucket, used by bucket_delete_bucket.
delete_child_cb :: proc(k: []u8, user_data: rawptr) -> Error {
	child := cast(^Bucket)(user_data)
	return bucket_delete_bucket(child, k)
}

// Bucket_Stats_Ctx carries the accumulators of the stats page walk.
Bucket_Stats_Ctx :: struct {
	b:         ^Bucket,
	s:         Bucket_Stats,
	sub_stats: Bucket_Stats,
}

// bucket_stats_page_cb accumulates stats for one page of a bucket tree.
bucket_stats_page_cb :: proc(p: ^Page, depth: int, pgidstack: []Pgid, user_data: rawptr) {
	ctx := cast(^Bucket_Stats_Ctx)(user_data)
	b := ctx.b
	s := &ctx.s

	if page_is_leaf_page(p) {
		s.key_n = s.key_n + int(p.count)

		used := PAGE_HEADER_SIZE
		if p.count != 0 {
			used += LEAF_PAGE_ELEMENT_SIZE * (int(p.count) - 1)
			last_element := page_leaf_element(p, p.count - 1)
			used += int(last_element.pos) + int(last_element.ksize) + int(last_element.vsize)
		}

		if bucket_root_page(b) == 0 {
			s.inline_bucket_inuse = s.inline_bucket_inuse + used
		} else {
			s.leaf_page_n = s.leaf_page_n + 1
			s.leaf_inuse = s.leaf_inuse + used
			s.leaf_overflow_n = s.leaf_overflow_n + int(p.overflow)

			for i in 0 ..< int(p.count) {
				e := page_leaf_element(p, u16(i))
				if (e.flags & BUCKET_LEAF_FLAG) != 0 {
					v := leaf_element_value(e)
					child := bucket_open_bucket(b, v)
					child_stats := bucket_stats(child)
					bucket_stats_add(&ctx.sub_stats, child_stats)
					bucket_free_tree(child)
				}
			}
		}
	} else if page_is_branch_page(p) {
		s.branch_page_n = s.branch_page_n + 1

		used := PAGE_HEADER_SIZE
		if p.count != 0 {
			last_element := page_branch_element(p, p.count - 1)
			used += BRANCH_PAGE_ELEMENT_SIZE * (int(p.count) - 1)
			used += int(last_element.pos) + int(last_element.ksize)
		}

		s.branch_inuse = s.branch_inuse + used
		s.branch_overflow_n = s.branch_overflow_n + int(p.overflow)
	}

	if depth + 1 > s.depth {
		s.depth = depth + 1
	}
}

// bucket_stats returns statistics on the bucket.
bucket_stats :: proc(b: ^Bucket) -> Bucket_Stats {
	ctx := Bucket_Stats_Ctx {
		b = b,
	}
	page_size := b.tx.db.page_size
	ctx.s.bucket_n = ctx.s.bucket_n + 1
	if bucket_root_page(b) == 0 {
		ctx.s.inline_bucket_n = ctx.s.inline_bucket_n + 1
	}
	bucket_for_each_page(b, bucket_stats_page_cb, rawptr(&ctx))

	ctx.s.branch_alloc = (ctx.s.branch_page_n + ctx.s.branch_overflow_n) * int(page_size)
	ctx.s.leaf_alloc = (ctx.s.leaf_page_n + ctx.s.leaf_overflow_n) * int(page_size)

	ctx.s.depth = ctx.s.depth + ctx.sub_stats.depth
	bucket_stats_add(&ctx.s, ctx.sub_stats)
	return ctx.s
}

// bucket_for_each_page iterates over every page in a bucket, including
// inline pages.
bucket_for_each_page :: proc(
	b: ^Bucket,
	fn: proc(p: ^Page, depth: int, pgidstack: []Pgid, user_data: rawptr),
	user_data: rawptr,
) {
	if b.page != nil {
		stack: [dynamic]Pgid
		append(&stack, bucket_root_page(b))
		fn(b.page, 0, stack[:], user_data)
		delete(stack)
		return
	}
	tx_for_each_page(b.tx, bucket_root_page(b), fn, user_data)
}

// bucket_for_each_page_node iterates over every page or node in a bucket.
bucket_for_each_page_node :: proc(
	b: ^Bucket,
	fn: proc(p: ^Page, n: ^Node, depth: int, user_data: rawptr),
	user_data: rawptr,
) {
	if b.page != nil {
		fn(b.page, nil, 0, user_data)
		return
	}
	bucket_for_each_page_node_internal(b, bucket_root_page(b), 0, fn, user_data)
}

// bucket_for_each_page_node_internal recurses over branch children.
bucket_for_each_page_node_internal :: proc(
	b: ^Bucket,
	pg_id: Pgid,
	depth: int,
	fn: proc(p: ^Page, n: ^Node, depth: int, user_data: rawptr),
	user_data: rawptr,
) {
	p, n := bucket_page_node(b, pg_id)
	fn(p, n, depth, user_data)
	if p != nil {
		if page_is_branch_page(p) {
			for i in 0 ..< int(p.count) {
				elem := page_branch_element(p, u16(i))
				bucket_for_each_page_node_internal(b, elem.pgid, depth + 1, fn, user_data)
			}
		}
	} else {
		if !n.is_leaf {
			for inode in n.inodes {
				bucket_for_each_page_node_internal(b, inode.pgid, depth + 1, fn, user_data)
			}
		}
	}
}

// bucket_spill writes all the nodes for this bucket to dirty pages.
bucket_spill :: proc(b: ^Bucket) -> Error {
	for name, child in b.buckets {
		value: []u8
		if bucket_inlineable(child) {
			bucket_free(child)
			v, werr := bucket_write(child)
			if werr != .NONE {
				return werr
			}
			value = v
		} else {
			serr := bucket_spill(child)
			if serr != .NONE {
				return serr
			}
			vv, aerr := make([]u8, BUCKET_HEADER_SIZE)
			if aerr != nil {
				return .NO_MEMORY
			}
			ib_dst := transmute(^In_Bucket)(rawptr(&vv[0]))
			ib_dst^ = child.in_bucket^
			value = vv
		}

		if child.root_node == nil {
			delete(value)
			continue
		}

		{
			c, cerr := bucket_cursor(b)
			if cerr != .NONE {
				delete(value)
				return cerr
			}
			defer cursor_close(c)
			name_bytes := str_to_bytes(name)
			k, _, flags := cursor_seek_raw(c, name_bytes)
			if !slice.equal(name_bytes, k) {
				panic("misplaced bucket header")
			}
			if (flags & BUCKET_LEAF_FLAG) == 0 {
				panic("unexpected bucket header flag")
			}
			perr := node_put(cursor_node(c), name_bytes, name_bytes, value, 0, BUCKET_LEAF_FLAG)
			delete(value)
			if perr != .NONE {
				return perr
			}
		}
	}

	if b.root_node == nil {
		return .NONE
	}

	err := node_spill(b.root_node)
	if err != .NONE {
		return err
	}
	b.root_node = node_root(b.root_node)

	if b.root_node.pgid >= b.tx.meta.pgid {
		panic("pgid above high water mark")
	}
	bucket_set_root_page(b, b.root_node.pgid)

	return .NONE
}

// bucket_inlineable returns true if a bucket is small enough to be written
// inline and contains no subbuckets.
bucket_inlineable :: proc(b: ^Bucket) -> bool {
	n := b.root_node
	if n == nil || !n.is_leaf {
		return false
	}
	size := PAGE_HEADER_SIZE
	for inode in n.inodes {
		size += LEAF_PAGE_ELEMENT_SIZE + len(inode.key) + len(inode.value)
		if (inode.flags & BUCKET_LEAF_FLAG) != 0 {
			return false
		}
		if u64(size) > bucket_max_inline_bucket_size(b) {
			return false
		}
	}
	return true
}

// bucket_max_inline_bucket_size returns the inline candidate threshold.
bucket_max_inline_bucket_size :: #force_inline proc "contextless" (b: ^Bucket) -> u64 {
	return u64(b.tx.db.page_size) / 4
}

// bucket_write allocates and writes a bucket to a byte slice.
bucket_write :: proc(b: ^Bucket) -> ([]u8, Error) {
	n := b.root_node
	value, aerr := make([]u8, BUCKET_HEADER_SIZE + node_size(n))
	if aerr != nil {
		return nil, .NO_MEMORY
	}
	ib_dst := transmute(^In_Bucket)(rawptr(&value[0]))
	ib_dst^ = b.in_bucket^
	p := transmute(^Page)(rawptr(
			cast(uintptr)(rawptr(&value[0])) + cast(uintptr)(BUCKET_HEADER_SIZE),
		))
	werr := node_write(n, p)
	if werr != .NONE {
		delete(value)
		return nil, werr
	}
	return value, .NONE
}

// bucket_rebalance attempts to balance all nodes.
bucket_rebalance :: proc(b: ^Bucket) {
	for _, n in b.nodes {
		node_rebalance(n)
	}
	for _, child in b.buckets {
		bucket_rebalance(child)
	}
}

// bucket_node creates a node from a page and associates it with a parent.
bucket_node :: proc(b: ^Bucket, pg_id: Pgid, parent: ^Node) -> (^Node, Error) {
	if b.nodes == nil {
		panic(
			fmt.aprintf(
				"bucket_node: nodes map expected, pgid={}, root={}, b={}, txroot={}, writable={}",
				u64(pg_id),
				u64(bucket_root_page(b)),
				rawptr(b),
				rawptr(b.tx.root),
				b.tx.writable,
			),
		)
	}
	if n, ok := b.nodes[pg_id]; ok {
		return n, .NONE
	}

	n, aerr := new(Node)
	if aerr != nil {
		return nil, .NO_MEMORY
	}
	n.bucket = b
	n.parent = parent
	if parent == nil {
		b.root_node = n
	} else {
		append(&parent.children, n)
	}

	p := b.page
	if p == nil {
		p = tx_page(b.tx, pg_id)
	} else {
		verify_assert(pg_id == 0, "page ID isn't 0 for an inline bucket")
	}

	rerr := node_read(n, p)
	if rerr != .NONE {
		runtime.mem_free(rawptr(n), context.allocator)
		return nil, rerr
	}
	b.nodes[pg_id] = n

	b.tx.stats.node_count = b.tx.stats.node_count + 1

	return n, .NONE
}

// bucket_free_page_cb releases one page or node of a bucket to the freelist.
bucket_free_page_cb :: proc(p: ^Page, n: ^Node, depth: int, user_data: rawptr) {
	tx := cast(^Tx)(user_data)
	if p != nil {
		ferr := freelist_free(tx.db.freelist, tx.meta.txid, p)
		if ferr != .NONE {
			panic("bucket_free: freelist error")
		}
	} else {
		node_free(n)
	}
}

// bucket_free recursively frees all pages in the bucket.
bucket_free :: proc(b: ^Bucket) {
	if bucket_root_page(b) == 0 {
		return
	}
	bucket_for_each_page_node(b, bucket_free_page_cb, rawptr(b.tx))
	bucket_set_root_page(b, 0)
}

// bucket_dereference removes all references to the old mmap.
bucket_dereference :: proc(b: ^Bucket) {
	if b.root_node != nil {
		node_dereference(node_root(b.root_node))
	}
	for _, child in b.buckets {
		bucket_dereference(child)
	}
}

// bucket_page_node returns the in-memory node if it exists, otherwise the
// underlying page.
bucket_page_node :: proc(b: ^Bucket, id: Pgid) -> (^Page, ^Node) {
	if bucket_root_page(b) == 0 {
		verify_assert(id == 0, "inline bucket non-zero page access")
		if b.root_node != nil {
			return nil, b.root_node
		}
		return b.page, nil
	}
	if b.nodes != nil {
		if n, ok := b.nodes[id]; ok {
			return nil, n
		}
	}
	return tx_page(b.tx, id), nil
}

// str_to_bytes converts a string to a byte slice view.
str_to_bytes :: proc "contextless" (s: string) -> []u8 {
	return slice.bytes_from_ptr(raw_data(s), len(s))
}
