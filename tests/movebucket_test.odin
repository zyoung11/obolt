package tests

import ".."
import "core:fmt"
import "core:os"
import "core:slice"
import "core:testing"

// read_whole_file returns the full content of a file.
read_whole_file :: proc(t: ^testing.T, path: string) -> [dynamic]u8 {
	d: [dynamic]u8
	d.allocator = context.allocator
	f, oerr := os.open(path, os.O_RDONLY, os.Permissions{})
	testing.expect(t, oerr == nil, fmt.aprintf("open {}: {}", path, oerr))
	if f == nil {
		return d
	}
	defer os.close(f)
	st, serr := os.fstat(f, context.allocator)
	testing.expect(t, serr == nil, fmt.aprintf("fstat {}: {}", path, serr))
	if serr != nil {
		return d
	}
	buf, aerr := make([]u8, int(st.size))
	if aerr != nil {
		return d
	}
	n, rerr := os.read_at(f, buf, 0)
	testing.expectf(t, rerr == nil && n == len(buf), "read {}: {}", path, rerr)
	if rerr == nil {
		append(&d, ..buf)
	}
	delete(buf)
	return d
}

// mb_case describes one TestTx_MoveBucket table case.
mb_case :: struct {
	name:                        string,
	src_bucket_path:             []string,
	dst_bucket_path:             []string,
	bucket_to_move:              string,
	bucket_exist_in_src:         bool,
	bucket_exist_in_dst:         bool,
	has_incompatible_key_in_src: bool,
	has_incompatible_key_in_dst: bool,
	expected_err:                obolt.Error,
}

// mb_open_bucket opens the child bucket by name, or the top-level bucket
// when the parent is the root bucket (nil).
mb_open_bucket :: proc(t: ^testing.T, tx: ^obolt.Tx, bk: ^obolt.Bucket, name: string) -> ^obolt.Bucket {
	key := str_to_bytes(name)
	if bk == nil {
		return obolt.tx_bucket(tx, key)
	}
	return obolt.bucket_get_bucket(bk, key)
}

// random_bytes returns a heap buffer of n pseudo-random bytes.
random_bytes :: proc(n: int, rng: ^Go_Rng) -> [dynamic]u8 {
	d: [dynamic]u8
	d.allocator = context.allocator
	i := 0
	for i < n {
		v := go_rng_uint64(rng)
		for j in 0 ..< 8 {
			if i >= n {
				break
			}
			append(&d, u8(v >> cast(u32)(j * 8)))
			i = i + 1
		}
	}
	return d
}

// mb_populate_sample_data fills the bucket with n random key/value pairs.
mb_populate_sample_data :: proc(t: ^testing.T, bk: ^obolt.Bucket, n: int, rng: ^Go_Rng) {
	for i in 0 ..< n {
		key_len := int(go_rng_intn(rng, 1023)) + 1
		val_len := int(go_rng_intn(rng, 1023)) + 1
		key := random_bytes(key_len, rng)
		val := random_bytes(val_len, rng)
		err := obolt.bucket_put(bk, key[:], val[:])
		testing.expect(t, err == .NONE, fmt.aprintf("put: {}", err))
		delete(key)
		delete(val)
	}
}

// mb_create_and_populate creates the child bucket and fills sample data.
mb_create_and_populate :: proc(
	t: ^testing.T,
	tx: ^obolt.Tx,
	bk: ^obolt.Bucket,
	name: string,
	rng: ^Go_Rng,
) -> ^obolt.Bucket {
	key := str_to_bytes(name)
	nb: ^obolt.Bucket = nil
	err: obolt.Error = .NONE
	if bk == nil {
		nb, err = obolt.tx_create_bucket(tx, key)
	} else {
		nb, err = obolt.bucket_create(bk, key)
	}
	testing.expect(t, err == .NONE && nb != nil, fmt.aprintf("create bucket {}: {}", name, err))
	if nb != nil {
		mb_populate_sample_data(t, nb, int(go_rng_intn(rng, 4096)), rng)
	}
	return nb
}

// mb_prepare_buckets opens the bucket chain and creates missing buckets.
mb_prepare_buckets :: proc(t: ^testing.T, tx: ^obolt.Tx, path: []string, rng: ^Go_Rng) -> ^obolt.Bucket {
	bk: ^obolt.Bucket = nil
	for name in path {
		child := mb_open_bucket(t, tx, bk, name)
		if child == nil {
			bk = mb_create_and_populate(t, tx, bk, name, rng)
		} else {
			bk = child
		}
	}
	return bk
}

// mb_dump_ctx carries the source and destination buckets of one clone step.
mb_dump_ctx :: struct {
	src: ^obolt.Bucket,
	dst: ^obolt.Bucket,
}

