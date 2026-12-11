package main

import obolt "../.."
import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"

// db_path is the tutorial database file.
db_path :: "readme_tutorial.db"

// C_Blue, C_Green and C_Red hold the Catppuccin Macchiato
// palette values used by the status prefixes.
C_Blue :: "\x1b[38;2;138;173;244m"
C_Green :: "\x1b[38;2;166;218;149m"
C_Red :: "\x1b[38;2;137;180;250m"
C_Reset :: "\x1b[0m"

// info prints one status line with the [i] prefix.
info :: proc(msg: string) {
	fmt.printf("{}[i]{} {}\n", C_Blue, C_Reset, msg)
}

// ok prints one success line with the [+] prefix.
ok :: proc(msg: string) {
	fmt.printf("{}[+]{} {}\n", C_Green, C_Reset, msg)
}

// fail prints one error line with the [-] prefix.
fail :: proc(msg: string) {
	fmt.printf("{}[-]{} {}\n", C_Red, C_Reset, msg)
}

// write_cb stores one record.
write_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	b, err := obolt.tx_create_bucket_if_not_exists(tx, obolt.str_to_bytes("users"))
	if err != .NONE {
		return err
	}
	return obolt.bucket_put(b, obolt.str_to_bytes("greeting"), obolt.str_to_bytes("world"))
}

// read_cb prints one record.
read_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	b := obolt.tx_bucket(tx, obolt.str_to_bytes("users"))
	if b == nil {
		return obolt.Error.BUCKET_NOT_FOUND
	}
	v := obolt.bucket_get(b, obolt.str_to_bytes("greeting"))
	if v == nil {
		fmt.eprintln("greeting missing")
		return .NONE
	}
	fmt.printf("greeting = {}\n", string(v[:]))
	return .NONE
}

// names_cb prints one top-level bucket.
names_cb :: proc(name: []u8, b: ^obolt.Bucket, user_data: rawptr) -> obolt.Error {
	fmt.printf("bucket: {}\n", string(name[:]))
	return .NONE
}

// foreach_fn prints one key/value pair.
foreach_fn :: proc(k: []u8, v: []u8, user_data: rawptr) -> obolt.Error {
	fmt.printf("{} = {}\n", string(k[:]), string(v[:]))
	return .NONE
}

// foreach_bucket_fn prints one sub-bucket name.
foreach_bucket_fn :: proc(k: []u8, user_data: rawptr) -> obolt.Error {
	fmt.printf("bucket: {}\n", string(k[:]))
	return .NONE
}

// my_logger prints one message.
my_logger :: proc(user_data: rawptr, level: obolt.Log_Level, msg: string) {
	fmt.printf("[{}] {}\n", level, msg)
}

// open_demo opens the database with default options and with an option
// block, then closes both handles.
open_demo :: proc() -> obolt.Error {
	open_path := "readme_open.db"
	os.remove(open_path)
	db, err := obolt.db_open(open_path, os.Permissions{.Read_User, .Write_User}, nil)
	if err != .NONE {
		return err
	}
	err = obolt.db_close(db)
	if err != .NONE {
		return err
	}

	opts := obolt.Options {
		page_size     = 4096,
		freelist_type = obolt.Freelist_Type.Array,
		no_sync       = true,
	}
	db2, err2 := obolt.db_open(open_path, os.Permissions{.Read_User, .Write_User}, &opts)
	if err2 != .NONE {
		return err2
	}
	err2 = obolt.db_close(db2)
	os.remove(open_path)
	return err2
}

// transaction_demo runs one read-write and one read-only transaction.
transaction_demo :: proc(db: ^obolt.DB) -> obolt.Error {
	err := obolt.db_update(db, write_cb, nil)
	if err != .NONE {
		return err
	}
	return obolt.db_view(db, read_cb, nil)
}

// batch_demo submits one batched write. The callback must be idempotent
// because the batch may run it more than once.
batch_demo :: proc(db: ^obolt.DB) -> obolt.Error {
	return obolt.db_batch(db, write_cb, nil)
}

