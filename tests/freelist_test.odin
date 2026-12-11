package tests

import ".."
import "core:fmt"
import "core:os"
import "core:slice"
import "core:testing"

// new_test_freelist creates a freelist backend selected by the
// TEST_FREELIST_TYPE environment variable, defaulting to the array backend.
new_test_freelist :: proc() -> ^obolt.Freelist {
	ty := obolt.Freelist_Type.Array
	if os.get_env_alloc("TEST_FREELIST_TYPE", context.allocator) == "hashmap" {
		ty = .HashMap
	}
	f, err := obolt.new_freelist(ty)
	if err != .NONE || f == nil {
		panic(fmt.aprintf("new_freelist: {}", err))
	}
	return f
}

// owned_pgids copies ids into a heap buffer whose ownership transfers to the
// freelist; the caller must not delete the returned handle.
owned_pgids :: proc(ids: []obolt.Pgid) -> [dynamic]obolt.Pgid {
	d: [dynamic]obolt.Pgid
	d.allocator = context.allocator
	if ids != nil {
		append(&d, ..ids)
	}
	return d
}

// copy_free_page_ids appends the free page ids of the freelist to out.
copy_free_page_ids :: proc(f: ^obolt.Freelist, out: ^[dynamic]obolt.Pgid) {
	scratch: [dynamic]obolt.Pgid
	scratch.allocator = context.allocator
	ids := f.vt.free_page_ids(f, &scratch)
	if ids != nil {
		append(out, ..ids)
	}
	delete(scratch)
}

// copy_pending_page_ids appends all pending page ids sorted to out.
copy_pending_page_ids :: proc(f: ^obolt.Freelist, out: ^[dynamic]obolt.Pgid) {
	for _, txp in f.pending {
		append(out, ..txp.ids[:])
	}
	slice.sort(out^[:])
}

// require_pages mirrors the requirePages helper of freelist_test.go: it
// checks the free && pending page sets && the Freed cache.
require_pages :: proc(t: ^testing.T, f: ^obolt.Freelist, want_free: []obolt.Pgid, want_pending: []obolt.Pgid) {
	testing.expectf(
		t,
		obolt.freelist_count(f) == len(want_free) + len(want_pending),
		"count mismatch: got {}, want {}",
		obolt.freelist_count(f),
		len(want_free) + len(want_pending),
	)

	got_free: [dynamic]obolt.Pgid
	got_free.allocator = context.allocator
	copy_free_page_ids(f, &got_free)
	testing.expectf(t, slice.equal(got_free[:], want_free), "unexpected free pages")
	delete(got_free)

	got_pending: [dynamic]obolt.Pgid
	got_pending.allocator = context.allocator
	copy_pending_page_ids(f, &got_pending)
	testing.expectf(t, slice.equal(got_pending[:], want_pending), "unexpected pending pages")
	testing.expectf(
		t,
		len(got_pending) == obolt.freelist_pending_count(f),
		"pending count mismatch: got {}, want {}",
		obolt.freelist_pending_count(f),
		len(got_pending),
	)
	delete(got_pending)

	for pgid in want_free {
		testing.expectf(t, obolt.freelist_freed(f, pgid), "free page {} not reported freed", u64(pgid))
	}
	for pgid in want_pending {
		testing.expectf(t, obolt.freelist_freed(f, pgid), "pending page {} not reported freed", u64(pgid))
	}
}

// expect_free_ids compares the free page ids of the freelist against the
// expected list, mirroring the Go freePageIds comparisons.
expect_free_ids :: proc(t: ^testing.T, f: ^obolt.Freelist, want: []obolt.Pgid) {
	got: [dynamic]obolt.Pgid
	got.allocator = context.allocator
	copy_free_page_ids(f, &got)
	testing.expectf(t, slice.equal(got[:], want), "free pages mismatch")
	delete(got)
}

// test_page builds a page header for freelist operations.
test_page :: proc(id: obolt.Pgid, flags: u16, overflow: u32) -> obolt.Page {
	return obolt.Page {
		id       = id,
		flags    = flags,
		count    = 0,
		overflow = overflow,
	}
}

// expect_allocs compares the allocs map against the expected pgid to txid map.
expect_allocs :: proc(t: ^testing.T, f: ^obolt.Freelist, want: map[obolt.Pgid]obolt.Txid) {
	testing.expectf(t, len(f.allocs) == len(want), "allocs size: got {}, want {}", len(f.allocs), len(want))
	for pgid, txid in want {
		got, ok := f.allocs[pgid]
		testing.expectf(t, ok && got == txid, "allocs[{}]: got {}, want {}", u64(pgid), u64(got), u64(txid))
	}
}

// expect_pending_entry checks the pending map holds one entry with the given
// page ids && allocation txids.
expect_pending_entry :: proc(
	t: ^testing.T,
	f: ^obolt.Freelist,
	tid: obolt.Txid,
	ids: []obolt.Pgid,
	alloctx: []obolt.Txid,
) {
	testing.expectf(t, len(f.pending) == 1, "pending size: got {}, want 1", len(f.pending))
	txp := f.pending[tid]
	testing.expect(t, txp != nil, fmt.aprintf("pending entry {} missing", u64(tid)))
	if txp == nil {
		return
	}
	testing.expectf(t, len(txp.ids) == len(ids), "pending ids size: got {}, want {}", len(txp.ids), len(ids))
	for i in 0 ..< len(ids) {
		if i >= len(txp.ids) {
			break
		}
		testing.expectf(t, txp.ids[i] == ids[i], "pending ids[{}]: got {}, want {}", i, u64(txp.ids[i]), u64(ids[i]))
	}
	testing.expectf(
		t,
		len(txp.alloctx) == len(alloctx),
		"pending alloctx size: got {}, want {}",
		len(txp.alloctx),
		len(alloctx),
	)
	for i in 0 ..< len(alloctx) {
		if i >= len(txp.alloctx) {
			break
		}
		testing.expectf(
			t,
			txp.alloctx[i] == alloctx[i],
			"pending alloctx[{}]: got {}, want {}",
			i,
			u64(txp.alloctx[i]),
			u64(alloctx[i]),
		)
	}
}

// run_rollback_case mirrors the array && hashmap rollback tests: free and
// allocate pages, verify the bookkeeping maps, then roll back.
run_rollback_case :: proc(t: ^testing.T, f: ^obolt.Freelist) {
	init_ids: [6]obolt.Pgid = {3, 5, 6, 7, 12, 13}
	owned := owned_pgids(init_ids[:])
	err := obolt.freelist_init(f, owned[:])
	testing.expect(t, err == .NONE, fmt.aprintf("init: {}", err))

	p20 := test_page(20, 0, 1)
	err = obolt.freelist_free(f, 100, &p20)
	testing.expect(t, err == .NONE, fmt.aprintf("free 20: {}", err))

	id, aerr := obolt.freelist_allocate(f, 100, 3)
	testing.expect(t, aerr == .NONE, fmt.aprintf("allocate 3: {}", aerr))
	testing.expect(t, id == 5, fmt.aprintf("allocate 3: got {}, want 5", u64(id)))

	p25 := test_page(25, 0, 0)
	err = obolt.freelist_free(f, 100, &p25)
	testing.expect(t, err == .NONE, fmt.aprintf("free 25: {}", err))

	id, aerr = obolt.freelist_allocate(f, 100, 2)
	testing.expect(t, aerr == .NONE, fmt.aprintf("allocate 2: {}", aerr))
	testing.expect(t, id == 12, fmt.aprintf("allocate 2: got {}, want 12", u64(id)))

	want_allocs := make(map[obolt.Pgid]obolt.Txid)
	want_allocs[5] = 100
	want_allocs[12] = 100
	expect_allocs(t, f, want_allocs)
	delete(want_allocs)

	pending_ids: [3]obolt.Pgid = {20, 21, 25}
	pending_alloctx: [3]obolt.Txid = {0, 0, 0}
	expect_pending_entry(t, f, 100, pending_ids[:], pending_alloctx[:])

	err = obolt.freelist_rollback(f, 100)
	testing.expect(t, err == .NONE, fmt.aprintf("rollback: {}", err))
	testing.expectf(t, len(f.allocs) == 0, "allocs not cleared: got {}", len(f.allocs))
	testing.expectf(t, len(f.pending) == 0, "pending not cleared: got {}", len(f.pending))
}

