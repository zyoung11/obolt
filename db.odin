package obolt

import "base:runtime"
import "core:os"
import "core:slice"
import "core:sync"
import "core:thread"
import "core:time"

// MAX_MAP_SIZE is the largest mmap size on 64-bit platforms.
MAX_MAP_SIZE :: 0xFFFFFFFFFFFF

// MAX_ALLOC_SIZE is the maximum write chunk size on 64-bit platforms.
MAX_ALLOC_SIZE :: 0x7FFFFFFF

// Options configures db_open, mirroring bbolt's Options fields.
Options :: struct {
	timeout:           time.Duration,
	no_sync:           bool,
	no_freelist_sync:  bool,
	preload_freelist:  bool,
	freelist_type:     Freelist_Type,
	read_only:         bool,
	mmap_flags:        u32,
	initial_mmap_size: i64,
	page_size:         i64,
	max_size:          i64,
	no_grow_sync:      bool,
	alloc_size:        i64,
	mlock:             bool,
	max_batch_size:    int,
	max_batch_delay:   time.Duration,
	logger:            Logger,
	no_statistics:     bool,
	strict_mode:       bool,
}

// default_options returns the options used when nil options are passed,
// mirroring bbolt's DefaultOptions.
default_options :: #force_inline proc "contextless" () -> Options {
	return Options{}
}

// Failpoint names the injected fault selected by the BBOLT_FAILPOINT
// environment variable. The names mirror the gofail injection points of
// bbolt. The default .None keeps normal operation free of injection.
Failpoint :: enum {
	None,
	Map_Error,
	Resize_File_Error,
	Lack_Of_Disk_Space,
	Before_Sync_Data_Pages,
	Before_Write_Meta_Error,
	Before_Sync_Meta_Page,
}

// failpoint_from_string parses the environment value into a Failpoint.
failpoint_from_string :: proc "contextless" (s: string) -> Failpoint {
	if s == "mapError" {
		return .Map_Error
	}
	if s == "resizeFileError" {
		return .Resize_File_Error
	}
	if s == "lackOfDiskSpace" {
		return .Lack_Of_Disk_Space
	}
	if s == "beforeSyncDataPages" {
		return .Before_Sync_Data_Pages
	}
	if s == "beforeWriteMetaError" {
		return .Before_Write_Meta_Error
	}
	if s == "beforeSyncMetaPage" {
		return .Before_Sync_Meta_Page
	}
	return .None
}

// DB is a collection of buckets persisted to a file on disk.
DB :: struct {
	strict_mode:      bool,
	no_sync:          bool,
	no_freelist_sync: bool,
	preload_freelist: bool,
	freelist_type:    Freelist_Type,
	no_grow_sync:     bool,
	mmap_flags:       u32,
	max_batch_size:   int,
	max_batch_delay:  time.Duration,
	alloc_size:       i64,
	max_size:         i64,
	mlock:            bool,
	logger:           Logger,
	path:             string,
	file:             ^os.File,
	region:           Mmap_Region,
	meta0:            ^Meta,
	meta1:            ^Meta,
	page_size:        i64,
	opened:           bool,
	rwtx:             ^Tx,
	stats:            ^Stats,
	freelist:         ^Freelist,
	freelist_loaded:  bool,
	txs:              [dynamic]^Tx,
	batch:            ^Batch,
	batch_quit:       bool,
	batch_threads:    [dynamic]^thread.Thread,
	batch_mu:         sync.Mutex,
	rwlock:           sync.Atomic_Mutex,
	metalock:         sync.Atomic_Mutex,
	mmaplock:         sync.Atomic_RW_Mutex,
	statlock:         sync.Atomic_RW_Mutex,
	read_only:        bool,
	failpoint:        Failpoint,
}

// db_logger returns the database logger, discarding when unset.
db_logger :: #force_inline proc "contextless" (db: ^DB) -> Logger {
	if db == nil || db.logger.write == nil {
		return Logger{}
	}
	return db.logger
}

// db_page retrieves a page reference from the mmap.
db_page :: #force_inline proc "contextless" (db: ^DB, id: Pgid) -> ^Page {
	pos := u64(id) * u64(db.page_size)
	return transmute(^Page)(rawptr(cast(uintptr)(db.region.data) + cast(uintptr)(pos)))
}