// manual_demo starts one transaction by hand and commits it.
manual_demo :: proc(db: ^obolt.DB) -> obolt.Error {
	tx, terr := obolt.db_begin(db, true)
	if terr != .NONE {
		return terr
	}
	b, err := obolt.tx_create_bucket_if_not_exists(tx, obolt.str_to_bytes("users"))
	if err != .NONE {
		obolt.tx_rollback(tx)
		return err
	}
	cerr := obolt.tx_commit(tx)
	if cerr != .NONE {
		obolt.tx_rollback(tx)
		return cerr
	}
	_ = b
	return .NONE
}

// bucket_demo covers bucket create, lookup, iteration and delete.
bucket_demo :: proc(db: ^obolt.DB) -> obolt.Error {
	tx, terr := obolt.db_begin(db, true)
	if terr != .NONE {
		return terr
	}

	b, err := obolt.tx_create_bucket(tx, obolt.str_to_bytes("colors"))
	if err != .NONE {
		obolt.tx_rollback(tx)
		return err
	}

	existing := obolt.tx_bucket(tx, obolt.str_to_bytes("colors"))
	if existing == nil {
		obolt.tx_rollback(tx)
		return obolt.Error.BUCKET_NOT_FOUND
	}

	b2, err2 := obolt.tx_create_bucket_if_not_exists(tx, obolt.str_to_bytes("users"))
	if err2 != .NONE {
		obolt.tx_rollback(tx)
		return err2
	}
	_ = b2

	ferr := obolt.tx_for_each(tx, names_cb, nil)
	if ferr != .NONE {
		obolt.tx_rollback(tx)
		return ferr
	}

	derr := obolt.tx_delete_bucket(tx, obolt.str_to_bytes("colors"))
	if derr != .NONE {
		obolt.tx_rollback(tx)
		return derr
	}
	_ = b
	return obolt.tx_commit(tx)
}

// kv_demo covers put, get and delete plus the zero-length value rule.
kv_demo :: proc(db: ^obolt.DB) -> obolt.Error {
	tx, terr := obolt.db_begin(db, true)
	if terr != .NONE {
		return terr
	}
	b := obolt.tx_bucket(tx, obolt.str_to_bytes("users"))
	if b == nil {
		obolt.tx_rollback(tx)
		return obolt.Error.BUCKET_NOT_FOUND
	}

	err := obolt.bucket_put(b, obolt.str_to_bytes("answer"), obolt.str_to_bytes("42"))
	if err != .NONE {
		obolt.tx_rollback(tx)
		return err
	}
	err = obolt.bucket_put(b, obolt.str_to_bytes("empty"), {})
	if err != .NONE {
		obolt.tx_rollback(tx)
		return err
	}

	v := obolt.bucket_get(b, obolt.str_to_bytes("answer"))
	if v == nil {
		obolt.tx_rollback(tx)
		return obolt.Error.BUCKET_NOT_FOUND
	}
	fmt.printf("answer = {}\n", string(v[:]))

	ev := obolt.bucket_get(b, obolt.str_to_bytes("empty"))
	if ev == nil {
		obolt.tx_rollback(tx)
		return obolt.Error.INVALID
	}
	fmt.printf("empty = (len {})\n", len(ev))

	miss := obolt.bucket_get(b, obolt.str_to_bytes("absent"))
	if miss != nil {
		obolt.tx_rollback(tx)
		return obolt.Error.INVALID
	}
	fmt.printf("absent = nil\n")

	err = obolt.bucket_delete(b, obolt.str_to_bytes("answer"))
	if err != .NONE {
		obolt.tx_rollback(tx)
		return err
	}
	return obolt.tx_commit(tx)
}

