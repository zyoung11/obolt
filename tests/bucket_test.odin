package tests

import ".."
import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:testing"

// open_bucket_db opens a fresh database at a per-test temp path.
open_bucket_db :: proc(t: ^testing.T, tag: string) -> (^obolt.DB, string) {
	path := fmt.aprintf("/tmp/obolt_bucket_{}_{}.db", tag, os.get_pid())
	opts := obolt.Options{}
	db, err := obolt.db_open(path, os.Permissions{.Read_User, .Write_User}, &opts)
	testing.expect(t, db != nil, fmt.aprintf("open {}: {}", tag, err))
	return db, path
}

// short_mode reports whether heavy tests should be skipped, mirroring Go's
// testing.Short(). Set the OBOLT_TEST_SHORT environment variable to enable.
short_mode :: proc() -> bool {
	_, found := os.lookup_env("OBOLT_TEST_SHORT", context.allocator)
	return found
}

// repeat_bytes returns n copies of c.
repeat_bytes :: proc(c: u8, n: int) -> []u8 {
	b, aerr := make([]u8, n)
	if aerr != nil {
		panic(fmt.aprintf("repeat_bytes: {}", aerr))
	}
	for i in 0 ..< n {
		b[i] = c
	}
	return b
}

// itoa_bytes renders i as decimal ASCII.
itoa_bytes :: proc(i: int) -> []u8 {
	return str_to_bytes(fmt.aprintf("{}", i))
}

// key8_bytes renders "key_" followed by i zero-padded to eight digits,
// mirroring Go's fmt.Sprintf("key_%08d", i). Odin's fmt has no width or
// zero-fill specifiers, so the padding is built by hand. The caller owns the
// returned slice.
key8_bytes :: proc(i: int) -> []u8 {
	out: [dynamic]u8
	out.allocator = context.allocator
	prefix := "key_"
	for j in 0 ..< 4 {
		append(&out, prefix[j])
	}
	buf: [8]u8
	for j in 0 ..< 8 {
		buf[j] = '0'
	}
	v := i
	j := 7
	for v > 0 && j >= 0 {
		buf[j] = u8('0' + v % 10)
		v = v / 10
		j -= 1
	}
	for j in 0 ..< 8 {
		append(&out, buf[j])
	}
	return out[:]
}

// be64_into writes v as 8 big-endian bytes at off in dst.
be64_into :: proc(dst: []u8, off: int, v: u64) {
	for i in 0 ..< 8 {
		dst[off + i] = cast(u8)((v >> cast(u32)((7 - i) * 8)) & 0xFF)
	}
}

// be32_into writes v as 4 big-endian bytes at off in dst.
be32_into :: proc(dst: []u8, off: int, v: u32) {
	for i in 0 ..< 4 {
		dst[off + i] = cast(u8)((v >> cast(u32)((3 - i) * 8)) & 0xFF)
	}
}

// stats_equal reports whether two bucket stats snapshots are identical.
stats_equal :: #force_inline proc "contextless" (
	a: obolt.Bucket_Stats,
	b: obolt.Bucket_Stats,
) -> bool {
	return(
		a.branch_page_n == b.branch_page_n &&
		a.branch_overflow_n == b.branch_overflow_n &&
		a.leaf_page_n == b.leaf_page_n &&
		a.leaf_overflow_n == b.leaf_overflow_n &&
		a.key_n == b.key_n &&
		a.depth == b.depth &&
		a.branch_alloc == b.branch_alloc &&
		a.branch_inuse == b.branch_inuse &&
		a.leaf_alloc == b.leaf_alloc &&
		a.leaf_inuse == b.leaf_inuse &&
		a.bucket_n == b.bucket_n &&
		a.inline_bucket_n == b.inline_bucket_n &&
		a.inline_bucket_inuse == b.inline_bucket_inuse \
	)
}

