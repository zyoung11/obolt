package tests

import ".."
import "core:fmt"
import "core:os"
import "core:slice"
import "core:testing"

// file_size returns the size of a file in bytes.
file_size :: proc(t: ^testing.T, path: string) -> i64 {
	fi, err := os.stat(path, context.allocator)
	testing.expect(t, err == nil, fmt.aprintf("stat {}: {}", path, err))
	if err != nil {
		return 0
	}
	return i64(fi.size)
}

// temp_db_path returns a unique database path for the given tag.
temp_db_path :: proc(t: ^testing.T, tag: string) -> string {
	return fmt.aprintf("/tmp/obolt_tx_{}_{}.db", tag, os.get_pid())
}

// update_put_cb creates the widgets bucket and writes foo/bar.
update_put_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	b, err := obolt.tx_create_bucket(tx, str_to_bytes("widgets"))
	if err != .NONE {
		return err
	}
	return obolt.bucket_put(b, str_to_bytes("foo"), str_to_bytes("bar"))
}

// view_fail_create_cb asserts bucket creation fails inside a view tx.
view_fail_create_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	_, err := obolt.tx_create_bucket(tx, str_to_bytes("foo"))
	testing.expectf(
		cast(^testing.T)(user_data),
		err == .TX_NOT_WRITABLE,
		"create bucket: got {}, want {}",
		err,
		obolt.error_to_string(.TX_NOT_WRITABLE),
	)
	return .NONE
}

// view_fail_delete_cb asserts bucket deletion fails inside a view tx.
view_fail_delete_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	err := obolt.tx_delete_bucket(tx, str_to_bytes("foo"))
	testing.expectf(
		cast(^testing.T)(user_data),
		err == .TX_NOT_WRITABLE,
		"delete bucket: got {}, want {}",
		err,
		obolt.error_to_string(.TX_NOT_WRITABLE),
	)
	return .NONE
}

// cursor_root_cb checks the root-bucket cursor walks both buckets.
cursor_root_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	t := cast(^testing.T)(user_data)
	_, err := obolt.tx_create_bucket(tx, str_to_bytes("widgets"))
	if err != .NONE {
		return err
	}
	_, err = obolt.tx_create_bucket(tx, str_to_bytes("woojits"))
	if err != .NONE {
		return err
	}
	c, cerr := obolt.tx_cursor(tx)
	if cerr != .NONE {
		return cerr
	}
	defer obolt.cursor_close(c)

	k, v := obolt.cursor_first(c)
	testing.expect(t, slice.equal(k, str_to_bytes("widgets")), fmt.aprintf("unexpected key: {}", k))
	testing.expect(t, v == nil, fmt.aprintf("unexpected value: {}", v))

	k, v = obolt.cursor_next(c)
	testing.expect(t, slice.equal(k, str_to_bytes("woojits")), fmt.aprintf("unexpected key: {}", k))
	testing.expect(t, v == nil, fmt.aprintf("unexpected value: {}", v))

	k, v = obolt.cursor_next(c)
	testing.expect(t, k == nil, fmt.aprintf("unexpected key: {}", k))
	testing.expect(t, v == nil, fmt.aprintf("unexpected value: {}", v))
	return .NONE
}

// bucket_exists_cb checks tx_bucket finds the created bucket.
bucket_exists_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	_, err := obolt.tx_create_bucket(tx, str_to_bytes("widgets"))
	if err != .NONE {
		return err
	}
	if obolt.tx_bucket(tx, str_to_bytes("widgets")) == nil {
		testing.expect(cast(^testing.T)(user_data), false, "expected bucket")
	}
	return .NONE
}

// get_not_found_cb checks a missing key reads back as nil.
get_not_found_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	b, err := obolt.tx_create_bucket(tx, str_to_bytes("widgets"))
	if err != .NONE {
		return err
	}
	perr := obolt.bucket_put(b, str_to_bytes("foo"), str_to_bytes("bar"))
	if perr != .NONE {
		return perr
	}
	if obolt.bucket_get(b, str_to_bytes("no_such_key")) != nil {
		testing.expect(cast(^testing.T)(user_data), false, "expected nil value")
	}
	return .NONE
}

// create_bucket_cb creates the widgets bucket.
create_bucket_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	_, err := obolt.tx_create_bucket(tx, str_to_bytes("widgets"))
	return err
}

// read_bucket_cb checks the widgets bucket exists.
read_bucket_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	if obolt.tx_bucket(tx, str_to_bytes("widgets")) == nil {
		testing.expect(cast(^testing.T)(user_data), false, "expected bucket")
	}
	return .NONE
}

// create_if_not_exists_cb creates widgets twice through the if-not-exists path.
create_if_not_exists_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	b, err := obolt.tx_create_bucket_if_not_exists(tx, str_to_bytes("widgets"))
	if err != .NONE {
		return err
	}
	if b == nil {
		testing.expect(cast(^testing.T)(user_data), false, "expected bucket")
	}
	b, err = obolt.tx_create_bucket_if_not_exists(tx, str_to_bytes("widgets"))
	if err != .NONE {
		return err
	}
	if b == nil {
		testing.expect(cast(^testing.T)(user_data), false, "expected bucket")
	}
	return .NONE
}

// create_if_not_exists_name_cb checks blank bucket names are rejected.
create_if_not_exists_name_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	_, err := obolt.tx_create_bucket_if_not_exists(tx, str_to_bytes(""))
	testing.expectf(
		cast(^testing.T)(user_data),
		err == .BUCKET_NAME_REQUIRED,
		"empty name: got {}, want {}",
		err,
		obolt.error_to_string(.BUCKET_NAME_REQUIRED),
	)
	_, err = obolt.tx_create_bucket_if_not_exists(tx, nil)
	testing.expectf(
		cast(^testing.T)(user_data),
		err == .BUCKET_NAME_REQUIRED,
		"nil name: got {}, want {}",
		err,
		obolt.error_to_string(.BUCKET_NAME_REQUIRED),
	)
	return .NONE
}

// create_bucket_exists_cb creates the widgets bucket.
create_bucket_exists_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	_, err := obolt.tx_create_bucket(tx, str_to_bytes("widgets"))
	return err
}

