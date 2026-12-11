package obolt

import "base:runtime"
import "core:os"
import "core:slice"
import "core:sync"

// Freelist_Type selects the freelist backend.
Freelist_Type :: enum {
	Array,
	HashMap,
}

// Tx_Pending tracks pages freed by a transaction that has not committed yet.
Tx_Pending :: struct {
	ids:                [dynamic]Pgid,
	alloctx:            [dynamic]Txid,
	last_release_begin: Txid,
}

// Freelist_Vtable holds the backend-specific operations.
// freelist_init takes ownership of the ids buffer for both backends: the
// array backend retains it, the hashmap backend releases it after expansion.
Freelist_Vtable :: struct {
	init:          proc(self: ^Freelist, ids: []Pgid) -> Error,
	allocate:      proc(self: ^Freelist, txid: Txid, n: int) -> (Pgid, Error),
	free_count:    proc(self: ^Freelist) -> int,
	free_page_ids: proc(self: ^Freelist, out: ^[dynamic]Pgid) -> []Pgid,
	merge_spans:   proc(self: ^Freelist, ids: []Pgid) -> Error,
}

// Freelist tracks free and pending pages inside a database.
Freelist :: struct {
	vt:               Freelist_Vtable,
	// shared state
	readonly_txids:   [dynamic]Txid,
	allocs:           map[Pgid]Txid,
	cache:            map[Pgid]bool,
	pending:          map[Txid]^Tx_Pending,
	// array backend
	ids:              []Pgid,
	ids_buf:          []Pgid,
	// hashmap backend
	free_pages_count: u64,
	freemaps:         map[u64]map[Pgid]bool,
	forward_map:      map[Pgid]u64,
	backward_map:     map[Pgid]u64,
}

// verify_state caches the BBOLT_VERIFY decision: 0 not computed, 1 enabled,
// 2 disabled. The environment is read exactly once, so assertion checks on
// hot paths cost one atomic load.
verify_state: i32 = 0
verify_mu: sync.Atomic_Mutex

// verify_enabled reports whether BBOLT_VERIFY requests assertion checks.
verify_enabled :: proc() -> bool {
	s := sync.atomic_load(&verify_state)
	if s != 0 {
		return s == 1
	}
	sync.atomic_mutex_lock(&verify_mu)
	if sync.atomic_load(&verify_state) == 0 {
		buf: [16]u8
		env := os.get_env_buf(buf[:], "BBOLT_VERIFY")
		if env == "all" || env == "assert" {
			s = 1
		} else {
			s = 2
		}
		sync.atomic_store(&verify_state, s)
	} else {
		s = sync.atomic_load(&verify_state)
	}
	sync.atomic_mutex_unlock(&verify_mu)
	return s == 1
}

// verify runs f when verification is enabled, mirroring common.Verify.
verify :: proc(f: proc()) {
	if verify_enabled() {
		f()
	}
}

// verify_assert aborts when verification is enabled and cond is false.
verify_assert :: proc(cond: bool, msg: string) {
	if verify_enabled() && !cond {
		panic(msg)
	}
}

// new_freelist creates a freelist of the given backend type.
new_freelist :: proc(t: Freelist_Type) -> (^Freelist, Error) {
	f, aerr := new(Freelist)
	if aerr != nil {
		return nil, .NO_MEMORY
	}
	f.allocs = make(map[Pgid]Txid)
	f.cache = make(map[Pgid]bool)
	f.pending = make(map[Txid]^Tx_Pending)
	f.readonly_txids.allocator = context.allocator
	if t == .Array {
		f.vt = array_vtable
	} else {
		f.vt = hashmap_vtable
		f.freemaps = make(map[u64]map[Pgid]bool)
		f.forward_map = make(map[Pgid]u64)
		f.backward_map = make(map[Pgid]u64)
	}
	return f, .NONE
}

// freelist_close frees all memory owned by the freelist.
freelist_close :: proc(f: ^Freelist) {
	for _, txp in f.pending {
		delete(txp.ids)
		delete(txp.alloctx)
		runtime.mem_free(rawptr(txp), context.allocator)
	}
	delete(f.pending)
	delete(f.allocs)
	delete(f.cache)
	delete(f.readonly_txids)
	delete(f.ids_buf)
	for _, m in f.freemaps {
		delete(m)
	}
	delete(f.freemaps)
	delete(f.forward_map)
	delete(f.backward_map)
	runtime.mem_free(rawptr(f), context.allocator)
}