// expect_stats fails t when got differs from want.
expect_stats :: proc(
	t: ^testing.T,
	got: obolt.Bucket_Stats,
	want: obolt.Bucket_Stats,
	what: string,
) {
	if !stats_equal(got, want) {
		testing.expectf(t, false, "{}: stats differ\ngot:  {:?}\nwant: {:?}", what, got, want)
	}
}
// T_Ctx carries the testing handle into transaction callbacks.
T_Ctx :: struct {
	t: ^testing.T,
}

// get_nonexistent_cb creates widgets and reads a missing key.
get_nonexistent_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	ctx := (^T_Ctx)(user_data)
	b, err := obolt.tx_create_bucket(tx, str_to_bytes("widgets"))
	testing.expect(ctx.t, err == .NONE, fmt.aprintf("create: {}", err))
	if err != .NONE {
		return err
	}
	v := obolt.bucket_get(b, str_to_bytes("foo"))
	testing.expect(ctx.t, v == nil, "expected nil value")
	if v != nil {
		return .INTERNAL
	}
	return .NONE
}

@(test)
test_bucket_get_nonexistent :: proc(t: ^testing.T) {
	db, path := open_bucket_db(t, "gnon")
	defer {
		os.remove(path)
		obolt.db_close(db)
	}
	ctx := T_Ctx {
		t = t,
	}
	err := obolt.db_update(db, get_nonexistent_cb, rawptr(&ctx))
	testing.expect(t, err == .NONE, fmt.aprintf("update: {}", err))
}

// get_from_node_cb reads back an unflushed value from the node tree.
get_from_node_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	ctx := (^T_Ctx)(user_data)
	b, err := obolt.tx_create_bucket(tx, str_to_bytes("widgets"))
	testing.expect(ctx.t, err == .NONE, fmt.aprintf("create: {}", err))
	if err != .NONE {
		return err
	}
	perr := obolt.bucket_put(b, str_to_bytes("foo"), str_to_bytes("bar"))
	testing.expect(ctx.t, perr == .NONE, fmt.aprintf("put: {}", perr))
	if perr != .NONE {
		return perr
	}
	v := obolt.bucket_get(b, str_to_bytes("foo"))
	ok := v != nil && slice.equal(v, str_to_bytes("bar"))
	testing.expect(ctx.t, ok, fmt.aprintf("unexpected value: {}", v))
	if !ok {
		return .INTERNAL
	}
	return .NONE
}

@(test)
test_bucket_get_from_node :: proc(t: ^testing.T) {
	db, path := open_bucket_db(t, "gfn")
	defer {
		os.remove(path)
		obolt.db_close(db)
	}
	ctx := T_Ctx {
		t = t,
	}
	err := obolt.db_update(db, get_from_node_cb, rawptr(&ctx))
	testing.expect(t, err == .NONE, fmt.aprintf("update: {}", err))
}

// get_incompatible_cb reads a bucket value through Get.
get_incompatible_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	ctx := (^T_Ctx)(user_data)
	_, err := obolt.tx_create_bucket(tx, str_to_bytes("widgets"))
	testing.expect(ctx.t, err == .NONE, fmt.aprintf("create: {}", err))
	if err != .NONE {
		return err
	}
	widgets := obolt.tx_bucket(tx, str_to_bytes("widgets"))
	_, err = obolt.bucket_create(widgets, str_to_bytes("foo"))
	testing.expect(ctx.t, err == .NONE, fmt.aprintf("create child: {}", err))
	if err != .NONE {
		return err
	}
	v := obolt.bucket_get(widgets, str_to_bytes("foo"))
	testing.expect(ctx.t, v == nil, "expected nil value")
	if v != nil {
		return .INTERNAL
	}
	return .NONE
}

@(test)
test_bucket_get_incompatible_value :: proc(t: ^testing.T) {
	db, path := open_bucket_db(t, "giv")
	defer {
		os.remove(path)
		obolt.db_close(db)
	}
	ctx := T_Ctx {
		t = t,
	}
	err := obolt.db_update(db, get_incompatible_cb, rawptr(&ctx))
	testing.expect(t, err == .NONE, fmt.aprintf("update: {}", err))
}