// create_bucket_exists_again_cb checks a second create returns ErrBucketExists.
create_bucket_exists_again_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	_, err := obolt.tx_create_bucket(tx, str_to_bytes("widgets"))
	testing.expectf(
		cast(^testing.T)(user_data),
		err == .BUCKET_EXISTS,
		"create again: got {}, want {}",
		err,
		obolt.error_to_string(.BUCKET_EXISTS),
	)
	return .NONE
}

// create_bucket_name_cb checks a nil bucket name is rejected.
create_bucket_name_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	_, err := obolt.tx_create_bucket(tx, nil)
	testing.expectf(
		cast(^testing.T)(user_data),
		err == .BUCKET_NAME_REQUIRED,
		"nil name: got {}, want {}",
		err,
		obolt.error_to_string(.BUCKET_NAME_REQUIRED),
	)
	return .NONE
}

// delete_bucket_setup_cb creates widgets and stores foo/bar.
delete_bucket_setup_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	b, err := obolt.tx_create_bucket(tx, str_to_bytes("widgets"))
	if err != .NONE {
		return err
	}
	return obolt.bucket_put(b, str_to_bytes("foo"), str_to_bytes("bar"))
}

// delete_bucket_verify_cb deletes widgets and checks it is gone.
delete_bucket_verify_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	err := obolt.tx_delete_bucket(tx, str_to_bytes("widgets"))
	if err != .NONE {
		return err
	}
	if obolt.tx_bucket(tx, str_to_bytes("widgets")) != nil {
		testing.expect(cast(^testing.T)(user_data), false, "unexpected bucket")
	}
	return .NONE
}

// delete_bucket_recreate_cb recreates widgets and checks no phantom value.
delete_bucket_recreate_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	b, err := obolt.tx_create_bucket(tx, str_to_bytes("widgets"))
	if err != .NONE {
		return err
	}
	v := obolt.bucket_get(b, str_to_bytes("foo"))
	if v != nil {
		testing.expectf(cast(^testing.T)(user_data), false, "unexpected phantom value: {}", v)
	}
	return .NONE
}

// delete_bucket_not_found_cb checks deleting a missing bucket fails.
delete_bucket_not_found_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	err := obolt.tx_delete_bucket(tx, str_to_bytes("widgets"))
	testing.expectf(
		cast(^testing.T)(user_data),
		err == .BUCKET_NOT_FOUND,
		"delete missing: got {}, want {}",
		err,
		obolt.error_to_string(.BUCKET_NOT_FOUND),
	)
	return .NONE
}

// for_each_setup_cb creates widgets with foo/bar.
for_each_setup_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	b, err := obolt.tx_create_bucket(tx, str_to_bytes("widgets"))
	if err != .NONE {
		return err
	}
	return obolt.bucket_put(b, str_to_bytes("foo"), str_to_bytes("bar"))
}

// for_each_no_error_cb walks every root entry without failing.
for_each_no_error_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	b, err := obolt.tx_create_bucket(tx, str_to_bytes("widgets"))
	if err != .NONE {
		return err
	}
	perr := obolt.bucket_put(b, str_to_bytes("foo"), str_to_bytes("bar"))
	if perr != .NONE {
		return perr
	}
	return obolt.tx_for_each(tx, for_each_count_fn, user_data)
}

// for_each_count_fn counts root entries.
for_each_count_fn :: proc(name: []u8, b: ^obolt.Bucket, user_data: rawptr) -> obolt.Error {
	ctx := cast(^for_each_ctx)(user_data)
	ctx.count = ctx.count + 1
	if b == nil {
		ctx.non_bucket = ctx.non_bucket + 1
	}
	return .NONE
}

// for_each_ctx carries the for-each test counters.
for_each_ctx :: struct {
	count:     int,
	non_bucket: int,
}

// for_each_marker_cb returns the marker error on the first entry.
for_each_marker_cb :: proc(name: []u8, b: ^obolt.Bucket, user_data: rawptr) -> obolt.Error {
	return .INTERNAL
}

// for_each_with_error_cb checks the marker error propagates out of ForEach.
for_each_with_error_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	b, err := obolt.tx_create_bucket(tx, str_to_bytes("widgets"))
	if err != .NONE {
		return err
	}
	perr := obolt.bucket_put(b, str_to_bytes("foo"), str_to_bytes("bar"))
	if perr != .NONE {
		return perr
	}
	err = obolt.tx_for_each(tx, for_each_marker_cb, user_data)
	testing.expectf(
		cast(^testing.T)(user_data),
		err == .INTERNAL,
		"for each: got {}, want {}",
		err,
		obolt.error_to_string(.INTERNAL),
	)
	return .NONE
}

// on_commit_counter counts the handlers that ran in the commit test. Every test
// owns a counter of its own because the test runner runs tests on every core.
on_commit_counter: i32

// on_commit_rollback_counter counts the handlers that ran in the rollback test.
on_commit_rollback_counter: i32

// on_commit_inc_one adds one to on_commit_counter.
on_commit_inc_one :: proc() {
	on_commit_counter = on_commit_counter + 1
}

// on_commit_inc_two adds two to on_commit_counter.
on_commit_inc_two :: proc() {
	on_commit_counter = on_commit_counter + 2
}

// on_commit_rollback_inc_one adds one to on_commit_rollback_counter.
on_commit_rollback_inc_one :: proc() {
	on_commit_rollback_counter = on_commit_rollback_counter + 1
}

// on_commit_rollback_inc_two adds two to on_commit_rollback_counter.
on_commit_rollback_inc_two :: proc() {
	on_commit_rollback_counter = on_commit_rollback_counter + 2
}

// on_commit_cb registers two commit handlers and creates widgets.
on_commit_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	obolt.tx_on_commit(tx, on_commit_inc_one)
	obolt.tx_on_commit(tx, on_commit_inc_two)
	_, err := obolt.tx_create_bucket(tx, str_to_bytes("widgets"))
	return err
}

// on_commit_rollback_cb registers handlers and returns an error to force rollback.
on_commit_rollback_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	obolt.tx_on_commit(tx, on_commit_rollback_inc_one)
	obolt.tx_on_commit(tx, on_commit_rollback_inc_two)
	_, err := obolt.tx_create_bucket(tx, str_to_bytes("widgets"))
	if err != .NONE {
		return err
	}
	return .INTERNAL
}

