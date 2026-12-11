package obolt

import "core:sort"

// hashmap_vtable is the vtable of the hashmap freelist backend.
hashmap_vtable :: Freelist_Vtable {
	init          = hashmap_init,
	allocate      = hashmap_allocate,
	free_count    = hashmap_free_count,
	free_page_ids = hashmap_free_page_ids,
	merge_spans   = hashmap_merge_spans,
}

// hashmap_init rebuilds the span maps from a sorted page id list. Ownership
// of the ids buffer transfers to the freelist and is released here.
hashmap_init :: proc(f: ^Freelist, pgids: []Pgid) -> Error {
	f.free_pages_count = 0
	for _, m in f.freemaps {
		delete(m)
	}
	delete(f.freemaps)
	delete(f.forward_map)
	delete(f.backward_map)
	f.freemaps = make(map[u64]map[Pgid]bool)
	f.forward_map = make(map[Pgid]u64)
	f.backward_map = make(map[Pgid]u64)

	if len(pgids) == 0 {
		return freelist_reindex(f)
	}

	for i in 1 ..< len(pgids) {
		if pgids[i] <= pgids[i - 1] {
			delete(pgids)
			return .INTERNAL
		}
	}

	size: u64 = 1
	start := pgids[0]
	for i in 1 ..< len(pgids) {
		if pgids[i] == pgids[i - 1] + 1 {
			size += 1
		} else {
			hashmap_add_span(f, start, size)
			size = 1
			start = pgids[i]
		}
	}
	hashmap_add_span(f, start, size)

	delete(pgids)
	return freelist_reindex(f)
}

// hashmap_allocate returns an exact-size span || splits a larger one.
hashmap_allocate :: proc(f: ^Freelist, txid: Txid, n: int) -> (Pgid, Error) {
	if n == 0 {
		return 0, .NONE
	}

	if bm, ok := f.freemaps[u64(n)]; ok {
		for pid in bm {
			hashmap_del_span(f, pid, u64(n))
			f.allocs[pid] = txid
			for j in 0 ..< n {
				delete_key(&f.cache, pid + Pgid(j))
			}
			return pid, .NONE
		}
	}

	for size, bm in f.freemaps {
		if size < u64(n) {
			continue
		}
		for pid in bm {
			hashmap_del_span(f, pid, size)
			f.allocs[pid] = txid
			remain := size - u64(n)
			hashmap_add_span(f, pid + Pgid(n), remain)
			for j in 0 ..< n {
				delete_key(&f.cache, pid + Pgid(j))
			}
			return pid, .NONE
		}
	}

	return 0, .NONE
}

// hashmap_free_count returns the number of free pages.
hashmap_free_count :: proc(f: ^Freelist) -> int {
	if verify_enabled() {
		expected := hashmap_free_count_slow(f)
		verify_assert(
			u64(expected) == f.free_pages_count,
			"hashmap: free_pages_count out of sync with span maps",
		)
	}
	return int(f.free_pages_count)
}

// hashmap_free_count_slow recomputes the free page count from forward_map.
hashmap_free_count_slow :: proc "contextless" (f: ^Freelist) -> int {
	count := 0
	for _, size in f.forward_map {
		count += int(size)
	}
	return count
}

// hashmap_free_page_ids expands all spans into a sorted page id list and
// writes the result into out, which the caller must release.
hashmap_free_page_ids :: proc(f: ^Freelist, out: ^[dynamic]Pgid) -> []Pgid {
	count := hashmap_free_count(f)
	if count == 0 {
		return nil
	}

	out.allocator = context.allocator

	start_page_ids: [dynamic]Pgid
	start_page_ids.allocator = context.allocator
	for start in f.forward_map {
		append(&start_page_ids, start)
	}
	sort_pgid_slice(start_page_ids[:])

	for start in start_page_ids {
		if size, ok := f.forward_map[start]; ok {
			for i in 0 ..< int(size) {
				append(out, start + Pgid(i))
			}
		}
	}
	delete(start_page_ids)
	return out[:]
}

// hashmap_add_span registers a free span [start, start+size).
hashmap_add_span :: proc(f: ^Freelist, start: Pgid, size: u64) {
	f.backward_map[start - 1 + Pgid(size)] = size
	f.forward_map[start] = size

	bm, ok := f.freemaps[size]
	if !ok {
		bm = make(map[Pgid]bool)
	}
	bm[start] = true
	f.freemaps[size] = bm

	f.free_pages_count += size
}