// mb_clone_cb clones one key/value pair or child bucket from src to dst.
mb_clone_cb :: proc(k: []u8, v: []u8, user_data: rawptr) -> obolt.Error {
	ctx := cast(^mb_dump_ctx)(user_data)
	if v == nil {
		child := obolt.bucket_get_bucket(ctx.src, k)
		dst_child, err := obolt.bucket_create(ctx.dst, k)
		if err != .NONE {
			return err
		}
		if child != nil {
			serr := obolt.bucket_set_sequence(dst_child, obolt.bucket_sequence(child))
			if serr != .NONE {
				return serr
			}
		}
		cctx := mb_dump_ctx {
			src = child,
			dst = dst_child,
		}
		return obolt.bucket_foreach(child, mb_clone_cb, rawptr(&cctx))
	}
	return obolt.bucket_put(ctx.dst, k, v)
}

// mb_dump_root_ctx carries the state of one dump database update.
mb_dump_root_ctx :: struct {
	src:  ^obolt.Bucket,
	name: []u8,
}

// mb_dump_update_cb creates the dump bucket and clones the source into it.
mb_dump_update_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	dctx := cast(^mb_dump_root_ctx)(user_data)
	dst_bucket, err := obolt.tx_create_bucket(tx, dctx.name)
	if err != .NONE {
		return err
	}
	cctx := mb_dump_ctx {
		src = dctx.src,
		dst = dst_bucket,
	}
	return obolt.bucket_foreach(dctx.src, mb_clone_cb, rawptr(&cctx))
}

// mb_dump_bucket clones the bucket tree into a fresh database file.
mb_dump_bucket :: proc(t: ^testing.T, name: string, src: ^obolt.Bucket, path: string) {
	testing.expect(t, src != nil, "dump source bucket is nil")
	if src == nil {
		return
	}
	_ = os.remove(path)
	dst_db, err := obolt.db_open(path, os.Permissions{.Read_User, .Write_User}, nil)
	testing.expect(t, dst_db != nil, fmt.aprintf("dump open: {}", err))
	if dst_db == nil {
		return
	}
	dctx := mb_dump_root_ctx {
		src  = src,
		name = str_to_bytes(name),
	}
	uerr := obolt.db_update(dst_db, mb_dump_update_cb, rawptr(&dctx))
	testing.expect(t, uerr == .NONE, fmt.aprintf("dump update: {}", uerr))
	cerr := obolt.db_close(dst_db)
	testing.expect(t, cerr == .NONE, fmt.aprintf("dump close: {}", cerr))
}

// mb_populate_ctx carries the table case state for the populate callback.
mb_populate_ctx :: struct {
	t:   ^testing.T,
	c:   ^mb_case,
	rng: ^Go_Rng,
}

// mb_populate_cb prepares the source and destination buckets and creates
// the optional incompatible keys of one table case.
mb_populate_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	ctx := cast(^mb_populate_ctx)(user_data)
	c := ctx.c
	src_bucket := mb_prepare_buckets(ctx.t, tx, c.src_bucket_path, ctx.rng)
	dst_bucket := mb_prepare_buckets(ctx.t, tx, c.dst_bucket_path, ctx.rng)
	if c.bucket_exist_in_src {
		mb_create_and_populate(ctx.t, tx, src_bucket, c.bucket_to_move, ctx.rng)
	}
	if c.bucket_exist_in_dst {
		mb_create_and_populate(ctx.t, tx, dst_bucket, c.bucket_to_move, ctx.rng)
	}
	if c.has_incompatible_key_in_src {
		sb := src_bucket
		if sb == nil {
			sb = tx.root
		}
		perr := obolt.bucket_put(sb, str_to_bytes(c.bucket_to_move), str_to_bytes("bar"))
		testing.expect(ctx.t, perr == .NONE, fmt.aprintf("incompatible put src: {}", perr))
	}
	if c.has_incompatible_key_in_dst {
		db := dst_bucket
		if db == nil {
			db = tx.root
		}
		perr := obolt.bucket_put(db, str_to_bytes(c.bucket_to_move), str_to_bytes("bar"))
		testing.expect(ctx.t, perr == .NONE, fmt.aprintf("incompatible put dst: {}", perr))
	}
	return .NONE
}

// mb_move_ctx carries the table case state for the move callback.
mb_move_ctx :: struct {
	t:            ^testing.T,
	c:            ^mb_case,
	rng:          ^Go_Rng,
	before:       string,
	after:        string,
	got_err:      obolt.Error,
	move_attempt: bool,
}