// copy_file_setup_cb creates widgets with foo/bar and baz/bat.
copy_file_setup_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	b, err := obolt.tx_create_bucket(tx, str_to_bytes("widgets"))
	if err != .NONE {
		return err
	}
	perr := obolt.bucket_put(b, str_to_bytes("foo"), str_to_bytes("bar"))
	if perr != .NONE {
		return perr
	}
	return obolt.bucket_put(b, str_to_bytes("baz"), str_to_bytes("bat"))
}

// copy_file_verify_cb checks both values exist in the copied database.
copy_file_verify_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	t := cast(^testing.T)(user_data)
	w := obolt.tx_bucket(tx, str_to_bytes("widgets"))
	testing.expect(t, w != nil, "widgets bucket missing")
	if w == nil {
		return .BUCKET_NOT_FOUND
	}
	foo := obolt.bucket_get(w, str_to_bytes("foo"))
	testing.expect(t, foo != nil, "foo missing")
	testing.expect(t, foo != nil && slice.equal(foo, str_to_bytes("bar")), "foo value mismatch")
	baz := obolt.bucket_get(w, str_to_bytes("baz"))
	testing.expect(t, baz != nil, "baz missing")
	testing.expect(t, baz != nil && slice.equal(baz, str_to_bytes("bat")), "baz value mismatch")
	return .NONE
}

// fail_writer mirrors bbolt's failWriter: writes fail once the byte budget
// is exhausted.
fail_writer :: struct {
	after: i64,
}

// fail_writer_write is the tx_copy writer callback for fail_writer.
fail_writer_write :: proc(data: []u8, user_data: rawptr) -> obolt.Error {
	fw := cast(^fail_writer)(user_data)
	n := i64(len(data))
	if n > fw.after {
		return .INTERNAL
	}
	fw.after = fw.after - n
	return .NONE
}

// copy_file_meta_cb copies to the failing writer with a zero budget.
copy_file_meta_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	ctx := cast(^copy_fail_ctx)(user_data)
	err := obolt.tx_copy(tx, fail_writer_write, rawptr(&ctx.fw))
	testing.expectf(ctx.t, err != .NONE, "copy: got {}, want injected error", err)
	return .NONE
}

// copy_file_normal_cb copies to the failing writer with a three-page budget.
copy_file_normal_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	ctx := cast(^copy_fail_ctx)(user_data)
	err := obolt.tx_copy(tx, fail_writer_write, rawptr(&ctx.fw))
	testing.expectf(ctx.t, err != .NONE, "copy: got {}, want injected error", err)
	return .NONE
}

// copy_file_cb_ctx carries the testing.T for the copy callbacks.
copy_file_cb_ctx :: struct {
	t: ^testing.T,
	path: string,
}

// copy_fail_ctx carries the testing.T and the failing writer.
copy_fail_ctx :: struct {
	t:  ^testing.T,
	fw: fail_writer,
}

// copy_file_view_cb copies the database to the given path.
copy_file_view_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	ctx := cast(^copy_file_cb_ctx)(user_data)
	return obolt.tx_copy_file(tx, ctx.path)
}

@(test)
test_tx_check_read_only :: proc(t: ^testing.T) {
	path := temp_db_path(t, "check_ro")
	defer os.remove(path)
	db, err := obolt.db_open(path, os.Permissions{.Read_User, .Write_User}, nil)
	testing.expect(t, db != nil, fmt.aprintf("open: {}", err))
	uerr := obolt.db_update(db, update_put_cb, nil)
	testing.expectf(t, uerr == .NONE, "update: {}", uerr)
	cerr := obolt.db_close(db)
	testing.expectf(t, cerr == .NONE, "close: {}", cerr)

	ropts := obolt.Options { read_only = true }
	ro_db, ro_err := obolt.db_open(path, os.Permissions{.Read_User, .Write_User}, &ropts)
	testing.expect(t, ro_db != nil, fmt.aprintf("open ro: {}", ro_err))
	tx, begin_err := obolt.db_begin(ro_db, false)
	testing.expect(t, tx != nil, fmt.aprintf("begin: {}", begin_err))
	num_checks := 2
	for i in 0 ..< num_checks {
		problems := obolt.tx_integrity_check(tx)
		testing.expectf(t, len(problems) == 0, "check {}: {}", i, problems)
		delete(problems)
	}
	rerr := obolt.tx_rollback(tx)
	testing.expectf(t, rerr == .NONE, "rollback: {}", rerr)
	derr := obolt.db_close(ro_db)
	testing.expectf(t, derr == .NONE, "close ro: {}", derr)
}

@(test)
test_tx_commit_err_tx_closed :: proc(t: ^testing.T) {
	path := temp_db_path(t, "commit_closed")
	defer os.remove(path)
	db, err := obolt.db_open(path, os.Permissions{.Read_User, .Write_User}, nil)
	testing.expect(t, db != nil, fmt.aprintf("open: {}", err))
	tx, berr := obolt.db_begin(db, true)
	testing.expect(t, tx != nil, fmt.aprintf("begin: {}", berr))
	_, cerr := obolt.tx_create_bucket(tx, str_to_bytes("foo"))
	testing.expectf(t, cerr == .NONE, "create: {}", cerr)
	verr := obolt.tx_commit(tx)
	testing.expectf(t, verr == .NONE, "commit: {}", verr)
	cerr = obolt.tx_commit(tx)
	testing.expectf(
		t,
		cerr == .TX_CLOSED,
		"second commit: got {}, want {}",
		cerr,
		obolt.error_to_string(.TX_CLOSED),
	)
	derr := obolt.db_close(db)
	testing.expectf(t, derr == .NONE, "close: {}", derr)
}

@(test)
test_tx_rollback_err_tx_closed :: proc(t: ^testing.T) {
	path := temp_db_path(t, "rollback_closed")
	defer os.remove(path)
	db, err := obolt.db_open(path, os.Permissions{.Read_User, .Write_User}, nil)
	testing.expect(t, db != nil, fmt.aprintf("open: {}", err))
	tx, berr := obolt.db_begin(db, true)
	testing.expect(t, tx != nil, fmt.aprintf("begin: {}", berr))
	verr := obolt.tx_rollback(tx)
	testing.expectf(t, verr == .NONE, "rollback: {}", verr)
	rerr := obolt.tx_rollback(tx)
	testing.expectf(
		t,
		rerr == .TX_CLOSED,
		"second rollback: got {}, want {}",
		rerr,
		obolt.error_to_string(.TX_CLOSED),
	)
	derr := obolt.db_close(db)
	testing.expectf(t, derr == .NONE, "close: {}", derr)
}

