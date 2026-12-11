package tests

import ".."
import "core:fmt"
import "core:os"
import "core:slice"
import "core:testing"

// db_meta_page_header_size is the byte size of a page header.
db_meta_page_header_size :: 16

// db_meta_version_off is the byte offset of the version field in Meta.
db_meta_version_off :: db_meta_page_header_size + 4

// db_meta_pgid_off is the byte offset of the pgid field in Meta.
db_meta_pgid_off :: db_meta_page_header_size + 40

// write_file_at writes data to path at the given offset.
write_file_at :: proc(t: ^testing.T, path: string, data: []u8, off: i64) {
	f, oerr := os.open(path, os.O_RDWR, os.Permissions{})
	testing.expectf(t, oerr == nil, "open {}: {}", path, oerr)
	if f == nil {
		return
	}
	n, werr := os.write_at(f, data, off)
	testing.expectf(t, werr == nil && n == len(data), "write {}: {}", path, werr)
	derr := os.close(f)
	testing.expectf(t, derr == nil, "close {}: {}", path, derr)
}

// bump_meta_field increments a little-endian integer field of the meta
// pages in the file at path. which selects the target: 0 both, 1 meta0,
// 2 meta1.
bump_meta_field :: proc(
	t: ^testing.T,
	path: string,
	page_size: i64,
	off: i64,
	size: int,
	which: i32,
) {
	buf := read_whole_file(t, path)
	testing.expect(t, len(buf) > 0, "read db file failed")
	if len(buf) == 0 {
		return
	}
	for i in 0 ..= 1 {
		if (which == 1 && i == 1) || (which == 2 && i == 0) {
			continue
		}
		off_i64 := i64(i) * page_size + off
		val: u64 = 0
		for j in 0 ..< size {
			val = val + (u64(buf[off_i64 + i64(j)]) << u64(8 * j))
		}
		val = val + 1
		for j in 0 ..< size {
			buf[off_i64 + i64(j)] = u8(val >> u64(8 * j))
		}
	}
	f, oerr := os.open(path, os.O_RDWR, os.Permissions{})
	testing.expectf(t, oerr == nil, "open {}: {}", path, oerr)
	if f == nil {
		return
	}
	n, werr := os.write_at(f, buf[:], 0)
	testing.expectf(t, werr == nil && n == len(buf), "write {}: {}", path, werr)
	os.close(f)
	delete(buf)
}

// fill_ctx carries the parameters of a fill transaction.
fill_ctx :: struct {
	bucket:     string,
	num_keys:   int,
	value_size: int,
}

// fill_cb inserts num_keys keys with fixed-size values in one tx.
fill_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	ctx := cast(^fill_ctx)(user_data)
	b, err := obolt.tx_create_bucket_if_not_exists(tx, str_to_bytes(ctx.bucket))
	if err != .NONE {
		return err
	}
	value := repeat_bytes(0, ctx.value_size)
	defer delete(value)
	for k in 0 ..< ctx.num_keys {
		key := key8_bytes(k)
		perr := obolt.bucket_put(b, key, value)
		delete(key)
		if perr != .NONE {
			return perr
		}
	}
	return .NONE
}

// fill_bucket inserts num_keys keys into the bucket in a single tx.
fill_bucket :: proc(
	t: ^testing.T,
	db: ^obolt.DB,
	bucket: string,
	num_keys: int,
	value_size: int,
) -> obolt.Error {
	ctx := fill_ctx {
		bucket     = bucket,
		num_keys   = num_keys,
		value_size = value_size,
	}
	return obolt.db_update(db, fill_cb, rawptr(&ctx))
}

// create_filled_db opens a db with the given options, forces the alloc size
// jump and fills it with num_keys 1KB keys.
create_filled_db :: proc(
	t: ^testing.T,
	path: string,
	opts: ^obolt.Options,
	alloc_size: i64,
	num_keys: int,
) -> ^obolt.DB {
	db, err := obolt.db_open(path, os.Permissions{.Read_User, .Write_User}, opts)
	testing.expectf(t, db != nil, "open {}: {}", path, err)
	if db == nil {
		return nil
	}
	db.alloc_size = alloc_size
	uerr := fill_bucket(t, db, "data", num_keys, 1000)
	testing.expectf(t, uerr == .NONE, "fill: {}", uerr)
	return db
}

// os_page_size returns the OS page size by opening a scratch database.
os_page_size :: proc(t: ^testing.T) -> i64 {
	path := temp_db_path(t, fmt.aprintf("os_page_{}", os.get_pid()))
	defer os.remove(path)
	db, err := obolt.db_open(path, os.Permissions{.Read_User, .Write_User}, nil)
	testing.expect(t, db != nil, fmt.aprintf("open scratch: {}", err))
	if db == nil {
		return 0
	}
	sz := obolt.db_info(db).page_size
	obolt.db_close(db)
	return i64(sz)
}

@(test)
test_open :: proc(t: ^testing.T) {
	path := temp_db_path(t, "open")
	defer os.remove(path)
	db, err := obolt.db_open(path, os.Permissions{.Read_User, .Write_User}, nil)
	testing.expectf(t, db != nil, "open: {}", err)
	if db == nil {
		return
	}
	testing.expectf(t, db.path == path, "unexpected path: {}", db.path)
	derr := obolt.db_close(db)
	testing.expectf(t, derr == .NONE, "close: {}", derr)
}