// mb_move_cb prepares the buckets, dumps the source bucket when the move is
// expected to succeed, then performs the move.
mb_move_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	ctx := cast(^mb_move_ctx)(user_data)
	c := ctx.c
	src_bucket := mb_prepare_buckets(ctx.t, tx, c.src_bucket_path, ctx.rng)
	dst_bucket := mb_prepare_buckets(ctx.t, tx, c.dst_bucket_path, ctx.rng)
	if c.expected_err == .NONE {
		bk := mb_open_bucket(ctx.t, tx, src_bucket, c.bucket_to_move)
		mb_dump_bucket(ctx.t, c.bucket_to_move, bk, ctx.before)
	}
	ctx.got_err = obolt.tx_move_bucket(tx, str_to_bytes(c.bucket_to_move), src_bucket, dst_bucket)
	ctx.move_attempt = true
	if c.expected_err == .NONE {
		bk := mb_open_bucket(ctx.t, tx, dst_bucket, c.bucket_to_move)
		mb_dump_bucket(ctx.t, c.bucket_to_move, bk, ctx.after)
	}
	return .NONE
}

@(test)
test_tx_move_bucket :: proc(t: ^testing.T) {
	p_sb12: [2]string = {"sb1", "sb2"}
	p_db12: [2]string = {"db1", "db2"}
	p_empty: [0]string = {}
	p_gp_sb2: [2]string = {"grandparent", "sb2"}
	p_gp_db2: [2]string = {"grandparent", "db2"}

	cases: [dynamic]mb_case
	cases.allocator = context.allocator
	append(&cases, mb_case {
		name = "normal case",
		src_bucket_path = p_sb12[:],
		dst_bucket_path = p_db12[:],
		bucket_to_move = "bucketToMove",
		bucket_exist_in_src = true,
		expected_err = .NONE,
	})
	append(&cases, mb_case {
		name = "the source and target bucket share the same grandparent",
		src_bucket_path = p_gp_sb2[:],
		dst_bucket_path = p_gp_db2[:],
		bucket_to_move = "bucketToMove",
		bucket_exist_in_src = true,
		expected_err = .NONE,
	})
	append(&cases, mb_case {
		name = "bucketToMove is a top level bucket",
		src_bucket_path = p_empty[:],
		dst_bucket_path = p_db12[:],
		bucket_to_move = "bucketToMove",
		bucket_exist_in_src = true,
		expected_err = .NONE,
	})
	append(&cases, mb_case {
		name = "convert bucketToMove to a top level bucket",
		src_bucket_path = p_sb12[:],
		dst_bucket_path = p_empty[:],
		bucket_to_move = "bucketToMove",
		bucket_exist_in_src = true,
		expected_err = .NONE,
	})
	append(&cases, mb_case {
		name = "bucketToMove not exist in source bucket",
		src_bucket_path = p_sb12[:],
		dst_bucket_path = p_db12[:],
		bucket_to_move = "bucketToMove",
		expected_err = .BUCKET_NOT_FOUND,
	})
	append(&cases, mb_case {
		name = "bucketToMove exist in target bucket",
		src_bucket_path = p_sb12[:],
		dst_bucket_path = p_db12[:],
		bucket_to_move = "bucketToMove",
		bucket_exist_in_src = true,
		bucket_exist_in_dst = true,
		expected_err = .BUCKET_EXISTS,
	})
	append(&cases, mb_case {
		name = "incompatible key exist in source bucket",
		src_bucket_path = p_sb12[:],
		dst_bucket_path = p_db12[:],
		bucket_to_move = "bucketToMove",
		has_incompatible_key_in_src = true,
		expected_err = .INCOMPATIBLE_VALUE,
	})
	append(&cases, mb_case {
		name = "incompatible key exist in target bucket",
		src_bucket_path = p_sb12[:],
		dst_bucket_path = p_db12[:],
		bucket_to_move = "bucketToMove",
		bucket_exist_in_src = true,
		has_incompatible_key_in_dst = true,
		expected_err = .INCOMPATIBLE_VALUE,
	})
	append(&cases, mb_case {
		name = "the source and target are the same bucket",
		src_bucket_path = p_sb12[:],
		dst_bucket_path = p_sb12[:],
		bucket_to_move = "bucketToMove",
		bucket_exist_in_src = true,
		expected_err = .SAME_BUCKETS,
	})
	append(&cases, mb_case {
		name = "both the source and target are the root bucket",
		src_bucket_path = p_empty[:],
		dst_bucket_path = p_empty[:],
		bucket_to_move = "bucketToMove",
		bucket_exist_in_src = true,
		expected_err = .SAME_BUCKETS,
	})

	for c, ci in cases {
		db, _ := open_bucket_db(t, fmt.aprintf("move_{}", ci))
		rng := go_rng_new(i64(1000 + ci))
		before := fmt.aprintf("/tmp/obolt_move_before_{}_{}.db", ci, os.get_pid())
		after := fmt.aprintf("/tmp/obolt_move_after_{}_{}.db", ci, os.get_pid())

		pctx := mb_populate_ctx { t = t, c = &cases[ci], rng = &rng }
		err := obolt.db_update(db, mb_populate_cb, rawptr(&pctx))
		testing.expectf(t, err == .NONE, "{}: populate: {}", c.name, err)

		mctx := mb_move_ctx {
			t = t,
			c = &cases[ci],
			rng = &rng,
			before = before,
			after = after,
		}
		err = obolt.db_update(db, mb_move_cb, rawptr(&mctx))
		testing.expectf(t, err == .NONE, "{}: move tx: {}", c.name, err)
		testing.expectf(t, mctx.move_attempt, "{}: move not attempted", c.name)
		testing.expectf(
			t,
			mctx.got_err == c.expected_err,
			"{}: move error: got {}, want {}",
			c.name,
			mctx.got_err,
			c.expected_err,
		)

		if c.expected_err == .NONE {
			before_data := read_whole_file(t, before)
			after_data := read_whole_file(t, after)
			testing.expectf(
				t,
				slice.equal(before_data[:], after_data[:]),
				"{}: dumps differ before and after move",
				c.name,
			)
			delete(before_data)
			delete(after_data)
		}

		_ = os.remove(before)
		_ = os.remove(after)
		cerr := obolt.db_close(db)
		testing.expectf(t, cerr == .NONE, "{}: close: {}", c.name, cerr)
	}
	delete(cases)
}