// db_meta returns the meta page reference with the highest valid txid.
db_meta :: proc(db: ^DB) -> ^Meta {
	meta_a := db.meta0
	meta_b := db.meta1
	if db.meta1.txid > db.meta0.txid {
		meta_a = db.meta1
		meta_b = db.meta0
	}
	if meta_validate(meta_a) == .NONE {
		return meta_a
	}
	if meta_validate(meta_b) == .NONE {
		return meta_b
	}
	panic("db_meta: invalid meta pages")
}

// db_has_synced_freelist reports whether the freelist page is on disk.
db_has_synced_freelist :: #force_inline proc(db: ^DB) -> bool {
	return db_meta(db).freelist != PGID_NO_FREELIST
}

// db_is_windows reports whether the build targets Windows.
db_is_windows :: #force_inline proc "contextless" () -> bool {
	return ODIN_OS == .Windows
}

// db_reachable_pages scans the whole database from the root bucket and
// records every reachable page, mirroring the scan part of bbolt's
// freepages.
db_reachable_pages :: proc(db: ^DB) -> (reachable: map[Pgid]^Page, err: Error) {
	tx, terr := db_begin(db, false)
	if terr != .NONE {
		return nil, terr
	}
	defer tx_rollback(tx)

	reachable = make(map[Pgid]^Page)
	tx_collect_reachable(tx.root, &reachable)
	return reachable, .NONE
}

// tx_collect_reachable walks a bucket tree and records every reachable page
// id with its overflow range into the map. It descends through the bucket
// headers stored on leaf pages instead of the bucket cache, so nested buckets
// stay reachable when the transaction has not opened them.
tx_collect_reachable :: proc(b: ^Bucket, reachable: ^map[Pgid]^Page) {
	tx_collect_reachable_root(b.tx, bucket_root_page(b), reachable)
}

// tx_collect_reachable_root records the bucket tree rooted at pgidnum. An
// inline bucket has root 0 and returns without recording anything.
tx_collect_reachable_root :: proc(tx: ^Tx, pgidnum: Pgid, reachable: ^map[Pgid]^Page) {
	if pgidnum == 0 {
		return
	}
	tx_collect_reachable_page(tx, pgidnum, reachable)
}

// tx_collect_reachable_page records the page tree rooted at pgidnum and
// follows branch children and nested bucket headers.
tx_collect_reachable_page :: proc(tx: ^Tx, pgidnum: Pgid, reachable: ^map[Pgid]^Page) {
	p := tx_page(tx, pgidnum)
	for i in 0 ..< int(p.overflow) + 1 {
		reachable^[p.id + Pgid(i)] = p
	}
	if page_is_branch_page(p) {
		for i in 0 ..< int(p.count) {
			elem := page_branch_element(p, u16(i))
			tx_collect_reachable_root(tx, elem.pgid, reachable)
		}
		return
	}
	if !page_is_leaf_page(p) {
		return
	}
	for i in 0 ..< int(p.count) {
		elem := page_leaf_element(p, u16(i))
		if !leaf_element_is_bucket_entry(elem) {
			continue
		}
		child_root := bucket_entry_child_root(leaf_element_value(elem))
		tx_collect_reachable_root(tx, child_root, reachable)
	}
}

// db_file_size returns the data file size in bytes.
db_file_size :: proc(db: ^DB) -> (sz: i64, err: Error) {
	stat, serr := os.fstat(db.file, context.allocator)
	if serr != nil {
		return 0, .INTERNAL
	}
	size := i64(stat.size)
	if size < db.page_size * 2 {
		return 0, .INTERNAL
	}
	return size, .NONE
}

// db_mmap_size determines the mmap size for a given size. The minimum size
// is 32KB and doubles until it reaches 1GB, then grows by 1GB steps.
db_mmap_size :: proc "contextless" (db: ^DB, size: i64) -> (sz: i64, err: Error) {
	for i in 15 ..< 31 {
		if size <= (i64(1) << u64(i)) {
			return i64(1) << u64(i), .NONE
		}
	}
	if size > MAX_MAP_SIZE {
		return 0, .INTERNAL
	}
	sz = size
	if remainder := sz % MAX_MMAP_STEP; remainder > 0 {
		sz = sz + (MAX_MMAP_STEP - remainder)
	}
	page_size := db.page_size
	if (sz % page_size) != 0 {
		sz = ((sz / page_size) + 1) * page_size
	}
	if sz > MAX_MAP_SIZE {
		sz = MAX_MAP_SIZE
	}
	return sz, .NONE
}