@(test)
test_open_err_path_required :: proc(t: ^testing.T) {
	_, err := obolt.db_open("", os.Permissions{.Read_User, .Write_User}, nil)
	testing.expect(t, err != .NONE, "expected error for blank path")
}

@(test)
test_open_err_not_exists :: proc(t: ^testing.T) {
	path := temp_db_path(t, "not_exists")
	defer os.remove(path)
	bad := fmt.aprintf("{}/bad-path", path)
	_, err := obolt.db_open(bad, os.Permissions{.Read_User, .Write_User}, nil)
	testing.expect(t, err != .NONE, "expected error for missing parent dir")
}

@(test)
test_open_err_invalid :: proc(t: ^testing.T) {
	path := temp_db_path(t, "invalid")
	defer os.remove(path)
	f, oerr := os.create(path)
	testing.expectf(t, oerr == nil, "create: {}", oerr)
	if f != nil {
		n, werr := os.write(f, str_to_bytes("this is not a bolt database\n"))
		testing.expectf(t, werr == nil && n > 0, "write: {}", werr)
		os.close(f)
	}
	_, err := obolt.db_open(path, os.Permissions{.Read_User, .Write_User}, nil)
	testing.expectf(
		t,
		err == .INVALID,
		"open invalid: got {}, want {}",
		err,
		obolt.error_to_string(.INVALID),
	)
}

@(test)
test_open_err_version_mismatch :: proc(t: ^testing.T) {
	page_size := os_page_size(t)
	if page_size != 4096 {
		return
	}
	path := temp_db_path(t, "version_mismatch")
	defer os.remove(path)
	db, err := obolt.db_open(path, os.Permissions{.Read_User, .Write_User}, nil)
	testing.expect(t, db != nil, fmt.aprintf("open: {}", err))
	if db != nil {
		obolt.db_close(db)
	}
	bump_meta_field(t, path, page_size, db_meta_version_off, 4, 0)
	_, err = obolt.db_open(path, os.Permissions{.Read_User, .Write_User}, nil)
	testing.expectf(
		t,
		err == .VERSION_MISMATCH,
		"open: got {}, want {}",
		err,
		obolt.error_to_string(.VERSION_MISMATCH),
	)
}

@(test)
test_open_err_checksum :: proc(t: ^testing.T) {
	page_size := os_page_size(t)
	if page_size != 4096 {
		return
	}
	path := temp_db_path(t, "checksum")
	defer os.remove(path)
	db, err := obolt.db_open(path, os.Permissions{.Read_User, .Write_User}, nil)
	testing.expect(t, db != nil, fmt.aprintf("open: {}", err))
	if db != nil {
		obolt.db_close(db)
	}
	bump_meta_field(t, path, page_size, db_meta_pgid_off, 8, 0)
	_, err = obolt.db_open(path, os.Permissions{.Read_User, .Write_User}, nil)
	testing.expectf(
		t,
		err == .CHECKSUM,
		"open: got {}, want {}",
		err,
		obolt.error_to_string(.CHECKSUM),
	)
}

@(test)
test_open_read_page_size_from_meta1_os :: proc(t: ^testing.T) {
	page_size := os_page_size(t)
	path := temp_db_path(t, "page_size_os")
	defer os.remove(path)
	db, err := obolt.db_open(path, os.Permissions{.Read_User, .Write_User}, nil)
	testing.expect(t, db != nil, fmt.aprintf("open: {}", err))
	if db != nil {
		obolt.db_close(db)
	}
	bump_meta_field(t, path, page_size, db_meta_pgid_off, 8, 1)
	db, err = obolt.db_open(path, os.Permissions{.Read_User, .Write_User}, nil)
	testing.expectf(t, db != nil, "reopen: {}", err)
	if db == nil {
		return
	}
	got := i64(obolt.db_info(db).page_size)
	testing.expectf(t, got == page_size, "check page size failed: got {}, want {}", got, page_size)
	derr := obolt.db_close(db)
	testing.expectf(t, derr == .NONE, "close: {}", derr)
}

@(test)
test_open_read_page_size_from_meta1_given :: proc(t: ^testing.T) {
	for i in 0 ..= 14 {
		given_page_size := i64(1024) << uint(i)
		path := temp_db_path(t, fmt.aprintf("page_size_given_{}", i))
		opts := obolt.Options {
			page_size = given_page_size,
		}
		db, err := obolt.db_open(path, os.Permissions{.Read_User, .Write_User}, &opts)
		testing.expectf(t, db != nil, "open page size {}: {}", given_page_size, err)
		if db == nil {
			continue
		}
		obolt.db_close(db)
		if i % 3 == 0 {
			bump_meta_field(t, path, given_page_size, db_meta_pgid_off, 8, 1)
		}
		db, err = obolt.db_open(path, os.Permissions{.Read_User, .Write_User}, nil)
		testing.expectf(t, db != nil, "reopen page size {}: {}", given_page_size, err)
		if db == nil {
			continue
		}
		got := i64(obolt.db_info(db).page_size)
		testing.expectf(
			t,
			got == given_page_size,
			"check page size failed: got {}, want {}",
			got,
			given_page_size,
		)
		obolt.db_close(db)
		os.remove(path)
	}
}

