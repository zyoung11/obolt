package obolt

// Compact_State carries the mutable state of the compact walk: the
// destination transaction, the running transaction byte size and the bucket
// key path from the root to the current bucket.
Compact_State :: struct {
	dst:         ^DB,
	src_tx:      ^Tx,
	tx:          ^Tx,
	size:        i64,
	tx_max_size: i64,
	keypath:     [dynamic][]u8,
}

// Walk_Bucket_Ctx carries the parent bucket and key path for one walkBucket
// child iteration.
Walk_Bucket_Ctx :: struct {
	st:      ^Compact_State,
	parent:  ^Bucket,
	keypath: ^[dynamic][]u8,
}

// compact creates a copy of the source database in the destination database,
// reclaiming space the source no longer uses. tx_max_size limits the
// transaction size and may trigger intermediate commits. A value of zero
// ignores transaction sizes.
compact :: proc(dst: ^DB, src: ^DB, tx_max_size: i64) -> Error {
	tx, err := db_begin(dst, true)
	if err != .NONE {
		return err
	}

	st := Compact_State {
		dst         = dst,
		tx          = tx,
		tx_max_size = tx_max_size,
	}
	st.keypath.allocator = context.allocator

	werr := db_view(src, compact_view_cb, rawptr(&st))

	result := werr
	if result == .NONE {
		cerr := tx_commit(tx)
		tx = nil
		if cerr != .NONE {
			result = cerr
		}
	}
	if tx != nil {
		if temp := tx_rollback(tx); temp != .NONE {
			result = temp
		}
	}

	delete(st.keypath)
	return result
}

// compact_view_cb mirrors walk: it opens a read transaction on the source
// and walks every top-level bucket.
compact_view_cb :: proc(tx: ^Tx, user_data: rawptr) -> Error {
	st := cast(^Compact_State)(user_data)
	st.src_tx = tx
	return bucket_foreach_bucket(tx.root, compact_top_bucket_cb, user_data)
}

// compact_top_bucket_cb walks one top-level bucket of the source.
compact_top_bucket_cb :: proc(k: []u8, user_data: rawptr) -> Error {
	st := cast(^Compact_State)(user_data)
	b := bucket_get_bucket(st.src_tx.root, k)
	return walk_bucket(b, &st.keypath, k, nil, bucket_sequence(b), user_data)
}

// walk_bucket mirrors bbolt's walkBucket: it calls compact_walk_fn for the
// current entry, then recurses into every child when the entry is a bucket.
walk_bucket :: proc(
	b: ^Bucket,
	keypath: ^[dynamic][]u8,
	k: []u8,
	v: []u8,
	seq: u64,
	user_data: rawptr,
) -> Error {
	if err := compact_walk_fn(keypath, k, v, seq, user_data); err != .NONE {
		return err
	}
	if v != nil {
		return .NONE
	}

	append(keypath, k)
	defer pop(keypath)

	ctx := Walk_Bucket_Ctx {
		st      = cast(^Compact_State)(user_data),
		parent  = b,
		keypath = keypath,
	}
	return bucket_foreach(b, walk_bucket_child_cb, rawptr(&ctx))
}

// walk_bucket_child_cb mirrors the walkBucket child loop. Bucket children
// recurse with their own sequence; key/value children recurse with the
// parent's sequence.
walk_bucket_child_cb :: proc(k: []u8, v: []u8, user_data: rawptr) -> Error {
	ctx := cast(^Walk_Bucket_Ctx)(user_data)
	if v == nil {
		child := bucket_get_bucket(ctx.parent, k)
		return walk_bucket(child, ctx.keypath, k, nil, bucket_sequence(child), rawptr(ctx.st))
	}
	return walk_bucket(ctx.parent, ctx.keypath, k, v, bucket_sequence(ctx.parent), rawptr(ctx.st))
}

// compact_walk_fn is the callback invoked for every key discovered by walk.
// keys is the list of keys to descend to the bucket owning k/v. A nil value
// marks a bucket entry.
compact_walk_fn :: proc(
	keys: ^[dynamic][]u8,
	k: []u8,
	v: []u8,
	seq: u64,
	user_data: rawptr,
) -> Error {
	st := cast(^Compact_State)(user_data)

	sz := i64(len(k)) + i64(len(v))
	if st.size + sz > st.tx_max_size && st.tx_max_size != 0 {
		if cerr := tx_commit(st.tx); cerr != .NONE {
			return cerr
		}
		new_tx, berr := db_begin(st.dst, true)
		if berr != .NONE {
			return berr
		}
		st.tx = new_tx
		st.size = 0
	}
	st.size = st.size + sz

	nk := len(keys^)
	if nk == 0 {
		bkt, err := tx_create_bucket(st.tx, k)
		if err != .NONE {
			return err
		}
		return bucket_set_sequence(bkt, seq)
	}

	b := tx_bucket(st.tx, keys^[0])
	if nk > 1 {
		for i in 1 ..< nk {
			b = bucket_get_bucket(b, keys^[i])
		}
	}

	b.fill_percent = 1.0

	if v == nil {
		bkt, err := bucket_create(b, k)
		if err != .NONE {
			return err
		}
		return bucket_set_sequence(bkt, seq)
	}

	return bucket_put(b, k, v)
}