// rr_page describes one page of the releaseRange table.
rr_page :: struct {
	id:       obolt.Pgid,
	n:        int,
	alloc_tx: obolt.Txid,
	free_tx:  obolt.Txid,
}

// rr_range describes one release range of the releaseRange table.
rr_range :: struct {
	begin: obolt.Txid,
	end:   obolt.Txid,
}

// run_release_range_case runs one releaseRange table case: init, allocate,
// free, release the ranges, then compare the free page ids.
run_release_range_case :: proc(
	t: ^testing.T,
	title: string,
	pages: []rr_page,
	ranges: []rr_range,
	want: []obolt.Pgid,
) {
	f := new_test_freelist()

	ids: [dynamic]obolt.Pgid
	ids.allocator = context.allocator
	for p in pages {
		for i in 0 ..< p.n {
			append(&ids, p.id + obolt.Pgid(i))
		}
	}
	err := obolt.freelist_init(f, ids[:])
	testing.expect(t, err == .NONE, fmt.aprintf("{}: init: {}", title, err))

	for p in pages {
		_, aerr := obolt.freelist_allocate(f, p.alloc_tx, p.n)
		testing.expectf(t, aerr == .NONE, "{}: allocate: {}", title, aerr)
	}
	for p in pages {
		pg := test_page(p.id, 0, u32(p.n - 1))
		ferr := obolt.freelist_free(f, p.free_tx, &pg)
		testing.expectf(t, ferr == .NONE, "{}: free: {}", title, ferr)
	}
	for r in ranges {
		rerr := obolt.freelist_release_range(f, r.begin, r.end)
		testing.expectf(t, rerr == .NONE, "{}: release_range: {}", title, rerr)
	}

	got: [dynamic]obolt.Pgid
	got.allocator = context.allocator
	copy_free_page_ids(f, &got)
	testing.expectf(t, slice.equal(got[:], want), "{}: free pages mismatch", title)
	delete(got)
	obolt.freelist_close(f)
}

// expect_pgid_u64_map compares a pgid to u64 map against the expected map.
expect_pgid_u64_map :: proc(t: ^testing.T, name: string, got: map[obolt.Pgid]u64, want: map[obolt.Pgid]u64) {
	testing.expectf(t, len(got) == len(want), "{}: map size: got {}, want {}", name, len(got), len(want))
	for k, v in want {
		g, ok := got[k]
		testing.expectf(t, ok && g == v, "{}: map[{}]: got {}, want {}", name, u64(k), u64(g), u64(v))
	}
}

// expect_freemaps compares the span index against the expected freemaps.
expect_freemaps :: proc(t: ^testing.T, name: string, got: map[u64]map[obolt.Pgid]bool, want: map[u64]map[obolt.Pgid]bool) {
	testing.expectf(t, len(got) == len(want), "{}: freemaps size: got {}, want {}", name, len(got), len(want))
	for size, starts in want {
		gset, ok := got[size]
		testing.expectf(t, ok, "{}: freemaps[{}] missing", name, size)
		if !ok {
			continue
		}
		testing.expectf(
			t,
			len(gset) == len(starts),
			"{}: freemaps[{}] size: got {}, want {}",
			name,
			size,
			len(gset),
			len(starts),
		)
		for start in starts {
			testing.expectf(t, start in gset, "{}: freemaps[{}] missing start {}", name, size, u64(start))
		}
	}
}

@(test)
test_freelist_free :: proc(t: ^testing.T) {
	f := new_test_freelist()
	pg := test_page(12, 0, 0)
	err := obolt.freelist_free(f, 100, &pg)
	testing.expect(t, err == .NONE, fmt.aprintf("free: {}", err))

	txp := f.pending[100]
	testing.expect(t, txp != nil, "pending entry 100 missing")
	if txp != nil {
		testing.expectf(t, len(txp.ids) == 1, "pending ids: got {}", len(txp.ids))
		if len(txp.ids) == 1 {
			testing.expect(t, txp.ids[0] == 12, fmt.aprintf("pending id: got {}", u64(txp.ids[0])))
		}
	}
	obolt.freelist_close(f)
}

@(test)
test_freelist_free_overflow :: proc(t: ^testing.T) {
	f := new_test_freelist()
	pg := test_page(12, 0, 3)
	err := obolt.freelist_free(f, 100, &pg)
	testing.expect(t, err == .NONE, fmt.aprintf("free: {}", err))

	txp := f.pending[100]
	testing.expect(t, txp != nil, "pending entry 100 missing")
	if txp != nil {
		testing.expectf(t, len(txp.ids) == 4, "pending ids: got {}", len(txp.ids))
		want: [4]obolt.Pgid = {12, 13, 14, 15}
		if len(txp.ids) == 4 {
			for i in 0 ..< 4 {
				testing.expectf(t, txp.ids[i] == want[i], "pending ids[{}]: got {}", i, u64(txp.ids[i]))
			}
		}
	}
	obolt.freelist_close(f)
}

@(test)
test_freelist_free_double_free :: proc(t: ^testing.T) {
	f := new_test_freelist()
	pg := test_page(12, 0, 3)
	err := obolt.freelist_free(f, 100, &pg)
	testing.expect(t, err == .NONE, fmt.aprintf("first free: {}", err))
	err = obolt.freelist_free(f, 100, &pg)
	testing.expect(t, err == .INTERNAL, fmt.aprintf("second free: got {}", err))
	obolt.freelist_close(f)
}

@(test)
test_freelist_free_meta :: proc(t: ^testing.T) {
	f := new_test_freelist()
	p0 := test_page(0, 0, 0)
	err := obolt.freelist_free(f, 100, &p0)
	testing.expect(t, err == .INTERNAL, fmt.aprintf("free page 0: got {}", err))
	p1 := test_page(1, 0, 0)
	err = obolt.freelist_free(f, 100, &p1)
	testing.expect(t, err == .INTERNAL, fmt.aprintf("free page 1: got {}", err))
	obolt.freelist_close(f)
}

@(test)
test_freelist_free_freelist :: proc(t: ^testing.T) {
	f := new_test_freelist()
	pg := test_page(12, obolt.FREELIST_PAGE_FLAG, 0)
	err := obolt.freelist_free(f, 100, &pg)
	testing.expect(t, err == .NONE, fmt.aprintf("free: {}", err))

	txp := f.pending[100]
	testing.expect(t, txp != nil, "pending entry 100 missing")
	if txp != nil {
		testing.expectf(t, len(txp.ids) == 1 && txp.ids[0] == 12, "pending ids mismatch")
		testing.expectf(t, len(txp.alloctx) == 1 && txp.alloctx[0] == 0, "pending alloctx mismatch")
	}
	obolt.freelist_close(f)
}

