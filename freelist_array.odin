package obolt

import "core:sort"

// array_vtable is the vtable of the array freelist backend.
array_vtable :: Freelist_Vtable {
	init          = array_init,
	allocate      = array_allocate,
	free_count    = array_free_count,
	free_page_ids = array_free_page_ids,
	merge_spans   = array_merge_spans,
}

// array_init adopts the given sorted ids buffer as the owned free list.
array_init :: proc(f: ^Freelist, ids: []Pgid) -> Error {
	if len(f.ids_buf) > 0 {
		delete(f.ids_buf)
	}
	f.ids = ids
	f.ids_buf = ids
	return freelist_reindex(f)
}

// array_allocate scans for a contiguous run of n free pages.
array_allocate :: proc(f: ^Freelist, txid: Txid, n: int) -> (Pgid, Error) {
	if len(f.ids) == 0 {
		return 0, .NONE
	}

	initial, previd: Pgid
	for id, i in f.ids {
		if id <= 1 {
			return 0, .INTERNAL
		}

		if previd == 0 || id - previd != 1 {
			initial = id
		}

		if (id - initial) + 1 == Pgid(n) {
			if (i + 1) == n {
				f.ids = f.ids[i + 1:]
			} else {
				copy(f.ids[i - n + 1:], f.ids[i + 1:])
				f.ids = f.ids[:len(f.ids) - n]
			}

			for j in 0 ..< n {
				delete_key(&f.cache, initial + Pgid(j))
			}
			f.allocs[initial] = txid
			return initial, .NONE
		}

		previd = id
	}
	return 0, .NONE
}

// array_free_count returns the number of free pages.
array_free_count :: proc(f: ^Freelist) -> int {
	return len(f.ids)
}

// array_free_page_ids returns the borrowed free page id slice.
array_free_page_ids :: proc(f: ^Freelist, out: ^[dynamic]Pgid) -> []Pgid {
	return f.ids
}

// array_merge_spans sorts ids and merges them into the free list.
array_merge_spans :: proc(f: ^Freelist, ids: []Pgid) -> Error {
	if len(ids) == 0 {
		return .NONE
	}
	sort_pgid_slice(ids)
	if verify_enabled() {
		ids_idx := make(map[Pgid]bool)
		for id in f.ids {
			verify_assert(
				!(id in ids_idx),
				"array_merge_spans: duplicated free page id in existing ids",
			)
			ids_idx[id] = true
		}
		prev := Pgid(0)
		for id in ids {
			verify_assert(prev != id, "array_merge_spans: duplicated free page id in ids")
			prev = id
			verify_assert(
				!(id in ids_idx),
				"array_merge_spans: overlapped free page id between ids and existing ids",
			)
		}
		delete(ids_idx)
	}
	new_ids := pgids_merge(f.ids, ids)
	if len(f.ids_buf) > 0 {
		delete(f.ids_buf)
	}
	f.ids_buf = new_ids
	f.ids = new_ids
	return .NONE
}

// pgids_merge returns the sorted union of a and b as a new owned buffer.
pgids_merge :: proc(a: []Pgid, b: []Pgid) -> []Pgid {
	dst, aerr := make([]Pgid, len(a) + len(b))
	if aerr != nil {
		panic("pgids_merge: out of memory")
	}
	pgids_merge_into(dst, a, b)
	return dst
}