// sequence_demo covers the autoincrementing bucket sequence.
sequence_demo :: proc(db: ^obolt.DB) -> obolt.Error {
	tx, terr := obolt.db_begin(db, true)
	if terr != .NONE {
		return terr
	}
	b := obolt.tx_bucket(tx, obolt.str_to_bytes("users"))
	if b == nil {
		obolt.tx_rollback(tx)
		return obolt.Error.BUCKET_NOT_FOUND
	}

	seq, err := obolt.bucket_next_sequence(b)
	if err != .NONE {
		obolt.tx_rollback(tx)
		return err
	}
	fmt.printf("seq = {}\n", seq)

	cur := obolt.bucket_sequence(b)
	fmt.printf("cur = {}\n", cur)

	err = obolt.bucket_set_sequence(b, 1000)
	if err != .NONE {
		obolt.tx_rollback(tx)
		return err
	}
	return obolt.tx_commit(tx)
}

// cursor_demo covers cursor positioning and iteration.
cursor_demo :: proc(db: ^obolt.DB) -> obolt.Error {
	tx, terr := obolt.db_begin(db, true)
	if terr != .NONE {
		return terr
	}
	b := obolt.tx_bucket(tx, obolt.str_to_bytes("users"))
	if b == nil {
		obolt.tx_rollback(tx)
		return obolt.Error.BUCKET_NOT_FOUND
	}
	for key in ([?]string{"user:a", "user:b", "user:m", "user:z"}) {
		err := obolt.bucket_put(b, obolt.str_to_bytes(key), obolt.str_to_bytes("x"))
		if err != .NONE {
			obolt.tx_rollback(tx)
			return err
		}
	}

	c, err := obolt.bucket_cursor(b)
	if err != .NONE {
		obolt.tx_rollback(tx)
		return err
	}
	defer obolt.cursor_close(c)

	k, v := obolt.cursor_first(c)
	for k != nil {
		fmt.printf("{} = {}\n", string(k[:]), string(v[:]))
		k, v = obolt.cursor_next(c)
	}

	lk, lv := obolt.cursor_last(c)
	fmt.printf("last = {}\n", string(lk[:]))
	_ = lv

	sk, sv := obolt.cursor_seek(c, obolt.str_to_bytes("user:b"))
	fmt.printf("seek = {}\n", string(sk[:]))
	_ = sv

	return obolt.tx_commit(tx)
}

// prefix_demo scans one key prefix.
prefix_demo :: proc(db: ^obolt.DB) -> obolt.Error {
	tx, terr := obolt.db_begin(db, false)
	if terr != .NONE {
		return terr
	}
	defer obolt.tx_rollback(tx)
	b := obolt.tx_bucket(tx, obolt.str_to_bytes("users"))
	if b == nil {
		return obolt.Error.BUCKET_NOT_FOUND
	}
	c, err := obolt.bucket_cursor(b)
	if err != .NONE {
		return err
	}
	defer obolt.cursor_close(c)

	prefix := obolt.str_to_bytes("user:")
	k, v := obolt.cursor_seek(c, prefix)
	for k != nil && len(k) >= len(prefix) && slice.equal(k[:len(prefix)], prefix) {
		fmt.printf("{} = {}\n", string(k[:]), string(v[:]))
		k, v = obolt.cursor_next(c)
	}
	return .NONE
}

// range_demo scans one key range.
range_demo :: proc(db: ^obolt.DB) -> obolt.Error {
	tx, terr := obolt.db_begin(db, false)
	if terr != .NONE {
		return terr
	}
	defer obolt.tx_rollback(tx)
	b := obolt.tx_bucket(tx, obolt.str_to_bytes("users"))
	if b == nil {
		return obolt.Error.BUCKET_NOT_FOUND
	}
	c, err := obolt.bucket_cursor(b)
	if err != .NONE {
		return err
	}
	defer obolt.cursor_close(c)

	end := obolt.str_to_bytes("user:m")
	k, v := obolt.cursor_seek(c, obolt.str_to_bytes("user:a"))
	for k != nil && mem.compare(k, end) < 0 {
		fmt.printf("{} = {}\n", string(k[:]), string(v[:]))
		k, v = obolt.cursor_next(c)
	}
	return .NONE
}