// test_bucket_get_capacity is skipped. Go asserts that slices returned from
// a bucket have capacity equal to length and can be appended to safely,
// which is a Go slice-aliasing property with no Odin equivalent.
@(test)
test_bucket_get_capacity :: proc(t: ^testing.T) {
	testing.expect(t, true, "skipped: Go-specific slice capacity semantics")
}

// put_cb writes foo=bar and reads it back.
put_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	ctx := (^T_Ctx)(user_data)
	b, err := obolt.tx_create_bucket(tx, str_to_bytes("widgets"))
	testing.expect(ctx.t, err == .NONE, fmt.aprintf("create: {}", err))
	if err != .NONE {
		return err
	}
	perr := obolt.bucket_put(b, str_to_bytes("foo"), str_to_bytes("bar"))
	testing.expect(ctx.t, perr == .NONE, fmt.aprintf("put: {}", perr))
	if perr != .NONE {
		return perr
	}
	v := obolt.bucket_get(obolt.tx_bucket(tx, str_to_bytes("widgets")), str_to_bytes("foo"))
	ok := v != nil && slice.equal(v, str_to_bytes("bar"))
	testing.expect(ctx.t, ok, fmt.aprintf("unexpected value: {}", v))
	if !ok {
		return .INTERNAL
	}
	return .NONE
}

@(test)
test_bucket_put :: proc(t: ^testing.T) {
	db, path := open_bucket_db(t, "put")
	defer {
		os.remove(path)
		obolt.db_close(db)
	}
	ctx := T_Ctx {
		t = t,
	}
	err := obolt.db_update(db, put_cb, rawptr(&ctx))
	testing.expect(t, err == .NONE, fmt.aprintf("update: {}", err))
}

// put_repeat_cb rewrites the same key twice.
put_repeat_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	ctx := (^T_Ctx)(user_data)
	b, err := obolt.tx_create_bucket(tx, str_to_bytes("widgets"))
	testing.expect(ctx.t, err == .NONE, fmt.aprintf("create: {}", err))
	if err != .NONE {
		return err
	}
	perr := obolt.bucket_put(b, str_to_bytes("foo"), str_to_bytes("bar"))
	testing.expect(ctx.t, perr == .NONE, fmt.aprintf("put: {}", perr))
	if perr != .NONE {
		return perr
	}
	perr = obolt.bucket_put(b, str_to_bytes("foo"), str_to_bytes("baz"))
	testing.expect(ctx.t, perr == .NONE, fmt.aprintf("repeat put: {}", perr))
	if perr != .NONE {
		return perr
	}
	v := obolt.bucket_get(obolt.tx_bucket(tx, str_to_bytes("widgets")), str_to_bytes("foo"))
	ok := v != nil && slice.equal(v, str_to_bytes("baz"))
	testing.expect(ctx.t, ok, fmt.aprintf("unexpected value: {}", v))
	if !ok {
		return .INTERNAL
	}
	return .NONE
}

@(test)
test_bucket_put_repeat :: proc(t: ^testing.T) {
	db, path := open_bucket_db(t, "putrep")
	defer {
		os.remove(path)
		obolt.db_close(db)
	}
	ctx := T_Ctx {
		t = t,
	}
	err := obolt.db_update(db, put_repeat_cb, rawptr(&ctx))
	testing.expect(t, err == .NONE, fmt.aprintf("update: {}", err))
}

// Put_Large_Ctx carries the put parameters into the large put callback.
Put_Large_Ctx :: struct {
	t:      ^testing.T,
	count:  int,
	factor: int,
}