@(test)
test_open_size :: proc(t: ^testing.T) {
	path := temp_db_path(t, "open_size")
	defer os.remove(path)
	db, err := obolt.db_open(path, os.Permissions{.Read_User, .Write_User}, nil)
	testing.expect(t, db != nil, fmt.aprintf("open: {}", err))
	if db == nil {
		return
	}
	pagesize := i64(obolt.db_info(db).page_size)
	uerr := fill_bucket(t, db, "data", 10000, 1000)
	testing.expectf(t, uerr == .NONE, "fill: {}", uerr)
	obolt.db_close(db)

	sz := file_size(t, path)
	testing.expectf(t, sz != 0, "unexpected new file size: {}", sz)

	db, err = obolt.db_open(path, os.Permissions{.Read_User, .Write_User}, nil)
	testing.expectf(t, db != nil, "reopen: {}", err)
	if db == nil {
		return
	}
	uerr = obolt.db_update(db, small_put_cb, nil)
	testing.expectf(t, uerr == .NONE, "update: {}", uerr)
	obolt.db_close(db)

	new_sz := file_size(t, path)
	testing.expectf(t, new_sz != 0, "unexpected new file size: {}", new_sz)
	testing.expectf(t, sz >= new_sz - 5 * pagesize, "unexpected file growth: {} => {}", sz, new_sz)
}

// small_put_cb puts a single small key-value pair.
small_put_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	b := obolt.tx_bucket(tx, str_to_bytes("data"))
	if b == nil {
		return .BUCKET_NOT_FOUND
	}
	zero := [1]u8{0}
	return obolt.bucket_put(b, zero[:], zero[:])
}

@(test)
test_open_check :: proc(t: ^testing.T) {
	path := temp_db_path(t, "open_check")
	defer os.remove(path)
	db, err := obolt.db_open(path, os.Permissions{.Read_User, .Write_User}, nil)
	testing.expect(t, db != nil, fmt.aprintf("open: {}", err))
	if db == nil {
		return
	}
	check_cb_ctx := check_cb_state {
		t = t,
	}
	verr := obolt.db_view(db, check_cb, rawptr(&check_cb_ctx))
	testing.expectf(t, verr == .NONE, "view check: {}", verr)
	obolt.db_close(db)

	db, err = obolt.db_open(path, os.Permissions{.Read_User, .Write_User}, nil)
	testing.expectf(t, db != nil, "reopen: {}", err)
	if db == nil {
		return
	}
	verr = obolt.db_view(db, check_cb, rawptr(&check_cb_ctx))
	testing.expectf(t, verr == .NONE, "view check: {}", verr)
	derr := obolt.db_close(db)
	testing.expectf(t, derr == .NONE, "close: {}", derr)
}

// check_cb_state carries the testing.T for the integrity check callback.
check_cb_state :: struct {
	t: ^testing.T,
}

// check_cb runs the integrity check and reports problems.
check_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	ctx := cast(^check_cb_state)(user_data)
	problems := obolt.tx_integrity_check(tx)
	testing.expectf(ctx.t, len(problems) == 0, "integrity check: {}", problems)
	delete(problems)
	return .NONE
}

@(test)
test_open_file_too_small :: proc(t: ^testing.T) {
	path := temp_db_path(t, "too_small")
	defer os.remove(path)
	db, err := obolt.db_open(path, os.Permissions{.Read_User, .Write_User}, nil)
	testing.expect(t, db != nil, fmt.aprintf("open: {}", err))
	if db == nil {
		return
	}
	page_size := i64(obolt.db_info(db).page_size)
	obolt.db_close(db)

	f, oerr := os.open(path, os.O_RDWR, os.Permissions{})
	testing.expectf(t, oerr == nil, "open: {}", oerr)
	if f != nil {
		trerr := os.truncate(f, page_size)
		testing.expectf(t, trerr == nil, "truncate: {}", trerr)
		os.close(f)
	}

	_, err = obolt.db_open(path, os.Permissions{.Read_User, .Write_User}, nil)
	testing.expect(t, err != .NONE, "expected error for too small file")
}

@(test)
test_db_open_initial_mmap_size :: proc(t: ^testing.T) {
	read_tx_flags := [2]bool{false, true}
	for with_read_tx, _ in read_tx_flags {
		path := temp_db_path(t, fmt.aprintf("initial_mmap_{}", with_read_tx))
		defer os.remove(path)
		init_mmap_size := i64(1) << 30
		test_write_size := 1 << 27
		opts := obolt.Options {
			initial_mmap_size = init_mmap_size,
		}
		db, err := obolt.db_open(path, os.Permissions{.Read_User, .Write_User}, &opts)
		testing.expectf(t, db != nil, "open: {}", err)
		if db == nil {
			continue
		}

		rtx: ^obolt.Tx = nil
		if with_read_tx {
			rtx, err = obolt.db_begin(db, false)
			testing.expectf(t, rtx != nil, "begin read: {}", err)
		}

		wtx, werr := obolt.db_begin(db, true)
		testing.expectf(t, wtx != nil, "begin write: {}", werr)
		if wtx == nil {
			continue
		}
		b, cerr := obolt.tx_create_bucket(wtx, str_to_bytes("test"))
		testing.expectf(t, cerr == .NONE, "create bucket: {}", cerr)
		if b == nil {
			continue
		}
		big := repeat_bytes(1, test_write_size)
		perr := obolt.bucket_put(b, str_to_bytes("foo"), big)
		delete(big)
		testing.expectf(t, perr == .NONE, "put: {}", perr)
		verr := obolt.tx_commit(wtx)
		testing.expectf(t, verr == .NONE, "commit: {}", verr)

		if rtx != nil {
			rerr := obolt.tx_rollback(rtx)
			testing.expectf(t, rerr == .NONE, "rollback read: {}", rerr)
		}
		derr := obolt.db_close(db)
		testing.expectf(t, derr == .NONE, "close: {}", derr)
	}
}