// foreach_demo walks keys and sub-buckets through callbacks.
foreach_demo :: proc(db: ^obolt.DB) -> obolt.Error {
	tx, terr := obolt.db_begin(db, false)
	if terr != .NONE {
		return terr
	}
	defer obolt.tx_rollback(tx)
	b := obolt.tx_bucket(tx, obolt.str_to_bytes("users"))
	if b == nil {
		return obolt.Error.BUCKET_NOT_FOUND
	}
	err := obolt.bucket_foreach(b, foreach_fn, nil)
	if err != .NONE {
		return err
	}
	return obolt.bucket_foreach_bucket(b, foreach_bucket_fn, nil)
}

// nested_demo covers nested bucket create, lookup and delete.
nested_demo :: proc(db: ^obolt.DB) -> obolt.Error {
	tx, terr := obolt.db_begin(db, true)
	if terr != .NONE {
		return terr
	}
	b := obolt.tx_bucket(tx, obolt.str_to_bytes("users"))
	if b == nil {
		obolt.tx_rollback(tx)
		return obolt.Error.BUCKET_NOT_FOUND
	}

	admin, err := obolt.bucket_create(b, obolt.str_to_bytes("admin"))
	if err != .NONE {
		obolt.tx_rollback(tx)
		return err
	}
	_ = admin

	sub := obolt.bucket_get_bucket(b, obolt.str_to_bytes("admin"))
	if sub == nil {
		obolt.tx_rollback(tx)
		return obolt.Error.BUCKET_NOT_FOUND
	}

	sub2, err2 := obolt.bucket_create_if_not_exists(b, obolt.str_to_bytes("admin"))
	if err2 != .NONE {
		obolt.tx_rollback(tx)
		return err2
	}
	_ = sub2

	derr := obolt.bucket_delete_bucket(b, obolt.str_to_bytes("admin"))
	if derr != .NONE {
		obolt.tx_rollback(tx)
		return derr
	}
	return obolt.tx_commit(tx)
}

// cursor_delete_demo removes one pair through the cursor.
cursor_delete_demo :: proc(db: ^obolt.DB) -> obolt.Error {
	tx, terr := obolt.db_begin(db, true)
	if terr != .NONE {
		return terr
	}
	b := obolt.tx_bucket(tx, obolt.str_to_bytes("users"))
	if b == nil {
		obolt.tx_rollback(tx)
		return obolt.Error.BUCKET_NOT_FOUND
	}
	c, err := obolt.bucket_cursor(b)
	if err != .NONE {
		obolt.tx_rollback(tx)
		return err
	}
	defer obolt.cursor_close(c)

	k, _ := obolt.cursor_first(c)
	for k != nil {
		derr := obolt.cursor_delete(c)
		if derr != .NONE {
			obolt.tx_rollback(tx)
			return derr
		}
		k, _ = obolt.cursor_first(c)
	}
	return obolt.tx_commit(tx)
}

// backup_demo compacts the database into a fresh file and copies the
// live database to a second file with tx_copy_file.
backup_demo :: proc() -> obolt.Error {
	src, err := obolt.db_open(db_path, os.Permissions{.Read_User, .Write_User}, nil)
	if err != .NONE {
		return err
	}
	defer obolt.db_close(src)

	dst, err2 := obolt.db_open("readme_compact.db", os.Permissions{.Read_User, .Write_User}, nil)
	if err2 != .NONE {
		return err2
	}
	defer obolt.db_close(dst)

	cerr := obolt.compact(dst, src, 0)
	if cerr != .NONE {
		return cerr
	}

	tx, terr := obolt.db_begin(src, false)
	if terr != .NONE {
		return terr
	}
	defer obolt.tx_rollback(tx)
	return obolt.tx_copy_file(tx, "readme_backup.db")
}

// stats_demo prints database statistics and one snapshot difference.
stats_demo :: proc(db: ^obolt.DB) -> obolt.Error {
	s := obolt.db_stats(db)
	fmt.printf("pages: {} free: {} tx_n: {}\n", s.tx_stats.page_count, s.free_page_n, s.tx_n)

	info := obolt.db_info(db)
	fmt.printf("page size: {}\n", info.page_size)

	prev := obolt.db_stats(db)
	next := obolt.db_stats(db)
	diff := obolt.db_stats_sub(next, prev)
	fmt.printf("diff tx_n: {}\n", diff.tx_n)
	return .NONE
}