@(test)
test_freelist_free_freelist_alloctx :: proc(t: ^testing.T) {
	f := new_test_freelist()
	pg := test_page(12, obolt.FREELIST_PAGE_FLAG, 0)
	err := obolt.freelist_free(f, 100, &pg)
	testing.expect(t, err == .NONE, fmt.aprintf("free: {}", err))
	err = obolt.freelist_rollback(f, 100)
	testing.expect(t, err == .NONE, fmt.aprintf("rollback: {}", err))
	require_pages(t, f, nil, nil)
	testing.expect(t, !obolt.freelist_freed(f, 12), "page 12 still freed after rollback")

	err = obolt.freelist_free(f, 101, &pg)
	testing.expect(t, err == .NONE, fmt.aprintf("free: {}", err))
	testing.expect(t, obolt.freelist_freed(f, 12), "page 12 not freed")

	txp := f.pending[101]
	testing.expect(t, txp != nil, "pending entry 101 missing")
	if txp != nil {
		testing.expectf(t, len(txp.ids) == 1 && txp.ids[0] == 12, "pending ids mismatch")
	}

	err = obolt.freelist_release_pending_pages(f)
	testing.expect(t, err == .NONE, fmt.aprintf("release: {}", err))
	testing.expect(t, obolt.freelist_freed(f, 12), "page 12 not freed after release")
	w12: [1]obolt.Pgid = {12}
	require_pages(t, f, w12[:], nil)
	obolt.freelist_close(f)
}

@(test)
test_freelist_release :: proc(t: ^testing.T) {
	f := new_test_freelist()
	p12 := test_page(12, 0, 1)
	err := obolt.freelist_free(f, 100, &p12)
	testing.expect(t, err == .NONE, fmt.aprintf("free 12: {}", err))
	p9 := test_page(9, 0, 0)
	err = obolt.freelist_free(f, 100, &p9)
	testing.expect(t, err == .NONE, fmt.aprintf("free 9: {}", err))
	p39 := test_page(39, 0, 0)
	err = obolt.freelist_free(f, 102, &p39)
	testing.expect(t, err == .NONE, fmt.aprintf("free 39: {}", err))

	err = obolt.freelist_release(f, 100)
	testing.expect(t, err == .NONE, fmt.aprintf("release 100: {}", err))
	err = obolt.freelist_release(f, 101)
	testing.expect(t, err == .NONE, fmt.aprintf("release 101: {}", err))
	w_rel1: [3]obolt.Pgid = {9, 12, 13}
	expect_free_ids(t, f, w_rel1[:])

	err = obolt.freelist_release(f, 102)
	testing.expect(t, err == .NONE, fmt.aprintf("release 102: {}", err))
	w_rel2: [4]obolt.Pgid = {9, 12, 13, 39}
	expect_free_ids(t, f, w_rel2[:])
	obolt.freelist_close(f)
}

@(test)
test_freelist_release_range :: proc(t: ^testing.T) {
	pages1: [1]rr_page = {rr_page { id = 3, n = 1, alloc_tx = 100, free_tx = 200 }}
	ranges1: [1]rr_range = {rr_range { begin = 1, end = 300 }}
	want1: [1]obolt.Pgid = {3}
	run_release_range_case(t, "single pending in range", pages1[:], ranges1[:], want1[:])

	pages2: [1]rr_page = {rr_page { id = 3, n = 1, alloc_tx = 100, free_tx = 200 }}
	ranges2: [1]rr_range = {rr_range { begin = 1, end = 200 }}
	run_release_range_case(t, "single pending with minimum end range", pages2[:], ranges2[:], want1[:])

	pages3: [1]rr_page = {rr_page { id = 3, n = 1, alloc_tx = 100, free_tx = 200 }}
	ranges3: [1]rr_range = {rr_range { begin = 1, end = 199 }}
	run_release_range_case(t, "single pending outside minimum end range", pages3[:], ranges3[:], nil)

	pages4: [1]rr_page = {rr_page { id = 3, n = 1, alloc_tx = 100, free_tx = 200 }}
	ranges4: [1]rr_range = {rr_range { begin = 100, end = 300 }}
	run_release_range_case(t, "single pending with minimum begin range", pages4[:], ranges4[:], want1[:])

	pages5: [1]rr_page = {rr_page { id = 3, n = 1, alloc_tx = 100, free_tx = 200 }}
	ranges5: [1]rr_range = {rr_range { begin = 101, end = 300 }}
	run_release_range_case(t, "single pending outside minimum begin range", pages5[:], ranges5[:], nil)

	pages6: [1]rr_page = {rr_page { id = 3, n = 1, alloc_tx = 199, free_tx = 200 }}
	ranges6: [1]rr_range = {rr_range { begin = 199, end = 200 }}
	run_release_range_case(t, "single pending in minimum range", pages6[:], ranges6[:], want1[:])

	pages7: [1]rr_page = {rr_page { id = 3, n = 1, alloc_tx = 199, free_tx = 200 }}
	ranges7: [2]rr_range = {rr_range { begin = 100, end = 198 }, rr_range { begin = 200, end = 300 }}
	run_release_range_case(t, "single pending && read transaction at 199", pages7[:], ranges7[:], nil)

	pages8: [2]rr_page = {
		rr_page { id = 3, n = 1, alloc_tx = 199, free_tx = 200 },
		rr_page { id = 4, n = 1, alloc_tx = 200, free_tx = 201 },
	}
	ranges8: [3]rr_range = {
		rr_range { begin = 100, end = 198 },
		rr_range { begin = 200, end = 199 },
		rr_range { begin = 201, end = 300 },
	}
	run_release_range_case(t, "adjacent pending && read transactions at 199, 200", pages8[:], ranges8[:], nil)

	pages9: [2]rr_page = {
		rr_page { id = 3, n = 1, alloc_tx = 199, free_tx = 200 },
		rr_page { id = 4, n = 1, alloc_tx = 200, free_tx = 201 },
	}
	ranges9: [3]rr_range = {
		rr_range { begin = 201, end = 199 },
		rr_range { begin = 201, end = 200 },
		rr_range { begin = 200, end = 200 },
	}
	run_release_range_case(t, "out of order ranges", pages9[:], ranges9[:], nil)

	pages10: [6]rr_page = {
		rr_page { id = 3, n = 1, alloc_tx = 100, free_tx = 200 },
		rr_page { id = 4, n = 1, alloc_tx = 100, free_tx = 125 },
		rr_page { id = 5, n = 1, alloc_tx = 125, free_tx = 150 },
		rr_page { id = 6, n = 1, alloc_tx = 125, free_tx = 175 },
		rr_page { id = 7, n = 2, alloc_tx = 150, free_tx = 175 },
		rr_page { id = 9, n = 2, alloc_tx = 175, free_tx = 200 },
	}
	ranges10: [2]rr_range = {
		rr_range { begin = 50, end = 149 },
		rr_range { begin = 151, end = 300 },
	}
	want10: [3]obolt.Pgid = {4, 9, 10}
	run_release_range_case(t, "multiple pending, read transaction at 150", pages10[:], ranges10[:], want10[:])
}

@(test)
test_freelist_init :: proc(t: ^testing.T) {
	buf: [4096]u8
	f := new_test_freelist()
	init_ids: [3]obolt.Pgid = {5, 6, 8}
	owned := owned_pgids(init_ids[:])
	err := obolt.freelist_init(f, owned[:])
	testing.expect(t, err == .NONE, fmt.aprintf("init: {}", err))

	p := transmute(^obolt.Page)(rawptr(&buf[0]))
	err = obolt.freelist_write(f, p)
	testing.expect(t, err == .NONE, fmt.aprintf("write: {}", err))

	f2 := new_test_freelist()
	err = obolt.freelist_read(f2, p)
	testing.expect(t, err == .NONE, fmt.aprintf("read: {}", err))
	w_init: [3]obolt.Pgid = {5, 6, 8}
	require_pages(t, f2, w_init[:], nil)

	err = obolt.freelist_init(f2, owned_pgids(nil)[:])
	testing.expect(t, err == .NONE, fmt.aprintf("empty init: {}", err))
	require_pages(t, f2, nil, nil)

	obolt.freelist_close(f)
	obolt.freelist_close(f2)
}

