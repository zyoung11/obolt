package tests

import ".."
import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:testing"

// u64_to_be encodes v as an 8-byte big-endian slice.
u64_to_be :: proc(v: u64) -> []u8 {
	out, aerr := make([]u8, 8)
	if aerr != nil {
		panic(fmt.aprintf("u64_to_be: {}", aerr))
	}
	for i in 0 ..< 8 {
		out[i] = cast(u8)((v >> cast(u32)((7 - i) * 8)) & 0xFF)
	}
	return out
}

// be64 decodes 8 big-endian bytes into u64.
be64 :: proc(b: []u8) -> u64 {
	v: u64 = 0
	for x in b {
		v = (v << 8) | u64(x)
	}
	return v
}

// fixed5_bytes renders i as 5 zero-padded ASCII digits.
fixed5_bytes :: proc(i: int) -> []u8 {
	out, aerr := make([]u8, 5)
	if aerr != nil {
		panic(fmt.aprintf("fixed5_bytes: {}", aerr))
	}
	n := i
	for idx := 4; idx >= 0; idx -= 1 {
		out[idx] = cast(u8)('0' + n % 10)
		n = n / 10
	}
	return out
}

// Value_Ctx carries one shared put value into a callback.
Value_Ctx :: struct {
	value: []u8,
}

// Repeat_Ctx carries the prepared keys into the repeat operation callbacks.
Repeat_Ctx :: struct {
	keys: [dynamic][]u8,
}

// Quick_Item is one generated key/value pair.
Quick_Item :: struct {
	key:   []u8,
	value: []u8,
}

// Quick_Rng is a deterministic linear congruential generator.
Quick_Rng :: struct {
	state: u32,
}

// Quick_Ctx carries generated items into the quick check callbacks.
Quick_Ctx :: struct {
	items: []Quick_Item,
}

// Example_Ctx collects formatted animal lines from the example callbacks.
Example_Ctx :: struct {
	lines: [dynamic]string,
}

// quick_next returns the next pseudo-random u32.
quick_next :: proc(r: ^Quick_Rng) -> u32 {
	r.state = r.state * 1664525 + 1013904223
	return r.state
}

// quick_intn returns a pseudo-random integer in the range 0..<n.
quick_intn :: proc(r: ^Quick_Rng, n: int) -> int {
	return int(quick_next(r) % u32(n))
}

// quick_rand_bytes returns n pseudo-random bytes in the range 0..<255.
quick_rand_bytes :: proc(r: ^Quick_Rng, n: int) -> []u8 {
	b, aerr := make([]u8, n)
	if aerr != nil {
		panic(fmt.aprintf("quick_rand_bytes: {}", aerr))
	}
	for i in 0 ..< n {
		b[i] = cast(u8)(quick_intn(r, 255))
	}
	return b
}

// quick_gen_items generates items with unique random keys, mirroring
// quick_test.go testdata.Generate.
quick_gen_items :: proc(r: ^Quick_Rng) -> [dynamic]Quick_Item {
	n := quick_intn(r, 999) + 1
	items: [dynamic]Quick_Item
	used := make(map[string]bool, 16)
	for i in 0 ..< n {
		item: Quick_Item
		for {
			item.key = quick_rand_bytes(r, quick_intn(r, 1023) + 1)
			if used[string(item.key)] {
				continue
			}
			used[string(item.key)] = true
			break
		}
		item.value = quick_rand_bytes(r, quick_intn(r, 1024))
		append(&items, item)
	}
	delete(used)
	return items
}

// quick_item_less reports whether i sorts before j by key.
quick_item_less :: proc(i: Quick_Item, j: Quick_Item) -> bool {
	return mem.compare(i.key, j.key) < 0
}

// quick_item_less_rev reports whether i sorts after j by key.
quick_item_less_rev :: proc(i: Quick_Item, j: Quick_Item) -> bool {
	return mem.compare(i.key, j.key) > 0
}

// repeat_prepare_cb inserts 1000 five-digit keys into the data bucket.
repeat_prepare_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	ctx := cast(^Repeat_Ctx)(user_data)
	b, err := obolt.tx_create_bucket(tx, str_to_bytes("data"))
	if err != .NONE {
		return err
	}
	for i in 0 ..< 1000 {
		k := fixed5_bytes(i)
		append(&ctx.keys, k)
		perr := obolt.bucket_put(b, k, k)
		if perr != .NONE {
			return perr
		}
	}
	return .NONE
}

// repeat_next_prev_next_cb checks that Next and Prev repeat at both ends.
repeat_next_prev_next_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	b := obolt.tx_bucket(tx, str_to_bytes("data"))
	c, cerr := obolt.bucket_cursor(b)
	if cerr != .NONE {
		return cerr
	}
	defer obolt.cursor_close(c)
	obolt.cursor_first(c)

	start := fixed5_bytes(2)
	returned, _ := obolt.cursor_seek(c, start)
	start_ok := slice.equal(returned, start)
	delete(start)
	if !start_ok {
		return .INTERNAL
	}

	for i in 3 ..< 1000 {
		want := fixed5_bytes(i)
		k, _ := obolt.cursor_next(c)
		ok := slice.equal(k, want)
		delete(want)
		if !ok {
			return .INTERNAL
		}
	}

	for _ in 0 ..< 10 {
		k, _ := obolt.cursor_next(c)
		if k != nil {
			return .INTERNAL
		}
	}

	for i := 998; i >= 0; i -= 1 {
		want := fixed5_bytes(i)
		k, _ := obolt.cursor_prev(c)
		ok := slice.equal(k, want)
		delete(want)
		if !ok {
			return .INTERNAL
		}
	}

	for _ in 0 ..< 10 {
		k, _ := obolt.cursor_prev(c)
		if k != nil {
			return .INTERNAL
		}
	}

	for i in 1 ..< 1000 {
		want := fixed5_bytes(i)
		k, _ := obolt.cursor_next(c)
		ok := slice.equal(k, want)
		delete(want)
		if !ok {
			return .INTERNAL
		}
	}
	return .NONE
}

