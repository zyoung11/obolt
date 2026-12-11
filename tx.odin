package obolt

import "base:runtime"
import "core:os"
import "core:slice"
import "core:sync"
import "core:time"

// Tx_Stats counts transaction statistics, mirroring bbolt's TxStats.
Tx_Stats :: struct {
	page_count:     i64,
	page_alloc:     i64,
	cursor_count:   i64,
	node_count:     i64,
	node_deref:     i64,
	rebalance:      i64,
	rebalance_time: i64,
	split:          i64,
	spill:          i64,
	spill_time:     i64,
	write:          i64,
	write_time:     i64,
}

// Tx is a read-only or read/write transaction on the database. Callers must
// commit or roll back every transaction; pages cannot be reclaimed while a
// transaction is open. The database keeps the Tx struct allocated after close
// so a second commit or rollback still reports TX_CLOSED.
Tx :: struct {
	writable:        bool,
	managed:         bool,
	db:              ^DB,
	meta:            ^Meta,
	root:            ^Bucket,
	pages:           map[Pgid]^Page,
	stats:           Tx_Stats,
	commit_handlers: [dynamic]proc(),
	write_flag:      i32,
	slot:            int,
	tracked:         bool,
}

// tx_init initializes the transaction, mirroring bbolt's Tx.init.
tx_init :: proc(tx: ^Tx, db: ^DB, writable: bool) -> Error {
	tx.db = db
	tx.pages = nil
	tx.writable = writable

	m, aerr := new(Meta)
	if aerr != nil {
		return .NO_MEMORY
	}
	tx.meta = m
	tx.meta^ = db_meta(db)^

	root, berr := new_bucket(tx)
	if berr != .NONE {
		return berr
	}
	tx.root = root
	tx.root.in_bucket^ = tx.meta.root

	if tx.writable {
		tx.pages = make(map[Pgid]^Page, 16)
		tx.meta.txid = tx.meta.txid + 1
	}
	return .NONE
}

// tx_id returns the transaction id, or -1 when closed.
tx_id :: #force_inline proc "contextless" (tx: ^Tx) -> i64 {
	if tx == nil || tx.meta == nil {
		return -1
	}
	return i64(tx.meta.txid)
}

// tx_db returns the database that created the transaction.
tx_db :: #force_inline proc "contextless" (tx: ^Tx) -> ^DB {
	return tx.db
}

// tx_size returns the current database size in bytes as seen by this tx.
tx_size :: #force_inline proc "contextless" (tx: ^Tx) -> i64 {
	return i64(tx.meta.pgid) * tx.db.page_size
}

// tx_writable reports whether the transaction can perform writes.
tx_writable :: #force_inline proc "contextless" (tx: ^Tx) -> bool {
	return tx.writable
}

// tx_stats returns a copy of the current transaction statistics.
tx_stats :: #force_inline proc "contextless" (tx: ^Tx) -> Tx_Stats {
	return tx.stats
}

// tx_stats_add accumulates other into s, mirroring TxStats.add.
tx_stats_add :: proc "contextless" (s: ^Tx_Stats, other: Tx_Stats) {
	s.page_count = s.page_count + other.page_count
	s.page_alloc = s.page_alloc + other.page_alloc
	s.cursor_count = s.cursor_count + other.cursor_count
	s.node_count = s.node_count + other.node_count
	s.node_deref = s.node_deref + other.node_deref
	s.rebalance = s.rebalance + other.rebalance
	s.rebalance_time = s.rebalance_time + other.rebalance_time
	s.split = s.split + other.split
	s.spill = s.spill + other.spill
	s.spill_time = s.spill_time + other.spill_time
	s.write = s.write + other.write
	s.write_time = s.write_time + other.write_time
}

// tx_inspect returns the recursive structure of the root bucket, mirroring
// Tx.Inspect.
tx_inspect :: proc(tx: ^Tx) -> Bucket_Structure {
	return bucket_inspect(tx.root)
}

// tx_cursor creates a cursor associated with the root bucket.
tx_cursor :: proc(tx: ^Tx) -> (^Cursor, Error) {
	if tx == nil || tx.db == nil || tx.root == nil {
		return nil, .TX_CLOSED
	}
	return bucket_cursor(tx.root)
}

// tx_bucket retrieves a bucket by name, or nil when it does not exist.
tx_bucket :: proc(tx: ^Tx, name: []u8) -> ^Bucket {
	if tx.db == nil || tx.root == nil {
		return nil
	}
	return bucket_get_bucket(tx.root, name)
}