// db_grow_size computes the new file size given mmap and grow sizes.
db_grow_size :: #force_inline proc "contextless" (db: ^DB, mmap_size: i64, grow_size: i64) -> i64 {
	if mmap_size <= db.alloc_size {
		return mmap_size
	}
	return grow_size + db.alloc_size
}

// db_munmap unmaps the data file and invalidates meta references.
db_munmap :: proc(db: ^DB) -> Error {
	defer db_invalidate(db)
	err := mmap_unmap(&db.region)
	if err != .NONE {
		logger_logf(db_logger(db), .Error, "munmap failed, datasz: {}", db.region.size)
		return err
	}
	return .NONE
}

// db_invalidate clears all mmap-derived references.
db_invalidate :: #force_inline proc "contextless" (db: ^DB) {
	db.region = mmap_empty()
	db.meta0 = nil
	db.meta1 = nil
}

// db_mmap memory-maps the data file and initializes the meta references.
db_mmap :: proc(db: ^DB, minsz: i64) -> Error {
	sync.atomic_rw_mutex_lock(&db.mmaplock)
	defer sync.atomic_rw_mutex_unlock(&db.mmaplock)

	lg := db_logger(db)

	file_size, err := db_file_size(db)
	if err != .NONE {
		logger_logf(lg, .Error, "getting file size failed")
		return err
	}
	size := file_size
	if size < minsz {
		size = minsz
	}
	size, err = db_mmap_size(db, size)
	if err != .NONE {
		logger_logf(lg, .Error, "getting map size failed")
		return err
	}

	if db.max_size > 0 && size > db.max_size {
		if size > file_size && db_is_windows() {
			logger_logf(
				lg,
				.Error,
				"maximum db size reached, size: {}, db.max_size: {}",
				size,
				db.max_size,
			)
			return .MAX_SIZE_REACHED
		}
	}

	if db.mlock {
		err = mmap_munlock(&db.region, u64(file_size))
		if err != .NONE {
			return err
		}
	}

	if db.rwtx != nil {
		bucket_dereference(db.rwtx.root)
	}

	err = db_munmap(db)
	if err != .NONE {
		return err
	}

	if db.failpoint == .Map_Error {
		return .FAILPOINT
	}
	region, merr := mmap_map(db.file, u64(size), db.mmap_flags, !db.read_only)
	if merr != .NONE {
		logger_logf(lg, .Error, "mmap failed, size: {}", size)
		return merr
	}
	db.region = region

	if db.mlock {
		err = mmap_mlock(&db.region, u64(file_size))
		if err != .NONE {
			_ = db_munmap(db)
			return err
		}
	}

	db.meta0 = page_meta(db_page(db, 0))
	db.meta1 = page_meta(db_page(db, 1))

	err0 := meta_validate(db.meta0)
	err1 := meta_validate(db.meta1)
	if err0 != .NONE && err1 != .NONE {
		logger_logf(lg, .Error, "both meta pages are invalid")
		return err0
	}

	return .NONE
}

// db_get_page_size reads the page size from the meta pages.
db_get_page_size :: proc(db: ^DB) -> (page_size: i64, err: Error) {
	meta0_can_read, ok0, sz0 := db_get_page_size_from_first_meta(db)
	if ok0 {
		return sz0, .NONE
	}
	meta1_can_read, ok1, sz1 := db_get_page_size_from_second_meta(db)
	if ok1 {
		return sz1, .NONE
	}
	if meta0_can_read || meta1_can_read {
		return db.page_size, .NONE
	}
	return 0, .INVALID
}

// db_get_page_size_from_first_meta reads the page size from page 0.
db_get_page_size_from_first_meta :: proc(db: ^DB) -> (can_read: bool, ok: bool, page_size: i64) {
	buf := make([]u8, 0x1000)
	n, rerr := os.read_at(db.file, buf, 0)
	if rerr == nil && n == len(buf) {
		can_read = true
		p := transmute(^Page)(rawptr(&buf[0]))
		m := transmute(^Meta)(page_meta(p))
		if meta_validate(m) == .NONE {
			page_size = i64(m.page_size)
			delete(buf)
			return can_read, true, page_size
		}
	}
	delete(buf)
	return can_read, false, 0
}