@(test)
test_db_open_read_only :: proc(t: ^testing.T) {
	path := temp_db_path(t, "read_only")
	defer os.remove(path)
	db, err := obolt.db_open(path, os.Permissions{.Read_User, .Write_User}, nil)
	testing.expect(t, db != nil, fmt.aprintf("open: {}", err))
	if db == nil {
		return
	}
	uerr := obolt.db_update(db, ro_setup_cb, nil)
	testing.expectf(t, uerr == .NONE, "update: {}", uerr)
	obolt.db_close(db)

	ropts := obolt.Options {
		read_only = true,
	}
	ro_db, ro_err := obolt.db_open(path, os.Permissions{.Read_User, .Write_User}, &ropts)
	testing.expect(t, ro_db != nil, fmt.aprintf("open ro: {}", ro_err))
	if ro_db == nil {
		return
	}
	testing.expect(t, obolt.db_is_read_only(ro_db), "expect db in read only mode")

	verr := obolt.db_view(ro_db, ro_verify_cb, rawptr(t))
	testing.expectf(t, verr == .NONE, "view: {}", verr)

	_, berr := obolt.db_begin(ro_db, true)
	testing.expectf(
		t,
		berr == .DATABASE_READ_ONLY,
		"begin rw: got {}, want {}",
		berr,
		obolt.error_to_string(.DATABASE_READ_ONLY),
	)
	derr := obolt.db_close(ro_db)
	testing.expectf(t, derr == .NONE, "close: {}", derr)
}

// ro_setup_cb creates widgets with foo/bar.
ro_setup_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	b, err := obolt.tx_create_bucket(tx, str_to_bytes("widgets"))
	if err != .NONE {
		return err
	}
	return obolt.bucket_put(b, str_to_bytes("foo"), str_to_bytes("bar"))
}

// ro_verify_cb checks foo reads back as bar.
ro_verify_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	t := cast(^testing.T)(user_data)
	w := obolt.tx_bucket(tx, str_to_bytes("widgets"))
	if w == nil {
		return .BUCKET_NOT_FOUND
	}
	v := obolt.bucket_get(w, str_to_bytes("foo"))
	testing.expect(t, v != nil, "expect value 'bar', got nil")
	testing.expect(t, v != nil && slice.equal(v, str_to_bytes("bar")), "expect value 'bar'")
	return .NONE
}

@(test)
test_db_open_read_only_no_create :: proc(t: ^testing.T) {
	path := temp_db_path(t, "ro_no_create")
	defer os.remove(path)
	ropts := obolt.Options {
		read_only = true,
	}
	_, err := obolt.db_open(path, os.Permissions{.Read_User, .Write_User}, &ropts)
	testing.expect(t, err != .NONE, "expected error opening missing file read-only")
}

@(test)
test_open_big_page :: proc(t: ^testing.T) {
	page_size := os_page_size(t)
	path1 := temp_db_path(t, "big_page_2")
	path2 := temp_db_path(t, "big_page_4")
	defer os.remove(path1)
	defer os.remove(path2)

	opts1 := obolt.Options {
		page_size = page_size * 2,
	}
	db1, err := obolt.db_open(path1, os.Permissions{.Read_User, .Write_User}, &opts1)
	testing.expectf(t, db1 != nil, "open db1: {}", err)
	if db1 != nil {
		obolt.db_close(db1)
	}

	opts2 := obolt.Options {
		page_size = page_size * 4,
	}
	db2, err2 := obolt.db_open(path2, os.Permissions{.Read_User, .Write_User}, &opts2)
	testing.expectf(t, db2 != nil, "open db2: {}", err2)
	if db2 != nil {
		obolt.db_close(db2)
	}

	db1sz := file_size(t, path1)
	db2sz := file_size(t, path2)
	testing.expectf(t, db1sz < db2sz, "expected {} < {}", db1sz, db2sz)
}