// freelist_init initializes the freelist with the given sorted page ids.
freelist_init :: proc(f: ^Freelist, ids: []Pgid) -> Error {
	return f.vt.init(f, ids)
}

// freelist_allocate tries to allocate n contiguous pages. Returns 0 on miss.
freelist_allocate :: proc(f: ^Freelist, txid: Txid, n: int) -> (Pgid, Error) {
	return f.vt.allocate(f, txid, n)
}

// freelist_count returns the number of free and pending pages.
freelist_count :: proc(f: ^Freelist) -> int {
	return f.vt.free_count(f) + freelist_pending_count(f)
}

// freelist_write_size returns the serialized size estimate of the freelist
// after Write, mirroring shared.estimatedWritePageSize.
freelist_write_size :: proc(f: ^Freelist) -> int {
	n := freelist_count(f)
	if n >= 0xFFFF {
		n = n + 1
	}
	return PAGE_HEADER_SIZE + 8 * n
}

// freelist_pending_count returns the number of pending pages.
freelist_pending_count :: proc(f: ^Freelist) -> int {
	count := 0
	for _, txp in f.pending {
		count += len(txp.ids)
	}
	return count
}

// freelist_freed reports whether a page is in the free list cache.
freelist_freed :: proc(f: ^Freelist, pgid: Pgid) -> bool {
	return pgid in f.cache
}

// freelist_free releases a page and all its overflow pages for a transaction.
freelist_free :: proc(f: ^Freelist, txid: Txid, p: ^Page) -> Error {
	if p.id <= 1 {
		return .INTERNAL
	}

	txp := f.pending[txid]
	if txp == nil {
		t, aerr := new(Tx_Pending)
		if aerr != nil {
			return .NO_MEMORY
		}
		t.ids.allocator = context.allocator
		t.alloctx.allocator = context.allocator
		f.pending[txid] = t
		txp = t
	}
	alloc_txid, ok := f.allocs[p.id]
	verify_assert(
		!ok || alloc_txid != txid,
		"free: freed page was allocated by the same transaction",
	)
	if ok {
		delete_key(&f.allocs, p.id)
	}

	for id := p.id; id <= p.id + Pgid(p.overflow); id += 1 {
		if id in f.cache {
			return .INTERNAL
		}
		append(&txp.ids, id)
		append(&txp.alloctx, alloc_txid)
		f.cache[id] = true
	}
	return .NONE
}

// freelist_rollback removes pages pending in a transaction.
freelist_rollback :: proc(f: ^Freelist, txid: Txid) -> Error {
	txp := f.pending[txid]
	if txp == nil {
		return .NONE
	}
	for pgid, i in txp.ids {
		delete_key(&f.cache, pgid)
		tx := txp.alloctx[i]
		if tx == 0 {
			continue
		}
		if tx != txid {
			f.allocs[pgid] = tx
		} else {
			return .INTERNAL
		}
	}
	delete_key(&f.pending, txid)

	for pgid, tid in f.allocs {
		if tid == txid {
			delete_key(&f.allocs, pgid)
		}
	}
	freelist_free_pending_entry(txp)
	return .NONE
}

// freelist_free_pending_entry releases the heap memory owned by one pending
// entry. The caller removes the entry from the pending map first.
freelist_free_pending_entry :: proc(txp: ^Tx_Pending) {
	if txp == nil {
		return
	}
	delete(txp.ids)
	delete(txp.alloctx)
	runtime.mem_free(rawptr(txp), context.allocator)
}

// freelist_add_readonly_txid registers a read-only transaction id.
freelist_add_readonly_txid :: proc(f: ^Freelist, tid: Txid) {
	append(&f.readonly_txids, tid)
}

// freelist_remove_readonly_txid unregisters a read-only transaction id.
freelist_remove_readonly_txid :: proc(f: ^Freelist, tid: Txid) {
	for i in 0 ..< len(f.readonly_txids) {
		if f.readonly_txids[i] == tid {
			last := len(f.readonly_txids) - 1
			f.readonly_txids[i], f.readonly_txids[last] =
				f.readonly_txids[last], f.readonly_txids[i]
			pop(&f.readonly_txids)
			break
		}
	}
}