// db_get_page_size_from_second_meta reads the page size from page 1 by
// trying every possible page size from 1KB to 16MB.
db_get_page_size_from_second_meta :: proc(db: ^DB) -> (can_read: bool, ok: bool, page_size: i64) {
	stat, serr := os.fstat(db.file, context.allocator)
	if serr != nil {
		return false, false, 0
	}
	file_size := i64(stat.size)
	buf := make([]u8, 0x1000)
	for i in 0 ..< 15 {
		pos: i64 = 1024 << u64(i)
		if pos >= file_size - 1024 {
			break
		}
		n, rerr := os.read_at(db.file, buf, pos)
		full := rerr == nil && n == len(buf)
		short_eof := n < len(buf) && pos + i64(n) == file_size
		if full || short_eof {
			can_read = true
			p := transmute(^Page)(rawptr(&buf[0]))
			m := transmute(^Meta)(page_meta(p))
			if meta_validate(m) == .NONE {
				delete(buf)
				return true, true, i64(m.page_size)
			}
		}
	}
	delete(buf)
	return false, false, 0
}

// db_init creates a new database file and initializes its meta pages.
db_init :: proc(db: ^DB) -> Error {
	buf := make([]u8, db.page_size * 4)
	if buf == nil {
		return .NO_MEMORY
	}
	for i in 0 ..< 2 {
		p := transmute(^Page)(rawptr(
				cast(uintptr)(raw_data(buf)) + cast(uintptr)(u64(i) * u64(db.page_size)),
			))
		p.id = Pgid(i)
		p.flags = META_PAGE_FLAG
		m := transmute(^Meta)(page_meta(p))
		m.magic = MAGIC
		m.version = FORMAT_VERSION
		m.page_size = u32(db.page_size)
		m.freelist = 2
		m.root.root = 3
		m.root.sequence = 0
		m.pgid = 4
		m.txid = Txid(i)
		m.checksum = meta_sum64(m)
	}
	fp := transmute(^Page)(rawptr(
			cast(uintptr)(raw_data(buf)) + cast(uintptr)(2 * u64(db.page_size)),
		))
	fp.id = 2
	fp.flags = FREELIST_PAGE_FLAG
	fp.count = 0
	lp := transmute(^Page)(rawptr(
			cast(uintptr)(raw_data(buf)) + cast(uintptr)(3 * u64(db.page_size)),
		))
	lp.id = 3
	lp.flags = LEAF_PAGE_FLAG
	lp.count = 0

	n, werr := os.write_at(db.file, buf, 0)
	if werr != nil || n != len(buf) {
		delete(buf)
		logger_logf(db_logger(db), .Error, "writeAt failed in db_init")
		return .INTERNAL
	}
	serr := file_fdatasync(db.file)
	delete(buf)
	if serr != .NONE {
		logger_logf(db_logger(db), .Error, "fdatasync failed in db_init")
		return serr
	}
	return .NONE
}

// db_load_freelist reads the freelist, or reconstructs it by scanning.
db_load_freelist :: proc(db: ^DB) -> Error {
	if db.freelist_loaded {
		return .NONE
	}
	db.freelist_loaded = true
	f, err := new_freelist(db.freelist_type)
	if err != .NONE {
		return err
	}
	db.freelist = f
	if !db_has_synced_freelist(db) {
		free_ids, ferr := db_scan_freepages(db)
		if ferr != .NONE {
			return ferr
		}
		serr := freelist_no_sync_reload(f, free_ids)
		if serr != .NONE {
			return serr
		}
	} else {
		rerr := freelist_read(f, db_page(db, db_meta(db).freelist))
		if rerr != .NONE {
			return rerr
		}
	}
	if db.stats != nil {
		db.stats.free_page_n = freelist_count(f)
	}
	return .NONE
}

// db_scan_freepages scans the database and returns the ids of pages that
// are not reachable, mirroring bbolt's freepages.
db_scan_freepages :: proc(db: ^DB) -> (free: []Pgid, err: Error) {
	reachable, serr := db_reachable_pages(db)
	if serr != .NONE {
		return nil, serr
	}
	ids: [dynamic]Pgid
	ids.allocator = context.allocator
	for i := Pgid(2); i < db_meta(db).pgid; i += 1 {
		if !(i in reachable) {
			append(&ids, i)
		}
	}
	free = ids[:]
	return free, .NONE
}