@(test)
test_open_recover_free_list :: proc(t: ^testing.T) {
	path := temp_db_path(t, "recover_freelist")
	defer os.remove(path)
	opts := obolt.Options {
		no_freelist_sync = true,
	}
	db, err := obolt.db_open(path, os.Permissions{.Read_User, .Write_User}, &opts)
	testing.expect(t, db != nil, fmt.aprintf("open: {}", err))
	if db == nil {
		return
	}

	tx, berr := obolt.db_begin(db, true)
	testing.expectf(t, tx != nil, "begin: {}", berr)
	if tx == nil {
		return
	}
	wbuf := repeat_bytes(0, 8192)
	defer delete(wbuf)
	for i in 0 ..< 100 {
		s := fmt.aprintf("{}", i)
		b, cerr := obolt.tx_create_bucket(tx, str_to_bytes(s))
		testing.expectf(t, cerr == .NONE, "create bucket {}: {}", s, cerr)
		if b == nil {
			continue
		}
		perr := obolt.bucket_put(b, str_to_bytes(s), wbuf)
		testing.expectf(t, perr == .NONE, "put {}: {}", s, perr)
	}
	verr := obolt.tx_commit(tx)
	testing.expectf(t, verr == .NONE, "commit: {}", verr)

	tx, berr = obolt.db_begin(db, true)
	testing.expectf(t, tx != nil, "begin: {}", berr)
	if tx != nil {
		for i in 0 ..< 50 {
			s := fmt.aprintf("{}", i)
			b := obolt.tx_bucket(tx, str_to_bytes(s))
			testing.expectf(t, b != nil, "bucket {} missing", s)
			if b == nil {
				continue
			}
			derr := obolt.bucket_delete(b, str_to_bytes(s))
			testing.expectf(t, derr == .NONE, "delete {}: {}", s, derr)
		}
		verr = obolt.tx_commit(tx)
		testing.expectf(t, verr == .NONE, "commit: {}", verr)
	}
	obolt.db_close(db)

	db, err = obolt.db_open(path, os.Permissions{.Read_User, .Write_User}, &opts)
	testing.expectf(t, db != nil, "reopen no sync: {}", err)
	if db == nil {
		return
	}
	freepages := obolt.db_stats(db).free_page_n
	testing.expectf(t, freepages != 0, "no free pages on NoFreelistSync reopen")
	obolt.db_close(db)

	db, err = obolt.db_open(path, os.Permissions{.Read_User, .Write_User}, nil)
	testing.expectf(t, db != nil, "reopen sync: {}", err)
	if db == nil {
		return
	}
	freepages = freepages - 1
	fp := obolt.db_stats(db).free_page_n
	testing.expectf(t, fp >= freepages, "closed with {} free pages, opened with {}", freepages, fp)
	derr := obolt.db_close(db)
	testing.expectf(t, derr == .NONE, "close: {}", derr)
}

@(test)
test_db_begin_err_database_not_open :: proc(t: ^testing.T) {
	db: obolt.DB
	_, err := obolt.db_begin(&db, false)
	testing.expectf(
		t,
		err == .DATABASE_NOT_OPEN,
		"begin: got {}, want {}",
		err,
		obolt.error_to_string(.DATABASE_NOT_OPEN),
	)
}

@(test)
test_db_begin_rw :: proc(t: ^testing.T) {
	path := temp_db_path(t, "begin_rw")
	defer os.remove(path)
	db, err := obolt.db_open(path, os.Permissions{.Read_User, .Write_User}, nil)
	testing.expect(t, db != nil, fmt.aprintf("open: {}", err))
	if db == nil {
		return
	}
	tx, berr := obolt.db_begin(db, true)
	testing.expectf(t, tx != nil, "begin: {}", berr)
	if tx != nil {
		testing.expect(t, tx.writable, "expected writable tx")
		testing.expect(t, tx.db == db, "expected same db")
		verr := obolt.tx_commit(tx)
		testing.expectf(t, verr == .NONE, "commit: {}", verr)
	}
	derr := obolt.db_close(db)
	testing.expectf(t, derr == .NONE, "close: {}", derr)
}

@(test)
// test_db_write_to_and_overwrite checks that a read snapshot survives the
// database path being replaced and that tx_copy_file writes a full backup.
// The rename step runs on Linux only, mirroring bbolt's guard because
// Windows forbids renaming a file that is still open.
test_db_write_to_and_overwrite :: proc(t: ^testing.T) {
	src := temp_db_path(t, "wto_src")
	other := temp_db_path(t, "wto_other")
	backup := temp_db_path(t, "wto_backup")
	defer os.remove(src)
	defer os.remove(other)
	defer os.remove(backup)
	opts := obolt.Options {
		page_size = 4096,
	}
	db, err := obolt.db_open(src, os.Permissions{.Read_User, .Write_User}, &opts)
	testing.expectf(t, db != nil, "open: {}", err)
	if db == nil {
		return
	}

	uerr := obolt.db_update(db, wto_setup_cb, nil)
	testing.expectf(t, uerr == .NONE, "populate: {}", uerr)

	rtx, berr := obolt.db_begin(db, false)
	testing.expectf(t, rtx != nil, "begin read: {}", berr)
	if rtx == nil {
		return
	}

	when ODIN_OS != .Windows {
		db2, err2 := obolt.db_open(other, os.Permissions{.Read_User, .Write_User}, &opts)
		testing.expectf(t, db2 != nil, "open db2: {}", err2)
		if db2 != nil {
			obolt.db_close(db2)
		}
		renerr := os.rename(other, src)
		testing.expectf(t, renerr == nil, "rename: {}", renerr)
	}

	cctx := copy_file_cb_ctx {
		t    = t,
		path = backup,
	}
	verr := obolt.tx_copy_file(rtx, backup)
	testing.expectf(t, verr == .NONE, "copy file: {}", verr)
	rerr := obolt.tx_rollback(rtx)
	testing.expectf(t, rerr == .NONE, "rollback: {}", rerr)

	ropts := obolt.Options {
		read_only = true,
	}
	new_db, err3 := obolt.db_open(backup, os.Permissions{.Read_User, .Write_User}, &ropts)
	testing.expectf(t, new_db != nil, "open backup: {}", err3)
	if new_db == nil {
		return
	}
	verr = obolt.db_view(new_db, wto_verify_cb, rawptr(t))
	testing.expectf(t, verr == .NONE, "verify: {}", verr)
	derr := obolt.db_close(new_db)
	testing.expectf(t, derr == .NONE, "close backup: {}", derr)
	derr = obolt.db_close(db)
	testing.expectf(t, derr == .NONE, "close src: {}", derr)
}