@(test)
test_bucket_move_bucket_diff_db :: proc(t: ^testing.T) {
	src_db, _ := open_bucket_db(t, "diffdb_src")
	rng1 := go_rng_new(11)
	err := obolt.db_update(src_db, mb_setup_cb, rawptr(&mb_setup_ctx { t = t, path = p_diffdb_src[:], rng = &rng1 }))
	testing.expect(t, err == .NONE, fmt.aprintf("src setup: {}", err))

	dst_db, _ := open_bucket_db(t, "diffdb_dst")
	rng2 := go_rng_new(12)
	err = obolt.db_update(dst_db, mb_setup_cb, rawptr(&mb_setup_ctx { t = t, path = p_diffdb_dst[:], rng = &rng2 }))
	testing.expect(t, err == .NONE, fmt.aprintf("dst setup: {}", err))

	s_tx, berr := obolt.db_begin(src_db, true)
	testing.expect(t, berr == .NONE && s_tx != nil, fmt.aprintf("src begin: {}", berr))
	src_bucket := mb_prepare_buckets(t, s_tx, p_diffdb_src[:], &rng1)

	derr := obolt.db_update(dst_db, mb_diff_db_move_cb, rawptr(&mb_diff_db_ctx {
		t = t,
		src_bucket = src_bucket,
	}))
	testing.expectf(t, derr == .NONE, "{}", derr)

	_ = obolt.tx_rollback(s_tx)
	scerr := obolt.db_close(src_db)
	testing.expect(t, scerr == .NONE, fmt.aprintf("src close: {}", scerr))
	dcerr := obolt.db_close(dst_db)
	testing.expect(t, dcerr == .NONE, fmt.aprintf("dst close: {}", dcerr))
}

p_diffdb_src: [2]string = {"sb1", "sb2"}
p_diffdb_dst: [2]string = {"db1", "db2"}

// mb_setup_ctx carries the bucket chain path of one setup update.
mb_setup_ctx :: struct {
	t:    ^testing.T,
	path: []string,
	rng:  ^Go_Rng,
}

// mb_setup_cb prepares the bucket chain in the update transaction.
mb_setup_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	ctx := cast(^mb_setup_ctx)(user_data)
	mb_prepare_buckets(ctx.t, tx, ctx.path, ctx.rng)
	return .NONE
}

// mb_diff_db_ctx carries the foreign source bucket for the cross-database move.
mb_diff_db_ctx :: struct {
	t:          ^testing.T,
	src_bucket: ^obolt.Bucket,
	got_err:    obolt.Error,
}

// mb_diff_db_move_cb moves the foreign bucket into the target and records
// the error.
mb_diff_db_move_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	ctx := cast(^mb_diff_db_ctx)(user_data)
	dst_bucket := mb_prepare_buckets(ctx.t, tx, p_diffdb_dst[:], nil)
	ctx.got_err = obolt.bucket_move_bucket(ctx.src_bucket, str_to_bytes("bucketToMove"), dst_bucket)
	testing.expectf(
		ctx.t,
		ctx.got_err == .DIFFERENT_DB,
		"move error: got {}, want {}",
		ctx.got_err,
		obolt.error_to_string(.DIFFERENT_DB),
	)
	return .NONE
}