@(test)
test_freelist_reload :: proc(t: ^testing.T) {
	buf: [4096]u8
	f := new_test_freelist()
	init_ids: [3]obolt.Pgid = {5, 6, 8}
	owned := owned_pgids(init_ids[:])
	err := obolt.freelist_init(f, owned[:])
	testing.expect(t, err == .NONE, fmt.aprintf("init: {}", err))

	p := transmute(^obolt.Page)(rawptr(&buf[0]))
	err = obolt.freelist_write(f, p)
	testing.expect(t, err == .NONE, fmt.aprintf("write: {}", err))

	f2 := new_test_freelist()
	err = obolt.freelist_read(f2, p)
	testing.expect(t, err == .NONE, fmt.aprintf("read: {}", err))
	w_reload: [3]obolt.Pgid = {5, 6, 8}
	expect_free_ids(t, f2, w_reload[:])

	pg := test_page(10, obolt.LEAF_PAGE_FLAG, 2)
	err = obolt.freelist_free(f2, 5, &pg)
	testing.expect(t, err == .NONE, fmt.aprintf("free: {}", err))

	err = obolt.freelist_reload(f2, p)
	testing.expect(t, err == .NONE, fmt.aprintf("reload: {}", err))
	expect_free_ids(t, f2, w_reload[:])
	pending_ids: [3]obolt.Pgid = {10, 11, 12}
	txp := f2.pending[5]
	testing.expect(t, txp != nil, "pending entry 5 missing")
	if txp != nil {
		testing.expectf(t, len(txp.ids) == 3, "pending ids: got {}", len(txp.ids))
		for i in 0 ..< 3 {
			if i < len(txp.ids) {
				testing.expectf(t, txp.ids[i] == pending_ids[i], "pending ids[{}]: got {}", i, u64(txp.ids[i]))
			}
		}
	}
	obolt.freelist_close(f)
	obolt.freelist_close(f2)
}

@(test)
test_txid_sorting :: proc(t: ^testing.T) {
	rng := go_rng_new(20260601)
	ids: [dynamic]obolt.Txid
	ids.allocator = context.allocator
	for i in 0 ..< 256 {
		append(&ids, obolt.Txid(go_rng_uint64(&rng)))
	}
	obolt.sort_txid_slice(ids[:])
	for i in 1 ..< len(ids) {
		testing.expect(t, ids[i - 1] <= ids[i], "txids were not sorted correctly")
	}
	delete(ids)
}

@(test)
test_freelist_read :: proc(t: ^testing.T) {
	buf: [4096]u8
	p := transmute(^obolt.Page)(rawptr(&buf[0]))
	p.flags = obolt.FREELIST_PAGE_FLAG
	p.count = 2
	base := obolt.page_ptr(rawptr(&buf[0]), obolt.PAGE_HEADER_SIZE)
	ids := slice.from_ptr(transmute(^obolt.Pgid)(base), 2)
	ids[0] = 23
	ids[1] = 50

	f := new_test_freelist()
	err := obolt.freelist_read(f, p)
	testing.expect(t, err == .NONE, fmt.aprintf("read: {}", err))
	w_read: [2]obolt.Pgid = {23, 50}
	require_pages(t, f, w_read[:], nil)
	obolt.freelist_close(f)
}

@(test)
test_freelist_read_panics :: proc(t: ^testing.T) {
	buf: [4096]u8
	p := transmute(^obolt.Page)(rawptr(&buf[0]))
	p.flags = obolt.BRANCH_PAGE_FLAG
	p.count = 2

	f := new_test_freelist()
	err := obolt.freelist_read(f, p)
	testing.expect(t, err == .INTERNAL, fmt.aprintf("read branch page: got {}", err))
	obolt.freelist_close(f)
}

@(test)
test_freelist_write :: proc(t: ^testing.T) {
	buf: [4096]u8
	f := new_test_freelist()
	init_ids: [2]obolt.Pgid = {12, 39}
	owned := owned_pgids(init_ids[:])
	err := obolt.freelist_init(f, owned[:])
	testing.expect(t, err == .NONE, fmt.aprintf("init: {}", err))

	txp1, aerr := new(obolt.Tx_Pending)
	testing.expect(t, aerr == nil, fmt.aprintf("new txp: {}", aerr))
	txp1.ids.allocator = context.allocator
	txp1.alloctx.allocator = context.allocator
	append(&txp1.ids, obolt.Pgid(28))
	append(&txp1.ids, obolt.Pgid(11))
	append(&txp1.alloctx, obolt.Txid(0))
	append(&txp1.alloctx, obolt.Txid(0))
	f.pending[100] = txp1

	txp2, aerr2 := new(obolt.Tx_Pending)
	testing.expect(t, aerr2 == nil, fmt.aprintf("new txp: {}", aerr2))
	txp2.ids.allocator = context.allocator
	txp2.alloctx.allocator = context.allocator
	append(&txp2.ids, obolt.Pgid(3))
	append(&txp2.alloctx, obolt.Txid(0))
	f.pending[101] = txp2

	p := transmute(^obolt.Page)(rawptr(&buf[0]))
	err = obolt.freelist_write(f, p)
	testing.expect(t, err == .NONE, fmt.aprintf("write: {}", err))

	f2 := new_test_freelist()
	err = obolt.freelist_read(f2, p)
	testing.expect(t, err == .NONE, fmt.aprintf("read: {}", err))
	w_write: [5]obolt.Pgid = {3, 11, 12, 28, 39}
	require_pages(t, f2, w_write[:], nil)

	obolt.freelist_close(f)
	obolt.freelist_close(f2)
}

@(test)
test_freelist_e2e_happy_path :: proc(t: ^testing.T) {
	f := new_test_freelist()
	err := obolt.freelist_init(f, owned_pgids(nil)[:])
	testing.expect(t, err == .NONE, fmt.aprintf("init: {}", err))
	require_pages(t, f, nil, nil)

	id, aerr := obolt.freelist_allocate(f, 1, 5)
	testing.expect(t, aerr == .NONE, fmt.aprintf("allocate: {}", aerr))
	testing.expect(t, id == 0, fmt.aprintf("allocate: got {}, want 0", u64(id)))

	p5 := test_page(5, obolt.LEAF_PAGE_FLAG, 0)
	p3 := test_page(3, obolt.LEAF_PAGE_FLAG, 0)
	p8 := test_page(8, obolt.LEAF_PAGE_FLAG, 0)
	err = obolt.freelist_free(f, 2, &p5)
	testing.expect(t, err == .NONE, fmt.aprintf("free 5: {}", err))
	err = obolt.freelist_free(f, 2, &p3)
	testing.expect(t, err == .NONE, fmt.aprintf("free 3: {}", err))
	err = obolt.freelist_free(f, 2, &p8)
	testing.expect(t, err == .NONE, fmt.aprintf("free 8: {}", err))
	w_hp1: [3]obolt.Pgid = {3, 5, 8}
	require_pages(t, f, nil, w_hp1[:])

	obolt.freelist_add_readonly_txid(f, 3)
	err = obolt.freelist_release_pending_pages(f)
	testing.expect(t, err == .NONE, fmt.aprintf("release: {}", err))
	require_pages(t, f, w_hp1[:], nil)

	id, aerr = obolt.freelist_allocate(f, 4, 2)
	testing.expect(t, aerr == .NONE, fmt.aprintf("allocate 2: {}", aerr))
	testing.expect(t, id == 0, fmt.aprintf("allocate 2: got {}, want 0", u64(id)))

	remaining := make(map[obolt.Pgid]bool)
	remaining[3] = true
	remaining[5] = true
	remaining[8] = true
	for i in 0 ..< 3 {
		id, aerr = obolt.freelist_allocate(f, 4, 1)
		testing.expect(t, aerr == .NONE, fmt.aprintf("allocate 1: {}", aerr))
		testing.expectf(t, id in remaining, "unexpected allocation {}", u64(id))
		testing.expectf(t, !obolt.freelist_freed(f, id), "allocated page {} still freed", u64(id))
		delete_key(&remaining, id)
	}
	testing.expectf(t, len(remaining) == 0, "pages still free: {}", len(remaining))
	delete(remaining)

	id, aerr = obolt.freelist_allocate(f, 4, 1)
	testing.expect(t, aerr == .NONE, fmt.aprintf("allocate: {}", aerr))
	testing.expect(t, id == 0, fmt.aprintf("allocate: got {}, want 0", u64(id)))
	obolt.freelist_close(f)
}