// repeat_prev_next_prev_cb checks that Prev and Next repeat at both ends.
repeat_prev_next_prev_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	b := obolt.tx_bucket(tx, str_to_bytes("data"))
	c, cerr := obolt.bucket_cursor(b)
	if cerr != .NONE {
		return cerr
	}
	defer obolt.cursor_close(c)

	start := fixed5_bytes(998)
	returned, _ := obolt.cursor_seek(c, start)
	start_ok := slice.equal(returned, start)
	delete(start)
	if !start_ok {
		return .INTERNAL
	}

	for i := 997; i >= 0; i -= 1 {
		want := fixed5_bytes(i)
		k, _ := obolt.cursor_prev(c)
		ok := slice.equal(k, want)
		delete(want)
		if !ok {
			return .INTERNAL
		}
	}

	for _ in 0 ..< 10 {
		k, _ := obolt.cursor_prev(c)
		if k != nil {
			return .INTERNAL
		}
	}

	for i in 1 ..< 1000 {
		want := fixed5_bytes(i)
		k, _ := obolt.cursor_next(c)
		ok := slice.equal(k, want)
		delete(want)
		if !ok {
			return .INTERNAL
		}
	}

	for _ in 0 ..< 10 {
		k, _ := obolt.cursor_next(c)
		if k != nil {
			return .INTERNAL
		}
	}

	for i := 998; i >= 0; i -= 1 {
		want := fixed5_bytes(i)
		k, _ := obolt.cursor_prev(c)
		ok := slice.equal(k, want)
		delete(want)
		if !ok {
			return .INTERNAL
		}
	}
	return .NONE
}

// cursor_bucket_cb checks that the cursor reports its creating bucket.
cursor_bucket_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	b, err := obolt.tx_create_bucket(tx, str_to_bytes("widgets"))
	if err != .NONE {
		return err
	}
	c, cerr := obolt.bucket_cursor(b)
	if cerr != .NONE {
		return cerr
	}
	defer obolt.cursor_close(c)
	if obolt.cursor_bucket(c) != b {
		return .INTERNAL
	}
	return .NONE
}

// seek_update_cb fills the widgets bucket with three keys and one bucket.
seek_update_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	b, err := obolt.tx_create_bucket(tx, str_to_bytes("widgets"))
	if err != .NONE {
		return err
	}
	perr := obolt.bucket_put(b, str_to_bytes("foo"), str_to_bytes("0001"))
	if perr != .NONE {
		return perr
	}
	perr = obolt.bucket_put(b, str_to_bytes("bar"), str_to_bytes("0002"))
	if perr != .NONE {
		return perr
	}
	perr = obolt.bucket_put(b, str_to_bytes("baz"), str_to_bytes("0003"))
	if perr != .NONE {
		return perr
	}
	_, cerr := obolt.bucket_create(b, str_to_bytes("bkt"))
	if cerr != .NONE {
		return cerr
	}
	return .NONE
}

// seek_view_cb checks exact, inexact, low, high and bucket seeks.
seek_view_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	b := obolt.tx_bucket(tx, str_to_bytes("widgets"))
	c, cerr := obolt.bucket_cursor(b)
	if cerr != .NONE {
		return cerr
	}
	defer obolt.cursor_close(c)

	k, v := obolt.cursor_seek(c, str_to_bytes("bar"))
	if !slice.equal(k, str_to_bytes("bar")) || !slice.equal(v, str_to_bytes("0002")) {
		return .INTERNAL
	}

	k, v = obolt.cursor_seek(c, str_to_bytes("bas"))
	if !slice.equal(k, str_to_bytes("baz")) || !slice.equal(v, str_to_bytes("0003")) {
		return .INTERNAL
	}

	k, v = obolt.cursor_seek(c, str_to_bytes(""))
	if !slice.equal(k, str_to_bytes("bar")) || !slice.equal(v, str_to_bytes("0002")) {
		return .INTERNAL
	}

	k, v = obolt.cursor_seek(c, str_to_bytes("zzz"))
	if k != nil || v != nil {
		return .INTERNAL
	}

	k, v = obolt.cursor_seek(c, str_to_bytes("bkt"))
	if !slice.equal(k, str_to_bytes("bkt")) || v != nil {
		return .INTERNAL
	}
	return .NONE
}

// delete_prepare_cb inserts 1000 fixed-width keys and the sub bucket.
delete_prepare_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	ctx := cast(^Value_Ctx)(user_data)
	b, err := obolt.tx_create_bucket(tx, str_to_bytes("widgets"))
	if err != .NONE {
		return err
	}
	for i in 0 ..< 1000 {
		kb := u64_to_be(u64(i))
		perr := obolt.bucket_put(b, kb, ctx.value)
		delete(kb)
		if perr != .NONE {
			return perr
		}
	}
	_, cerr := obolt.bucket_create(b, str_to_bytes("sub"))
	if cerr != .NONE {
		return cerr
	}
	return .NONE
}