@(test)
test_bucket_write_after_move_bucket :: proc(t: ^testing.T) {
	db, _ := open_bucket_db(t, "write_after_move")
	err := obolt.db_update(db, mb_write_after_setup_cb, nil)
	testing.expect(t, err == .NONE, fmt.aprintf("setup: {}", err))

	err = obolt.db_update(db, mb_write_after_move_cb, nil)
	testing.expectf(t, err == .NONE, "move and write: {}", err)

	vctx := mb_view_t { t = t }
	verr := obolt.db_view(db, mb_write_after_view_cb, rawptr(&vctx))
	testing.expectf(t, verr == .NONE, "view: {}", verr)
	cerr := obolt.db_close(db)
	testing.expect(t, cerr == .NONE, fmt.aprintf("close: {}", cerr))
}

// mb_write_after_setup_cb creates b1, b2 and the child bucket to move.
mb_write_after_setup_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	b1, err := obolt.tx_create_bucket(tx, str_to_bytes("b1"))
	if err != .NONE {
		return err
	}
	_, err = obolt.tx_create_bucket(tx, str_to_bytes("b2"))
	if err != .NONE {
		return err
	}
	_, err = obolt.bucket_create(b1, str_to_bytes("childToMove"))
	if err != .NONE {
		return err
	}
	return .NONE
}

// mb_write_after_move_ctx carries the moved child bucket reference.
mb_write_after_move_ctx :: struct {
	child: ^obolt.Bucket,
}

// mb_write_after_move_cb moves childToMove from b1 to b2 and writes through
// the old bucket reference.
mb_write_after_move_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	b1 := obolt.tx_bucket(tx, str_to_bytes("b1"))
	b2 := obolt.tx_bucket(tx, str_to_bytes("b2"))
	child := obolt.bucket_get_bucket(b1, str_to_bytes("childToMove"))
	merr := obolt.tx_move_bucket(tx, str_to_bytes("childToMove"), b1, b2)
	if merr != .NONE {
		return merr
	}
	return obolt.bucket_put(child, str_to_bytes("foo"), str_to_bytes("bar"))
}

// mb_write_after_view_cb verifies the written value under b2.
mb_write_after_view_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	vctx := cast(^mb_view_t)(user_data)
	b2 := obolt.tx_bucket(tx, str_to_bytes("b2"))
	testing.expect(vctx.t, b2 != nil, "b2 missing")
	if b2 == nil {
		return .NONE
	}
	child := obolt.bucket_get_bucket(b2, str_to_bytes("childToMove"))
	testing.expect(vctx.t, child != nil, "childToMove missing under b2")
	if child == nil {
		return .NONE
	}
	v := obolt.bucket_get(child, str_to_bytes("foo"))
	testing.expect(vctx.t, v != nil, "foo missing")
	if v != nil {
		testing.expect(vctx.t, slice.equal(v, str_to_bytes("bar")), "foo value mismatch")
	}
	return .NONE
}

// t is captured through a context struct to keep the callback free of
// captures; the write-after test passes its testing.T here.
mb_view_t :: struct {
	t: ^testing.T,
}

@(test)
test_tx_move_bucket_multiple_times_cyclic :: proc(t: ^testing.T) {
	db, _ := open_bucket_db(t, "cyclic_multi")
	err := obolt.db_update(db, mb_cyclic_multi_setup_cb, nil)
	testing.expectf(t, err == .NONE, "setup: {}", err)

	mctx := mb_cyclic_move_ctx { t = t }
	err = obolt.db_update(db, mb_cyclic_multi_move_cb, rawptr(&mctx))
	testing.expectf(t, err == .NONE, "move tx: {}", err)
	testing.expectf(
		t,
		mctx.move_err == .CYCLIC_BUCKET_MOVE,
		"second move: got {}, want {}",
		mctx.move_err,
		obolt.error_to_string(.CYCLIC_BUCKET_MOVE),
	)
	cerr := obolt.db_close(db)
	testing.expect(t, cerr == .NONE, fmt.aprintf("close: {}", cerr))
}

// mb_cyclic_move_ctx carries the second move error of the cyclic test.
mb_cyclic_move_ctx :: struct {
	t:        ^testing.T,
	move_err: obolt.Error,
}

// mb_cyclic_multi_setup_cb creates a/b and x.
mb_cyclic_multi_setup_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	a, err := obolt.tx_create_bucket(tx, str_to_bytes("a"))
	if err != .NONE {
		return err
	}
	_, err = obolt.bucket_create(a, str_to_bytes("b"))
	if err != .NONE {
		return err
	}
	_, err = obolt.tx_create_bucket(tx, str_to_bytes("x"))
	if err != .NONE {
		return err
	}
	return .NONE
}