// db_grow grows the data file to the given size. The file resize and its
// resizeFileError injection point run on non-Windows only, mirroring bbolt
// where Windows extends the file at mmap time instead.
db_grow :: proc(db: ^DB, sz: i64) -> Error {
	lg := db_logger(db)
	file_size, err := db_file_size(db)
	if err != .NONE {
		logger_logf(lg, .Error, "getting file size failed")
		return err
	}
	if sz <= file_size {
		return .NONE
	}

	new_sz := db_grow_size(db, i64(db.region.size), sz)

	if !db.no_grow_sync && !db.read_only {
		if !db_is_windows() {
			if db.failpoint == .Resize_File_Error {
				return .FAILPOINT
			}
			terr := os.truncate(db.file, new_sz)
			if terr != nil {
				logger_logf(lg, .Error, "truncating file failed, size: {}", new_sz)
				return .INTERNAL
			}
		}
		serr := os.sync(db.file)
		if serr != nil {
			logger_logf(lg, .Error, "syncing file failed")
			return .INTERNAL
		}
		if db.mlock {
			uerr := mmap_munlock(&db.region, u64(file_size))
			if uerr != .NONE {
				return uerr
			}
			lerr := mmap_mlock(&db.region, u64(new_sz))
			if lerr != .NONE {
				return lerr
			}
		}
	}
	return .NONE
}

// db_allocate returns a contiguous block of pages starting at a given page.
db_allocate :: proc(db: ^DB, txid: Txid, count: int) -> (^Page, Error) {
	buf, aerr := make([]u8, count * int(db.page_size))
	if aerr != nil {
		return nil, .NO_MEMORY
	}
	p := transmute(^Page)(rawptr(&buf[0]))
	p.overflow = u32(count - 1)

	pid, ferr := freelist_allocate(db.freelist, txid, count)
	if ferr != .NONE {
		runtime.mem_free(rawptr(&buf[0]), context.allocator)
		return nil, ferr
	}
	p.id = pid
	if p.id != 0 {
		return p, .NONE
	}

	p.id = db.rwtx.meta.pgid
	minsz := (i64(u64(p.id) + u64(count)) + 1) * db.page_size
	if db.max_size > 0 {
		next_alloc_size := minsz
		next_mmap_size, merr := db_mmap_size(db, minsz)
		if merr != .NONE {
			runtime.mem_free(rawptr(&buf[0]), context.allocator)
			return nil, .INTERNAL
		}
		if db_is_windows() {
			next_alloc_size = next_mmap_size
		} else {
			next_alloc_size = db_grow_size(db, next_mmap_size, next_alloc_size)
		}
		if next_alloc_size > db.max_size {
			runtime.mem_free(rawptr(&buf[0]), context.allocator)
			logger_logf(db_logger(db), .Error, "maximum db size reached")
			return nil, .MAX_SIZE_REACHED
		}
	}
	if minsz >= i64(db.region.size) {
		merr := db_mmap(db, minsz)
		if merr != .NONE {
			runtime.mem_free(rawptr(&buf[0]), context.allocator)
			return nil, merr
		}
	}

	cur_pgid := db.rwtx.meta.pgid
	db.rwtx.meta.pgid = cur_pgid + Pgid(count)

	return p, .NONE
}

// db_write_at writes a buffer to the data file at an offset.
db_write_at :: proc(db: ^DB, b: []u8, off: i64) -> Error {
	n, werr := os.write_at(db.file, b, off)
	if werr != nil || n != len(b) {
		logger_logf(db_logger(db), .Error, "writeAt failed, offset: {}", off)
		return .INTERNAL
	}
	return .NONE
}