// delete_run_cb deletes every key below the midpoint and checks that
// deleting a bucket entry returns an incompatible value error.
delete_run_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	b := obolt.tx_bucket(tx, str_to_bytes("widgets"))
	c, cerr := obolt.bucket_cursor(b)
	if cerr != .NONE {
		return cerr
	}
	defer obolt.cursor_close(c)
	bound := u64_to_be(500)
	k, _ := obolt.cursor_first(c)
	for k != nil && mem.compare(k, bound) < 0 {
		derr := obolt.cursor_delete(c)
		if derr != .NONE {
			delete(bound)
			return derr
		}
		k, _ = obolt.cursor_next(c)
	}

	obolt.cursor_seek(c, str_to_bytes("sub"))
	derr := obolt.cursor_delete(c)
	delete(bound)
	if derr != .INCOMPATIBLE_VALUE {
		return derr
	}
	return .NONE
}

// delete_stats_cb checks that the widgets bucket holds 501 keys.
delete_stats_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	b := obolt.tx_bucket(tx, str_to_bytes("widgets"))
	stats := obolt.bucket_stats(b)
	if stats.key_n != 501 {
		return .INTERNAL
	}
	return .NONE
}

// seek_large_prepare_cb inserts 5000 even-numbered fixed-width keys.
seek_large_prepare_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	ctx := cast(^Value_Ctx)(user_data)
	b, err := obolt.tx_create_bucket(tx, str_to_bytes("widgets"))
	if err != .NONE {
		return err
	}
	for i := 0; i < 10000; i = i + 100 {
		for j in i ..< (i + 100) {
			if j % 2 != 0 {
				continue
			}
			kb := u64_to_be(u64(j))
			perr := obolt.bucket_put(b, kb, ctx.value)
			delete(kb)
			if perr != .NONE {
				return perr
			}
		}
	}
	return .NONE
}

// seek_large_view_cb seeks every index and checks exact or next landing.
seek_large_view_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	b := obolt.tx_bucket(tx, str_to_bytes("widgets"))
	c, cerr := obolt.bucket_cursor(b)
	if cerr != .NONE {
		return cerr
	}
	defer obolt.cursor_close(c)
	for i in 0 ..< 10000 {
		{
			kb := u64_to_be(u64(i))
			defer delete(kb)
			k, _ := obolt.cursor_seek(c, kb)
			if i == 9999 {
				if k != nil {
					return .INTERNAL
				}
				continue
			}
			num := be64(k)
			if i % 2 == 0 {
				if num != u64(i) {
					return .INTERNAL
				}
			} else {
				if num != u64(i + 1) {
					return .INTERNAL
				}
			}
		}
	}
	return .NONE
}

// empty_create_cb creates the empty widgets bucket.
empty_create_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	_, err := obolt.tx_create_bucket(tx, str_to_bytes("widgets"))
	return err
}

// empty_first_cb checks that First returns no key on an empty bucket.
empty_first_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	b := obolt.tx_bucket(tx, str_to_bytes("widgets"))
	c, cerr := obolt.bucket_cursor(b)
	if cerr != .NONE {
		return cerr
	}
	defer obolt.cursor_close(c)
	k, v := obolt.cursor_first(c)
	if k != nil || v != nil {
		return .INTERNAL
	}
	return .NONE
}

// empty_last_cb checks that Last returns no key on an empty bucket.
empty_last_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	b := obolt.tx_bucket(tx, str_to_bytes("widgets"))
	c, cerr := obolt.bucket_cursor(b)
	if cerr != .NONE {
		return cerr
	}
	defer obolt.cursor_close(c)
	k, v := obolt.cursor_last(c)
	if k != nil || v != nil {
		return .INTERNAL
	}
	return .NONE
}

// leaf_update_cb fills the widgets bucket with three value shapes.
leaf_update_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	ctx := cast(^Leaf_Ctx)(user_data)
	b, err := obolt.tx_create_bucket(tx, str_to_bytes("widgets"))
	if err != .NONE {
		return err
	}
	perr := obolt.bucket_put(b, str_to_bytes("baz"), ctx.empty)
	if perr != .NONE {
		return perr
	}
	perr = obolt.bucket_put(b, str_to_bytes("foo"), ctx.zero)
	if perr != .NONE {
		return perr
	}
	perr = obolt.bucket_put(b, str_to_bytes("bar"), ctx.one)
	if perr != .NONE {
		return perr
	}
	return .NONE
}

// Leaf_Ctx carries the three value shapes for the leaf tests.
Leaf_Ctx :: struct {
	empty: []u8,
	zero:  []u8,
	one:   []u8,
}

// restart_update_cb fills the widgets bucket with two empty values.
restart_update_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	ctx := cast(^Value_Ctx)(user_data)
	b, err := obolt.tx_create_bucket(tx, str_to_bytes("widgets"))
	if err != .NONE {
		return err
	}
	perr := obolt.bucket_put(b, str_to_bytes("bar"), ctx.value)
	if perr != .NONE {
		return perr
	}
	perr = obolt.bucket_put(b, str_to_bytes("foo"), ctx.value)
	if perr != .NONE {
		return perr
	}
	return .NONE
}