@(test)
test_tx_commit_err_tx_not_writable :: proc(t: ^testing.T) {
	path := temp_db_path(t, "commit_ro")
	defer os.remove(path)
	db, err := obolt.db_open(path, os.Permissions{.Read_User, .Write_User}, nil)
	testing.expect(t, db != nil, fmt.aprintf("open: {}", err))
	tx, berr := obolt.db_begin(db, false)
	testing.expect(t, tx != nil, fmt.aprintf("begin: {}", berr))
	verr := obolt.tx_commit(tx)
	testing.expectf(
		t,
		verr == .TX_NOT_WRITABLE,
		"commit ro: got {}, want {}",
		verr,
		obolt.error_to_string(.TX_NOT_WRITABLE),
	)
	rerr := obolt.tx_rollback(tx)
	testing.expectf(t, rerr == .NONE, "rollback: {}", rerr)
	derr := obolt.db_close(db)
	testing.expectf(t, derr == .NONE, "close: {}", derr)
}

@(test)
test_tx_cursor :: proc(t: ^testing.T) {
	path := temp_db_path(t, "cursor")
	defer os.remove(path)
	db, err := obolt.db_open(path, os.Permissions{.Read_User, .Write_User}, nil)
	testing.expect(t, db != nil, fmt.aprintf("open: {}", err))
	uerr := obolt.db_update(db, cursor_root_cb, rawptr(t))
	testing.expectf(t, uerr == .NONE, "update: {}", uerr)
	derr := obolt.db_close(db)
	testing.expectf(t, derr == .NONE, "close: {}", derr)
}

@(test)
test_tx_create_bucket_err_tx_not_writable :: proc(t: ^testing.T) {
	path := temp_db_path(t, "create_ro")
	defer os.remove(path)
	db, err := obolt.db_open(path, os.Permissions{.Read_User, .Write_User}, nil)
	testing.expect(t, db != nil, fmt.aprintf("open: {}", err))
	verr := obolt.db_view(db, view_fail_create_cb, rawptr(t))
	testing.expectf(t, verr == .NONE, "view: {}", verr)
	derr := obolt.db_close(db)
	testing.expectf(t, derr == .NONE, "close: {}", derr)
}

@(test)
test_tx_create_bucket_err_tx_closed :: proc(t: ^testing.T) {
	path := temp_db_path(t, "create_closed")
	defer os.remove(path)
	db, err := obolt.db_open(path, os.Permissions{.Read_User, .Write_User}, nil)
	testing.expect(t, db != nil, fmt.aprintf("open: {}", err))
	tx, berr := obolt.db_begin(db, true)
	testing.expect(t, tx != nil, fmt.aprintf("begin: {}", berr))
	verr := obolt.tx_commit(tx)
	testing.expectf(t, verr == .NONE, "commit: {}", verr)
	_, cerr := obolt.tx_create_bucket(tx, str_to_bytes("foo"))
	testing.expectf(
		t,
		cerr == .TX_CLOSED,
		"create closed: got {}, want {}",
		cerr,
		obolt.error_to_string(.TX_CLOSED),
	)
	derr := obolt.db_close(db)
	testing.expectf(t, derr == .NONE, "close: {}", derr)
}

@(test)
test_tx_bucket :: proc(t: ^testing.T) {
	path := temp_db_path(t, "bucket")
	defer os.remove(path)
	db, err := obolt.db_open(path, os.Permissions{.Read_User, .Write_User}, nil)
	testing.expect(t, db != nil, fmt.aprintf("open: {}", err))
	uerr := obolt.db_update(db, bucket_exists_cb, rawptr(t))
	testing.expectf(t, uerr == .NONE, "update: {}", uerr)
	derr := obolt.db_close(db)
	testing.expectf(t, derr == .NONE, "close: {}", derr)
}

@(test)
test_tx_get_not_found :: proc(t: ^testing.T) {
	path := temp_db_path(t, "get_nf")
	defer os.remove(path)
	db, err := obolt.db_open(path, os.Permissions{.Read_User, .Write_User}, nil)
	testing.expect(t, db != nil, fmt.aprintf("open: {}", err))
	uerr := obolt.db_update(db, get_not_found_cb, rawptr(t))
	testing.expectf(t, uerr == .NONE, "update: {}", uerr)
	derr := obolt.db_close(db)
	testing.expectf(t, derr == .NONE, "close: {}", derr)
}

@(test)
test_tx_create_bucket :: proc(t: ^testing.T) {
	path := temp_db_path(t, "create")
	defer os.remove(path)
	db, err := obolt.db_open(path, os.Permissions{.Read_User, .Write_User}, nil)
	testing.expect(t, db != nil, fmt.aprintf("open: {}", err))
	uerr := obolt.db_update(db, create_bucket_cb, nil)
	testing.expectf(t, uerr == .NONE, "update: {}", uerr)
	verr := obolt.db_view(db, read_bucket_cb, rawptr(t))
	testing.expectf(t, verr == .NONE, "view: {}", verr)
	derr := obolt.db_close(db)
	testing.expectf(t, derr == .NONE, "close: {}", derr)
}

@(test)
test_tx_create_bucket_if_not_exists :: proc(t: ^testing.T) {
	path := temp_db_path(t, "create_ine")
	defer os.remove(path)
	db, err := obolt.db_open(path, os.Permissions{.Read_User, .Write_User}, nil)
	testing.expect(t, db != nil, fmt.aprintf("open: {}", err))
	uerr := obolt.db_update(db, create_if_not_exists_cb, rawptr(t))
	testing.expectf(t, uerr == .NONE, "update: {}", uerr)
	verr := obolt.db_view(db, read_bucket_cb, rawptr(t))
	testing.expectf(t, verr == .NONE, "view: {}", verr)
	derr := obolt.db_close(db)
	testing.expectf(t, derr == .NONE, "close: {}", derr)
}