// tx_create_bucket creates a new bucket by name.
tx_create_bucket :: proc(tx: ^Tx, name: []u8) -> (^Bucket, Error) {
	if tx.db == nil || tx.root == nil {
		return nil, .TX_CLOSED
	}
	return bucket_create(tx.root, name)
}

// tx_create_bucket_if_not_exists creates a bucket when it is missing.
tx_create_bucket_if_not_exists :: proc(tx: ^Tx, name: []u8) -> (^Bucket, Error) {
	if tx.db == nil || tx.root == nil {
		return nil, .TX_CLOSED
	}
	return bucket_create_if_not_exists(tx.root, name)
}

// tx_delete_bucket deletes a bucket by name.
tx_delete_bucket :: proc(tx: ^Tx, name: []u8) -> Error {
	if tx.db == nil || tx.root == nil {
		return .TX_CLOSED
	}
	return bucket_delete_bucket(tx.root, name)
}

// tx_move_bucket moves a sub-bucket between buckets.
tx_move_bucket :: proc(tx: ^Tx, child: []u8, src: ^Bucket, dst: ^Bucket) -> Error {
	src_b := src
	dst_b := dst
	if src_b == nil {
		src_b = tx.root
	}
	if dst_b == nil {
		dst_b = tx.root
	}
	return bucket_move_bucket(src_b, child, dst_b)
}

// tx_on_commit adds a handler executed after a successful commit.
tx_on_commit :: proc(tx: ^Tx, fn: proc()) {
	append(&tx.commit_handlers, fn)
}

// tx_commit writes all changes to disk, updates the meta page and closes
// the transaction.
tx_commit :: proc(tx: ^Tx) -> Error {
	lg := db_logger(tx.db)
	verify_assert(!tx.managed, "managed tx commit not allowed")
	if tx.db == nil {
		return .TX_CLOSED
	}
	if !tx.writable {
		return .TX_NOT_WRITABLE
	}

	logger_logf(lg, .Debug, "Committing transaction {}", tx_id(tx))

	bucket_rebalance(tx.root)

	opgid := tx.meta.pgid

	err := bucket_spill(tx.root)
	if err != .NONE {
		logger_logf(lg, .Error, "spilling data onto dirty pages failed")
		tx_rollback_internal(tx)
		return err
	}

	tx.meta.root.root = tx.root.in_bucket.root

	if tx.meta.freelist != PGID_NO_FREELIST {
		ferr := freelist_free(tx.db.freelist, tx.meta.txid, db_page(tx.db, tx.meta.freelist))
		if ferr != .NONE {
			panic("tx_commit: freelist free error")
		}
	}

	if !tx.db.no_freelist_sync {
		ferr := tx_commit_freelist(tx)
		if ferr != .NONE {
			logger_logf(lg, .Error, "committing freelist failed")
			return ferr
		}
	} else {
		tx.meta.freelist = PGID_NO_FREELIST
	}

	if tx.meta.pgid > opgid {
		if tx.db.failpoint == .Lack_Of_Disk_Space {
			tx_rollback_internal(tx)
			return .FAILPOINT
		}
		gerr := db_grow(tx.db, (i64(u64(tx.meta.pgid) + 1)) * tx.db.page_size)
		if gerr != .NONE {
			logger_logf(lg, .Error, "growing db size failed")
			tx_rollback_internal(tx)
			return gerr
		}
	}

	werr := tx_write(tx)
	if werr != .NONE {
		logger_logf(lg, .Error, "writing data failed")
		tx_rollback_internal(tx)
		return werr
	}

	if tx.db.strict_mode {
		tx_check_strict(tx)
	}

	merr := tx_write_meta(tx)
	if merr != .NONE {
		logger_logf(lg, .Error, "writeMeta failed")
		tx_rollback_internal(tx)
		return merr
	}

	handlers: [dynamic]proc()
	handlers.allocator = context.allocator
	append(&handlers, ..tx.commit_handlers[:])

	tx_close(tx)

	for fn in handlers {
		fn()
	}
	delete(handlers)

	return .NONE
}

// tx_commit_freelist writes the freelist to a fresh page.
tx_commit_freelist :: proc(tx: ^Tx) -> Error {
	est := freelist_estimated_write_page_size(tx.db.freelist)
	count := est / int(tx.db.page_size) + 1
	p, aerr := tx_allocate(tx, count)
	if aerr != .NONE {
		tx_rollback_internal(tx)
		return aerr
	}
	werr := freelist_write(tx.db.freelist, p)
	if werr != .NONE {
		tx_rollback_internal(tx)
		return werr
	}
	tx.meta.freelist = p.id
	return .NONE
}