// mb_cyclic_multi_move_cb moves b into x, then moves x into b.
mb_cyclic_multi_move_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	ctx := cast(^mb_cyclic_move_ctx)(user_data)
	a := obolt.tx_bucket(tx, str_to_bytes("a"))
	x := obolt.tx_bucket(tx, str_to_bytes("x"))
	b := obolt.bucket_get_bucket(a, str_to_bytes("b"))
	testing.expect(ctx.t, b != nil, "b missing")
	testing.expect(ctx.t, b != nil && obolt.bucket_root_page(b) == 0, "b root not inline")
	merr := obolt.tx_move_bucket(tx, str_to_bytes("b"), a, x)
	if merr != .NONE {
		return merr
	}
	ctx.move_err = obolt.tx_move_bucket(tx, str_to_bytes("x"), nil, b)
	return .NONE
}

// mb_cyclic_case describes one cyclic move table case.
mb_cyclic_case :: struct {
	name:          string,
	dst_bucket_path: []string,
}

@(test)
test_tx_move_bucket_cyclic :: proc(t: ^testing.T) {
	p_child: [1]string = {"child"}
	p_child_grandchild: [2]string = {"child", "grandchild"}
	p_empty: [0]string = {}

	cases: [dynamic]mb_cyclic_case
	cases.allocator = context.allocator
	append(&cases, mb_cyclic_case { name = "moving a bucket into itself", dst_bucket_path = p_empty[:] })
	append(&cases, mb_cyclic_case { name = "moving a bucket into its own child", dst_bucket_path = p_child[:] })
	append(&cases, mb_cyclic_case { name = "moving a bucket into its own grandchild", dst_bucket_path = p_child_grandchild[:] })

	for c, ci in cases {
		db, _ := open_bucket_db(t, fmt.aprintf("cyclic_{}", ci))
		rng := go_rng_new(i64(20 + ci))
		err := obolt.db_update(db, mb_cyclic_setup_cb, rawptr(&mb_cyclic_setup_ctx {
			t = t,
			path = p_sb12_cyclic[:],
			dst_path = c.dst_bucket_path,
			rng = &rng,
		}))
		testing.expectf(t, err == .NONE, "{}: setup: {}", c.name, err)

		mctx := mb_cyclic_move_ctx2 { t = t, dst_path = c.dst_bucket_path }
		err = obolt.db_update(db, mb_cyclic_move_cb2, rawptr(&mctx))
		testing.expectf(t, err == .NONE, "{}: move tx: {}", c.name, err)
		testing.expectf(
			t,
			mctx.got_err == .CYCLIC_BUCKET_MOVE,
			"{}: move: got {}, want {}",
			c.name,
			mctx.got_err,
			obolt.error_to_string(.CYCLIC_BUCKET_MOVE),
		)
		cerr := obolt.db_close(db)
		testing.expectf(t, cerr == .NONE, "{}: close: {}", c.name, cerr)
	}
	delete(cases)
}

p_sb12_cyclic: [2]string = {"sb1", "sb2"}

// mb_cyclic_setup_ctx carries the source bucket path of the cyclic setup.
mb_cyclic_setup_ctx :: struct {
	t:        ^testing.T,
	path:     []string,
	dst_path: []string,
	rng:       ^Go_Rng,
}

// mb_cyclic_setup_cb creates the source chain, the moved bucket and the
// nested destination path inside the moved bucket.
mb_cyclic_setup_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	ctx := cast(^mb_cyclic_setup_ctx)(user_data)
	src_bucket := mb_prepare_buckets(ctx.t, tx, ctx.path, ctx.rng)
	moved := mb_create_and_populate(ctx.t, tx, src_bucket, "bucketToMove", ctx.rng)
	testing.expect(ctx.t, moved != nil, "moved bucket missing")
	if moved == nil {
		return .NONE
	}
	nested := moved
	for name in ctx.dst_path {
		nested = mb_create_and_populate(ctx.t, tx, nested, name, ctx.rng)
		if nested == nil {
			return .INTERNAL
		}
	}
	return .NONE
}

// mb_cyclic_move_ctx2 carries the nested destination path of one cyclic case.
mb_cyclic_move_ctx2 :: struct {
	t:        ^testing.T,
	dst_path: []string,
	got_err:  obolt.Error,
}