// freelist_release_pending_pages releases pages of closed read-only txs.
freelist_release_pending_pages :: proc(f: ^Freelist) -> Error {
	sort_txid_slice(f.readonly_txids[:])
	minid := Txid(0xFFFFFFFFFFFFFFFF)
	if len(f.readonly_txids) > 0 {
		minid = f.readonly_txids[0]
	}
	if minid > 0 {
		err := freelist_release(f, minid - 1)
		if err != .NONE {
			return err
		}
	}
	for tid in f.readonly_txids {
		err := freelist_release_range(f, minid, tid - 1)
		if err != .NONE {
			return err
		}
		minid = tid + 1
	}
	return freelist_release_range(f, minid, Txid(0xFFFFFFFFFFFFFFFF))
}

// freelist_release moves all pending pages up to txid to the free list.
freelist_release :: proc(f: ^Freelist, txid: Txid) -> Error {
	m: [dynamic]Pgid
	m.allocator = context.allocator
	for tid, txp in f.pending {
		if tid <= txid {
			append(&m, ..txp.ids[:])
			delete_key(&f.pending, tid)
			freelist_free_pending_entry(txp)
		}
	}
	err := f.vt.merge_spans(f, m[:])
	delete(m)
	return err
}

// freelist_release_range moves pending pages allocated within [begin, end].
freelist_release_range :: proc(f: ^Freelist, begin: Txid, end: Txid) -> Error {
	if begin > end {
		return .NONE
	}
	m: [dynamic]Pgid
	m.allocator = context.allocator
	for tid, txp in f.pending {
		if tid < begin || tid > end {
			continue
		}
		if txp.last_release_begin == begin {
			continue
		}
		i := 0
		for i < len(txp.ids) {
			atx := txp.alloctx[i]
			if atx < begin || atx > end {
				i += 1
				continue
			}
			append(&m, txp.ids[i])
			last := len(txp.ids) - 1
			txp.ids[i], txp.ids[last] = txp.ids[last], txp.ids[i]
			pop(&txp.ids)
			txp.alloctx[i], txp.alloctx[last] = txp.alloctx[last], txp.alloctx[i]
			pop(&txp.alloctx)
		}
		txp.last_release_begin = begin
		if len(txp.ids) == 0 {
			delete_key(&f.pending, tid)
			freelist_free_pending_entry(txp)
		}
	}
	err := f.vt.merge_spans(f, m[:])
	delete(m)
	return err
}

// freelist_copyall copies free ids and pending ids into dst as one sorted list.
freelist_copyall :: proc(f: ^Freelist, dst: []Pgid) -> Error {
	m: [dynamic]Pgid
	m.allocator = context.allocator
	for _, txp in f.pending {
		append(&m, ..txp.ids[:])
	}
	sort_pgid_slice(m[:])
	scratch: [dynamic]Pgid
	free_ids := f.vt.free_page_ids(f, &scratch)
	err := pgids_merge_into(dst, free_ids, m[:])
	delete(scratch)
	delete(m)
	return err
}

// freelist_reload reads the freelist from a page and filters pending items.
freelist_reload :: proc(f: ^Freelist, p: ^Page) -> Error {
	err := freelist_read(f, p)
	if err != .NONE {
		return err
	}
	scratch: [dynamic]Pgid
	ids := f.vt.free_page_ids(f, &scratch)
	ids_copy, aerr := make([]Pgid, len(ids))
	if aerr != nil {
		delete(scratch)
		return .NO_MEMORY
	}
	copy(ids_copy, ids)
	delete(scratch)
	return freelist_no_sync_reload(f, ids_copy)
}

// freelist_no_sync_reload rebuilds the freelist from page ids, dropping
// pages that are still pending. Ownership of pgids transfers to the freelist.
freelist_no_sync_reload :: proc(f: ^Freelist, pgids: []Pgid) -> Error {
	pcache := make(map[Pgid]bool)
	for _, txp in f.pending {
		for pending_id in txp.ids {
			pcache[pending_id] = true
		}
	}
	a: [dynamic]Pgid
	a.allocator = context.allocator
	for id in pgids {
		if !(id in pcache) {
			append(&a, id)
		}
	}
	delete(pcache)
	delete(pgids)
	return freelist_init(f, a[:])
}