// wto_setup_cb writes ten deterministic key-value pairs.
wto_setup_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	b, err := obolt.tx_create_bucket(tx, str_to_bytes("data"))
	if err != .NONE {
		return err
	}
	for k in 0 ..< 10 {
		key := fmt.aprintf("key_{}", k)
		value := fmt.aprintf("value_{}", k)
		perr := obolt.bucket_put(b, str_to_bytes(key), str_to_bytes(value))
		if perr != .NONE {
			return perr
		}
	}
	return .NONE
}

// wto_verify_cb checks every key reads back with its expected value.
wto_verify_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	t := cast(^testing.T)(user_data)
	b := obolt.tx_bucket(tx, str_to_bytes("data"))
	testing.expect(t, b != nil, "data bucket missing")
	if b == nil {
		return .BUCKET_NOT_FOUND
	}
	for k in 0 ..< 10 {
		key := fmt.aprintf("key_{}", k)
		want := fmt.aprintf("value_{}", k)
		v := obolt.bucket_get(b, str_to_bytes(key))
		testing.expectf(t, v != nil, "{} missing", key)
		testing.expectf(
			t,
			v != nil && slice.equal(v, str_to_bytes(want)),
			"{}: got {}, want {}",
			key,
			v,
			want,
		)
	}
	return .NONE
}

@(test)
test_db_begin_rw_closed :: proc(t: ^testing.T) {
	db: obolt.DB
	_, err := obolt.db_begin(&db, true)
	testing.expectf(
		t,
		err == .DATABASE_NOT_OPEN,
		"begin: got {}, want {}",
		err,
		obolt.error_to_string(.DATABASE_NOT_OPEN),
	)
}

@(test)
test_db_update :: proc(t: ^testing.T) {
	path := temp_db_path(t, "db_update")
	defer os.remove(path)
	db, err := obolt.db_open(path, os.Permissions{.Read_User, .Write_User}, nil)
	testing.expect(t, db != nil, fmt.aprintf("open: {}", err))
	if db == nil {
		return
	}
	uerr := obolt.db_update(db, db_update_cb, nil)
	testing.expectf(t, uerr == .NONE, "update: {}", uerr)
	verr := obolt.db_view(db, db_update_verify_cb, rawptr(t))
	testing.expectf(t, verr == .NONE, "view: {}", verr)
	derr := obolt.db_close(db)
	testing.expectf(t, derr == .NONE, "close: {}", derr)
}

// db_update_cb creates widgets, writes two keys and deletes one.
db_update_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	b, err := obolt.tx_create_bucket(tx, str_to_bytes("widgets"))
	if err != .NONE {
		return err
	}
	perr := obolt.bucket_put(b, str_to_bytes("foo"), str_to_bytes("bar"))
	if perr != .NONE {
		return perr
	}
	perr = obolt.bucket_put(b, str_to_bytes("baz"), str_to_bytes("bat"))
	if perr != .NONE {
		return perr
	}
	return obolt.bucket_delete(b, str_to_bytes("foo"))
}

// db_update_verify_cb checks foo is gone and baz survives.
db_update_verify_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	t := cast(^testing.T)(user_data)
	b := obolt.tx_bucket(tx, str_to_bytes("widgets"))
	if b == nil {
		return .BUCKET_NOT_FOUND
	}
	v := obolt.bucket_get(b, str_to_bytes("foo"))
	testing.expectf(t, v == nil, "expected nil value, got: {}", v)
	v = obolt.bucket_get(b, str_to_bytes("baz"))
	testing.expectf(t, v != nil && slice.equal(v, str_to_bytes("bat")), "unexpected value: {}", v)
	return .NONE
}

@(test)
test_db_update_closed :: proc(t: ^testing.T) {
	db: obolt.DB
	err := obolt.db_update(&db, closed_update_cb, nil)
	testing.expectf(
		t,
		err == .DATABASE_NOT_OPEN,
		"update: got {}, want {}",
		err,
		obolt.error_to_string(.DATABASE_NOT_OPEN),
	)
}

// closed_update_cb fails if it ever runs on a closed database.
closed_update_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	_, err := obolt.tx_create_bucket(tx, str_to_bytes("widgets"))
	return err
}

@(test)
test_db_view_error :: proc(t: ^testing.T) {
	path := temp_db_path(t, "view_error")
	defer os.remove(path)
	db, err := obolt.db_open(path, os.Permissions{.Read_User, .Write_User}, nil)
	testing.expect(t, db != nil, fmt.aprintf("open: {}", err))
	if db == nil {
		return
	}
	verr := obolt.db_view(db, view_error_cb, nil)
	testing.expectf(t, verr == .INTERNAL, "view: got {}, want injected error", verr)
	derr := obolt.db_close(db)
	testing.expectf(t, derr == .NONE, "close: {}", derr)
}