// test_page_spec pairs a page id with its overflow count.
test_page_spec :: struct {
	id:       obolt.Pgid,
	overflow: u32,
}

@(test)
test_freelist_e2e_multi_span_overflows :: proc(t: ^testing.T) {
	f := new_test_freelist()
	err := obolt.freelist_init(f, owned_pgids(nil)[:])
	testing.expect(t, err == .NONE, fmt.aprintf("init: {}", err))

	frees: [5]test_page_spec = {
		test_page_spec { id = 20, overflow = 1 },
		test_page_spec { id = 25, overflow = 2 },
		test_page_spec { id = 35, overflow = 3 },
		test_page_spec { id = 39, overflow = 2 },
		test_page_spec { id = 45, overflow = 4 },
	}
	for s in frees {
		pg := test_page(s.id, obolt.LEAF_PAGE_FLAG, s.overflow)
		err = obolt.freelist_free(f, 10, &pg)
		testing.expectf(t, err == .NONE, "free {}: {}", u64(s.id), err)
	}
	all_ids: [17]obolt.Pgid = {20, 21, 25, 26, 27, 35, 36, 37, 38, 39, 40, 41, 45, 46, 47, 48, 49}
	w_all := owned_pgids(all_ids[:])
	require_pages(t, f, nil, w_all[:])
	err = obolt.freelist_release_pending_pages(f)
	testing.expect(t, err == .NONE, fmt.aprintf("release: {}", err))
	require_pages(t, f, w_all[:], nil)

	alloc_seq: [4]int = {7, 5, 3, 2}
	expected_starts: [4]obolt.Pgid = {35, 45, 25, 20}
	for i in 0 ..< 4 {
		id, aerr := obolt.freelist_allocate(f, 11, alloc_seq[i])
		testing.expect(t, aerr == .NONE, fmt.aprintf("allocate: {}", aerr))
		testing.expectf(
			t,
			id == expected_starts[i],
			"allocate {}: got {}, want {}",
			alloc_seq[i],
			u64(id),
			u64(expected_starts[i]),
		)
		for j in 0 ..< alloc_seq[i] {
			testing.expectf(t, !obolt.freelist_freed(f, id + obolt.Pgid(j)), "page {} still freed", u64(id + obolt.Pgid(j)))
		}
	}
	obolt.freelist_close(f)
}

@(test)
test_freelist_e2e_rollbacks :: proc(t: ^testing.T) {
	f := new_test_freelist()
	err := obolt.freelist_init(f, owned_pgids(nil)[:])
	testing.expect(t, err == .NONE, fmt.aprintf("init: {}", err))

	p5 := test_page(5, obolt.LEAF_PAGE_FLAG, 1)
	p8 := test_page(8, obolt.LEAF_PAGE_FLAG, 0)
	err = obolt.freelist_free(f, 2, &p5)
	testing.expect(t, err == .NONE, fmt.aprintf("free 5: {}", err))
	err = obolt.freelist_free(f, 2, &p8)
	testing.expect(t, err == .NONE, fmt.aprintf("free 8: {}", err))
	w_rb1: [3]obolt.Pgid = {5, 6, 8}
	require_pages(t, f, nil, w_rb1[:])

	err = obolt.freelist_rollback(f, 2)
	testing.expect(t, err == .NONE, fmt.aprintf("rollback 2: {}", err))
	require_pages(t, f, nil, nil)

	p13 := test_page(13, obolt.LEAF_PAGE_FLAG, 3)
	err = obolt.freelist_free(f, 4, &p13)
	testing.expect(t, err == .NONE, fmt.aprintf("free 13: {}", err))
	w_rb2: [4]obolt.Pgid = {13, 14, 15, 16}
	require_pages(t, f, nil, w_rb2[:])

	err = obolt.freelist_release_pending_pages(f)
	testing.expect(t, err == .NONE, fmt.aprintf("release: {}", err))
	require_pages(t, f, w_rb2[:], nil)

	err = obolt.freelist_rollback(f, 1337)
	testing.expect(t, err == .NONE, fmt.aprintf("rollback 1337: {}", err))
	require_pages(t, f, w_rb2[:], nil)
	obolt.freelist_close(f)
}

@(test)
test_freelist_e2e_rollback_panics :: proc(t: ^testing.T) {
	// Under BBOLT_VERIFY the free path panics by design (mirroring bbolt's
	// verify hook) and Odin tests cannot recover panics, so the assertion
	// path is only exercised with verification disabled.
	if obolt.verify_enabled() {
		return
	}
	f := new_test_freelist()
	init_ids: [1]obolt.Pgid = {5}
	owned := owned_pgids(init_ids[:])
	err := obolt.freelist_init(f, owned[:])
	testing.expect(t, err == .NONE, fmt.aprintf("init: {}", err))
	w_rp: [1]obolt.Pgid = {5}
	require_pages(t, f, w_rp[:], nil)

	_, aerr := obolt.freelist_allocate(f, 5, 1)
	testing.expect(t, aerr == .NONE, fmt.aprintf("allocate: {}", aerr))

	pg := test_page(5, obolt.LEAF_PAGE_FLAG, 0)
	err = obolt.freelist_free(f, 5, &pg)
	testing.expect(t, err == .NONE, fmt.aprintf("free: {}", err))

	err = obolt.freelist_rollback(f, 5)
	testing.expect(t, err == .INTERNAL, fmt.aprintf("rollback: got {}", err))
	obolt.freelist_close(f)
}