// tx_rollback closes the transaction and ignores all previous updates.
tx_rollback :: proc(tx: ^Tx) -> Error {
	verify_assert(!tx.managed, "managed tx rollback not allowed")
	if tx.db == nil {
		return .TX_CLOSED
	}
	tx_non_physical_rollback(tx)
	return .NONE
}

// tx_non_physical_rollback closes without reloading the freelist.
tx_non_physical_rollback :: proc(tx: ^Tx) {
	if tx.db == nil {
		return
	}
	if tx.writable {
		ferr := freelist_rollback(tx.db.freelist, tx.meta.txid)
		if ferr != .NONE {
			panic("tx_non_physical_rollback: freelist rollback error")
		}
	}
	tx_close(tx)
}

// tx_rollback reloads the freelist from disk after a system error.
tx_rollback_internal :: proc(tx: ^Tx) {
	if tx.db == nil {
		return
	}
	if tx.writable {
		ferr := freelist_rollback(tx.db.freelist, tx.meta.txid)
		if ferr != .NONE {
			panic("tx_rollback: freelist rollback error")
		}
		if tx.db.region.data != nil {
			if !db_has_synced_freelist(tx.db) {
				free_ids, serr := db_scan_freepages(tx.db)
				if serr != .NONE {
					panic("tx_rollback: scan freepages failed")
				}
				rerr := freelist_no_sync_reload(tx.db.freelist, free_ids)
				if rerr != .NONE {
					panic("tx_rollback: no sync reload failed")
				}
			} else {
				rerr := freelist_reload(tx.db.freelist, db_page(tx.db, db_meta(tx.db).freelist))
				if rerr != .NONE {
					panic("tx_rollback: freelist reload error")
				}
			}
		}
	}
	tx_close(tx)
}

// tx_close finalizes the transaction and releases its memory. The Tx struct
// stays allocated so a second commit or rollback still reports TX_CLOSED,
// mirroring bbolt. The struct leaves the open transaction list here, so the
// list holds only transactions that are still open.
tx_close :: proc(tx: ^Tx) {
	if tx.db == nil {
		return
	}
	if tx.writable {
		free_n := tx.db.freelist.vt.free_count(tx.db.freelist)
		pending_n := freelist_pending_count(tx.db.freelist)
		inuse := freelist_write_size(tx.db.freelist)
		tx.db.rwtx = nil
		sync.atomic_mutex_unlock(&tx.db.rwlock)
		if tx.db.stats != nil {
			sync.atomic_rw_mutex_lock(&tx.db.statlock)
			tx.db.stats.free_page_n = free_n
			tx.db.stats.pending_page_n = pending_n
			tx.db.stats.free_alloc = (free_n + pending_n) * int(tx.db.page_size)
			tx.db.stats.freelist_inuse = inuse
			tx_stats_add(&tx.db.stats.tx_stats, tx.stats)
			sync.atomic_rw_mutex_unlock(&tx.db.statlock)
		}
		tx_detach(tx.db, tx)
	} else {
		db_remove_tx(tx.db, tx)
		tx_detach(tx.db, tx)
	}

	tx_release(tx)

	tx.db = nil
}

// tx_release releases the heap memory owned by a transaction without
// touching database state. Calling it on an already released tx is safe.
tx_release :: proc(tx: ^Tx) {
	if tx == nil {
		return
	}
	if tx.meta != nil {
		runtime.mem_free(rawptr(tx.meta), context.allocator)
		tx.meta = nil
	}
	if tx.root != nil {
		bucket_free_tree(tx.root)
		tx.root = nil
	}
	if tx.pages != nil {
		delete(tx.pages)
		tx.pages = nil
	}
	if len(tx.commit_handlers) > 0 {
		delete(tx.commit_handlers)
		tx.commit_handlers = nil
	}
}

// tx_allocate returns a contiguous block of pages starting at a given page.
tx_allocate :: proc(tx: ^Tx, count: int) -> (^Page, Error) {
	p, err := db_allocate(tx.db, tx.meta.txid, count)
	if err != .NONE {
		return nil, err
	}
	tx.pages[p.id] = p
	tx.stats.page_count = tx.stats.page_count + i64(count)
	tx.stats.page_alloc = tx.stats.page_alloc + i64(count) * tx.db.page_size
	return p, .NONE
}