// empty_pages_first_cb deletes 600 of 1000 keys and counts 400 remain.
empty_pages_first_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	ctx := cast(^Value_Ctx)(user_data)
	b, err := obolt.tx_create_bucket(tx, str_to_bytes("widgets"))
	if err != .NONE {
		return err
	}
	for i in 0 ..< 1000 {
		kb := u64_to_be(u64(i))
		perr := obolt.bucket_put(b, kb, ctx.value)
		delete(kb)
		if perr != .NONE {
			return perr
		}
	}
	for i in 0 ..< 600 {
		kb := u64_to_be(u64(i))
		derr := obolt.bucket_delete(b, kb)
		delete(kb)
		if derr != .NONE {
			return derr
		}
	}
	c, cerr := obolt.bucket_cursor(b)
	if cerr != .NONE {
		return cerr
	}
	defer obolt.cursor_close(c)
	n := 0
	k, _ := obolt.cursor_first(c)
	for k != nil {
		n = n + 1
		k, _ = obolt.cursor_next(c)
	}
	if n != 400 {
		return .INTERNAL
	}
	return .NONE
}

// empty_pages_last_cb deletes the last 800 keys and counts 200 remain.
empty_pages_last_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	ctx := cast(^Value_Ctx)(user_data)
	b, err := obolt.tx_create_bucket(tx, str_to_bytes("widgets"))
	if err != .NONE {
		return err
	}
	for i in 0 ..< 1000 {
		kb := u64_to_be(u64(i))
		perr := obolt.bucket_put(b, kb, ctx.value)
		delete(kb)
		if perr != .NONE {
			return perr
		}
	}
	for i in 200 ..< 1000 {
		kb := u64_to_be(u64(i))
		derr := obolt.bucket_delete(b, kb)
		delete(kb)
		if derr != .NONE {
			return derr
		}
	}
	c, cerr := obolt.bucket_cursor(b)
	if cerr != .NONE {
		return cerr
	}
	defer obolt.cursor_close(c)
	n := 0
	k, _ := obolt.cursor_last(c)
	for k != nil {
		n = n + 1
		k, _ = obolt.cursor_prev(c)
	}
	if n != 200 {
		return .INTERNAL
	}
	return .NONE
}

// quick_write_cb inserts all generated items into the widgets bucket.
quick_write_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	ctx := cast(^Quick_Ctx)(user_data)
	b, err := obolt.tx_create_bucket(tx, str_to_bytes("widgets"))
	if err != .NONE {
		return err
	}
	for item in ctx.items {
		perr := obolt.bucket_put(b, item.key, item.value)
		if perr != .NONE {
			return perr
		}
	}
	return .NONE
}

// quick_read_cb walks the widgets bucket and compares every item.
quick_read_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	ctx := cast(^Quick_Ctx)(user_data)
	b := obolt.tx_bucket(tx, str_to_bytes("widgets"))
	c, cerr := obolt.bucket_cursor(b)
	if cerr != .NONE {
		return cerr
	}
	defer obolt.cursor_close(c)
	index := 0
	k, v := obolt.cursor_first(c)
	for k != nil && index < len(ctx.items) {
		if !slice.equal(k, ctx.items[index].key) {
			return .INTERNAL
		}
		if !slice.equal(v, ctx.items[index].value) {
			return .INTERNAL
		}
		index = index + 1
		k, v = obolt.cursor_next(c)
	}
	if len(ctx.items) != index {
		return .INTERNAL
	}
	return .NONE
}

// quick_read_rev_cb walks the widgets bucket in reverse and compares items.
quick_read_rev_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	ctx := cast(^Quick_Ctx)(user_data)
	b := obolt.tx_bucket(tx, str_to_bytes("widgets"))
	c, cerr := obolt.bucket_cursor(b)
	if cerr != .NONE {
		return cerr
	}
	defer obolt.cursor_close(c)
	index := 0
	k, v := obolt.cursor_last(c)
	for k != nil && index < len(ctx.items) {
		if !slice.equal(k, ctx.items[index].key) {
			return .INTERNAL
		}
		if !slice.equal(v, ctx.items[index].value) {
			return .INTERNAL
		}
		index = index + 1
		k, v = obolt.cursor_prev(c)
	}
	if len(ctx.items) != index {
		return .INTERNAL
	}
	return .NONE
}

// buckets_update_cb creates the widgets bucket with three child buckets.
buckets_update_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	b, err := obolt.tx_create_bucket(tx, str_to_bytes("widgets"))
	if err != .NONE {
		return err
	}
	_, cerr := obolt.bucket_create(b, str_to_bytes("foo"))
	if cerr != .NONE {
		return cerr
	}
	_, cerr = obolt.bucket_create(b, str_to_bytes("bar"))
	if cerr != .NONE {
		return cerr
	}
	_, cerr = obolt.bucket_create(b, str_to_bytes("baz"))
	if cerr != .NONE {
		return cerr
	}
	return .NONE
}

// buckets_fwd_view_cb collects bucket names in forward order.
buckets_fwd_view_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	ctx := cast(^Name_Ctx)(user_data)
	b := obolt.tx_bucket(tx, str_to_bytes("widgets"))
	c, cerr := obolt.bucket_cursor(b)
	if cerr != .NONE {
		return cerr
	}
	defer obolt.cursor_close(c)
	k, v := obolt.cursor_first(c)
	for k != nil {
		if v != nil {
			return .INTERNAL
		}
		append(&ctx.names, string(k))
		k, v = obolt.cursor_next(c)
	}
	return .NONE
}

