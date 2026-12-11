package tests

import ".."
import "core:fmt"
import "core:os"
import "core:testing"

// check_db_path returns a per-test temp database path.
check_db_path :: proc(tag: string) -> string {
	return fmt.aprintf("/tmp/obolt_check_{}_{}.db", tag, os.get_pid())
}

// open_check_db opens a fresh database for the check tests.
open_check_db :: proc(t: ^testing.T, tag: string) -> (^obolt.DB, string) {
	path := check_db_path(tag)
	opts := obolt.Options{}
	db, err := obolt.db_open(path, os.Permissions{.Read_User, .Write_User}, &opts)
	testing.expect(t, db != nil, fmt.aprintf("open {}: {}", tag, err))
	return db, path
}

// zero_pad4 renders i as four zero-padded ASCII digits.
zero_pad4 :: proc(i: int) -> [dynamic]u8 {
	d: [dynamic]u8
	d.allocator = context.allocator
	append(&d, u8(48 + (i / 1000) % 10))
	append(&d, u8(48 + (i / 100) % 10))
	append(&d, u8(48 + (i / 10) % 10))
	append(&d, u8(48 + i % 10))
	return d
}

// fill_data_cb creates the data bucket && fills 100 key/value pairs with
// 100-byte zero values, mirroring the Go test Fill calls.
fill_data_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	b, err := obolt.tx_create_bucket(tx, str_to_bytes("data"))
	if err != .NONE {
		return err
	}
	value := repeat_bytes(0, 100)
	for i in 0 ..< 100 {
		k := zero_pad4(i)
		perr := obolt.bucket_put(b, k[:], value)
		delete(k)
		if perr != .NONE {
			delete(value)
			return perr
		}
	}
	delete(value)
	return .NONE
}

// read_db_page reads one page of the database file at the given page id.
read_db_page :: proc(t: ^testing.T, f: ^os.File, pgid: u64) -> []u8 {
	buf, aerr := make([]u8, 4096)
	testing.expect(t, aerr == nil, fmt.aprintf("read_db_page: {}", aerr))
	n, rerr := os.read_at(f, buf, i64(pgid) * 4096)
	testing.expectf(t, rerr == nil && n == 4096, "read page {}: {}", pgid, rerr)
	return buf
}

// write_db_page writes one page buffer back to the database file.
write_db_page :: proc(t: ^testing.T, f: ^os.File, pgid: u64, buf: []u8) {
	n, werr := os.write_at(f, buf, i64(pgid) * 4096)
	testing.expectf(t, werr == nil && n == 4096, "write page {}: {}", pgid, werr)
}

// open_data_file opens the database file for direct page corruption.
open_data_file :: proc(t: ^testing.T, path: string) -> ^os.File {
	f, oerr := os.open(path, os.O_RDWR, os.Permissions{.Read_User, .Write_User})
	testing.expect(t, oerr == nil, fmt.aprintf("open data file: {}", oerr))
	return f
}

// get_data_root_page returns the root page id of the data bucket.
get_data_root_page :: proc(t: ^testing.T, db: ^obolt.DB) -> obolt.Pgid {
	tx, err := obolt.db_begin(db, false)
	testing.expect(t, err == .NONE && tx != nil, fmt.aprintf("begin: {}", err))
	if tx == nil {
		return 0
	}
	b := obolt.tx_bucket(tx, str_to_bytes("data"))
	testing.expect(t, b != nil, "data bucket missing")
	root := obolt.Pgid(0)
	if b != nil {
		root = obolt.bucket_root_page(b)
	}
	_ = obolt.tx_rollback(tx)
	return root
}

@(test)
test_tx_check_corrupt_page :: proc(t: ^testing.T) {
	db, path := open_check_db(t, "corrupt")
	err := obolt.db_update(db, fill_data_cb, nil)
	testing.expect(t, err == .NONE, fmt.aprintf("fill: {}", err))

	root_pg := get_data_root_page(t, db)

	f := open_data_file(t, path)
	root_buf := read_db_page(t, f, u64(root_pg))
	root := transmute(^obolt.Page)(rawptr(&root_buf[0]))
	testing.expect(t, obolt.page_is_branch_page(root), "root page is not a branch page")

	child_ids: [dynamic]obolt.Pgid
	child_ids.allocator = context.allocator
	for e in obolt.page_branch_elements(root) {
		append(&child_ids, e.pgid)
	}
	testing.expectf(t, len(child_ids) > 1, "branch child count: got {}", len(child_ids))

	rng := go_rng_new(7)
	idx := go_rng_int31n(&rng, i32(len(child_ids)))
	victim := child_ids[idx]

	victim_buf := read_db_page(t, f, u64(victim))
	vp := transmute(^obolt.Page)(rawptr(&victim_buf[0]))
	testing.expect(t, obolt.page_is_leaf_page(vp), "victim page is not a leaf page")
	testing.expectf(t, vp.count > 1, "victim page count: got {}", vp.count)
	key := obolt.leaf_element_key(obolt.page_leaf_element(vp, 1))
	key[0] = 0
	write_db_page(t, f, u64(victim), victim_buf[:])
	os.close(f)

	tx, berr := obolt.db_begin(db, false)
	testing.expect(t, berr == .NONE && tx != nil, fmt.aprintf("begin: {}", berr))
	if tx != nil {
		msgs := obolt.tx_integrity_check_page(tx, u64(victim))
		testing.expectf(t, len(msgs) > 0, "victim page check reported no errors")
		delete(msgs)

		for pgid in child_ids {
			if pgid == victim {
				continue
			}
			m := obolt.tx_integrity_check_page(tx, u64(pgid))
			testing.expectf(t, len(m) == 0, "valid page {} reported {} errors", u64(pgid), len(m))
			delete(m)
		}
		_ = obolt.tx_rollback(tx)
	}

	delete(root_buf)
	delete(victim_buf)
	delete(child_ids)
	cerr := obolt.db_close(db)
	testing.expect(t, cerr == .NONE, fmt.aprintf("close: {}", cerr))
}