// freelist_reindex rebuilds the free cache from free and pending lists.
freelist_reindex :: proc(f: ^Freelist) -> Error {
	scratch: [dynamic]Pgid
	free := f.vt.free_page_ids(f, &scratch)
	cache, aerr := make(map[Pgid]bool, len(free))
	if aerr != nil {
		delete(scratch)
		return .NO_MEMORY
	}
	for id in free {
		cache[id] = true
	}
	for _, txp in f.pending {
		for pending_id in txp.ids {
			cache[pending_id] = true
		}
	}
	delete(scratch)
	delete(f.cache)
	f.cache = cache
	return .NONE
}

// freelist_read initializes the freelist from the ids stored in a page.
// Ownership of the decoded ids buffer transfers to the freelist.
freelist_read :: proc(f: ^Freelist, p: ^Page) -> Error {
	if !page_is_freelist_page(p) {
		return .INTERNAL
	}
	ids, err := page_freelist_page_ids(p)
	if err != .NONE {
		return err
	}
	if len(ids) == 0 {
		return freelist_init(f, nil)
	}
	ids_copy, aerr := make([]Pgid, len(ids))
	if aerr != nil {
		return .NO_MEMORY
	}
	copy(ids_copy, ids)
	sort_pgid_slice(ids_copy)
	return freelist_init(f, ids_copy)
}

// freelist_estimated_write_page_size returns the serialized size in bytes.
freelist_estimated_write_page_size :: proc(f: ^Freelist) -> int {
	n := freelist_count(f)
	if n >= 0xFFFF {
		n += 1
	}
	return PAGE_HEADER_SIZE + PGID_SIZE * n
}

// freelist_write serializes the freelist into a page.
freelist_write :: proc(f: ^Freelist, p: ^Page) -> Error {
	p.flags = FREELIST_PAGE_FLAG
	l := freelist_count(f)
	if l == 0 {
		p.count = 0
		return .NONE
	}
	base := page_ptr(page_base(p), PAGE_HEADER_SIZE)
	if l < 0xFFFF {
		p.count = u16(l)
		ids := slice.from_ptr(transmute(^Pgid)(base), l)
		return freelist_copyall(f, ids)
	}
	p.count = 0xFFFF
	ids := slice.from_ptr(transmute(^Pgid)(base), l + 1)
	ids[0] = Pgid(l)
	return freelist_copyall(f, ids[1:])
}

// sort_pgid_slice sorts pgids in ascending order.
sort_pgid_slice :: proc(ids: []Pgid) {
	slice.sort(ids)
}

// sort_txid_slice sorts txids in ascending order.
sort_txid_slice :: proc(ids: []Txid) {
	slice.sort(ids)
}

// pgids_merge_into copies the sorted union of a and b into dst.
pgids_merge_into :: proc "contextless" (dst: []Pgid, a: []Pgid, b: []Pgid) -> Error {
	if len(dst) < len(a) + len(b) {
		return .INTERNAL
	}
	if len(a) == 0 {
		copy(dst, b)
		return .NONE
	}
	if len(b) == 0 {
		copy(dst, a)
		return .NONE
	}

	n := 0
	lead, follow := a, b
	if b[0] < a[0] {
		lead, follow = b, a
	}
	for len(lead) > 0 {
		k := pgid_search_prefix(lead, follow[0])
		copy(dst[n:n + k], lead[:k])
		n += k
		if k >= len(lead) {
			break
		}
		lead, follow = follow, lead[k:]
	}
	copy(dst[n:], follow)
	return .NONE
}

// pgid_search_prefix returns the first index where s[i] > target.
pgid_search_prefix :: proc "contextless" (s: []Pgid, target: Pgid) -> int {
	lo, hi := 0, len(s)
	for lo < hi {
		mid := (lo + hi) >> 1
		if s[mid] > target {
			hi = mid
		} else {
			lo = mid + 1
		}
	}
	return lo
}