// put_large_cb writes count-1 keys with shifting key and value sizes.
put_large_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	ctx := (^Put_Large_Ctx)(user_data)
	b, err := obolt.tx_create_bucket(tx, str_to_bytes("widgets"))
	testing.expect(ctx.t, err == .NONE, fmt.aprintf("create: {}", err))
	if err != .NONE {
		return err
	}
	for i := 1; i < ctx.count; i += 1 {
		key := repeat_bytes('0', i * ctx.factor)
		value := repeat_bytes('X', (ctx.count - i) * ctx.factor)
		perr := obolt.bucket_put(b, key, value)
		testing.expect(ctx.t, perr == .NONE, fmt.aprintf("put {}: {}", i, perr))
		delete(key)
		delete(value)
		if perr != .NONE {
			return perr
		}
	}
	return .NONE
}

// put_large_view_cb verifies every key written by put_large_cb.
put_large_view_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	ctx := (^Put_Large_Ctx)(user_data)
	b := obolt.tx_bucket(tx, str_to_bytes("widgets"))
	if b == nil {
		testing.expect(ctx.t, false, "widgets bucket missing")
		return .BUCKET_NOT_FOUND
	}
	for i := 1; i < ctx.count; i += 1 {
		key := repeat_bytes('0', i * ctx.factor)
		value := obolt.bucket_get(b, key)
		ok := value != nil && slice.equal(value, repeat_bytes('X', (ctx.count - i) * ctx.factor))
		testing.expect(ctx.t, ok, fmt.aprintf("unexpected value for key {}: {}", i, value))
		delete(key)
		if !ok {
			return .INTERNAL
		}
	}
	return .NONE
}

@(test)
test_bucket_put_large :: proc(t: ^testing.T) {
	db, path := open_bucket_db(t, "putlarge")
	defer {
		os.remove(path)
		obolt.db_close(db)
	}
	ctx := Put_Large_Ctx {
		t      = t,
		count  = 100,
		factor = 200,
	}
	err := obolt.db_update(db, put_large_cb, rawptr(&ctx))
	testing.expect(t, err == .NONE, fmt.aprintf("update: {}", err))
	err = obolt.db_view(db, put_large_view_cb, rawptr(&ctx))
	testing.expect(t, err == .NONE, fmt.aprintf("view: {}", err))
}

// put_incompatible_cb puts a value on top of a sub-bucket.
put_incompatible_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	ctx := (^T_Ctx)(user_data)
	b0, err := obolt.tx_create_bucket(tx, str_to_bytes("widgets"))
	testing.expect(ctx.t, err == .NONE, fmt.aprintf("create: {}", err))
	if err != .NONE {
		return err
	}
	_, err = obolt.bucket_create(obolt.tx_bucket(tx, str_to_bytes("widgets")), str_to_bytes("foo"))
	testing.expect(ctx.t, err == .NONE, fmt.aprintf("create child: {}", err))
	if err != .NONE {
		return err
	}
	perr := obolt.bucket_put(b0, str_to_bytes("foo"), str_to_bytes("bar"))
	testing.expect(ctx.t, perr == .INCOMPATIBLE_VALUE, fmt.aprintf("unexpected error: {}", perr))
	return perr == .INCOMPATIBLE_VALUE ? .NONE : .INTERNAL
}

@(test)
test_bucket_put_incompatible_value :: proc(t: ^testing.T) {
	db, path := open_bucket_db(t, "putinc")
	defer {
		os.remove(path)
		obolt.db_close(db)
	}
	ctx := T_Ctx {
		t = t,
	}
	err := obolt.db_update(db, put_incompatible_cb, rawptr(&ctx))
	testing.expect(t, err == .NONE, fmt.aprintf("update: {}", err))
}

@(test)
test_bucket_put_closed :: proc(t: ^testing.T) {
	db, path := open_bucket_db(t, "putclosed")
	defer {
		os.remove(path)
		obolt.db_close(db)
	}
	tx, err := obolt.db_begin(db, true)
	testing.expect(t, tx != nil, fmt.aprintf("begin: {}", err))
	if tx == nil {
		return
	}
	b, cerr := obolt.tx_create_bucket(tx, str_to_bytes("widgets"))
	testing.expect(t, cerr == .NONE, fmt.aprintf("create: {}", cerr))
	if cerr != .NONE {
		return
	}
	rerr := obolt.tx_rollback(tx)
	testing.expect(t, rerr == .NONE, fmt.aprintf("rollback: {}", rerr))
	perr := obolt.bucket_put(b, str_to_bytes("foo"), str_to_bytes("bar"))
	testing.expect(t, perr == .TX_CLOSED, fmt.aprintf("unexpected error: {}", perr))
}