@(test)
test_freelist_e2e_reload :: proc(t: ^testing.T) {
	f := new_test_freelist()
	err := obolt.freelist_init(f, owned_pgids(nil)[:])
	testing.expect(t, err == .NONE, fmt.aprintf("init: {}", err))

	p5 := test_page(5, obolt.LEAF_PAGE_FLAG, 1)
	p8 := test_page(8, obolt.LEAF_PAGE_FLAG, 0)
	err = obolt.freelist_free(f, 2, &p5)
	testing.expect(t, err == .NONE, fmt.aprintf("free 5: {}", err))
	err = obolt.freelist_free(f, 2, &p8)
	testing.expect(t, err == .NONE, fmt.aprintf("free 8: {}", err))
	err = obolt.freelist_release_pending_pages(f)
	testing.expect(t, err == .NONE, fmt.aprintf("release: {}", err))
	w_rl1: [3]obolt.Pgid = {5, 6, 8}
	require_pages(t, f, w_rl1[:], nil)

	buf: [4096]u8
	p := transmute(^obolt.Page)(rawptr(&buf[0]))
	err = obolt.freelist_write(f, p)
	testing.expect(t, err == .NONE, fmt.aprintf("write: {}", err))

	p3 := test_page(3, obolt.LEAF_PAGE_FLAG, 1)
	p10 := test_page(10, obolt.LEAF_PAGE_FLAG, 2)
	err = obolt.freelist_free(f, 3, &p3)
	testing.expect(t, err == .NONE, fmt.aprintf("free 3: {}", err))
	err = obolt.freelist_free(f, 3, &p10)
	testing.expect(t, err == .NONE, fmt.aprintf("free 10: {}", err))
	w_rl2: [5]obolt.Pgid = {3, 4, 10, 11, 12}
	require_pages(t, f, w_rl1[:], w_rl2[:])

	other: [4096]u8
	px := transmute(^obolt.Page)(rawptr(&other[0]))
	err = obolt.freelist_write(f, px)
	testing.expect(t, err == .NONE, fmt.aprintf("write px: {}", err))

	load := new_test_freelist()
	err = obolt.freelist_init(load, owned_pgids(nil)[:])
	testing.expect(t, err == .NONE, fmt.aprintf("init load: {}", err))
	err = obolt.freelist_read(load, px)
	testing.expect(t, err == .NONE, fmt.aprintf("read load: {}", err))
	w_rl3: [8]obolt.Pgid = {3, 4, 5, 6, 8, 10, 11, 12}
	require_pages(t, load, w_rl3[:], nil)

	err = obolt.freelist_reload(load, p)
	testing.expect(t, err == .NONE, fmt.aprintf("reload load: {}", err))
	require_pages(t, load, w_rl1[:], nil)

	f2 := new_test_freelist()
	err = obolt.freelist_init(f2, owned_pgids(nil)[:])
	testing.expect(t, err == .NONE, fmt.aprintf("init f2: {}", err))
	p5b := test_page(5, obolt.LEAF_PAGE_FLAG, 4)
	err = obolt.freelist_free(f2, 5, &p5b)
	testing.expect(t, err == .NONE, fmt.aprintf("free 5: {}", err))
	err = obolt.freelist_reload(f2, p)
	testing.expect(t, err == .NONE, fmt.aprintf("reload f2: {}", err))
	w_rl4: [5]obolt.Pgid = {5, 6, 7, 8, 9}
	require_pages(t, f2, nil, w_rl4[:])

	obolt.freelist_close(f)
	obolt.freelist_close(load)
	obolt.freelist_close(f2)
}

@(test)
test_freelist_e2e_serde_happy_path :: proc(t: ^testing.T) {
	f := new_test_freelist()
	err := obolt.freelist_init(f, owned_pgids(nil)[:])
	testing.expect(t, err == .NONE, fmt.aprintf("init: {}", err))

	p5 := test_page(5, obolt.LEAF_PAGE_FLAG, 1)
	p8 := test_page(8, obolt.LEAF_PAGE_FLAG, 0)
	err = obolt.freelist_free(f, 2, &p5)
	testing.expect(t, err == .NONE, fmt.aprintf("free 5: {}", err))
	err = obolt.freelist_free(f, 2, &p8)
	testing.expect(t, err == .NONE, fmt.aprintf("free 8: {}", err))
	err = obolt.freelist_release_pending_pages(f)
	testing.expect(t, err == .NONE, fmt.aprintf("release: {}", err))
	w_sh1: [3]obolt.Pgid = {5, 6, 8}
	require_pages(t, f, w_sh1[:], nil)

	p3 := test_page(3, obolt.LEAF_PAGE_FLAG, 1)
	p10 := test_page(10, obolt.LEAF_PAGE_FLAG, 2)
	err = obolt.freelist_free(f, 3, &p3)
	testing.expect(t, err == .NONE, fmt.aprintf("free 3: {}", err))
	err = obolt.freelist_free(f, 3, &p10)
	testing.expect(t, err == .NONE, fmt.aprintf("free 10: {}", err))
	w_sh2: [5]obolt.Pgid = {3, 4, 10, 11, 12}
	require_pages(t, f, w_sh1[:], w_sh2[:])

	testing.expectf(
		t,
		obolt.freelist_estimated_write_page_size(f) == 80,
		"estimated size: got {}",
		obolt.freelist_estimated_write_page_size(f),
	)

	buf: [4096]u8
	p := transmute(^obolt.Page)(rawptr(&buf[0]))
	err = obolt.freelist_write(f, p)
	testing.expect(t, err == .NONE, fmt.aprintf("write: {}", err))

	load := new_test_freelist()
	err = obolt.freelist_init(load, owned_pgids(nil)[:])
	testing.expect(t, err == .NONE, fmt.aprintf("init load: {}", err))
	err = obolt.freelist_read(load, p)
	testing.expect(t, err == .NONE, fmt.aprintf("read load: {}", err))
	w_sh3: [8]obolt.Pgid = {3, 4, 5, 6, 8, 10, 11, 12}
	require_pages(t, load, w_sh3[:], nil)

	obolt.freelist_close(f)
	obolt.freelist_close(load)
}

@(test)
test_freelist_e2e_serde_across_implementations :: proc(t: ^testing.T) {
	sizes: [8]int = {0, 1, 10, 100, 1000, 65535, 65536, 131070}
	for size in sizes {
		f := new_test_freelist()
		err := obolt.freelist_init(f, owned_pgids(nil)[:])
		testing.expect(t, err == .NONE, fmt.aprintf("init: {}", err))

		expected: [dynamic]obolt.Pgid
		expected.allocator = context.allocator
		for i in 0 ..< size {
			pgid := obolt.Pgid(i + 2)
			pg := test_page(pgid, obolt.LEAF_PAGE_FLAG, 0)
			ferr := obolt.freelist_free(f, 1, &pg)
			testing.expectf(t, ferr == .NONE, "n={}: free: {}", size, ferr)
			append(&expected, pgid)
		}
		err = obolt.freelist_release_pending_pages(f)
		testing.expectf(t, err == .NONE, "n={}: release: {}", size, err)
		require_pages(t, f, expected[:], nil)

		sz := obolt.freelist_estimated_write_page_size(f)
		buf, aerr := make([]u8, sz)
		testing.expect(t, aerr == nil, fmt.aprintf("n={}: alloc: {}", size, aerr))
		p := transmute(^obolt.Page)(rawptr(&buf[0]))
		err = obolt.freelist_write(f, p)
		testing.expectf(t, err == .NONE, "n={}: write: {}", size, err)

		backends: [2]obolt.Freelist_Type = {obolt.Freelist_Type.Array, obolt.Freelist_Type.HashMap}
		for ty in backends {
			f2, nerr := obolt.new_freelist(ty)
			testing.expect(t, nerr == .NONE, fmt.aprintf("n={}: new_freelist: {}", size, nerr))
			err = obolt.freelist_read(f2, p)
			testing.expectf(t, err == .NONE, "n={}: read: {}", size, err)
			require_pages(t, f2, expected[:], nil)
			obolt.freelist_close(f2)
		}

		delete(buf)
		delete(expected)
		obolt.freelist_close(f)
	}
}