// readonly_demo reopens the database in read-only mode.
readonly_demo :: proc() -> obolt.Error {
	opts := obolt.Options {
		read_only = true,
	}
	db, err := obolt.db_open(db_path, os.Permissions{.Read_User, .Write_User}, &opts)
	if err != .NONE {
		return err
	}
	defer obolt.db_close(db)
	return obolt.db_view(db, read_cb, nil)
}

// logger_demo routes database messages through a custom logger.
logger_demo :: proc() -> obolt.Error {
	opts := obolt.Options {
		no_sync = true,
	}
	db, err := obolt.db_open(db_path, os.Permissions{.Read_User, .Write_User}, &opts)
	if err != .NONE {
		return err
	}
	defer obolt.db_close(db)
	db.logger = obolt.Logger {
		write     = my_logger,
		user_data = nil,
	}
	return obolt.db_view(db, read_cb, nil)
}

// db_section is one tutorial section that operates on the open db.
db_section :: proc(db: ^obolt.DB) -> obolt.Error

// plain_section is one tutorial section that opens its own handles.
plain_section :: proc() -> obolt.Error

// run_section runs one db section and reports the outcome.
run_section :: proc(name: string, fn: db_section, db: ^obolt.DB) -> bool {
	info(name)
	err := fn(db)
	if err == .NONE {
		ok(name)
		return true
	}
	fail(fmt.tprintf("{}: {}", name, obolt.error_to_string(err)))
	return false
}

// run_plain runs one self-contained section and reports the outcome.
run_plain :: proc(name: string, fn: plain_section) -> bool {
	info(name)
	err := fn()
	if err == .NONE {
		ok(name)
		return true
	}
	fail(fmt.tprintf("{}: {}", name, obolt.error_to_string(err)))
	return false
}

// main runs every README tutorial section in order.
main :: proc() {
	os.remove(db_path)
	os.remove("readme_compact.db")
	os.remove("readme_backup.db")

	passed := true
	db, err := obolt.db_open(db_path, os.Permissions{.Read_User, .Write_User}, nil)
	if err != .NONE {
		fail(fmt.tprintf("open: {}", obolt.error_to_string(err)))
		return
	}

	passed = run_plain("opening a database", open_demo) && passed
	passed = run_section("read-write transactions", transaction_demo, db) && passed
	passed = run_section("batch transactions", batch_demo, db) && passed
	passed = run_section("managing transactions manually", manual_demo, db) && passed
	passed = run_section("using buckets", bucket_demo, db) && passed
	passed = run_section("using key/value pairs", kv_demo, db) && passed
	passed = run_section("autoincrementing integer", sequence_demo, db) && passed
	passed = run_section("iterating over keys", cursor_demo, db) && passed
	passed = run_section("prefix scans", prefix_demo, db) && passed
	passed = run_section("range scans", range_demo, db) && passed
	passed = run_section("foreach", foreach_demo, db) && passed
	passed = run_section("nested buckets", nested_demo, db) && passed
	passed = run_section("deleting inside a cursor", cursor_delete_demo, db) && passed
	passed = run_section("statistics", stats_demo, db) && passed

	cerr := obolt.db_close(db)
	if cerr != .NONE {
		fail(fmt.tprintf("close: {}", obolt.error_to_string(cerr)))
		return
	}

	passed = run_plain("database backups", backup_demo) && passed
	passed = run_plain("read-only mode", readonly_demo) && passed
	passed = run_plain("logger", logger_demo) && passed

	_ = obolt.error_to_string(obolt.Error.NONE)

	os.remove(db_path)
	os.remove("readme_compact.db")
	os.remove("readme_backup.db")

	if passed {
		ok("all sections passed")
	} else {
		fail("some sections failed")
	}
}