@(test)
test_tx_create_bucket_if_not_exists_err_bucket_name_required :: proc(t: ^testing.T) {
	path := temp_db_path(t, "create_ine_name")
	defer os.remove(path)
	db, err := obolt.db_open(path, os.Permissions{.Read_User, .Write_User}, nil)
	testing.expect(t, db != nil, fmt.aprintf("open: {}", err))
	uerr := obolt.db_update(db, create_if_not_exists_name_cb, rawptr(t))
	testing.expectf(t, uerr == .NONE, "update: {}", uerr)
	derr := obolt.db_close(db)
	testing.expectf(t, derr == .NONE, "close: {}", derr)
}

@(test)
test_tx_create_bucket_err_bucket_exists :: proc(t: ^testing.T) {
	path := temp_db_path(t, "create_exists")
	defer os.remove(path)
	db, err := obolt.db_open(path, os.Permissions{.Read_User, .Write_User}, nil)
	testing.expect(t, db != nil, fmt.aprintf("open: {}", err))
	uerr := obolt.db_update(db, create_bucket_exists_cb, nil)
	testing.expectf(t, uerr == .NONE, "first update: {}", uerr)
	uerr = obolt.db_update(db, create_bucket_exists_again_cb, rawptr(t))
	testing.expectf(t, uerr == .NONE, "second update: {}", uerr)
	derr := obolt.db_close(db)
	testing.expectf(t, derr == .NONE, "close: {}", derr)
}

@(test)
test_tx_create_bucket_err_bucket_name_required :: proc(t: ^testing.T) {
	path := temp_db_path(t, "create_name")
	defer os.remove(path)
	db, err := obolt.db_open(path, os.Permissions{.Read_User, .Write_User}, nil)
	testing.expect(t, db != nil, fmt.aprintf("open: {}", err))
	uerr := obolt.db_update(db, create_bucket_name_cb, rawptr(t))
	testing.expectf(t, uerr == .NONE, "update: {}", uerr)
	derr := obolt.db_close(db)
	testing.expectf(t, derr == .NONE, "close: {}", derr)
}

@(test)
test_tx_delete_bucket :: proc(t: ^testing.T) {
	path := temp_db_path(t, "delete")
	defer os.remove(path)
	db, err := obolt.db_open(path, os.Permissions{.Read_User, .Write_User}, nil)
	testing.expect(t, db != nil, fmt.aprintf("open: {}", err))
	uerr := obolt.db_update(db, delete_bucket_setup_cb, nil)
	testing.expectf(t, uerr == .NONE, "setup: {}", uerr)
	uerr = obolt.db_update(db, delete_bucket_verify_cb, rawptr(t))
	testing.expectf(t, uerr == .NONE, "delete: {}", uerr)
	uerr = obolt.db_update(db, delete_bucket_recreate_cb, rawptr(t))
	testing.expectf(t, uerr == .NONE, "recreate: {}", uerr)
	derr := obolt.db_close(db)
	testing.expectf(t, derr == .NONE, "close: {}", derr)
}

@(test)
test_tx_delete_bucket_err_tx_closed :: proc(t: ^testing.T) {
	path := temp_db_path(t, "delete_closed")
	defer os.remove(path)
	db, err := obolt.db_open(path, os.Permissions{.Read_User, .Write_User}, nil)
	testing.expect(t, db != nil, fmt.aprintf("open: {}", err))
	tx, berr := obolt.db_begin(db, true)
	testing.expect(t, tx != nil, fmt.aprintf("begin: {}", berr))
	verr := obolt.tx_commit(tx)
	testing.expectf(t, verr == .NONE, "commit: {}", verr)
	derr2 := obolt.tx_delete_bucket(tx, str_to_bytes("foo"))
	testing.expectf(
		t,
		derr2 == .TX_CLOSED,
		"delete closed: got {}, want {}",
		derr2,
		obolt.error_to_string(.TX_CLOSED),
	)
	derr := obolt.db_close(db)
	testing.expectf(t, derr == .NONE, "close: {}", derr)
}

@(test)
test_tx_delete_bucket_read_only :: proc(t: ^testing.T) {
	path := temp_db_path(t, "delete_ro")
	defer os.remove(path)
	db, err := obolt.db_open(path, os.Permissions{.Read_User, .Write_User}, nil)
	testing.expect(t, db != nil, fmt.aprintf("open: {}", err))
	verr := obolt.db_view(db, view_fail_delete_cb, rawptr(t))
	testing.expectf(t, verr == .NONE, "view: {}", verr)
	derr := obolt.db_close(db)
	testing.expectf(t, derr == .NONE, "close: {}", derr)
}

@(test)
test_tx_delete_bucket_not_found :: proc(t: ^testing.T) {
	path := temp_db_path(t, "delete_nf")
	defer os.remove(path)
	db, err := obolt.db_open(path, os.Permissions{.Read_User, .Write_User}, nil)
	testing.expect(t, db != nil, fmt.aprintf("open: {}", err))
	uerr := obolt.db_update(db, delete_bucket_not_found_cb, rawptr(t))
	testing.expectf(t, uerr == .NONE, "update: {}", uerr)
	derr := obolt.db_close(db)
	testing.expectf(t, derr == .NONE, "close: {}", derr)
}

@(test)
test_tx_for_each_no_error :: proc(t: ^testing.T) {
	path := temp_db_path(t, "for_each")
	defer os.remove(path)
	db, err := obolt.db_open(path, os.Permissions{.Read_User, .Write_User}, nil)
	testing.expect(t, db != nil, fmt.aprintf("open: {}", err))
	fctx := for_each_ctx {}
	uerr := obolt.db_update(db, for_each_no_error_cb, rawptr(&fctx))
	testing.expectf(t, uerr == .NONE, "update: {}", uerr)
	testing.expect(t, fctx.count == 1, fmt.aprintf("entry count: got {}, want 1", fctx.count))
	testing.expect(t, fctx.non_bucket == 0, fmt.aprintf("non-bucket count: got {}, want 0", fctx.non_bucket))
	derr := obolt.db_close(db)
	testing.expectf(t, derr == .NONE, "close: {}", derr)
}

@(test)
test_tx_for_each_with_error :: proc(t: ^testing.T) {
	path := temp_db_path(t, "for_each_err")
	defer os.remove(path)
	db, err := obolt.db_open(path, os.Permissions{.Read_User, .Write_User}, nil)
	testing.expect(t, db != nil, fmt.aprintf("open: {}", err))
	uerr := obolt.db_update(db, for_each_with_error_cb, rawptr(t))
	testing.expectf(t, uerr == .NONE, "update: {}", uerr)
	derr := obolt.db_close(db)
	testing.expectf(t, derr == .NONE, "close: {}", derr)
}