// put_readonly_cb puts into a read-only bucket.
put_readonly_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	ctx := (^T_Ctx)(user_data)
	b := obolt.tx_bucket(tx, str_to_bytes("widgets"))
	if b == nil {
		testing.expect(ctx.t, false, "widgets bucket missing")
		return .BUCKET_NOT_FOUND
	}
	perr := obolt.bucket_put(b, str_to_bytes("foo"), str_to_bytes("bar"))
	testing.expect(ctx.t, perr == .TX_NOT_WRITABLE, fmt.aprintf("unexpected error: {}", perr))
	return perr == .TX_NOT_WRITABLE ? .NONE : .INTERNAL
}

// create_widgets_cb creates the widgets bucket for read-only phases.
create_widgets_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	ctx := (^T_Ctx)(user_data)
	_, err := obolt.tx_create_bucket(tx, str_to_bytes("widgets"))
	testing.expect(ctx.t, err == .NONE, fmt.aprintf("create: {}", err))
	return err
}

@(test)
test_bucket_put_read_only :: proc(t: ^testing.T) {
	db, path := open_bucket_db(t, "putro")
	defer {
		os.remove(path)
		obolt.db_close(db)
	}
	ctx := T_Ctx {
		t = t,
	}
	err := obolt.db_update(db, create_widgets_cb, rawptr(&ctx))
	testing.expect(t, err == .NONE, fmt.aprintf("update: {}", err))
	err = obolt.db_view(db, put_readonly_cb, rawptr(&ctx))
	testing.expect(t, err == .NONE, fmt.aprintf("view: {}", err))
}

// delete_cb puts then deletes foo.
delete_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	ctx := (^T_Ctx)(user_data)
	b, err := obolt.tx_create_bucket(tx, str_to_bytes("widgets"))
	testing.expect(ctx.t, err == .NONE, fmt.aprintf("create: {}", err))
	if err != .NONE {
		return err
	}
	perr := obolt.bucket_put(b, str_to_bytes("foo"), str_to_bytes("bar"))
	testing.expect(ctx.t, perr == .NONE, fmt.aprintf("put: {}", perr))
	if perr != .NONE {
		return perr
	}
	derr := obolt.bucket_delete(b, str_to_bytes("foo"))
	testing.expect(ctx.t, derr == .NONE, fmt.aprintf("delete: {}", derr))
	if derr != .NONE {
		return derr
	}
	v := obolt.bucket_get(b, str_to_bytes("foo"))
	testing.expect(ctx.t, v == nil, fmt.aprintf("unexpected value: {}", v))
	if v != nil {
		return .INTERNAL
	}
	return .NONE
}

@(test)
test_bucket_delete :: proc(t: ^testing.T) {
	db, path := open_bucket_db(t, "del")
	defer {
		os.remove(path)
		obolt.db_close(db)
	}
	ctx := T_Ctx {
		t = t,
	}
	err := obolt.db_update(db, delete_cb, rawptr(&ctx))
	testing.expect(t, err == .NONE, fmt.aprintf("update: {}", err))
}

// delete_large_put_cb inserts 100 one-kilobyte values.
delete_large_put_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	ctx := (^T_Ctx)(user_data)
	b, err := obolt.tx_create_bucket(tx, str_to_bytes("widgets"))
	testing.expect(ctx.t, err == .NONE, fmt.aprintf("create: {}", err))
	if err != .NONE {
		return err
	}
	value := repeat_bytes('*', 1024)
	defer delete(value)
	for i in 0 ..< 100 {
		perr := obolt.bucket_put(b, itoa_bytes(i), value)
		testing.expect(ctx.t, perr == .NONE, fmt.aprintf("put {}: {}", i, perr))
		if perr != .NONE {
			return perr
		}
	}
	return .NONE
}