// view_error_cb returns the marker error.
view_error_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	return .INTERNAL
}

@(test)
test_db_stats :: proc(t: ^testing.T) {
	path := temp_db_path(t, "db_stats")
	defer os.remove(path)
	db, err := obolt.db_open(path, os.Permissions{.Read_User, .Write_User}, nil)
	testing.expect(t, db != nil, fmt.aprintf("open: {}", err))
	if db == nil {
		return
	}
	uerr := obolt.db_update(db, db_stats_cb, nil)
	testing.expectf(t, uerr == .NONE, "update: {}", uerr)

	stats := obolt.db_stats(db)
	testing.expectf(
		t,
		stats.tx_stats.page_count == 2,
		"unexpected TxStats.PageCount: {}",
		stats.tx_stats.page_count,
	)
	testing.expectf(t, stats.free_page_n == 0, "unexpected FreePageN != 0: {}", stats.free_page_n)
	testing.expectf(
		t,
		stats.pending_page_n == 2,
		"unexpected PendingPageN != 2: {}",
		stats.pending_page_n,
	)
	derr := obolt.db_close(db)
	testing.expectf(t, derr == .NONE, "close: {}", derr)
}

// db_stats_cb creates the widgets bucket.
db_stats_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	_, err := obolt.tx_create_bucket(tx, str_to_bytes("widgets"))
	return err
}

// page_type_cb_state carries the testing.T for the consistency callback.
page_type_cb_state :: struct {
	t: ^testing.T,
}

// expect_page_type checks the type of the page with the given id, mirroring
// bbolt's Tx.Page: pages beyond the meta pgid are missing, freed pages
// report "free" regardless of their stale flags.
expect_page_type :: proc(t: ^testing.T, tx: ^obolt.Tx, id: obolt.Pgid, want: string) {
	if id >= tx.meta.pgid {
		testing.expectf(t, want == "missing", "page {}: expected {}, page exists", id, want)
		return
	}
	p := obolt.tx_page(tx, id)
	got := obolt.page_typ(p)
	if obolt.freelist_freed(tx.db.freelist, id) {
		got = "free"
	}
	testing.expectf(t, got == want, "page {}: got {}, want {}", id, got, want)
}

// consistency_cb checks the expected page order and types.
consistency_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	ctx := cast(^page_type_cb_state)(user_data)
	expect_page_type(ctx.t, tx, 0, "meta")
	expect_page_type(ctx.t, tx, 1, "meta")
	expect_page_type(ctx.t, tx, 2, "free")
	expect_page_type(ctx.t, tx, 3, "free")
	expect_page_type(ctx.t, tx, 4, "leaf")
	expect_page_type(ctx.t, tx, 5, "freelist")
	expect_page_type(ctx.t, tx, 6, "missing")
	return .NONE
}

@(test)
test_db_consistency :: proc(t: ^testing.T) {
	path := temp_db_path(t, "consistency")
	defer os.remove(path)
	db, err := obolt.db_open(path, os.Permissions{.Read_User, .Write_User}, nil)
	testing.expect(t, db != nil, fmt.aprintf("open: {}", err))
	if db == nil {
		return
	}
	uerr := obolt.db_update(db, db_stats_cb, nil)
	testing.expectf(t, uerr == .NONE, "update: {}", uerr)
	for i in 0 ..< 10 {
		uerr = obolt.db_update(db, consistency_put_cb, nil)
		testing.expectf(t, uerr == .NONE, "put {}: {}", i, uerr)
	}

	ctx := page_type_cb_state {
		t = t,
	}
	verr := obolt.db_view(db, consistency_cb, rawptr(&ctx))
	testing.expectf(t, verr == .NONE, "view: {}", verr)
	derr := obolt.db_close(db)
	testing.expectf(t, derr == .NONE, "close: {}", derr)
}

// consistency_put_cb writes foo/bar into the widgets bucket.
consistency_put_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	b := obolt.tx_bucket(tx, str_to_bytes("widgets"))
	if b == nil {
		return .BUCKET_NOT_FOUND
	}
	return obolt.bucket_put(b, str_to_bytes("foo"), str_to_bytes("bar"))
}

@(test)
test_db_stats_sub :: proc(t: ^testing.T) {
	a := obolt.Stats {
		tx_stats = obolt.Tx_Stats{page_count = 3},
		free_page_n = 4,
	}
	b := obolt.Stats {
		tx_stats = obolt.Tx_Stats{page_count = 10},
		free_page_n = 14,
	}
	diff := obolt.db_stats_sub(b, a)
	testing.expectf(
		t,
		diff.tx_stats.page_count == 7,
		"unexpected TxStats.PageCount: {}",
		diff.tx_stats.page_count,
	)
	testing.expectf(t, diff.free_page_n == 14, "unexpected FreePageN: {}", diff.free_page_n)
}