// db_open creates or opens a database at the given path.
db_open :: proc(path: string, mode: os.Permissions, options: ^Options) -> (^DB, Error) {
	opts := default_options()
	if options != nil {
		opts = options^
	}

	db, aerr := new(DB)
	if aerr != nil {
		return nil, .NO_MEMORY
	}
	db.txs.allocator = context.allocator
	db.batch_threads.allocator = context.allocator
	db.opened = true
	db.no_sync = opts.no_sync
	db.no_grow_sync = opts.no_grow_sync
	db.mmap_flags = opts.mmap_flags
	db.no_freelist_sync = opts.no_freelist_sync
	db.preload_freelist = opts.preload_freelist
	db.freelist_type = opts.freelist_type
	db.mlock = opts.mlock
	db.max_size = opts.max_size
	db.strict_mode = opts.strict_mode
	fp_buf: [64]u8
	fp := os.get_env_buf(fp_buf[:], "BBOLT_FAILPOINT")
	db.failpoint = failpoint_from_string(fp)
	db.max_batch_size = DEFAULT_MAX_BATCH_SIZE
	if opts.max_batch_size > 0 {
		db.max_batch_size = opts.max_batch_size
	}
	db.max_batch_delay = DEFAULT_MAX_BATCH_DELAY
	if opts.max_batch_delay > 0 {
		db.max_batch_delay = opts.max_batch_delay
	}
	db.alloc_size = DEFAULT_ALLOC_SIZE
	if opts.alloc_size > 0 {
		db.alloc_size = opts.alloc_size
	}

	if !opts.no_statistics {
		db.stats, aerr = new(Stats)
		if aerr != nil {
			runtime.mem_free(rawptr(db), context.allocator)
			return nil, .NO_MEMORY
		}
	}
	db.logger = opts.logger

	lg := db_logger(db)
	logger_logf(lg, .Info, "Opening db file ({})", path)

	flags := os.O_RDWR
	if opts.read_only {
		flags = os.O_RDONLY
		db.read_only = true
	} else {
		db.preload_freelist = true
		flags = flags + os.O_CREATE
	}

	f, oerr := os.open(path, flags, mode)
	if f == nil {
		logger_logf(lg, .Error, "failed to open db file ({}): {}", path, oerr)
		runtime.mem_free(rawptr(db), context.allocator)
		return nil, platform_open_error(oerr)
	}
	db.file = f
	db.path = path

	err := file_flock(f, !db.read_only, opts.timeout)
	if err != .NONE {
		_ = db_close(db)
		logger_logf(lg, .Error, "failed to lock db file ({})", path)
		return nil, err
	}
	db.page_size = opts.page_size
	if db.page_size == 0 {
		db.page_size = posix_page_size()
	}

	stat, serr := os.fstat(f, context.allocator)
	if serr != nil {
		_ = db_close(db)
		return nil, .INTERNAL
	}
	if i64(stat.size) == 0 {
		if ierr := db_init(db); ierr != .NONE {
			_ = db_close(db)
			return nil, ierr
		}
	} else {
		page_size, perr := db_get_page_size(db)
		if perr != .NONE {
			_ = db_close(db)
			return nil, perr
		}
		db.page_size = page_size
	}

	merr := db_mmap(db, opts.initial_mmap_size)
	if merr != .NONE {
		_ = db_close(db)
		return nil, merr
	}

	if db.preload_freelist {
		ferr := db_load_freelist(db)
		if ferr != .NONE {
			_ = db_close(db)
			return nil, ferr
		}
	}

	if db.read_only {
		logger_logf(lg, .Info, "Opening bbolt db ({}) successfully", path)
		return db, .NONE
	}

	if !db.no_freelist_sync && !db_has_synced_freelist(db) {
		tx, terr := db_begin(db, true)
		if tx != nil {
			terr = tx_commit(tx)
		}
		if terr != .NONE {
			logger_logf(lg, .Error, "starting readwrite transaction failed")
			_ = db_close(db)
			return nil, terr
		}
	}

	logger_logf(lg, .Info, "Opening bbolt db ({}) successfully", path)
	return db, .NONE
}

// db_close releases all database resources.
db_close :: proc(db: ^DB) -> Error {
	db_batch_quiesce(db)

	sync.atomic_mutex_lock(&db.rwlock)
	sync.atomic_mutex_lock(&db.metalock)
	sync.atomic_rw_mutex_lock(&db.mmaplock)

	was_open := db.opened
	err := db_close_internal(db)

	sync.atomic_rw_mutex_unlock(&db.mmaplock)
	sync.atomic_mutex_unlock(&db.metalock)
	sync.atomic_mutex_unlock(&db.rwlock)

	if was_open {
		runtime.mem_free(rawptr(db), context.allocator)
	}
	return err
}