// delete_large_del_cb deletes the 100 keys.
delete_large_del_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	ctx := (^T_Ctx)(user_data)
	b := obolt.tx_bucket(tx, str_to_bytes("widgets"))
	if b == nil {
		testing.expect(ctx.t, false, "widgets bucket missing")
		return .BUCKET_NOT_FOUND
	}
	for i in 0 ..< 100 {
		derr := obolt.bucket_delete(b, itoa_bytes(i))
		testing.expect(ctx.t, derr == .NONE, fmt.aprintf("delete {}: {}", i, derr))
		if derr != .NONE {
			return derr
		}
	}
	return .NONE
}

// delete_large_view_cb verifies every key is gone.
delete_large_view_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	ctx := (^T_Ctx)(user_data)
	b := obolt.tx_bucket(tx, str_to_bytes("widgets"))
	if b == nil {
		testing.expect(ctx.t, false, "widgets bucket missing")
		return .BUCKET_NOT_FOUND
	}
	for i in 0 ..< 100 {
		v := obolt.bucket_get(b, itoa_bytes(i))
		testing.expect(ctx.t, v == nil, fmt.aprintf("unexpected value: {} i={}", v, i))
		if v != nil {
			return .INTERNAL
		}
	}
	return .NONE
}

@(test)
test_bucket_delete_large :: proc(t: ^testing.T) {
	db, path := open_bucket_db(t, "dellarge")
	defer {
		os.remove(path)
		obolt.db_close(db)
	}
	ctx := T_Ctx {
		t = t,
	}
	err := obolt.db_update(db, delete_large_put_cb, rawptr(&ctx))
	testing.expect(t, err == .NONE, fmt.aprintf("put: {}", err))
	err = obolt.db_update(db, delete_large_del_cb, rawptr(&ctx))
	testing.expect(t, err == .NONE, fmt.aprintf("delete: {}", err))
	err = obolt.db_view(db, delete_large_view_cb, rawptr(&ctx))
	testing.expect(t, err == .NONE, fmt.aprintf("view: {}", err))
}

// delete_nonexisting_create_cb creates widgets with a nested bucket.
delete_nonexisting_create_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	ctx := (^T_Ctx)(user_data)
	b, err := obolt.tx_create_bucket(tx, str_to_bytes("widgets"))
	testing.expect(ctx.t, err == .NONE, fmt.aprintf("create: {}", err))
	if err != .NONE {
		return err
	}
	_, err = obolt.bucket_create(b, str_to_bytes("nested"))
	testing.expect(ctx.t, err == .NONE, fmt.aprintf("create nested: {}", err))
	return err
}

// delete_nonexisting_check_cb deletes a missing key and keeps nested.
delete_nonexisting_check_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	ctx := (^T_Ctx)(user_data)
	b := obolt.tx_bucket(tx, str_to_bytes("widgets"))
	if b == nil {
		testing.expect(ctx.t, false, "widgets bucket missing")
		return .BUCKET_NOT_FOUND
	}
	derr := obolt.bucket_delete(b, str_to_bytes("foo"))
	testing.expect(ctx.t, derr == .NONE, fmt.aprintf("delete: {}", derr))
	if derr != .NONE {
		return derr
	}
	nested := obolt.bucket_get_bucket(b, str_to_bytes("nested"))
	testing.expect(ctx.t, nested != nil, "nested bucket has been deleted")
	if nested == nil {
		return .INTERNAL
	}
	return .NONE
}