// tx_write writes dirty pages to disk in id order.
tx_write :: proc(tx: ^Tx) -> Error {
	pages: [dynamic]^Page
	for _, p in tx.pages {
		append(&pages, p)
	}
	delete(tx.pages)
	tx.pages = nil
	slice.sort_by(pages[:], page_id_less)

	page_size := tx.db.page_size
	for p, i in pages {
		rem := (u64(p.overflow) + 1) * u64(page_size)
		offset := i64(u64(p.id)) * page_size
		written: i64 = 0
		for {
			sz := rem
			if sz > MAX_ALLOC_SIZE - 1 {
				sz = MAX_ALLOC_SIZE - 1
			}
			buf := slice.bytes_from_ptr(
				rawptr(cast(uintptr)(rawptr(p)) + cast(uintptr)(written)),
				int(sz),
			)
			werr := db_write_at(tx.db, buf, offset)
			if werr != .NONE {
				for q in pages[i:] {
					runtime.mem_free(rawptr(q), context.allocator)
				}
				delete(pages)
				return werr
			}
			tx.stats.write = tx.stats.write + 1
			rem -= sz
			if rem == 0 {
				break
			}
			offset = offset + i64(sz)
			written = written + i64(sz)
		}
		runtime.mem_free(rawptr(p), context.allocator)
	}
	delete(pages)

	if !tx.db.no_sync {
		if tx.db.failpoint == .Before_Sync_Data_Pages {
			return .FAILPOINT
		}
		serr := file_fdatasync(tx.db.file)
		if serr != .NONE {
			return serr
		}
	}
	return .NONE
}

// page_id_less orders pages by id.
page_id_less :: #force_inline proc(i: ^Page, j: ^Page) -> bool {
	return i.id < j.id
}

// tx_write_meta writes the meta page to disk.
tx_write_meta :: proc(tx: ^Tx) -> Error {
	if tx.db.failpoint == .Before_Write_Meta_Error {
		return .FAILPOINT
	}
	buf, aerr := make([]u8, tx.db.page_size)
	if aerr != nil {
		return .NO_MEMORY
	}
	p := transmute(^Page)(rawptr(&buf[0]))
	merr := meta_write(tx.meta, p)
	if merr != .NONE {
		delete(buf)
		return merr
	}

	sync.atomic_mutex_lock(&tx.db.metalock)
	werr := db_write_at(tx.db, buf, i64(u64(p.id)) * tx.db.page_size)
	sync.atomic_mutex_unlock(&tx.db.metalock)
	delete(buf)
	if werr != .NONE {
		return werr
	}

	if !tx.db.no_sync {
		if tx.db.failpoint == .Before_Sync_Meta_Page {
			return .FAILPOINT
		}
		serr := file_fdatasync(tx.db.file)
		if serr != .NONE {
			return serr
		}
	}

	tx.stats.write = tx.stats.write + 1
	return .NONE
}

// tx_page returns a reference to the page with a given id. Dirty pages are
// returned from the page cache, otherwise from the mmap.
tx_page :: proc(tx: ^Tx, id: Pgid) -> ^Page {
	if tx.pages != nil {
		if p, ok := tx.pages[id]; ok {
			fcerr := page_fast_check(p, id)
			if fcerr != .NONE {
				panic("tx_page: page fast check failed")
			}
			return p
		}
	}
	p := db_page(tx.db, id)
	fcerr := page_fast_check(p, id)
	if fcerr != .NONE {
		panic("tx_page: page fast check failed")
	}
	return p
}

// tx_for_each_page iterates over every page in the tree rooted at pgidnum.
tx_for_each_page :: proc(
	tx: ^Tx,
	pgidnum: Pgid,
	fn: proc(p: ^Page, depth: int, pgidstack: []Pgid, user_data: rawptr),
	user_data: rawptr,
) {
	stack: [dynamic]Pgid
	append(&stack, pgidnum)
	tx_for_each_page_internal(tx, &stack, fn, user_data)
	delete(stack)
}

// tx_for_each_page_internal recurses over branch page children.
tx_for_each_page_internal :: proc(
	tx: ^Tx,
	stack: ^[dynamic]Pgid,
	fn: proc(p: ^Page, depth: int, pgidstack: []Pgid, user_data: rawptr),
	user_data: rawptr,
) {
	p := tx_page(tx, stack[len(stack) - 1])
	fn(p, len(stack) - 1, stack^[:], user_data)
	if page_is_branch_page(p) {
		for i in 0 ..< int(p.count) {
			elem := page_branch_element(p, u16(i))
			append(stack, elem.pgid)
			tx_for_each_page_internal(tx, stack, fn, user_data)
			pop(stack)
		}
	}
}