@(test)
test_tx_on_commit :: proc(t: ^testing.T) {
	path := temp_db_path(t, "on_commit")
	defer os.remove(path)
	db, err := obolt.db_open(path, os.Permissions{.Read_User, .Write_User}, nil)
	testing.expect(t, db != nil, fmt.aprintf("open: {}", err))
	on_commit_counter = 0
	uerr := obolt.db_update(db, on_commit_cb, nil)
	testing.expectf(t, uerr == .NONE, "update: {}", uerr)
	testing.expectf(t, on_commit_counter == 3, "unexpected counter: {}", on_commit_counter)
	derr := obolt.db_close(db)
	testing.expectf(t, derr == .NONE, "close: {}", derr)
}

@(test)
test_tx_on_commit_rollback :: proc(t: ^testing.T) {
	path := temp_db_path(t, "on_commit_rb")
	defer os.remove(path)
	db, err := obolt.db_open(path, os.Permissions{.Read_User, .Write_User}, nil)
	testing.expect(t, db != nil, fmt.aprintf("open: {}", err))
	on_commit_rollback_counter = 0
	uerr := obolt.db_update(db, on_commit_rollback_cb, nil)
	testing.expectf(
		t,
		uerr == .INTERNAL,
		"update: got {}, want injected error",
		uerr,
	)
	testing.expectf(t, on_commit_rollback_counter == 0, "handlers ran on rollback: {}", on_commit_rollback_counter)
	derr := obolt.db_close(db)
	testing.expectf(t, derr == .NONE, "close: {}", derr)
}

@(test)
test_tx_copy_file :: proc(t: ^testing.T) {
	src := temp_db_path(t, "copy_src")
	dst := temp_db_path(t, "copy_dst")
	defer os.remove(src)
	defer os.remove(dst)
	db, err := obolt.db_open(src, os.Permissions{.Read_User, .Write_User}, nil)
	testing.expect(t, db != nil, fmt.aprintf("open: {}", err))
	uerr := obolt.db_update(db, copy_file_setup_cb, nil)
	testing.expectf(t, uerr == .NONE, "update: {}", uerr)
	cctx := copy_file_cb_ctx { t = t, path = dst }
	verr := obolt.db_view(db, copy_file_view_cb, rawptr(&cctx))
	testing.expectf(t, verr == .NONE, "copy file: {}", verr)
	derr := obolt.db_close(db)
	testing.expectf(t, derr == .NONE, "close: {}", derr)

	db2, err2 := obolt.db_open(dst, os.Permissions{.Read_User, .Write_User}, nil)
	testing.expect(t, db2 != nil, fmt.aprintf("open copy: {}", err2))
	verr = obolt.db_view(db2, copy_file_verify_cb, rawptr(t))
	testing.expectf(t, verr == .NONE, "verify copy: {}", verr)
	derr = obolt.db_close(db2)
	testing.expectf(t, derr == .NONE, "close copy: {}", derr)
}

@(test)
test_tx_copy_file_error_meta :: proc(t: ^testing.T) {
	path := temp_db_path(t, "copy_meta")
	defer os.remove(path)
	db, err := obolt.db_open(path, os.Permissions{.Read_User, .Write_User}, nil)
	testing.expect(t, db != nil, fmt.aprintf("open: {}", err))
	uerr := obolt.db_update(db, copy_file_setup_cb, nil)
	testing.expectf(t, uerr == .NONE, "update: {}", uerr)
	fctx := copy_fail_ctx { t = t, fw = fail_writer { after = 0 } }
	verr := obolt.db_view(db, copy_file_meta_cb, rawptr(&fctx))
	testing.expectf(t, verr == .NONE, "view: {}", verr)
	derr := obolt.db_close(db)
	testing.expectf(t, derr == .NONE, "close: {}", derr)
}

@(test)
test_tx_copy_file_error_normal :: proc(t: ^testing.T) {
	path := temp_db_path(t, "copy_normal")
	defer os.remove(path)
	db, err := obolt.db_open(path, os.Permissions{.Read_User, .Write_User}, nil)
	testing.expect(t, db != nil, fmt.aprintf("open: {}", err))
	uerr := obolt.db_update(db, copy_file_setup_cb, nil)
	testing.expectf(t, uerr == .NONE, "update: {}", uerr)
	fctx := copy_fail_ctx { t = t, fw = fail_writer { after = 3 * db.page_size } }
	verr := obolt.db_view(db, copy_file_normal_cb, rawptr(&fctx))
	testing.expectf(t, verr == .NONE, "view: {}", verr)
	derr := obolt.db_close(db)
	testing.expectf(t, derr == .NONE, "close: {}", derr)
}

@(test)
test_tx_rollback :: proc(t: ^testing.T) {
	sync_flags := [2]bool{false, true}
	for is_sync_freelist, _ in sync_flags {
		path := temp_db_path(t, fmt.aprintf("rollback_{}", is_sync_freelist))
		defer os.remove(path)
		opts := obolt.Options { no_freelist_sync = is_sync_freelist }
		db, err := obolt.db_open(path, os.Permissions{.Read_User, .Write_User}, &opts)
		testing.expect(t, db != nil, fmt.aprintf("open: {}", err))
		tx, berr := obolt.db_begin(db, true)
		testing.expectf(t, tx != nil, "error starting tx: {}", berr)
		_, cerr := obolt.tx_create_bucket(tx, str_to_bytes("mybucket"))
		testing.expectf(t, cerr == .NONE, "error creating bucket: {}", cerr)
		verr := obolt.tx_commit(tx)
		testing.expectf(t, verr == .NONE, "error on commit: {}", verr)

		tx, err = obolt.db_begin(db, true)
		testing.expectf(t, tx != nil, "error starting tx: {}", err)
		b := obolt.tx_bucket(tx, str_to_bytes("mybucket"))
		testing.expect(t, b != nil, "mybucket missing")
		if b == nil {
			break
		}
		perr := obolt.bucket_put(b, str_to_bytes("k"), str_to_bytes("v"))
		testing.expectf(t, perr == .NONE, "error on put: {}", perr)
		rerr := obolt.tx_rollback(tx)
		testing.expectf(t, rerr == .NONE, "error on rollback: {}", rerr)

		tx, err = obolt.db_begin(db, false)
		testing.expectf(t, tx != nil, "error starting tx: {}", err)
		b = obolt.tx_bucket(tx, str_to_bytes("mybucket"))
		testing.expect(t, b != nil, "mybucket missing")
		if b != nil {
			v := obolt.bucket_get(b, str_to_bytes("k"))
			testing.expect(t, v == nil, "value for k should not have been stored")
		}
		rerr = obolt.tx_rollback(tx)
		testing.expectf(t, rerr == .NONE, "error on rollback: {}", rerr)
		derr := obolt.db_close(db)
		testing.expectf(t, derr == .NONE, "close: {}", derr)
	}
}