// hashmap_del_span removes a free span [start, start+size).
hashmap_del_span :: proc(f: ^Freelist, start: Pgid, size: u64) {
	delete_key(&f.forward_map, start)
	delete_key(&f.backward_map, start + Pgid(size - 1))
	if bm, ok := f.freemaps[size]; ok {
		delete_key(&bm, start)
		if len(bm) == 0 {
			delete_key(&f.freemaps, size)
			delete(bm)
		} else {
			f.freemaps[size] = bm
		}
	}
	f.free_pages_count -= size
}

// hashmap_merge_spans sorts ids and merges them with adjacent free spans.
hashmap_merge_spans :: proc(f: ^Freelist, ids: []Pgid) -> Error {
	if len(ids) == 0 {
		return .NONE
	}
	sort_pgid_slice(ids)

	if verify_enabled() {
		ids1 := hashmap_ids_from_freemaps(f)
		ids2 := hashmap_ids_from_forward_map(f)
		ids3 := hashmap_ids_from_backward_map(f)
		verify_assert(sets_equal(ids1, ids2), "hashmap: freemaps and forward_map disagree")
		verify_assert(sets_equal(ids1, ids3), "hashmap: freemaps and backward_map disagree")

		prev := Pgid(0)
		for id in ids {
			verify_assert(prev != id, "hashmap: duplicated free page id in ids")
			prev = id
			verify_assert(
				!(id in ids1),
				"hashmap: overlapped free page id between ids and freemaps",
			)
		}
		delete(ids1)
		delete(ids2)
		delete(ids3)
	}

	start := ids[0]
	end := ids[0]
	for i in 1 ..< len(ids) {
		id := ids[i]
		if id == end + 1 {
			end = id
			continue
		}
		hashmap_merge_with_existing_span(f, start, end)
		start, end = id, id
	}
	hashmap_merge_with_existing_span(f, start, end)
	return .NONE
}

// hashmap_merge_with_existing_span merges span [start, end] with neighbors.
hashmap_merge_with_existing_span :: proc(f: ^Freelist, start: Pgid, end: Pgid) {
	prev := start - 1
	next := end + 1

	pre_size, merge_with_prev := f.backward_map[prev]
	next_size, merge_with_next := f.forward_map[next]
	new_start := start
	new_size := u64(end - start + 1)

	if merge_with_prev {
		prev_start := prev + 1 - Pgid(pre_size)
		hashmap_del_span(f, prev_start, pre_size)
		new_start -= Pgid(pre_size)
		new_size += pre_size
	}
	if merge_with_next {
		hashmap_del_span(f, next, next_size)
		new_size += next_size
	}
	hashmap_add_span(f, new_start, new_size)
}

// hashmap_ids_from_freemaps expands all spans recorded in freemaps.
hashmap_ids_from_freemaps :: proc(f: ^Freelist) -> map[Pgid]bool {
	ids := make(map[Pgid]bool)
	for size, id_set in f.freemaps {
		for start in id_set {
			for i in 0 ..< int(size) {
				ids[start + Pgid(i)] = true
			}
		}
	}
	return ids
}

// hashmap_ids_from_forward_map expands all spans recorded in forward_map.
hashmap_ids_from_forward_map :: proc(f: ^Freelist) -> map[Pgid]bool {
	ids := make(map[Pgid]bool)
	for start, size in f.forward_map {
		for i in 0 ..< int(size) {
			ids[start + Pgid(i)] = true
		}
	}
	return ids
}

// hashmap_ids_from_backward_map expands all spans recorded in backward_map.
hashmap_ids_from_backward_map :: proc(f: ^Freelist) -> map[Pgid]bool {
	ids := make(map[Pgid]bool)
	for end, size in f.backward_map {
		for i in 0 ..< int(size) {
			ids[end - Pgid(i)] = true
		}
	}
	return ids
}

// sets_equal reports whether two pgid sets contain the same elements.
sets_equal :: proc "contextless" (a: map[Pgid]bool, b: map[Pgid]bool) -> bool {
	if len(a) != len(b) {
		return false
	}
	for k in a {
		if !(k in b) {
			return false
		}
	}
	return true
}