// db_close_internal closes the database without taking locks. The caller
// frees the DB struct after releasing the locks, because closing the
// database unlocks its own mutexes.
db_close_internal :: proc(db: ^DB) -> Error {
	if !db.opened {
		return .NONE
	}
	db.opened = false
	if db.freelist != nil {
		freelist_close(db.freelist)
		db.freelist = nil
	}

	err := db_munmap(db)

	if db.file != nil {
		if !db.read_only {
			ferr := file_funlock(db.file)
			if ferr != .NONE && err == .NONE {
				err = ferr
			}
		}
		cerr := os.close(db.file)
		if cerr != nil && err == .NONE {
			err = .INTERNAL
		}
		db.file = nil
	}

	db.path = ""
	for t in db.txs {
		tx_release(t)
		runtime.mem_free(rawptr(t), context.allocator)
	}
	delete(db.txs)
	if db.stats != nil {
		runtime.mem_free(rawptr(db.stats), context.allocator)
		db.stats = nil
	}
	return err
}

// db_begin starts a new transaction.
db_begin :: proc(db: ^DB, writable: bool) -> (^Tx, Error) {
	if writable {
		return db_begin_rw_tx(db)
	}
	return db_begin_tx(db)
}

// db_begin_tx starts a read-only transaction.
db_begin_tx :: proc(db: ^DB) -> (^Tx, Error) {
	sync.atomic_mutex_lock(&db.metalock)
	sync.atomic_rw_mutex_shared_lock(&db.mmaplock)

	if !db.opened {
		sync.atomic_rw_mutex_shared_unlock(&db.mmaplock)
		sync.atomic_mutex_unlock(&db.metalock)
		return nil, .DATABASE_NOT_OPEN
	}
	if db.region.data == nil {
		sync.atomic_rw_mutex_shared_unlock(&db.mmaplock)
		sync.atomic_mutex_unlock(&db.metalock)
		return nil, .INVALID_MAPPING
	}

	t, aerr := new(Tx)
	if aerr != nil {
		sync.atomic_rw_mutex_shared_unlock(&db.mmaplock)
		sync.atomic_mutex_unlock(&db.metalock)
		return nil, .NO_MEMORY
	}
	t_err := tx_init(t, db, false)
	if t_err != .NONE {
		runtime.mem_free(rawptr(t), context.allocator)
		sync.atomic_rw_mutex_shared_unlock(&db.mmaplock)
		sync.atomic_mutex_unlock(&db.metalock)
		return nil, t_err
	}
	tx_track(db, t)

	if db.freelist != nil {
		freelist_add_readonly_txid(db.freelist, t.meta.txid)
	}

	sync.atomic_mutex_unlock(&db.metalock)

	if db.stats != nil {
		sync.atomic_rw_mutex_lock(&db.statlock)
		db.stats.tx_n = db.stats.tx_n + 1
		db.stats.open_tx_n = db.stats.open_tx_n + 1
		sync.atomic_rw_mutex_unlock(&db.statlock)
	}

	return t, .NONE
}

// db_begin_rw_tx starts a writable transaction.
db_begin_rw_tx :: proc(db: ^DB) -> (^Tx, Error) {
	if db.read_only {
		return nil, .DATABASE_READ_ONLY
	}

	sync.atomic_mutex_lock(&db.rwlock)
	sync.atomic_mutex_lock(&db.metalock)
	defer sync.atomic_mutex_unlock(&db.metalock)

	if !db.opened {
		sync.atomic_mutex_unlock(&db.rwlock)
		return nil, .DATABASE_NOT_OPEN
	}
	if db.region.data == nil {
		sync.atomic_mutex_unlock(&db.rwlock)
		return nil, .INVALID_MAPPING
	}

	t, aerr := new(Tx)
	if aerr != nil {
		sync.atomic_mutex_unlock(&db.rwlock)
		return nil, .NO_MEMORY
	}
	t.writable = true
	t_err := tx_init(t, db, true)
	if t_err != .NONE {
		runtime.mem_free(rawptr(t), context.allocator)
		sync.atomic_mutex_unlock(&db.rwlock)
		return nil, t_err
	}
	tx_track(db, t)
	db.rwtx = t
	ferr := freelist_release_pending_pages(db.freelist)
	if ferr != .NONE {
		sync.atomic_mutex_unlock(&db.rwlock)
		return nil, ferr
	}
	return t, .NONE
}