// release_range_put_cb writes one key-value pair into the shared bucket.
release_range_put_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	ctx := cast(^release_range_ctx)(user_data)
	b, err := obolt.tx_create_bucket_if_not_exists(tx, str_to_bytes("bucket"))
	if err != .NONE {
		return err
	}
	return obolt.bucket_put(b, str_to_bytes(ctx.key), str_to_bytes(ctx.value))
}

// release_range_del_cb deletes one key from the shared bucket.
release_range_del_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	ctx := cast(^release_range_ctx)(user_data)
	b, err := obolt.tx_create_bucket_if_not_exists(tx, str_to_bytes("bucket"))
	if err != .NONE {
		return err
	}
	return obolt.bucket_delete(b, str_to_bytes(ctx.key))
}

// release_range_ctx carries the key and value of a put or delete operation.
release_range_ctx :: struct {
	key:   string,
	value: string,
}

// release_range_check_cb checks the value visible under a held read tx.
release_range_check_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	ctx := cast(^release_range_check_ctx)(user_data)
	b := obolt.tx_bucket(tx, str_to_bytes("bucket"))
	if b == nil {
		return .BUCKET_NOT_FOUND
	}
	v := obolt.bucket_get(b, str_to_bytes(ctx.key))
	if ctx.want == nil {
		if v != nil {
			testing.expectf(cast(^testing.T)(user_data), false, "{}: wanted nil for key {}", ctx.key, ctx.key)
		}
		return .NONE
	}
	if v == nil || !slice.equal(v, ctx.want) {
		testing.expectf(cast(^testing.T)(user_data), false, "{}: wanted {}, got {}", ctx.key, ctx.want, v)
	}
	return .NONE
}

// release_range_check_ctx carries the key and expected value of a check.
release_range_check_ctx :: struct {
	key:  string,
	want: []u8,
	t:    ^testing.T,
}

// rr_put writes one key-value pair into the shared bucket.
rr_put :: proc(t: ^testing.T, db: ^obolt.DB, key: string, value: string) {
	ctx := release_range_ctx { key = key, value = value }
	uerr := obolt.db_update(db, release_range_put_cb, rawptr(&ctx))
	testing.expectf(t, uerr == .NONE, "put {}: {}", key, uerr)
}

// rr_del deletes one key from the shared bucket.
rr_del :: proc(t: ^testing.T, db: ^obolt.DB, key: string) {
	ctx := release_range_ctx { key = key }
	uerr := obolt.db_update(db, release_range_del_cb, rawptr(&ctx))
	testing.expectf(t, uerr == .NONE, "del {}: {}", key, uerr)
}

// rr_open_read begins a held read transaction.
rr_open_read :: proc(t: ^testing.T, db: ^obolt.DB) -> ^obolt.Tx {
	rtx, berr := obolt.db_begin(db, false)
	testing.expectf(t, rtx != nil, "begin read: {}", berr)
	return rtx
}

// rr_check checks the value visible under a held read tx.
rr_check :: proc(t: ^testing.T, rtx: ^obolt.Tx, key: string, want: []u8) {
	ctx := release_range_check_ctx { key = key, want = want, t = t }
	verr := release_range_check_cb(rtx, rawptr(&ctx))
	testing.expectf(t, verr == .NONE, "check {}: {}", key, verr)
}

@(test)
test_tx_release_range :: proc(t: ^testing.T) {
	path := temp_db_path(t, "release_range")
	defer os.remove(path)
	opts := obolt.Options { initial_mmap_size = 4096 * 100 }
	db, err := obolt.db_open(path, os.Permissions{.Read_User, .Write_User}, &opts)
	testing.expect(t, db != nil, fmt.aprintf("open: {}", err))

	rr_put(t, db, "k1", "v1")
	rtx1 := rr_open_read(t, db)
	rr_put(t, db, "k2", "v2")
	hold1 := rr_open_read(t, db)
	rr_put(t, db, "k3", "v3")
	hold2 := rr_open_read(t, db)
	rr_del(t, db, "k3")
	rtx2 := rr_open_read(t, db)
	rr_del(t, db, "k1")
	hold3 := rr_open_read(t, db)
	rr_del(t, db, "k2")
	hold4 := rr_open_read(t, db)
	rr_put(t, db, "k4", "v4")
	hold5 := rr_open_read(t, db)

	rerr := obolt.tx_rollback(hold1)
	testing.expectf(t, rerr == .NONE, "rollback hold1: {}", rerr)
	rerr = obolt.tx_rollback(hold2)
	testing.expectf(t, rerr == .NONE, "rollback hold2: {}", rerr)
	rerr = obolt.tx_rollback(hold3)
	testing.expectf(t, rerr == .NONE, "rollback hold3: {}", rerr)
	rerr = obolt.tx_rollback(hold4)
	testing.expectf(t, rerr == .NONE, "rollback hold4: {}", rerr)
	rerr = obolt.tx_rollback(hold5)
	testing.expectf(t, rerr == .NONE, "rollback hold5: {}", rerr)

	rr_put(t, db, "k4", "v4")

	rr_check(t, rtx1, "k1", str_to_bytes("v1"))
	rr_check(t, rtx2, "k2", str_to_bytes("v2"))
	rerr = obolt.tx_rollback(rtx1)
	testing.expectf(t, rerr == .NONE, "rollback rtx1: {}", rerr)
	rerr = obolt.tx_rollback(rtx2)
	testing.expectf(t, rerr == .NONE, "rollback rtx2: {}", rerr)

	rtx7 := rr_open_read(t, db)
	rr_check(t, rtx7, "k1", nil)
	rr_check(t, rtx7, "k2", nil)
	rr_check(t, rtx7, "k3", nil)
	rr_check(t, rtx7, "k4", str_to_bytes("v4"))
	rerr = obolt.tx_rollback(rtx7)
	testing.expectf(t, rerr == .NONE, "rollback rtx7: {}", rerr)

	derr := obolt.db_close(db)
	testing.expectf(t, derr == .NONE, "close: {}", derr)
}