@(test)
test_bucket_delete_nonexisting :: proc(t: ^testing.T) {
	db, path := open_bucket_db(t, "delne")
	defer {
		os.remove(path)
		obolt.db_close(db)
	}
	ctx := T_Ctx {
		t = t,
	}
	err := obolt.db_update(db, delete_nonexisting_create_cb, rawptr(&ctx))
	testing.expect(t, err == .NONE, fmt.aprintf("update: {}", err))
	err = obolt.db_update(db, delete_nonexisting_check_cb, rawptr(&ctx))
	testing.expect(t, err == .NONE, fmt.aprintf("update: {}", err))
}

// empty_value_put_cb stores a zero-length value and checks that the same
// write transaction keeps it distinct from a missing key.
empty_value_put_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	ctx := (^T_Ctx)(user_data)
	b, err := obolt.tx_create_bucket(tx, str_to_bytes("widgets"))
	testing.expect(ctx.t, err == .NONE, fmt.aprintf("create: {}", err))
	if err != .NONE {
		return err
	}
	perr := obolt.bucket_put(b, str_to_bytes("empty"), {})
	testing.expect(ctx.t, perr == .NONE, fmt.aprintf("put: {}", perr))
	if perr != .NONE {
		return perr
	}
	v := obolt.bucket_get(b, str_to_bytes("empty"))
	testing.expect(ctx.t, v != nil, "empty value missing in the write transaction")
	testing.expect(ctx.t, len(v) == 0, "empty value grew in the write transaction")
	m := obolt.bucket_get(b, str_to_bytes("absent"))
	testing.expect(ctx.t, m == nil, "missing key returned a value")
	return .NONE
}

// empty_value_rewrite_cb writes a sibling key so the leaf holding the
// zero-length value is materialized, then checks the value again.
empty_value_rewrite_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	ctx := (^T_Ctx)(user_data)
	b := obolt.tx_bucket(tx, str_to_bytes("widgets"))
	if b == nil {
		testing.expect(ctx.t, false, "widgets bucket missing")
		return .BUCKET_NOT_FOUND
	}
	perr := obolt.bucket_put(b, str_to_bytes("other"), str_to_bytes("x"))
	testing.expect(ctx.t, perr == .NONE, fmt.aprintf("put: {}", perr))
	if perr != .NONE {
		return perr
	}
	v := obolt.bucket_get(b, str_to_bytes("empty"))
	testing.expect(ctx.t, v != nil, "empty value missing after node rewrite")
	testing.expect(ctx.t, len(v) == 0, "empty value grew after node rewrite")
	return .NONE
}

// empty_value_read_cb checks the committed zero-length value from a fresh
// read-only transaction.
empty_value_read_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	ctx := (^T_Ctx)(user_data)
	b := obolt.tx_bucket(tx, str_to_bytes("widgets"))
	if b == nil {
		testing.expect(ctx.t, false, "widgets bucket missing")
		return .BUCKET_NOT_FOUND
	}
	v := obolt.bucket_get(b, str_to_bytes("empty"))
	testing.expect(ctx.t, v != nil, "empty value missing after commit")
	testing.expect(ctx.t, len(v) == 0, "empty value grew after commit")
	m := obolt.bucket_get(b, str_to_bytes("absent"))
	testing.expect(ctx.t, m == nil, "missing key returned a value after commit")
	return .NONE
}

@(test)
test_bucket_empty_value_distinct :: proc(t: ^testing.T) {
	db, path := open_bucket_db(t, "empty")
	defer {
		os.remove(path)
		obolt.db_close(db)
	}
	ctx := T_Ctx {
		t = t,
	}
	err := obolt.db_update(db, empty_value_put_cb, rawptr(&ctx))
	testing.expect(t, err == .NONE, fmt.aprintf("update: {}", err))
	err = obolt.db_update(db, empty_value_rewrite_cb, rawptr(&ctx))
	testing.expect(t, err == .NONE, fmt.aprintf("rewrite: {}", err))
	err = obolt.db_view(db, empty_value_read_cb, rawptr(&ctx))
	testing.expect(t, err == .NONE, fmt.aprintf("view: {}", err))
}