// mb_cyclic_move_cb2 moves the bucket into one of its own descendants.
mb_cyclic_move_cb2 :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	ctx := cast(^mb_cyclic_move_ctx2)(user_data)
	src_bucket := mb_prepare_buckets(ctx.t, tx, p_sb12_cyclic[:], nil)
	moved := obolt.bucket_get_bucket(src_bucket, str_to_bytes("bucketToMove"))
	testing.expect(ctx.t, moved != nil, "moved bucket missing")
	if moved == nil {
		return .NONE
	}
	dst := moved
	for name in ctx.dst_path {
		dst = obolt.bucket_get_bucket(dst, str_to_bytes(name))
		testing.expectf(ctx.t, dst != nil, "nested bucket {} missing", name)
		if dst == nil {
			return .NONE
		}
	}
	ctx.got_err = obolt.tx_move_bucket(tx, str_to_bytes("bucketToMove"), src_bucket, dst)
	return .NONE
}

@(test)
test_tx_move_bucket_cyclic_with_inline_bucket :: proc(t: ^testing.T) {
	db, _ := open_bucket_db(t, "cyclic_inline")
	err := obolt.db_update(db, mb_cyclic_inline_setup_cb, nil)
	testing.expectf(t, err == .NONE, "setup: {}", err)

	mctx := mb_cyclic_inline_move_ctx { t = t }
	err = obolt.db_update(db, mb_cyclic_inline_move_cb, rawptr(&mctx))
	testing.expectf(t, err == .NONE, "move tx: {}", err)
	testing.expectf(
		t,
		mctx.got_err == .CYCLIC_BUCKET_MOVE,
		"move: got {}, want {}",
		mctx.got_err,
		obolt.error_to_string(.CYCLIC_BUCKET_MOVE),
	)
	cerr := obolt.db_close(db)
	testing.expect(t, cerr == .NONE, fmt.aprintf("close: {}", cerr))
}

// mb_cyclic_inline_move_ctx carries the move error of the inline test.
mb_cyclic_inline_move_ctx :: struct {
	t:        ^testing.T,
	got_err:  obolt.Error,
}

// mb_cyclic_inline_setup_cb creates b1/b2/b3 where b3 is an inline bucket.
mb_cyclic_inline_setup_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	b1, err := obolt.tx_create_bucket_if_not_exists(tx, str_to_bytes("b1"))
	if err != .NONE {
		return err
	}
	b2, cerr := obolt.bucket_create_if_not_exists(b1, str_to_bytes("b2"))
	if cerr != .NONE {
		return cerr
	}
	b3, berr := obolt.bucket_create_if_not_exists(b2, str_to_bytes("b3"))
	if berr != .NONE {
		return berr
	}
	return obolt.bucket_put(b3, str_to_bytes("key"), str_to_bytes("value"))
}

// mb_cyclic_inline_move_cb moves b2 into its inline descendant b3.
mb_cyclic_inline_move_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	ctx := cast(^mb_cyclic_inline_move_ctx)(user_data)
	b1 := obolt.tx_bucket(tx, str_to_bytes("b1"))
	b2 := obolt.bucket_get_bucket(b1, str_to_bytes("b2"))
	b3 := obolt.bucket_get_bucket(b2, str_to_bytes("b3"))
	testing.expect(ctx.t, b1 != nil && b2 != nil && b3 != nil, "bucket chain missing")
	if b1 == nil || b2 == nil || b3 == nil {
		return .NONE
	}
	ctx.got_err = obolt.tx_move_bucket(tx, str_to_bytes("b2"), b1, b3)
	return .NONE
}

// mb_diff_tx_case describes one DiffTx table case.
mb_diff_tx_case :: struct {
	name:             string,
	src_bucket_path:  []string,
	dst_bucket_path:  []string,
	is_src_writable:  bool,
	is_dst_writable:  bool,
	expected_err:     obolt.Error,
}