// buckets_rev_view_cb collects bucket names in reverse order.
buckets_rev_view_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	ctx := cast(^Name_Ctx)(user_data)
	b := obolt.tx_bucket(tx, str_to_bytes("widgets"))
	c, cerr := obolt.bucket_cursor(b)
	if cerr != .NONE {
		return cerr
	}
	defer obolt.cursor_close(c)
	k, v := obolt.cursor_last(c)
	for k != nil {
		if v != nil {
			return .INTERNAL
		}
		append(&ctx.names, string(k))
		k, v = obolt.cursor_prev(c)
	}
	return .NONE
}

// Name_Ctx collects bucket names seen during iteration.
Name_Ctx :: struct {
	names: [dynamic]string,
}

// example_cb writes the animal bucket and collects forward iteration lines.
example_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	ctx := cast(^Example_Ctx)(user_data)
	b, err := obolt.tx_create_bucket(tx, str_to_bytes("animals"))
	if err != .NONE {
		return err
	}
	perr := obolt.bucket_put(b, str_to_bytes("dog"), str_to_bytes("fun"))
	if perr != .NONE {
		return perr
	}
	perr = obolt.bucket_put(b, str_to_bytes("cat"), str_to_bytes("lame"))
	if perr != .NONE {
		return perr
	}
	perr = obolt.bucket_put(b, str_to_bytes("liger"), str_to_bytes("awesome"))
	if perr != .NONE {
		return perr
	}
	c, cerr := obolt.bucket_cursor(b)
	if cerr != .NONE {
		return cerr
	}
	defer obolt.cursor_close(c)
	for k, v := obolt.cursor_first(c); k != nil; k, v = obolt.cursor_next(c) {
		append(&ctx.lines, fmt.aprintf("A {} is {}.", string(k), string(v)))
	}
	return .NONE
}

// example_rev_cb writes the animal bucket and collects reverse iteration lines.
example_rev_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	ctx := cast(^Example_Ctx)(user_data)
	b, err := obolt.tx_create_bucket(tx, str_to_bytes("animals"))
	if err != .NONE {
		return err
	}
	perr := obolt.bucket_put(b, str_to_bytes("dog"), str_to_bytes("fun"))
	if perr != .NONE {
		return perr
	}
	perr = obolt.bucket_put(b, str_to_bytes("cat"), str_to_bytes("lame"))
	if perr != .NONE {
		return perr
	}
	perr = obolt.bucket_put(b, str_to_bytes("liger"), str_to_bytes("awesome"))
	if perr != .NONE {
		return perr
	}
	c, cerr := obolt.bucket_cursor(b)
	if cerr != .NONE {
		return cerr
	}
	defer obolt.cursor_close(c)
	for k, v := obolt.cursor_last(c); k != nil; k, v = obolt.cursor_prev(c) {
		append(&ctx.lines, fmt.aprintf("A {} is {}.", string(k), string(v)))
	}
	return .NONE
}

// expect_names checks collected names against the expected list.
expect_names :: proc(t: ^testing.T, names: []string, want: []string) {
	testing.expect(
		t,
		len(names) == len(want),
		fmt.aprintf("name count: got {}, want {}", len(names), len(want)),
	)
	for i in 0 ..< len(want) {
		if i < len(names) {
			testing.expectf(
				t,
				names[i] == want[i],
				"name {}: got {}, want {}",
				i,
				names[i],
				want[i],
			)
		}
	}
}

// open_cursor_db opens a fresh database at a per-test temp path.
open_cursor_db :: proc(t: ^testing.T, tag: string) -> (^obolt.DB, string) {
	path := fmt.aprintf("/tmp/obolt_cursor_{}_{}.db", tag, os.get_pid())
	opts := obolt.Options{}
	db, err := obolt.db_open(path, os.Permissions{.Read_User, .Write_User}, &opts)
	testing.expect(t, db != nil, fmt.aprintf("open {}: {}", tag, err))
	return db, path
}

@(test)
test_cursor_repeat_next_prev_next :: proc(t: ^testing.T) {
	db, path := open_cursor_db(t, "rnpn")
	defer {
		os.remove(path)
		obolt.db_close(db)
	}

	ctx := Repeat_Ctx{}
	uerr := obolt.db_update(db, repeat_prepare_cb, rawptr(&ctx))
	testing.expect(t, uerr == .NONE, fmt.aprintf("prepare: {}", uerr))

	verr := obolt.db_view(db, repeat_next_prev_next_cb, nil)
	testing.expect(t, verr == .NONE, fmt.aprintf("repeat: {}", verr))

	for k in ctx.keys {
		delete(k)
	}
	delete(ctx.keys)
}

@(test)
test_cursor_repeat_prev_next_prev :: proc(t: ^testing.T) {
	db, path := open_cursor_db(t, "rpn")
	defer {
		os.remove(path)
		obolt.db_close(db)
	}

	ctx := Repeat_Ctx{}
	uerr := obolt.db_update(db, repeat_prepare_cb, rawptr(&ctx))
	testing.expect(t, uerr == .NONE, fmt.aprintf("prepare: {}", uerr))

	verr := obolt.db_view(db, repeat_prev_next_prev_cb, nil)
	testing.expect(t, verr == .NONE, fmt.aprintf("repeat: {}", verr))

	for k in ctx.keys {
		delete(k)
	}
	delete(ctx.keys)
}