@(test)
test_tx_stats_get_and_inc :: proc(t: ^testing.T) {
	stats := obolt.Tx_Stats{}
	stats.page_count = 1
	testing.expectf(t, stats.page_count == 1, "page count: got {}", stats.page_count)
	stats.page_alloc = 2
	testing.expectf(t, stats.page_alloc == 2, "page alloc: got {}", stats.page_alloc)
	stats.cursor_count = 3
	testing.expectf(t, stats.cursor_count == 3, "cursor count: got {}", stats.cursor_count)
	stats.node_count = 100
	testing.expectf(t, stats.node_count == 100, "node count: got {}", stats.node_count)
	stats.node_deref = 101
	testing.expectf(t, stats.node_deref == 101, "node deref: got {}", stats.node_deref)
	stats.rebalance = 1000
	testing.expectf(t, stats.rebalance == 1000, "rebalance: got {}", stats.rebalance)
	stats.rebalance_time = 1001
	testing.expectf(t, stats.rebalance_time == 1001, "rebalance time: got {}", stats.rebalance_time)
	stats.split = 10000
	testing.expectf(t, stats.split == 10000, "split: got {}", stats.split)
	stats.spill = 10001
	testing.expectf(t, stats.spill == 10001, "spill: got {}", stats.spill)
	stats.spill_time = 10001
	testing.expectf(t, stats.spill_time == 10001, "spill time: got {}", stats.spill_time)
	stats.write = 100000
	testing.expectf(t, stats.write == 100000, "write: got {}", stats.write)
	stats.write_time = 100001
	testing.expectf(t, stats.write_time == 100001, "write time: got {}", stats.write_time)

	want := obolt.Tx_Stats {
		page_count = 1,
		page_alloc = 2,
		cursor_count = 3,
		node_count = 100,
		node_deref = 101,
		rebalance = 1000,
		rebalance_time = 1001,
		split = 10000,
		spill = 10001,
		spill_time = 10001,
		write = 100000,
		write_time = 100001,
	}
	testing.expectf(t, stats == want, "stats mismatch: got {}, want {}", stats, want)
}

@(test)
test_tx_stats_sub :: proc(t: ^testing.T) {
	stats_a := obolt.Tx_Stats {
		page_count = 1,
		page_alloc = 2,
		cursor_count = 3,
		node_count = 100,
		node_deref = 101,
		rebalance = 1000,
		rebalance_time = 1001,
		split = 10000,
		spill = 10001,
		spill_time = 10001,
		write = 100000,
		write_time = 100001,
	}
	stats_b := obolt.Tx_Stats {
		page_count = 2,
		page_alloc = 3,
		cursor_count = 4,
		node_count = 101,
		node_deref = 102,
		rebalance = 1001,
		rebalance_time = 1002,
		split = 11001,
		spill = 11002,
		spill_time = 11002,
		write = 110001,
		write_time = 100010,
	}
	diff := obolt.tx_stats_sub(stats_b, stats_a)
	testing.expectf(t, diff.page_count == 1, "page count: got {}", diff.page_count)
	testing.expectf(t, diff.page_alloc == 1, "page alloc: got {}", diff.page_alloc)
	testing.expectf(t, diff.cursor_count == 1, "cursor count: got {}", diff.cursor_count)
	testing.expectf(t, diff.node_count == 1, "node count: got {}", diff.node_count)
	testing.expectf(t, diff.node_deref == 1, "node deref: got {}", diff.node_deref)
	testing.expectf(t, diff.rebalance == 1, "rebalance: got {}", diff.rebalance)
	testing.expectf(t, diff.rebalance_time == 1, "rebalance time: got {}", diff.rebalance_time)
	testing.expectf(t, diff.split == 1001, "split: got {}", diff.split)
	testing.expectf(t, diff.spill == 1001, "spill: got {}", diff.spill)
	testing.expectf(t, diff.spill_time == 1001, "spill time: got {}", diff.spill_time)
	testing.expectf(t, diff.write == 10001, "write: got {}", diff.write)
	testing.expectf(t, diff.write_time == 9, "write time: got {}", diff.write_time)
}

@(test)
test_tx_truncate_before_write :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows {
		return
	}
	sync_flags := [2]bool{false, true}
	for is_sync_freelist, _ in sync_flags {
		path := temp_db_path(t, fmt.aprintf("truncate_{}", is_sync_freelist))
		defer os.remove(path)
		opts := obolt.Options { no_freelist_sync = is_sync_freelist }
		db, err := obolt.db_open(path, os.Permissions{.Read_User, .Write_User}, &opts)
		testing.expect(t, db != nil, fmt.aprintf("open: {}", err))
		bigvalue := repeat_bytes(7, int(db.alloc_size / 100))
		count := 0
		for {
			count = count + 1
			tx, berr := obolt.db_begin(db, true)
			testing.expectf(t, tx != nil, "begin: {}", berr)
			b, cerr := obolt.tx_create_bucket_if_not_exists(tx, str_to_bytes("bucket"))
			testing.expectf(t, cerr == .NONE, "create bucket: {}", cerr)
			key := [1]u8{u8(count)}
			perr := obolt.bucket_put(b, key[:], bigvalue)
			testing.expectf(t, perr == .NONE, "put: {}", perr)
			verr := obolt.tx_commit(tx)
			testing.expectf(t, verr == .NONE, "commit: {}", verr)

			size := file_size(t, path)
			testing.expectf(
				t,
				!(size > db.alloc_size && size < db.alloc_size * 2),
				"db.grow doesn't run when file size changes, file size: {}",
				size,
			)
			if size > db.alloc_size {
				break
			}
		}
		delete(bigvalue)
		derr := obolt.db_close(db)
		testing.expectf(t, derr == .NONE, "close: {}", derr)
	}
}