@(test)
test_db_max_size_not_exceeded :: proc(t: ^testing.T) {
	cases: [dynamic]obolt.Options
	cases.allocator = context.allocator
	append(&cases, obolt.Options{max_size = 5 * 1024 * 1024, page_size = 4096})
	append(
		&cases,
		obolt.Options{max_size = 5 * 1024 * 1024, page_size = 4096, no_grow_sync = true},
	)
	defer delete(cases)

	for ci in 0 ..< len(cases) {
		opts := cases[ci]
		path := temp_db_path(t, fmt.aprintf("max_size_{}", ci))
		defer os.remove(path)
		db := create_filled_db(t, path, &opts, 4 * 1024 * 1024, 2000)
		if db == nil {
			continue
		}

		err := fill_bucket(t, db, "data", 2, 100000)
		testing.expectf(
			t,
			err == .MAX_SIZE_REACHED,
			"{}: oversized fill: got {}, want {}",
			ci,
			err,
			obolt.error_to_string(.MAX_SIZE_REACHED),
		)

		new_sz := file_size(t, path)
		testing.expectf(t, new_sz > 0, "unexpected new file size: {}", new_sz)
		testing.expectf(
			t,
			new_sz <= db.max_size,
			"the size of the data file should not exceed db.MaxSize",
		)

		err = fill_bucket(t, db, "data", 1, 1)
		testing.expectf(t, err == .NONE, "{}: adding an entry after a failed write: {}", ci, err)
		derr := obolt.db_close(db)
		testing.expectf(t, derr == .NONE, "close: {}", derr)
	}
}

@(test)
test_db_max_size_exceeded_can_open :: proc(t: ^testing.T) {
	path := temp_db_path(t, "max_size_open")
	defer os.remove(path)
	db := create_filled_db(t, path, nil, 4 * 1024 * 1024, 2000)
	if db == nil {
		return
	}
	err := fill_bucket(t, db, "data", 2000, 1000)
	testing.expectf(t, err == .NONE, "fill: {}", err)
	derr := obolt.db_close(db)
	testing.expectf(t, derr == .NONE, "close: {}", derr)

	minimum_size := i64(1024 * 1024)
	new_sz := file_size(t, path)
	testing.expectf(t, new_sz >= minimum_size, "unexpected new file size: {}", new_sz)

	mopts := obolt.Options {
		max_size = 1,
	}
	db, err = obolt.db_open(path, os.Permissions{.Read_User, .Write_User}, &mopts)
	testing.expectf(t, db != nil, "should be able to open database bigger than MaxSize: {}", err)
	if db == nil {
		return
	}
	derr = obolt.db_close(db)
	testing.expectf(t, derr == .NONE, "close: {}", derr)
}

@(test)
test_db_max_size_exceeded_can_open_with_high_mmap :: proc(t: ^testing.T) {
	path := temp_db_path(t, "max_size_high_mmap")
	defer os.remove(path)
	db := create_filled_db(t, path, nil, 4 * 1024 * 1024, 2000)
	if db == nil {
		return
	}
	derr := obolt.db_close(db)
	testing.expectf(t, derr == .NONE, "close: {}", derr)

	minimum_size := i64(1024 * 1024)
	new_sz := file_size(t, path)
	testing.expectf(t, new_sz >= minimum_size, "unexpected new file size: {}", new_sz)

	mopts := obolt.Options {
		max_size          = 1,
		initial_mmap_size = minimum_size * 2,
	}
	err: obolt.Error
	db, err = obolt.db_open(path, os.Permissions{.Read_User, .Write_User}, &mopts)
	testing.expectf(t, db != nil, "open with high mmap: {}", err)
	if db == nil {
		return
	}
	derr = obolt.db_close(db)
	testing.expectf(t, derr == .NONE, "close: {}", derr)
}

@(test)
test_db_max_size_with_high_initial_mmap_does_not_grow_on_write :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows {
		return
	}
	max_size := i64(64 * 1024 * 1024)
	initial_mmap_size := max_size * 2
	value_size := 50 * 1024 * 1024
	path := temp_db_path(t, "max_size_no_grow")
	defer os.remove(path)

	opts := obolt.Options {
		max_size          = max_size,
		initial_mmap_size = initial_mmap_size,
	}
	db, err := obolt.db_open(path, os.Permissions{.Read_User, .Write_User}, &opts)
	testing.expectf(t, db != nil, "open: {}", err)
	if db == nil {
		return
	}

	vs := value_size
	uerr := obolt.db_update(db, huge_value_cb, rawptr(&vs))
	testing.expectf(
		t,
		uerr == .MAX_SIZE_REACHED,
		"huge write: got {}, want {}",
		uerr,
		obolt.error_to_string(.MAX_SIZE_REACHED),
	)

	new_sz := file_size(t, path)
	testing.expectf(t, new_sz > 0, "unexpected new file size: {}", new_sz)
	testing.expectf(
		t,
		new_sz <= max_size,
		"the size of the data file should not exceed MaxSize: {}",
		new_sz,
	)
	derr := obolt.db_close(db)
	testing.expectf(t, derr == .NONE, "close: {}", derr)
}

// huge_value_cb writes a single large value into the data bucket.
huge_value_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	value_size := (cast(^i64)(user_data))^
	b, err := obolt.tx_create_bucket_if_not_exists(tx, str_to_bytes("data"))
	if err != .NONE {
		return err
	}
	value := repeat_bytes(cast(u8)('v'), int(value_size))
	defer delete(value)
	return obolt.bucket_put(b, str_to_bytes("large-value"), value)
}