@(test)
test_cursor_bucket :: proc(t: ^testing.T) {
	db, path := open_cursor_db(t, "bucket")
	defer {
		os.remove(path)
		obolt.db_close(db)
	}

	uerr := obolt.db_update(db, cursor_bucket_cb, nil)
	testing.expect(t, uerr == .NONE, fmt.aprintf("bucket: {}", uerr))
}

@(test)
test_cursor_seek :: proc(t: ^testing.T) {
	db, path := open_cursor_db(t, "seek")
	defer {
		os.remove(path)
		obolt.db_close(db)
	}

	uerr := obolt.db_update(db, seek_update_cb, nil)
	testing.expect(t, uerr == .NONE, fmt.aprintf("update: {}", uerr))

	verr := obolt.db_view(db, seek_view_cb, nil)
	testing.expect(t, verr == .NONE, fmt.aprintf("seek: {}", verr))
}

@(test)
test_cursor_delete :: proc(t: ^testing.T) {
	db, path := open_cursor_db(t, "delete")
	defer {
		os.remove(path)
		obolt.db_close(db)
	}

	value, aerr := make([]u8, 100)
	testing.expect(t, aerr == nil, fmt.aprintf("value: {}", aerr))
	vctx := Value_Ctx {
		value = value,
	}

	uerr := obolt.db_update(db, delete_prepare_cb, rawptr(&vctx))
	testing.expect(t, uerr == .NONE, fmt.aprintf("prepare: {}", uerr))

	uerr = obolt.db_update(db, delete_run_cb, nil)
	testing.expect(t, uerr == .NONE, fmt.aprintf("run: {}", uerr))

	verr := obolt.db_view(db, delete_stats_cb, nil)
	testing.expect(t, verr == .NONE, fmt.aprintf("stats: {}", verr))

	delete(value)
}

@(test)
test_cursor_seek_large :: proc(t: ^testing.T) {
	db, path := open_cursor_db(t, "seeks")
	defer {
		os.remove(path)
		obolt.db_close(db)
	}

	value, aerr := make([]u8, 100)
	testing.expect(t, aerr == nil, fmt.aprintf("value: {}", aerr))
	vctx := Value_Ctx {
		value = value,
	}

	uerr := obolt.db_update(db, seek_large_prepare_cb, rawptr(&vctx))
	testing.expect(t, uerr == .NONE, fmt.aprintf("prepare: {}", uerr))

	verr := obolt.db_view(db, seek_large_view_cb, nil)
	testing.expect(t, verr == .NONE, fmt.aprintf("seek: {}", verr))

	delete(value)
}

@(test)
test_cursor_empty_bucket :: proc(t: ^testing.T) {
	db, path := open_cursor_db(t, "empty")
	defer {
		os.remove(path)
		obolt.db_close(db)
	}

	uerr := obolt.db_update(db, empty_create_cb, nil)
	testing.expect(t, uerr == .NONE, fmt.aprintf("create: {}", uerr))

	verr := obolt.db_view(db, empty_first_cb, nil)
	testing.expect(t, verr == .NONE, fmt.aprintf("first: {}", verr))
}

@(test)
test_cursor_empty_bucket_reverse :: proc(t: ^testing.T) {
	db, path := open_cursor_db(t, "emptyrev")
	defer {
		os.remove(path)
		obolt.db_close(db)
	}

	uerr := obolt.db_update(db, empty_create_cb, nil)
	testing.expect(t, uerr == .NONE, fmt.aprintf("create: {}", uerr))

	verr := obolt.db_view(db, empty_last_cb, nil)
	testing.expect(t, verr == .NONE, fmt.aprintf("last: {}", verr))
}

@(test)
test_cursor_iterate_leaf :: proc(t: ^testing.T) {
	db, path := open_cursor_db(t, "leaf")
	defer {
		os.remove(path)
		obolt.db_close(db)
	}

	empty, aerr := make([]u8, 0)
	testing.expect(t, aerr == nil, fmt.aprintf("empty: {}", aerr))
	zero, aerr2 := make([]u8, 1)
	testing.expect(t, aerr2 == nil, fmt.aprintf("zero: {}", aerr2))
	one, aerr3 := make([]u8, 1)
	testing.expect(t, aerr3 == nil, fmt.aprintf("one: {}", aerr3))
	one[0] = 1
	lctx := Leaf_Ctx {
		empty = empty,
		zero  = zero,
		one   = one,
	}

	uerr := obolt.db_update(db, leaf_update_cb, rawptr(&lctx))
	testing.expect(t, uerr == .NONE, fmt.aprintf("update: {}", uerr))

	tx, berr := obolt.db_begin(db, false)
	testing.expect(t, tx != nil, fmt.aprintf("begin: {}", berr))

	b := obolt.tx_bucket(tx, str_to_bytes("widgets"))
	c, cerr := obolt.bucket_cursor(b)
	testing.expect(t, cerr == .NONE, fmt.aprintf("cursor: {}", cerr))
	defer obolt.cursor_close(c)

	k, v := obolt.cursor_first(c)
	testing.expect(
		t,
		slice.equal(k, str_to_bytes("bar")),
		fmt.aprintf("first key: {}", k == nil ? "nil" : string(k)),
	)
	testing.expect(t, slice.equal(v, one), "first value mismatch")

	k, v = obolt.cursor_next(c)
	testing.expect(t, slice.equal(k, str_to_bytes("baz")), "next key mismatch")
	testing.expect(t, slice.equal(v, empty), "second value mismatch")

	k, v = obolt.cursor_next(c)
	testing.expect(t, slice.equal(k, str_to_bytes("foo")), "next key mismatch")
	testing.expect(t, slice.equal(v, zero), "third value mismatch")

	k, v = obolt.cursor_next(c)
	testing.expect(t, k == nil && v == nil, "expected end of cursor")

	k, v = obolt.cursor_next(c)
	testing.expect(t, k == nil && v == nil, "expected end of cursor")

	rerr := obolt.tx_rollback(tx)
	testing.expect(t, rerr == .NONE, fmt.aprintf("rollback: {}", rerr))

	delete(empty)
	delete(zero)
	delete(one)
}