// nested_fill_cb creates a parent bucket with 10 keys && a nested bucket
// with 2000 keys, mirroring TestTx_Check_WithNestBucket.
nested_fill_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	pb, err := obolt.tx_create_bucket(tx, str_to_bytes("parentBucket"))
	if err != .NONE {
		return err
	}
	for i in 0 ..< 10 {
		k := zero_pad4(i)
		v := str_to_bytes(fmt.aprintf("value_{}", i))
		perr := obolt.bucket_put(pb, k[:], v)
		delete(k)
		if perr != .NONE {
			return perr
		}
	}
	cb, cerr := obolt.bucket_create(pb, str_to_bytes("nestedBucket"))
	if cerr != .NONE {
		return cerr
	}
	for i in 0 ..< 2000 {
		k := zero_pad4(i)
		v := str_to_bytes(fmt.aprintf("value_{}", i))
		perr := obolt.bucket_put(cb, k[:], v)
		delete(k)
		if perr != .NONE {
			return perr
		}
	}
	return .NONE
}

@(test)
test_tx_check_with_nest_bucket :: proc(t: ^testing.T) {
	db, _ := open_check_db(t, "nested")
	err := obolt.db_update(db, nested_fill_cb, nil)
	testing.expect(t, err == .NONE, fmt.aprintf("fill: {}", err))

	tx, berr := obolt.db_begin(db, false)
	testing.expect(t, berr == .NONE && tx != nil, fmt.aprintf("begin: {}", berr))
	if tx != nil {
		parent := obolt.tx_bucket(tx, str_to_bytes("parentBucket"))
		testing.expect(t, parent != nil, "parent bucket missing")
		if parent != nil {
			root_pg := obolt.bucket_root_page(parent)
			testing.expectf(t, root_pg != 0, "parent root page is 0")
			msgs := obolt.tx_integrity_check_page(tx, u64(root_pg))
			testing.expectf(t, len(msgs) == 0, "nested check reported {} errors", len(msgs))
			delete(msgs)
		}
		_ = obolt.tx_rollback(tx)
	}
	cerr := obolt.db_close(db)
	testing.expect(t, cerr == .NONE, fmt.aprintf("close: {}", cerr))
}

@(test)
test_tx_check_panic :: proc(t: ^testing.T) {
	db, path := open_check_db(t, "panic")
	err := obolt.db_update(db, fill_data_cb, nil)
	testing.expect(t, err == .NONE, fmt.aprintf("fill: {}", err))

	root_pg := get_data_root_page(t, db)

	f := open_data_file(t, path)
	root_buf := read_db_page(t, f, u64(root_pg))
	root := transmute(^obolt.Page)(rawptr(&root_buf[0]))
	testing.expect(t, obolt.page_is_branch_page(root), "root page is not a branch page")
	root.flags = 0
	write_db_page(t, f, u64(root_pg), root_buf[:])
	os.close(f)
	delete(root_buf)

	derr := obolt.db_close(db)
	testing.expect(t, derr == .NONE, fmt.aprintf("close: {}", derr))

	db2, _ := open_check_db(t, "panic")
	tx, berr := obolt.db_begin(db2, false)
	testing.expect(t, berr == .NONE && tx != nil, fmt.aprintf("begin: {}", berr))
	if tx != nil {
		msgs := obolt.tx_integrity_check(tx)
		testing.expectf(t, len(msgs) > 0, "check reported no errors for corrupted root page")
		delete(msgs)
		_ = obolt.tx_rollback(tx)
	}
	cerr := obolt.db_close(db2)
	testing.expect(t, cerr == .NONE, fmt.aprintf("close: {}", cerr))
}