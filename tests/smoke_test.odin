package tests

import ".."
import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:testing"

// open_golden_readonly opens a golden database in read-only mode.
open_golden_readonly :: proc(t: ^testing.T, name: string) -> ^obolt.DB {
	opts := obolt.Options {
		read_only = true,
	}
	db, err := obolt.db_open(
		fmt.aprintf("tests/golden/{}", name),
		os.Permissions{.Read_User, .Write_User},
		&opts,
	)
	testing.expect(t, db != nil, fmt.aprintf("open {}: {}", name, err))
	return db
}

// expect_value_bytes compares a borrowed value against a hex string.
expect_value_bytes :: proc(t: ^testing.T, ctx_str: string, got: []u8, want_hex: string) {
	want := hex_to_bytes(want_hex)
	testing.expectf(
		t,
		slice.equal(got, want),
		"{}: value mismatch, got {} bytes, want {}",
		ctx_str,
		len(got),
		len(want),
	)
	delete(want)
}

@(test)
test_open_readonly_read :: proc(t: ^testing.T) {
	db := open_golden_readonly(t, "nested.db")
	tx, err := obolt.db_begin(db, false)
	testing.expect(t, tx != nil, fmt.aprintf("begin: {}", err))

	root := obolt.tx_bucket(tx, str_to_bytes("root"))
	testing.expect(t, root != nil, "root bucket missing")

	v := obolt.bucket_get(root, str_to_bytes("key00000000"))
	testing.expect(t, v != nil, "key00000000 missing")
	expect_value_bytes(t, "root get", v, "000102030405060708090a0b0c0d0e0f")

	missing := obolt.bucket_get(root, str_to_bytes("nope"))
	testing.expect(t, missing == nil, "unexpected key found")

	level1 := obolt.bucket_get_bucket(root, str_to_bytes("level1"))
	testing.expect(t, level1 != nil, "level1 bucket missing")
	lv := obolt.bucket_get(level1, str_to_bytes("key00000000"))
	testing.expect(t, lv != nil, "level1 key missing")

	count := 0
	c, cerr := obolt.bucket_cursor(root)
	testing.expect(t, cerr == .NONE, fmt.aprintf("cursor: {}", cerr))
	defer obolt.cursor_close(c)
	for k, _ := obolt.cursor_first(c); k != nil; k, _ = obolt.cursor_next(c) {
		count = count + 1
	}
	testing.expect(t, count == 11, fmt.aprintf("root entry count: got {}, want 11", count))

	rerr := obolt.tx_rollback(tx)
	testing.expect(t, rerr == .NONE, fmt.aprintf("rollback: {}", rerr))
	derr := obolt.db_close(db)
	testing.expect(t, derr == .NONE, fmt.aprintf("close: {}", derr))
}

// update_cb creates a bucket, writes keys and a nested bucket.
update_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	users, err := obolt.tx_create_bucket(tx, str_to_bytes("users"))
	if err != .NONE {
		return err
	}
	perr := obolt.bucket_put(users, str_to_bytes("bernard"), str_to_bytes("melville"))
	if perr != .NONE {
		return perr
	}
	perr = obolt.bucket_put(users, str_to_bytes("bernice"), str_to_bytes("off"))
	if perr != .NONE {
		return perr
	}
	nested, nerr := obolt.bucket_create_if_not_exists(users, str_to_bytes("inner"))
	if nerr != .NONE {
		return nerr
	}
	perr = obolt.bucket_put(nested, str_to_bytes("deep"), str_to_bytes("value"))
	if perr != .NONE {
		return perr
	}
	return .NONE
}

// verify_cb reads back everything written by update_cb.
verify_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	users := obolt.tx_bucket(tx, str_to_bytes("users"))
	if users == nil {
		return .BUCKET_NOT_FOUND
	}
	v := obolt.bucket_get(users, str_to_bytes("bernard"))
	if v == nil || !slice.equal(v, str_to_bytes("melville")) {
		return .INCOMPATIBLE_VALUE
	}
	inner := obolt.bucket_get_bucket(users, str_to_bytes("inner"))
	if inner == nil {
		return .BUCKET_NOT_FOUND
	}
	v = obolt.bucket_get(inner, str_to_bytes("deep"))
	if v == nil || !slice.equal(v, str_to_bytes("value")) {
		return .INCOMPATIBLE_VALUE
	}
	count := 0
	c, cerr := obolt.bucket_cursor(users)
	if cerr != .NONE {
		return cerr
	}
	defer obolt.cursor_close(c)
	for k, _ := obolt.cursor_first(c); k != nil; k, _ = obolt.cursor_next(c) {
		count = count + 1
	}
	if count != 3 {
		return .INTERNAL
	}
	return .NONE
}

@(test)
test_write_roundtrip :: proc(t: ^testing.T) {
	path := fmt.aprintf("/tmp/obolt_smoke_{}.db", os.get_pid())
	defer os.remove(path)

	opts := obolt.Options{}
	db, err := obolt.db_open(path, os.Permissions{.Read_User, .Write_User}, &opts)
	testing.expect(t, db != nil, fmt.aprintf("open new db: {}", err))

	uerr := obolt.db_update(db, update_cb, nil)
	testing.expect(t, uerr == .NONE, fmt.aprintf("update: {}", uerr))
	derr := obolt.db_close(db)
	testing.expect(t, derr == .NONE, fmt.aprintf("close: {}", derr))

	ropts := obolt.Options {
		read_only = true,
	}
	db2, err2 := obolt.db_open(path, os.Permissions{.Read_User, .Write_User}, &ropts)
	testing.expect(t, db2 != nil, fmt.aprintf("reopen db: {}", err2))
	verr := obolt.db_view(db2, verify_cb, nil)
	testing.expect(t, verr == .NONE, fmt.aprintf("view verify: {}", verr))
	derr = obolt.db_close(db2)
	testing.expect(t, derr == .NONE, fmt.aprintf("close: {}", derr))
}

@(test)
test_cursor_order :: proc(t: ^testing.T) {
	db := open_golden_readonly(t, "small_array.db")
	tx, err := obolt.db_begin(db, false)
	testing.expect(t, tx != nil, fmt.aprintf("begin: {}", err))

	root := obolt.tx_bucket(tx, str_to_bytes("root"))
	testing.expect(t, root != nil, "root bucket missing")

	c, cerr := obolt.bucket_cursor(root)
	testing.expect(t, cerr == .NONE, fmt.aprintf("cursor: {}", cerr))
	defer obolt.cursor_close(c)

	count := 0
	prev: []u8 = nil
	ordered := true
	for k, _ := obolt.cursor_first(c); k != nil; k, _ = obolt.cursor_next(c) {
		if prev != nil && mem.compare(prev, k) >= 0 {
			ordered = false
		}
		prev = k
		count = count + 1
	}
	testing.expect_value(t, count, 100)
	testing.expect(t, ordered, "keys not in lexicographical order")

	rerr := obolt.tx_rollback(tx)
	testing.expect(t, rerr == .NONE, fmt.aprintf("rollback: {}", rerr))
	derr := obolt.db_close(db)
	testing.expect(t, derr == .NONE, fmt.aprintf("close: {}", derr))
}