@(test)
test_cursor_leaf_root_reverse :: proc(t: ^testing.T) {
	db, path := open_cursor_db(t, "leafrev")
	defer {
		os.remove(path)
		obolt.db_close(db)
	}

	empty, aerr := make([]u8, 0)
	testing.expect(t, aerr == nil, fmt.aprintf("empty: {}", aerr))
	zero, aerr2 := make([]u8, 1)
	testing.expect(t, aerr2 == nil, fmt.aprintf("zero: {}", aerr2))
	one, aerr3 := make([]u8, 1)
	testing.expect(t, aerr3 == nil, fmt.aprintf("one: {}", aerr3))
	one[0] = 1
	lctx := Leaf_Ctx {
		empty = empty,
		zero  = zero,
		one   = one,
	}

	uerr := obolt.db_update(db, leaf_update_cb, rawptr(&lctx))
	testing.expect(t, uerr == .NONE, fmt.aprintf("update: {}", uerr))

	tx, berr := obolt.db_begin(db, false)
	testing.expect(t, tx != nil, fmt.aprintf("begin: {}", berr))

	b := obolt.tx_bucket(tx, str_to_bytes("widgets"))
	c, cerr := obolt.bucket_cursor(b)
	testing.expect(t, cerr == .NONE, fmt.aprintf("cursor: {}", cerr))
	defer obolt.cursor_close(c)

	k, v := obolt.cursor_last(c)
	testing.expect(t, slice.equal(k, str_to_bytes("foo")), "last key mismatch")
	testing.expect(t, slice.equal(v, zero), "last value mismatch")

	k, v = obolt.cursor_prev(c)
	testing.expect(t, slice.equal(k, str_to_bytes("baz")), "prev key mismatch")
	testing.expect(t, slice.equal(v, empty), "second value mismatch")

	k, v = obolt.cursor_prev(c)
	testing.expect(t, slice.equal(k, str_to_bytes("bar")), "prev key mismatch")
	testing.expect(t, slice.equal(v, one), "third value mismatch")

	k, v = obolt.cursor_prev(c)
	testing.expect(t, k == nil && v == nil, "expected start of cursor")

	k, v = obolt.cursor_prev(c)
	testing.expect(t, k == nil && v == nil, "expected start of cursor")

	rerr := obolt.tx_rollback(tx)
	testing.expect(t, rerr == .NONE, fmt.aprintf("rollback: {}", rerr))

	delete(empty)
	delete(zero)
	delete(one)
}

@(test)
test_cursor_restart :: proc(t: ^testing.T) {
	db, path := open_cursor_db(t, "restart")
	defer {
		os.remove(path)
		obolt.db_close(db)
	}

	empty, aerr := make([]u8, 0)
	testing.expect(t, aerr == nil, fmt.aprintf("empty: {}", aerr))
	vctx := Value_Ctx {
		value = empty,
	}

	uerr := obolt.db_update(db, restart_update_cb, rawptr(&vctx))
	testing.expect(t, uerr == .NONE, fmt.aprintf("update: {}", uerr))

	tx, berr := obolt.db_begin(db, false)
	testing.expect(t, tx != nil, fmt.aprintf("begin: {}", berr))

	b := obolt.tx_bucket(tx, str_to_bytes("widgets"))
	c, cerr := obolt.bucket_cursor(b)
	testing.expect(t, cerr == .NONE, fmt.aprintf("cursor: {}", cerr))
	defer obolt.cursor_close(c)

	k, _ := obolt.cursor_first(c)
	testing.expect(t, slice.equal(k, str_to_bytes("bar")), "first key mismatch")
	k, _ = obolt.cursor_next(c)
	testing.expect(t, slice.equal(k, str_to_bytes("foo")), "next key mismatch")

	k, _ = obolt.cursor_first(c)
	testing.expect(t, slice.equal(k, str_to_bytes("bar")), "restart first key mismatch")
	k, _ = obolt.cursor_next(c)
	testing.expect(t, slice.equal(k, str_to_bytes("foo")), "restart next key mismatch")

	rerr := obolt.tx_rollback(tx)
	testing.expect(t, rerr == .NONE, fmt.aprintf("rollback: {}", rerr))

	delete(empty)
}

@(test)
test_cursor_first_empty_pages :: proc(t: ^testing.T) {
	db, path := open_cursor_db(t, "emptypg")
	defer {
		os.remove(path)
		obolt.db_close(db)
	}

	empty, aerr := make([]u8, 0)
	testing.expect(t, aerr == nil, fmt.aprintf("empty: {}", aerr))
	vctx := Value_Ctx {
		value = empty,
	}

	uerr := obolt.db_update(db, empty_pages_first_cb, rawptr(&vctx))
	testing.expect(t, uerr == .NONE, fmt.aprintf("empty pages: {}", uerr))

	delete(empty)
}