// tx_for_each executes fn for every entry in the root bucket.
tx_for_each :: proc(
	tx: ^Tx,
	fn: proc(name: []u8, b: ^Bucket, user_data: rawptr) -> Error,
	user_data: rawptr,
) -> Error {
	if tx.db == nil {
		return .TX_CLOSED
	}
	root := tx.root
	if root == nil {
		return .NONE
	}
	c, cerr := bucket_cursor(root)
	if cerr != .NONE {
		return cerr
	}
	defer cursor_close(c)
	k, _ := cursor_first(c)
	for k != nil {
		ferr := fn(k, tx_bucket(tx, k), user_data)
		if ferr != .NONE {
			return ferr
		}
		k, _ = cursor_next(c)
	}
	return .NONE
}

// tx_stats_sub returns the difference between two sets of transaction stats.
tx_stats_sub :: #force_inline proc "contextless" (s: Tx_Stats, other: Tx_Stats) -> Tx_Stats {
	diff: Tx_Stats
	diff.page_count = s.page_count - other.page_count
	diff.page_alloc = s.page_alloc - other.page_alloc
	diff.cursor_count = s.cursor_count - other.cursor_count
	diff.node_count = s.node_count - other.node_count
	diff.node_deref = s.node_deref - other.node_deref
	diff.rebalance = s.rebalance - other.rebalance
	diff.rebalance_time = s.rebalance_time - other.rebalance_time
	diff.split = s.split - other.split
	diff.spill = s.spill - other.spill
	diff.spill_time = s.spill_time - other.spill_time
	diff.write = s.write - other.write
	diff.write_time = s.write_time - other.write_time
	return diff
}

// tx_copy_file_cb carries the target file of a copy.
tx_copy_file_cb :: struct {
	f:   ^os.File,
	off: i64,
}

// tx_copy_file_emit writes a buffer to the copy target at the current offset.
tx_copy_file_emit :: proc(data: []u8, user_data: rawptr) -> Error {
	cb := cast(^tx_copy_file_cb)(user_data)
	n, werr := os.write_at(cb.f, data, cb.off)
	if werr != nil || n != len(data) {
		return .INTERNAL
	}
	cb.off = cb.off + i64(n)
	return .NONE
}

// tx_copy_file copies the entire database to a new file at path.
tx_copy_file :: proc(tx: ^Tx, path: string) -> Error {
	if tx.db == nil {
		return .TX_CLOSED
	}
	f, oerr := os.open(path, os.O_RDWR | os.O_CREATE | os.O_TRUNC, os.Permissions { .Read_User, .Write_User })
	if oerr != nil {
		return .INTERNAL
	}
	defer os.close(f)
	cb := tx_copy_file_cb { f = f }
	return tx_copy(tx, tx_copy_file_emit, rawptr(&cb))
}

// tx_copy writes the entire database to the writer callback. The writer
// receives two meta pages followed by the data pages in 32 KiB chunks.
tx_copy :: proc(
	tx: ^Tx,
	write_fn: proc(data: []u8, user_data: rawptr) -> Error,
	user_data: rawptr,
) -> Error {
	if tx.db == nil {
		return .TX_CLOSED
	}
	buf, aerr := make([]u8, tx.db.page_size)
	if aerr != nil {
		return .NO_MEMORY
	}
	defer delete(buf)
	p := transmute(^Page)(rawptr(&buf[0]))
	dest := slice.bytes_from_ptr(page_meta(p), META_SIZE)
	p.id = 0
	p.flags = META_PAGE_FLAG
	m := tx.meta^
	m.checksum = meta_sum64(&m)
	meta_encode(m, dest, 0)
	werr := write_fn(buf[:], user_data)
	if werr != .NONE {
		return werr
	}
	p.id = 1
	m.txid = m.txid - 1
	m.checksum = meta_sum64(&m)
	meta_encode(m, dest, 0)
	werr = write_fn(buf[:], user_data)
	if werr != .NONE {
		return werr
	}
	data_off := i64(tx.db.page_size) * 2
	data_size := tx_size(tx) - data_off
	for data_size > 0 {
		sz := data_size
		if sz > 32768 {
			sz = 32768
		}
		tmp, aerr := make([]u8, int(sz))
		if aerr != nil {
			return .NO_MEMORY
		}
		n, rerr := os.read_at(tx.db.file, tmp, data_off)
		if rerr != nil || n != int(sz) {
			delete(tmp)
			return .INTERNAL
		}
		werr = write_fn(tmp[:], user_data)
		delete(tmp)
		if werr != .NONE {
			return werr
		}
		data_off = data_off + i64(sz)
		data_size = data_size - i64(sz)
	}
	return .NONE
}
