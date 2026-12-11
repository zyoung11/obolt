package obolt

// Stats represents database-wide statistics, mirroring bbolt's Stats.
Stats :: struct {
	tx_stats:       Tx_Stats,
	free_page_n:    int,
	pending_page_n: int,
	free_alloc:     int,
	freelist_inuse: int,
	tx_n:           int,
	open_tx_n:      int,
}

// Info gives internal access to the raw mapped data bytes, mirroring
// bbolt's DB.Info.
Info :: struct {
	data:      uintptr,
	page_size: int,
}

// db_info returns the raw data pointer and page size of the mapping.
db_info :: proc(db: ^DB) -> Info {
	verify_assert(db.region.data != nil, "database file isn't correctly mapped")
	return Info{data = cast(uintptr)(db.region.data), page_size = int(db.page_size)}
}

// db_stats_sub returns the difference between two stats snapshots. The free
// page stats are copied from the receiver and not subtracted, mirroring
// bbolt's Stats.Sub.
db_stats_sub :: proc "contextless" (s: Stats, other: Stats) -> Stats {
	diff: Stats
	diff.free_page_n = s.free_page_n
	diff.pending_page_n = s.pending_page_n
	diff.free_alloc = s.free_alloc
	diff.freelist_inuse = s.freelist_inuse
	diff.tx_n = s.tx_n - other.tx_n
	diff.tx_stats = tx_stats_sub(s.tx_stats, other.tx_stats)
	return diff
}