@(test)
test_cursor_last_empty_pages :: proc(t: ^testing.T) {
	db, path := open_cursor_db(t, "emptypgl")
	defer {
		os.remove(path)
		obolt.db_close(db)
	}

	empty, aerr := make([]u8, 0)
	testing.expect(t, aerr == nil, fmt.aprintf("empty: {}", aerr))
	vctx := Value_Ctx {
		value = empty,
	}

	uerr := obolt.db_update(db, empty_pages_last_cb, rawptr(&vctx))
	testing.expect(t, uerr == .NONE, fmt.aprintf("empty pages: {}", uerr))

	delete(empty)
}

// quick_run runs one forward quick check iteration on a fresh database.
quick_run :: proc(t: ^testing.T, tag: string, rng: ^Quick_Rng, reverse: bool) {
	db, path := open_cursor_db(t, tag)
	defer {
		os.remove(path)
		obolt.db_close(db)
	}

	items := quick_gen_items(rng)
	qctx := Quick_Ctx {
		items = items[:],
	}

	uerr := obolt.db_update(db, quick_write_cb, rawptr(&qctx))
	testing.expect(t, uerr == .NONE, fmt.aprintf("quick write: {}", uerr))

	if reverse {
		slice.sort_by(items[:], quick_item_less_rev)
		verr := obolt.db_view(db, quick_read_rev_cb, rawptr(&qctx))
		testing.expect(t, verr == .NONE, fmt.aprintf("quick read reverse: {}", verr))
	} else {
		slice.sort_by(items[:], quick_item_less)
		verr := obolt.db_view(db, quick_read_cb, rawptr(&qctx))
		testing.expect(t, verr == .NONE, fmt.aprintf("quick read: {}", verr))
	}
	for item in items {
		delete(item.key)
		delete(item.value)
	}
	delete(items)
}

@(test)
test_cursor_quick_check :: proc(t: ^testing.T) {
	rng := Quick_Rng {
		state = 99999,
	}
	for iter in 0 ..< 5 {
		quick_run(t, fmt.aprintf("qc{}", iter), &rng, false)
	}
}

@(test)
test_cursor_quick_check_reverse :: proc(t: ^testing.T) {
	rng := Quick_Rng {
		state = 55555,
	}
	for iter in 0 ..< 5 {
		quick_run(t, fmt.aprintf("qcr{}", iter), &rng, true)
	}
}

@(test)
test_cursor_quick_check_buckets_only :: proc(t: ^testing.T) {
	db, path := open_cursor_db(t, "bkts")
	defer {
		os.remove(path)
		obolt.db_close(db)
	}

	uerr := obolt.db_update(db, buckets_update_cb, nil)
	testing.expect(t, uerr == .NONE, fmt.aprintf("update: {}", uerr))

	nctx := Name_Ctx{}
	verr := obolt.db_view(db, buckets_fwd_view_cb, rawptr(&nctx))
	testing.expect(t, verr == .NONE, fmt.aprintf("view: {}", verr))

	want: [dynamic]string
	append(&want, "bar")
	append(&want, "baz")
	append(&want, "foo")
	expect_names(t, nctx.names[:], want[:])
	delete(want)
	delete(nctx.names)
}

@(test)
test_cursor_quick_check_buckets_only_reverse :: proc(t: ^testing.T) {
	db, path := open_cursor_db(t, "bktrev")
	defer {
		os.remove(path)
		obolt.db_close(db)
	}

	uerr := obolt.db_update(db, buckets_update_cb, nil)
	testing.expect(t, uerr == .NONE, fmt.aprintf("update: {}", uerr))

	nctx := Name_Ctx{}
	verr := obolt.db_view(db, buckets_rev_view_cb, rawptr(&nctx))
	testing.expect(t, verr == .NONE, fmt.aprintf("view: {}", verr))

	want: [dynamic]string
	append(&want, "foo")
	append(&want, "baz")
	append(&want, "bar")
	expect_names(t, nctx.names[:], want[:])
	delete(want)
	delete(nctx.names)
}

@(test)
test_cursor_example :: proc(t: ^testing.T) {
	db, path := open_cursor_db(t, "ex")
	defer {
		os.remove(path)
		obolt.db_close(db)
	}

	ectx := Example_Ctx{}
	uerr := obolt.db_update(db, example_cb, rawptr(&ectx))
	testing.expect(t, uerr == .NONE, fmt.aprintf("update: {}", uerr))

	want: [dynamic]string
	append(&want, "A cat is lame.")
	append(&want, "A dog is fun.")
	append(&want, "A liger is awesome.")
	expect_names(t, ectx.lines[:], want[:])
	delete(want)
	delete(ectx.lines)
}

@(test)
test_cursor_example_reverse :: proc(t: ^testing.T) {
	db, path := open_cursor_db(t, "exrev")
	defer {
		os.remove(path)
		obolt.db_close(db)
	}

	ectx := Example_Ctx{}
	uerr := obolt.db_update(db, example_rev_cb, rawptr(&ectx))
	testing.expect(t, uerr == .NONE, fmt.aprintf("update: {}", uerr))

	want: [dynamic]string
	append(&want, "A liger is awesome.")
	append(&want, "A dog is fun.")
	append(&want, "A cat is lame.")
	expect_names(t, ectx.lines[:], want[:])
	delete(want)
	delete(ectx.lines)
}