@(test)
test_freelist_read_ids_and_get_free_page_ids :: proc(t: ^testing.T) {
	f := new_test_freelist()
	exp: [9]obolt.Pgid = {3, 4, 5, 6, 7, 9, 12, 13, 18}
	owned := owned_pgids(exp[:])
	err := obolt.freelist_init(f, owned[:])
	testing.expect(t, err == .NONE, fmt.aprintf("init: {}", err))
	require_pages(t, f, exp[:], nil)
	obolt.freelist_close(f)

	f2 := new_test_freelist()
	err = obolt.freelist_init(f2, owned_pgids(nil)[:])
	testing.expect(t, err == .NONE, fmt.aprintf("init: {}", err))
	require_pages(t, f2, nil, nil)
	obolt.freelist_close(f2)
}

@(test)
test_freelist_array_allocate :: proc(t: ^testing.T) {
	f, err := obolt.new_freelist(obolt.Freelist_Type.Array)
	testing.expect(t, err == .NONE, fmt.aprintf("new_freelist: {}", err))
	ids: [9]obolt.Pgid = {3, 4, 5, 6, 7, 9, 12, 13, 18}
	owned := owned_pgids(ids[:])
	err = obolt.freelist_init(f, owned[:])
	testing.expect(t, err == .NONE, fmt.aprintf("init: {}", err))

	id, aerr := obolt.freelist_allocate(f, 1, 3)
	testing.expect(t, aerr == .NONE, fmt.aprintf("allocate: {}", aerr))
	testing.expect(t, id == 3, fmt.aprintf("allocate 3: got {}", u64(id)))
	id, aerr = obolt.freelist_allocate(f, 1, 1)
	testing.expect(t, aerr == .NONE, fmt.aprintf("allocate: {}", aerr))
	testing.expect(t, id == 6, fmt.aprintf("allocate 1: got {}", u64(id)))
	id, aerr = obolt.freelist_allocate(f, 1, 3)
	testing.expect(t, aerr == .NONE, fmt.aprintf("allocate: {}", aerr))
	testing.expect(t, id == 0, fmt.aprintf("allocate miss: got {}", u64(id)))
	id, aerr = obolt.freelist_allocate(f, 1, 2)
	testing.expect(t, aerr == .NONE, fmt.aprintf("allocate: {}", aerr))
	testing.expect(t, id == 12, fmt.aprintf("allocate 2: got {}", u64(id)))
	id, aerr = obolt.freelist_allocate(f, 1, 1)
	testing.expect(t, aerr == .NONE, fmt.aprintf("allocate: {}", aerr))
	testing.expect(t, id == 7, fmt.aprintf("allocate 1: got {}", u64(id)))
	id, aerr = obolt.freelist_allocate(f, 1, 0)
	testing.expect(t, aerr == .NONE, fmt.aprintf("allocate 0: {}", aerr))
	testing.expect(t, id == 0, fmt.aprintf("allocate 0: got {}", u64(id)))
	id, aerr = obolt.freelist_allocate(f, 1, 0)
	testing.expect(t, aerr == .NONE, fmt.aprintf("allocate 0: {}", aerr))
	testing.expect(t, id == 0, fmt.aprintf("allocate 0: got {}", u64(id)))
	w_arr1: [2]obolt.Pgid = {9, 18}
	require_pages(t, f, w_arr1[:], nil)

	id, aerr = obolt.freelist_allocate(f, 1, 1)
	testing.expect(t, aerr == .NONE, fmt.aprintf("allocate: {}", aerr))
	testing.expect(t, id == 9, fmt.aprintf("allocate 1: got {}", u64(id)))
	id, aerr = obolt.freelist_allocate(f, 1, 1)
	testing.expect(t, aerr == .NONE, fmt.aprintf("allocate: {}", aerr))
	testing.expect(t, id == 18, fmt.aprintf("allocate 1: got {}", u64(id)))
	id, aerr = obolt.freelist_allocate(f, 1, 1)
	testing.expect(t, aerr == .NONE, fmt.aprintf("allocate: {}", aerr))
	testing.expect(t, id == 0, fmt.aprintf("allocate miss: got {}", u64(id)))
	require_pages(t, f, nil, nil)
	obolt.freelist_close(f)
}

@(test)
test_invalid_array_allocation :: proc(t: ^testing.T) {
	f, err := obolt.new_freelist(obolt.Freelist_Type.Array)
	testing.expect(t, err == .NONE, fmt.aprintf("new_freelist: {}", err))
	ids: [1]obolt.Pgid = {1}
	owned := owned_pgids(ids[:])
	err = obolt.freelist_init(f, owned[:])
	testing.expect(t, err == .NONE, fmt.aprintf("init: {}", err))
	id, aerr := obolt.freelist_allocate(f, 1, 1)
	testing.expect(t, aerr == .INTERNAL, fmt.aprintf("allocate: got {}", aerr))
	testing.expect(t, id == 0, fmt.aprintf("allocate: got {}", u64(id)))
	obolt.freelist_close(f)
}

@(test)
test_freelist_array_rollback :: proc(t: ^testing.T) {
	f, err := obolt.new_freelist(obolt.Freelist_Type.Array)
	testing.expect(t, err == .NONE, fmt.aprintf("new_freelist: {}", err))
	run_rollback_case(t, f)
	obolt.freelist_close(f)
}

@(test)
test_freelist_hashmap_init_panics :: proc(t: ^testing.T) {
	f, err := obolt.new_freelist(obolt.Freelist_Type.HashMap)
	testing.expect(t, err == .NONE, fmt.aprintf("new_freelist: {}", err))
	unsorted: [2]obolt.Pgid = {25, 5}
	owned := owned_pgids(unsorted[:])
	err = obolt.freelist_init(f, owned[:])
	testing.expect(t, err == .INTERNAL, fmt.aprintf("init unsorted: got {}", err))
	obolt.freelist_close(f)
}

@(test)
test_freelist_hashmap_allocate :: proc(t: ^testing.T) {
	f, err := obolt.new_freelist(obolt.Freelist_Type.HashMap)
	testing.expect(t, err == .NONE, fmt.aprintf("new_freelist: {}", err))
	ids: [9]obolt.Pgid = {3, 4, 5, 6, 7, 9, 12, 13, 18}
	owned := owned_pgids(ids[:])
	err = obolt.freelist_init(f, owned[:])
	testing.expect(t, err == .NONE, fmt.aprintf("init: {}", err))

	_, aerr := obolt.freelist_allocate(f, 1, 3)
	testing.expect(t, aerr == .NONE, fmt.aprintf("allocate: {}", aerr))
	testing.expectf(t, f.vt.free_count(f) == 6, "free count: got {}", f.vt.free_count(f))
	_, aerr = obolt.freelist_allocate(f, 1, 2)
	testing.expect(t, aerr == .NONE, fmt.aprintf("allocate: {}", aerr))
	testing.expectf(t, f.vt.free_count(f) == 4, "free count: got {}", f.vt.free_count(f))
	_, aerr = obolt.freelist_allocate(f, 1, 1)
	testing.expect(t, aerr == .NONE, fmt.aprintf("allocate: {}", aerr))
	testing.expectf(t, f.vt.free_count(f) == 3, "free count: got {}", f.vt.free_count(f))
	_, aerr = obolt.freelist_allocate(f, 1, 0)
	testing.expect(t, aerr == .NONE, fmt.aprintf("allocate 0: {}", aerr))
	testing.expectf(t, f.vt.free_count(f) == 3, "free count: got {}", f.vt.free_count(f))
	obolt.freelist_close(f)
}

// hm_case describes one mergeWithExistingSpan table case.
hm_case :: struct {
	name:          string,
	ids:           []obolt.Pgid,
	start_pgid:    obolt.Pgid,
	end_pgid:      obolt.Pgid,
	want:          []obolt.Pgid,
	want_forward:  map[obolt.Pgid]u64,
	want_backward: map[obolt.Pgid]u64,
	want_freemaps: map[u64]map[obolt.Pgid]bool,
}