@(test)
test_bucket_move_bucket_diff_tx :: proc(t: ^testing.T) {
	p_sb12: [2]string = {"sb1", "sb2"}
	p_db12: [2]string = {"db1", "db2"}
	cases: [dynamic]mb_diff_tx_case
	cases.allocator = context.allocator
	append(&cases, mb_diff_tx_case {
		name = "src is RWTx and target is RTx",
		src_bucket_path = p_sb12[:],
		dst_bucket_path = p_db12[:],
		is_src_writable = true,
		is_dst_writable = false,
		expected_err = .TX_NOT_WRITABLE,
	})
	append(&cases, mb_diff_tx_case {
		name = "src is RTx and target is RWTx",
		src_bucket_path = p_sb12[:],
		dst_bucket_path = p_db12[:],
		is_src_writable = false,
		is_dst_writable = true,
		expected_err = .TX_NOT_WRITABLE,
	})

	for c, ci in cases {
		db, _ := open_bucket_db(t, fmt.aprintf("difftx_{}", ci))
		rng := go_rng_new(i64(30 + ci))
		err := obolt.db_update(db, mb_diff_tx_setup_cb, rawptr(&mb_diff_tx_setup_ctx {
			t = t,
			src_path = c.src_bucket_path,
			dst_path = c.dst_bucket_path,
			rng = &rng,
		}))
		testing.expectf(t, err == .NONE, "{}: setup: {}", c.name, err)

		s_tx, berr := obolt.db_begin(db, c.is_src_writable)
		testing.expectf(t, berr == .NONE && s_tx != nil, "{}: src begin: {}", c.name, berr)
		src_bucket := mb_prepare_buckets(t, s_tx, c.src_bucket_path, &rng)

		d_tx, berr2 := obolt.db_begin(db, c.is_dst_writable)
		testing.expectf(t, berr2 == .NONE && d_tx != nil, "{}: dst begin: {}", c.name, berr2)
		dst_bucket := mb_prepare_buckets(t, d_tx, c.dst_bucket_path, &rng)

		if src_bucket != nil && dst_bucket != nil {
			merr := obolt.bucket_move_bucket(src_bucket, str_to_bytes("bucketToMove"), dst_bucket)
			testing.expectf(
				t,
				merr == c.expected_err,
				"{}: move: got {}, want {}",
				c.name,
				merr,
				c.expected_err,
			)
		}

		_ = obolt.tx_rollback(s_tx)
		_ = obolt.tx_rollback(d_tx)
		cerr := obolt.db_close(db)
		testing.expectf(t, cerr == .NONE, "{}: close: {}", c.name, cerr)
	}
	delete(cases)
}

// mb_diff_tx_setup_ctx carries the two bucket chains of the DiffTx setup.
mb_diff_tx_setup_ctx :: struct {
	t:         ^testing.T,
	src_path:  []string,
	dst_path:  []string,
	rng:       ^Go_Rng,
}

// mb_diff_tx_setup_cb creates the source and destination bucket chains.
mb_diff_tx_setup_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	ctx := cast(^mb_diff_tx_setup_ctx)(user_data)
	mb_prepare_buckets(ctx.t, tx, ctx.src_path, ctx.rng)
	mb_prepare_buckets(ctx.t, tx, ctx.dst_path, ctx.rng)
	return .NONE
}

@(test)
test_bucket_move_bucket_preserves_sequence :: proc(t: ^testing.T) {
	db, _ := open_bucket_db(t, "preserve_seq")
	err := obolt.db_update(db, mb_preserve_seq_setup_cb, nil)
	testing.expectf(t, err == .NONE, "setup: {}", err)
	err = obolt.db_view(db, mb_preserve_seq_view_cb, rawptr(&mb_view_t { t = t }))
	testing.expectf(t, err == .NONE, "view: {}", err)
	cerr := obolt.db_close(db)
	testing.expect(t, cerr == .NONE, fmt.aprintf("close: {}", cerr))
}

// mb_preserve_seq_setup_cb moves a sequence-bearing bucket and checks the
// sequence survives the move.
mb_preserve_seq_setup_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	src, err := obolt.tx_create_bucket(tx, str_to_bytes("src"))
	if err != .NONE {
		return err
	}
	dst, derr := obolt.tx_create_bucket(tx, str_to_bytes("dst"))
	if derr != .NONE {
		return derr
	}
	child, cerr := obolt.bucket_create(src, str_to_bytes("child"))
	if cerr != .NONE {
		return cerr
	}
	err = obolt.bucket_set_sequence(child, 42)
	if err != .NONE {
		return err
	}
	merr := obolt.bucket_move_bucket(src, str_to_bytes("child"), dst)
	if merr != .NONE {
		return merr
	}
	moved := obolt.bucket_get_bucket(dst, str_to_bytes("child"))
	if moved == nil {
		return .BUCKET_NOT_FOUND
	}
	if obolt.bucket_sequence(moved) != 42 {
		return .INTERNAL
	}
	return .NONE
}

// mb_preserve_seq_view_cb checks the moved bucket keeps its sequence after
// the transaction commits.
mb_preserve_seq_view_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	vctx := cast(^mb_view_t)(user_data)
	dst := obolt.tx_bucket(tx, str_to_bytes("dst"))
	if dst == nil {
		return .BUCKET_NOT_FOUND
	}
	child := obolt.bucket_get_bucket(dst, str_to_bytes("child"))
	if child == nil {
		return .BUCKET_NOT_FOUND
	}
	testing.expect(
		vctx.t,
		obolt.bucket_sequence(child) == 42,
		fmt.aprintf("sequence: got {}", obolt.bucket_sequence(child)),
	)
	return .NONE
}