// db_remove_tx removes a read-only transaction from the database.
db_remove_tx :: proc(db: ^DB, tx: ^Tx) {
	sync.atomic_rw_mutex_shared_unlock(&db.mmaplock)

	sync.atomic_mutex_lock(&db.metalock)
	if db.freelist != nil {
		freelist_remove_readonly_txid(db.freelist, tx.meta.txid)
	}
	sync.atomic_mutex_unlock(&db.metalock)

	if db.stats != nil {
		sync.atomic_rw_mutex_lock(&db.statlock)
		db.stats.open_tx_n = db.stats.open_tx_n - 1
		tx_stats_add(&db.stats.tx_stats, tx.stats)
		sync.atomic_rw_mutex_unlock(&db.statlock)
	}
}

// db_sync executes fdatasync against the database file handle.
db_sync :: proc(db: ^DB) -> Error {
	logger_logf(db_logger(db), .Debug, "Syncing bbolt db ({})", db.path)
	return file_fdatasync(db.file)
}

// db_path returns the path of the open database file.
db_path :: #force_inline proc "contextless" (db: ^DB) -> string {
	return db.path
}

// db_is_read_only reports whether the database is read-only.
db_is_read_only :: #force_inline proc "contextless" (db: ^DB) -> bool {
	return db.read_only
}

// db_stats returns a snapshot of database-wide statistics, mirroring
// DB.Stats.
db_stats :: proc(db: ^DB) -> Stats {
	s: Stats
	if db.stats != nil {
		sync.atomic_rw_mutex_lock(&db.statlock)
		s = db.stats^
		sync.atomic_rw_mutex_unlock(&db.statlock)
	}
	return s
}

// db_update executes fn within a read-write managed transaction.
db_update :: proc(db: ^DB, fn: tx_proc, user_data: rawptr) -> Error {
	t, err := db_begin(db, true)
	if err != .NONE {
		return err
	}
	t.managed = true
	ferr := fn(t, user_data)
	t.managed = false
	if ferr != .NONE {
		_ = tx_rollback(t)
		tx_free(t)
		return ferr
	}
	cerr := tx_commit(t)
	tx_free(t)
	return cerr
}

// db_view executes fn within a managed read-only transaction.
db_view :: proc(db: ^DB, fn: tx_proc, user_data: rawptr) -> Error {
	t, err := db_begin(db, false)
	if err != .NONE {
		return err
	}
	t.managed = true
	ferr := fn(t, user_data)
	t.managed = false
	if ferr != .NONE {
		_ = tx_rollback(t)
		tx_free(t)
		return ferr
	}
	_ = tx_rollback(t)
	tx_free(t)
	return .NONE
}

// tx_free releases the Tx struct of a managed transaction. Managed wrappers
// own the struct they create, so they release it once the transaction is
// committed or rolled back. A manually started transaction stays allocated
// until the database closes, which keeps a second commit or rollback
// reporting TX_CLOSED.
tx_free :: proc(tx: ^Tx) {
	if tx == nil {
		return
	}
	tx_release(tx)
	runtime.mem_free(rawptr(tx), context.allocator)
}

// tx_track records a transaction in the open transaction list of the database.
// The database owns every transaction it hands out, so tx_close releases the
// Tx struct when the transaction commits or rolls back.
tx_track :: proc(db: ^DB, tx: ^Tx) {
	tx.slot = len(db.txs)
	tx.tracked = true
	append(&db.txs, tx)
}

// tx_detach removes a transaction from the open transaction list. It runs in
// constant time by swapping the last entry into the removed slot.
tx_detach :: proc(db: ^DB, tx: ^Tx) {
	if tx == nil || !tx.tracked {
		return
	}
	sync.atomic_mutex_lock(&db.metalock)
	slot := tx.slot
	last := len(db.txs) - 1
	if slot < last {
		moved := db.txs[last]
		db.txs[slot] = moved
		moved.slot = slot
	}
	db.txs[last], db.txs[slot] = db.txs[slot], db.txs[last]
	pop(&db.txs)
	tx.tracked = false
	sync.atomic_mutex_unlock(&db.metalock)
}

// tx_proc is the callback signature for managed transactions.
tx_proc :: proc(tx: ^Tx, user_data: rawptr) -> Error