// new_hm_case builds one mergeWithExistingSpan table case.
new_hm_case :: proc(
	name: string,
	ids: []obolt.Pgid,
	start_pgid: obolt.Pgid,
	end_pgid: obolt.Pgid,
	want: []obolt.Pgid,
	want_forward: map[obolt.Pgid]u64,
	want_backward: map[obolt.Pgid]u64,
	want_freemaps: map[u64]map[obolt.Pgid]bool,
) -> hm_case {
	return hm_case {
		name          = name,
		ids           = ids,
		start_pgid    = start_pgid,
		end_pgid      = end_pgid,
		want          = want,
		want_forward  = want_forward,
		want_backward = want_backward,
		want_freemaps = want_freemaps,
	}
}

@(test)
test_freelist_hashmap_merge_with_exist :: proc(t: ^testing.T) {
	cases: [dynamic]hm_case
	cases.allocator = context.allocator

	ids1: [5]obolt.Pgid = {1, 2, 4, 5, 6}
	fwd1 := make(map[obolt.Pgid]u64)
	fwd1[1] = 6
	bwd1 := make(map[obolt.Pgid]u64)
	bwd1[6] = 6
	fm1 := make(map[u64]map[obolt.Pgid]bool)
	s1 := make(map[obolt.Pgid]bool)
	s1[1] = true
	fm1[6] = s1
	want_t1: [6]obolt.Pgid = {1, 2, 3, 4, 5, 6}
	append(&cases, new_hm_case("test1", ids1[:], 3, 3, want_t1[:], fwd1, bwd1, fm1))

	ids2: [4]obolt.Pgid = {1, 2, 5, 6}
	fwd2 := make(map[obolt.Pgid]u64)
	fwd2[1] = 3
	fwd2[5] = 2
	bwd2 := make(map[obolt.Pgid]u64)
	bwd2[6] = 2
	bwd2[3] = 3
	fm2 := make(map[u64]map[obolt.Pgid]bool)
	s2a := make(map[obolt.Pgid]bool)
	s2a[1] = true
	fm2[3] = s2a
	s2b := make(map[obolt.Pgid]bool)
	s2b[5] = true
	fm2[2] = s2b
	want_t2: [5]obolt.Pgid = {1, 2, 3, 5, 6}
	append(&cases, new_hm_case("test2", ids2[:], 3, 3, want_t2[:], fwd2, bwd2, fm2))

	ids3: [2]obolt.Pgid = {1, 2}
	fwd3 := make(map[obolt.Pgid]u64)
	fwd3[1] = 3
	bwd3 := make(map[obolt.Pgid]u64)
	bwd3[3] = 3
	fm3 := make(map[u64]map[obolt.Pgid]bool)
	s3 := make(map[obolt.Pgid]bool)
	s3[1] = true
	fm3[3] = s3
	want_t3: [3]obolt.Pgid = {1, 2, 3}
	append(&cases, new_hm_case("test3", ids3[:], 3, 3, want_t3[:], fwd3, bwd3, fm3))

	ids4: [2]obolt.Pgid = {2, 3}
	fwd4 := make(map[obolt.Pgid]u64)
	fwd4[1] = 3
	bwd4 := make(map[obolt.Pgid]u64)
	bwd4[3] = 3
	fm4 := make(map[u64]map[obolt.Pgid]bool)
	s4 := make(map[obolt.Pgid]bool)
	s4[1] = true
	fm4[3] = s4
	want_t4: [3]obolt.Pgid = {1, 2, 3}
	append(&cases, new_hm_case("test4", ids4[:], 1, 1, want_t4[:], fwd4, bwd4, fm4))

	ids5: [3]obolt.Pgid = {1, 2, 6}
	fwd5 := make(map[obolt.Pgid]u64)
	fwd5[1] = 6
	bwd5 := make(map[obolt.Pgid]u64)
	bwd5[6] = 6
	fm5 := make(map[u64]map[obolt.Pgid]bool)
	s5 := make(map[obolt.Pgid]bool)
	s5[1] = true
	fm5[6] = s5
	want_t5: [6]obolt.Pgid = {1, 2, 3, 4, 5, 6}
	append(&cases, new_hm_case("test5", ids5[:], 3, 5, want_t5[:], fwd5, bwd5, fm5))

	ids6: [3]obolt.Pgid = {1, 2, 6}
	fwd6 := make(map[obolt.Pgid]u64)
	fwd6[1] = 4
	fwd6[6] = 1
	bwd6 := make(map[obolt.Pgid]u64)
	bwd6[4] = 4
	bwd6[6] = 1
	fm6 := make(map[u64]map[obolt.Pgid]bool)
	s6a := make(map[obolt.Pgid]bool)
	s6a[1] = true
	fm6[4] = s6a
	s6b := make(map[obolt.Pgid]bool)
	s6b[6] = true
	fm6[1] = s6b
	want_t6: [5]obolt.Pgid = {1, 2, 3, 4, 6}
	append(&cases, new_hm_case("test6", ids6[:], 3, 4, want_t6[:], fwd6, bwd6, fm6))

	for c in cases {
		f, err := obolt.new_freelist(obolt.Freelist_Type.HashMap)
		testing.expect(t, err == .NONE, fmt.aprintf("{}: new_freelist: {}", c.name, err))
		owned := owned_pgids(c.ids)
		err = obolt.freelist_init(f, owned[:])
		testing.expectf(t, err == .NONE, "{}: init: {}", c.name, err)

		obolt.hashmap_merge_with_existing_span(f, c.start_pgid, c.end_pgid)

		out: [dynamic]obolt.Pgid
		out.allocator = context.allocator
		copy_free_page_ids(f, &out)
		testing.expectf(t, slice.equal(out[:], c.want), "{}: free pages mismatch", c.name)
		delete(out)
		expect_pgid_u64_map(t, fmt.aprintf("{} forward", c.name), f.forward_map, c.want_forward)
		expect_pgid_u64_map(t, fmt.aprintf("{} backward", c.name), f.backward_map, c.want_backward)
		expect_freemaps(t, fmt.aprintf("{} freemaps", c.name), f.freemaps, c.want_freemaps)
		obolt.freelist_close(f)
	}
	delete(cases)
}

@(test)
test_freelist_hashmap_get_free_page_ids :: proc(t: ^testing.T) {
	f, err := obolt.new_freelist(obolt.Freelist_Type.HashMap)
	testing.expect(t, err == .NONE, fmt.aprintf("new_freelist: {}", err))

	rng := go_rng_new(100000)
	n: i32 = 100000
	i: i32 = 0
	for i < n {
		val := go_rng_int31n(&rng, 1000) + 1
		f.forward_map[obolt.Pgid(u64(i))] = u64(val)
		f.free_pages_count = f.free_pages_count + u64(val)
		i = i + val
	}

	out: [dynamic]obolt.Pgid
	out.allocator = context.allocator
	ids := f.vt.free_page_ids(f, &out)
	testing.expect(t, len(ids) > 0, "no free page ids returned")
	for j in 1 ..< len(ids) {
		testing.expectf(t, ids[j - 1] < ids[j], "pgids not sorted at index {}", j)
	}
	delete(out)
	obolt.freelist_close(f)
}

@(test)
test_freelist_hashmap_rollback :: proc(t: ^testing.T) {
	f, err := obolt.new_freelist(obolt.Freelist_Type.HashMap)
	testing.expect(t, err == .NONE, fmt.aprintf("new_freelist: {}", err))
	run_rollback_case(t, f)
	obolt.freelist_close(f)
}