package obolt

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:time"

// C_Slice mirrors obolt_slice in obolt.h: a borrowed byte range.
C_Slice :: struct {
	data: rawptr,
	len:  uint,
}

// C_KV mirrors obolt_kv in obolt.h: one key and its value.
C_KV :: struct {
	key:   C_Slice,
	value: C_Slice,
}

// C_Tx_Stats mirrors obolt_tx_stats in obolt.h.
C_Tx_Stats :: struct {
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

// C_Stats mirrors obolt_stats in obolt.h.
C_Stats :: struct {
	tx_stats:       C_Tx_Stats,
	free_page_n:    i64,
	pending_page_n: i64,
	free_alloc:     i64,
	freelist_inuse: i64,
	tx_n:           i64,
	open_tx_n:      i64,
}

// C_Info mirrors obolt_info in obolt.h.
C_Info :: struct {
	data:      rawptr,
	page_size: i64,
}

// C_Options mirrors obolt_options in obolt.h. All-zero fields select defaults.
C_Options :: struct {
	timeout_ns:         i64,
	no_sync:            i32,
	no_freelist_sync:   i32,
	preload_freelist:   i32,
	freelist_type:      i32,
	read_only:          i32,
	mmap_flags:         u32,
	initial_mmap_size:  i64,
	page_size:          i64,
	max_size:           i64,
	no_grow_sync:       i32,
	alloc_size:         i64,
	mlock:              i32,
	max_batch_size:     i32,
	max_batch_delay_ns: i64,
	log_fn:             proc "c" (user_data: rawptr, level: i32, msg: rawptr, msg_len: uint),
	log_user_data:      rawptr,
	no_statistics:      i32,
	strict_mode:        i32,
}

// C_Tx_Pair binds a C callback and its user data for transaction procs.
C_Tx_Pair :: struct {
	fn:        proc "c" (tx: rawptr, user_data: rawptr) -> i32,
	user_data: rawptr,
}

// C_KV_Pair binds a C callback and its user data for key/value procs.
C_KV_Pair :: struct {
	fn:        proc "c" (key: C_Slice, value: C_Slice, user_data: rawptr) -> i32,
	user_data: rawptr,
}

// C_Key_Pair binds a C callback and its user data for key-only procs.
C_Key_Pair :: struct {
	fn:        proc "c" (key: C_Slice, user_data: rawptr) -> i32,
	user_data: rawptr,
}

// C_Bucket_Pair binds a C callback and its user data for bucket procs.
C_Bucket_Pair :: struct {
	fn:        proc "c" (name: C_Slice, bucket: rawptr, user_data: rawptr) -> i32,
	user_data: rawptr,
}

// C_Write_Pair binds a C callback and its user data for stream write procs.
C_Write_Pair :: struct {
	fn:        proc "c" (data: rawptr, len: uint, user_data: rawptr) -> i32,
	user_data: rawptr,
}

// C_Log_Pair binds a C callback and its user data for the logger. It is
// allocated by the C API entry points and freed by obolt_db_close.
C_Log_Pair :: struct {
	fn:        proc "c" (user_data: rawptr, level: i32, msg: rawptr, msg_len: uint),
	user_data: rawptr,
}

// ffi_bytes borrows a byte range from a C pointer and length pair.
ffi_bytes :: proc(p: rawptr, n: uint) -> []u8 {
	if p == nil || n == 0 {
		return nil
	}
	return (cast([^]u8)p)[:int(n)]
}

// ffi_slice wraps an Odin byte slice as a C borrowed slice. The data
// pointer stays non-nil for zero-length values that back onto a page or
// node, so callers can tell them apart from missing keys.
ffi_slice :: proc(s: []u8) -> C_Slice {
	p := raw_data(s)
	if p == nil {
		return C_Slice{}
	}
	return C_Slice{data = rawptr(p), len = uint(len(s))}
}

// ffi_kv wraps one key and value pair as a C pair.
ffi_kv :: proc(k: []u8, v: []u8) -> C_KV {
	return C_KV{key = ffi_slice(k), value = ffi_slice(v)}
}

// ffi_err converts an Error into a plain C error code.
ffi_err :: proc(err: Error) -> i32 {
	return i32(err)
}

// ffi_tx_adapter forwards one C transaction callback into the Odin API.
ffi_tx_adapter :: proc(tx: ^Tx, user_data: rawptr) -> Error {
	pair := (^C_Tx_Pair)(user_data)
	return Error(pair.fn(tx, pair.user_data))
}

// ffi_kv_adapter forwards one C key/value callback into the Odin API.
ffi_kv_adapter :: proc(k: []u8, v: []u8, user_data: rawptr) -> Error {
	pair := (^C_KV_Pair)(user_data)
	return Error(pair.fn(ffi_slice(k), ffi_slice(v), pair.user_data))
}

// ffi_key_adapter forwards one C key-only callback into the Odin API.
ffi_key_adapter :: proc(k: []u8, user_data: rawptr) -> Error {
	pair := (^C_Key_Pair)(user_data)
	return Error(pair.fn(ffi_slice(k), pair.user_data))
}

// ffi_bucket_adapter forwards one C bucket callback into the Odin API.
ffi_bucket_adapter :: proc(name: []u8, b: ^Bucket, user_data: rawptr) -> Error {
	pair := (^C_Bucket_Pair)(user_data)
	return Error(pair.fn(ffi_slice(name), rawptr(b), pair.user_data))
}

// ffi_write_adapter forwards one streamed block to the C write callback.
ffi_write_adapter :: proc(data: []u8, user_data: rawptr) -> Error {
	pair := (^C_Write_Pair)(user_data)
	return Error(pair.fn(ffi_slice(data).data, uint(len(data)), pair.user_data))
}

// ffi_log_adapter forwards one log message to the C log callback.
ffi_log_adapter :: proc(user_data: rawptr, level: Log_Level, msg: string) {
	pair := (^C_Log_Pair)(user_data)
	pair.fn(pair.user_data, i32(level), ffi_slice(msg_to_bytes(msg)).data, uint(len(msg)))
}

// msg_to_bytes reinterprets a string as its backing bytes without copy.
msg_to_bytes :: proc(s: string) -> []u8 {
	return (cast([^]u8)raw_data(s))[:len(s)]
}

// ffi_make_options converts a C options block into the Odin options.
ffi_make_options :: proc(co: ^C_Options) -> (Options, ^C_Log_Pair) {
	opts: Options
	pair: ^C_Log_Pair
	if co == nil {
		return opts, nil
	}
	opts.timeout = time.Duration(co.timeout_ns)
	opts.no_sync = co.no_sync != 0
	opts.no_freelist_sync = co.no_freelist_sync != 0
	opts.preload_freelist = co.preload_freelist != 0
	opts.freelist_type = Freelist_Type(co.freelist_type)
	opts.read_only = co.read_only != 0
	opts.mmap_flags = co.mmap_flags
	opts.initial_mmap_size = co.initial_mmap_size
	opts.page_size = co.page_size
	opts.max_size = co.max_size
	opts.no_grow_sync = co.no_grow_sync != 0
	opts.alloc_size = co.alloc_size
	opts.mlock = co.mlock != 0
	opts.max_batch_size = int(co.max_batch_size)
	opts.max_batch_delay = time.Duration(co.max_batch_delay_ns)
	opts.no_statistics = co.no_statistics != 0
	opts.strict_mode = co.strict_mode != 0
	if co.log_fn != nil {
		pair = new(C_Log_Pair)
		if pair != nil {
			pair.fn = co.log_fn
			pair.user_data = co.log_user_data
			opts.logger = Logger {
				write     = ffi_log_adapter,
				user_data = pair,
			}
		}
	}
	return opts, pair
}

// obolt_db_open opens or creates a database file. The mode argument uses
// POSIX permission bits, for example 0644. A nil opts selects defaults.
// On success it writes the handle to out_db and returns 0.
@(export)
obolt_db_open :: proc "c" (path: cstring, mode: u32, opts: ^C_Options, out_db: ^rawptr) -> i32 {
	context = runtime.default_context()
	if path == nil || out_db == nil {
		return ffi_err(.INVALID)
	}
	odin_opts, pair := ffi_make_options(opts)
	db, err := db_open(string(path), transmute(os.Permissions)mode, &odin_opts)
	if err != .NONE {
		if pair != nil {
			free(pair)
		}
		return ffi_err(err)
	}
	out_db^ = rawptr(db)
	return 0
}

// obolt_db_close closes the database and releases every resource the C
// API allocated for it. It must not be called twice on one handle.
@(export)
obolt_db_close :: proc "c" (db: rawptr) -> i32 {
	context = runtime.default_context()
	d := (^DB)(db)
	if d == nil {
		return ffi_err(.INVALID)
	}
	pair: ^C_Log_Pair
	if d.logger.write == ffi_log_adapter {
		pair = (^C_Log_Pair)(d.logger.user_data)
	}
	err := db_close(d)
	if pair != nil {
		free(pair)
	}
	return ffi_err(err)
}

// obolt_db_begin starts one transaction. Pass writable as non-zero for a
// read-write transaction. On success it writes the handle to out_tx.
@(export)
obolt_db_begin :: proc "c" (db: rawptr, writable: i32, out_tx: ^rawptr) -> i32 {
	context = runtime.default_context()
	d := (^DB)(db)
	if d == nil || out_tx == nil {
		return ffi_err(.INVALID)
	}
	tx, err := db_begin(d, writable != 0)
	if err != .NONE {
		return ffi_err(err)
	}
	out_tx^ = rawptr(tx)
	return 0
}

// obolt_db_update runs fn inside one read-write transaction and commits
// on success. The callback must be idempotent when used with obolt_db_batch.
@(export)
obolt_db_update :: proc "c" (
	db: rawptr,
	fn: proc "c" (tx: rawptr, user_data: rawptr) -> i32,
	user_data: rawptr,
) -> i32 {
	context = runtime.default_context()
	d := (^DB)(db)
	if d == nil || fn == nil {
		return ffi_err(.INVALID)
	}
	pair := C_Tx_Pair {
		fn        = fn,
		user_data = user_data,
	}
	return ffi_err(db_update(d, ffi_tx_adapter, &pair))
}

// obolt_db_view runs fn inside one read-only transaction.
@(export)
obolt_db_view :: proc "c" (
	db: rawptr,
	fn: proc "c" (tx: rawptr, user_data: rawptr) -> i32,
	user_data: rawptr,
) -> i32 {
	context = runtime.default_context()
	d := (^DB)(db)
	if d == nil || fn == nil {
		return ffi_err(.INVALID)
	}
	pair := C_Tx_Pair {
		fn        = fn,
		user_data = user_data,
	}
	return ffi_err(db_view(d, ffi_tx_adapter, &pair))
}

// obolt_db_batch merges concurrent submissions into shared transactions.
// It only pays off when several threads call it. The callback may run
// more than once and must therefore be idempotent.
@(export)
obolt_db_batch :: proc "c" (
	db: rawptr,
	fn: proc "c" (tx: rawptr, user_data: rawptr) -> i32,
	user_data: rawptr,
) -> i32 {
	context = runtime.default_context()
	d := (^DB)(db)
	if d == nil || fn == nil {
		return ffi_err(.INVALID)
	}
	pair := C_Tx_Pair {
		fn        = fn,
		user_data = user_data,
	}
	return ffi_err(db_batch(d, ffi_tx_adapter, &pair))
}

// obolt_db_stats fills out with a snapshot of the database counters.
@(export)
obolt_db_stats :: proc "c" (db: rawptr, out: ^C_Stats) {
	context = runtime.default_context()
	d := (^DB)(db)
	if d == nil || out == nil {
		return
	}
	s := db_stats(d)
	out^ = C_Stats {
		tx_stats = C_Tx_Stats {
			page_count = s.tx_stats.page_count,
			page_alloc = s.tx_stats.page_alloc,
			cursor_count = s.tx_stats.cursor_count,
			node_count = s.tx_stats.node_count,
			node_deref = s.tx_stats.node_deref,
			rebalance = s.tx_stats.rebalance,
			rebalance_time = s.tx_stats.rebalance_time,
			split = s.tx_stats.split,
			spill = s.tx_stats.spill,
			spill_time = s.tx_stats.spill_time,
			write = s.tx_stats.write,
			write_time = s.tx_stats.write_time,
		},
		free_page_n = i64(s.free_page_n),
		pending_page_n = i64(s.pending_page_n),
		free_alloc = i64(s.free_alloc),
		freelist_inuse = i64(s.freelist_inuse),
		tx_n = i64(s.tx_n),
		open_tx_n = i64(s.open_tx_n),
	}
}

// obolt_db_info fills out with the mapping address and the page size.
@(export)
obolt_db_info :: proc "c" (db: rawptr, out: ^C_Info) {
	context = runtime.default_context()
	d := (^DB)(db)
	if d == nil || out == nil {
		return
	}
	info := db_info(d)
	out^ = C_Info {
		data      = rawptr(info.data),
		page_size = i64(info.page_size),
	}
}

// obolt_db_set_logger installs a log callback. Pass a nil fn to discard
// every message. The previous callback resource is released.
@(export)
obolt_db_set_logger :: proc "c" (
	db: rawptr,
	fn: proc "c" (user_data: rawptr, level: i32, msg: rawptr, msg_len: uint),
	user_data: rawptr,
) -> i32 {
	context = runtime.default_context()
	d := (^DB)(db)
	if d == nil {
		return ffi_err(.INVALID)
	}
	old: ^C_Log_Pair
	if d.logger.write == ffi_log_adapter {
		old = (^C_Log_Pair)(d.logger.user_data)
	}
	if old != nil {
		free(old)
	}
	d.logger = Logger{}
	if fn == nil {
		return 0
	}
	pair := new(C_Log_Pair)
	if pair == nil {
		return ffi_err(.NO_MEMORY)
	}
	pair.fn = fn
	pair.user_data = user_data
	d.logger = Logger {
		write     = ffi_log_adapter,
		user_data = pair,
	}
	return 0
}

// obolt_logger_stderr is a ready-made log callback that writes one line
// per message to standard error.
@(export)
obolt_logger_stderr :: proc "c" (user_data: rawptr, level: i32, msg: rawptr, msg_len: uint) {
	context = runtime.default_context()
	prefix: string
	switch cast(Log_Level)level {
	case .Debug:
		prefix = "DEBUG"
	case .Info:
		prefix = "INFO"
	case .Warning:
		prefix = "WARN"
	case .Error:
		prefix = "ERROR"
	case .Fatal:
		prefix = "FATAL"
	case .Panic:
		prefix = "PANIC"
	}
	m := ""
	if msg != nil {
		m = string((cast([^]u8)msg)[:int(msg_len)])
	}
	fmt.eprintf("{}: {}\n", prefix, m)
}

// obolt_tx_commit persists the transaction. It returns 0 on success.
@(export)
obolt_tx_commit :: proc "c" (tx: rawptr) -> i32 {
	context = runtime.default_context()
	t := (^Tx)(tx)
	if t == nil {
		return ffi_err(.INVALID)
	}
	return ffi_err(tx_commit(t))
}

// obolt_tx_rollback discards the transaction changes.
@(export)
obolt_tx_rollback :: proc "c" (tx: rawptr) -> i32 {
	context = runtime.default_context()
	t := (^Tx)(tx)
	if t == nil {
		return ffi_err(.INVALID)
	}
	return ffi_err(tx_rollback(t))
}

// obolt_tx_bucket looks up a top-level bucket. It returns nil when the
// name is missing.
@(export)
obolt_tx_bucket :: proc "c" (tx: rawptr, name: rawptr, name_len: uint) -> rawptr {
	context = runtime.default_context()
	t := (^Tx)(tx)
	if t == nil {
		return nil
	}
	return rawptr(tx_bucket(t, ffi_bytes(name, name_len)))
}

// obolt_tx_create_bucket creates a top-level bucket and writes its
// handle to out_bucket.
@(export)
obolt_tx_create_bucket :: proc "c" (
	tx: rawptr,
	name: rawptr,
	name_len: uint,
	out_bucket: ^rawptr,
) -> i32 {
	context = runtime.default_context()
	t := (^Tx)(tx)
	if t == nil || out_bucket == nil {
		return ffi_err(.INVALID)
	}
	b, err := tx_create_bucket(t, ffi_bytes(name, name_len))
	if err != .NONE {
		return ffi_err(err)
	}
	out_bucket^ = rawptr(b)
	return 0
}

// obolt_tx_create_bucket_if_not_exists creates the bucket only when the
// name is missing and returns the existing one otherwise.
@(export)
obolt_tx_create_bucket_if_not_exists :: proc "c" (
	tx: rawptr,
	name: rawptr,
	name_len: uint,
	out_bucket: ^rawptr,
) -> i32 {
	context = runtime.default_context()
	t := (^Tx)(tx)
	if t == nil || out_bucket == nil {
		return ffi_err(.INVALID)
	}
	b, err := tx_create_bucket_if_not_exists(t, ffi_bytes(name, name_len))
	if err != .NONE {
		return ffi_err(err)
	}
	out_bucket^ = rawptr(b)
	return 0
}

// obolt_tx_delete_bucket removes one top-level bucket.
@(export)
obolt_tx_delete_bucket :: proc "c" (tx: rawptr, name: rawptr, name_len: uint) -> i32 {
	context = runtime.default_context()
	t := (^Tx)(tx)
	if t == nil {
		return ffi_err(.INVALID)
	}
	return ffi_err(tx_delete_bucket(t, ffi_bytes(name, name_len)))
}

// obolt_tx_for_each visits every top-level bucket. Return a non-zero
// code from fn to stop the walk and propagate the code back.
@(export)
obolt_tx_for_each :: proc "c" (
	tx: rawptr,
	fn: proc "c" (name: C_Slice, bucket: rawptr, user_data: rawptr) -> i32,
	user_data: rawptr,
) -> i32 {
	context = runtime.default_context()
	t := (^Tx)(tx)
	if t == nil || fn == nil {
		return ffi_err(.INVALID)
	}
	pair := C_Bucket_Pair {
		fn        = fn,
		user_data = user_data,
	}
	return ffi_err(tx_for_each(t, ffi_bucket_adapter, &pair))
}

// obolt_tx_stats fills out with a snapshot of the transaction counters.
@(export)
obolt_tx_get_stats :: proc "c" (tx: rawptr, out: ^C_Tx_Stats) {
	context = runtime.default_context()
	t := (^Tx)(tx)
	if t == nil || out == nil {
		return
	}
	s := tx_stats(t)
	out^ = C_Tx_Stats {
		page_count     = s.page_count,
		page_alloc     = s.page_alloc,
		cursor_count   = s.cursor_count,
		node_count     = s.node_count,
		node_deref     = s.node_deref,
		rebalance      = s.rebalance,
		rebalance_time = s.rebalance_time,
		split          = s.split,
		spill          = s.spill,
		spill_time     = s.spill_time,
		write          = s.write,
		write_time     = s.write_time,
	}
}

// obolt_tx_copy streams a consistent view of the database to fn.
@(export)
obolt_tx_copy :: proc "c" (
	tx: rawptr,
	fn: proc "c" (data: rawptr, len: uint, user_data: rawptr) -> i32,
	user_data: rawptr,
) -> i32 {
	context = runtime.default_context()
	t := (^Tx)(tx)
	if t == nil || fn == nil {
		return ffi_err(.INVALID)
	}
	pair := C_Write_Pair {
		fn        = fn,
		user_data = user_data,
	}
	return ffi_err(tx_copy(t, ffi_write_adapter, &pair))
}

// obolt_tx_copy_file writes a consistent view of the database to one
// file. Call it inside a read-only transaction for a hot backup.
@(export)
obolt_tx_copy_file :: proc "c" (tx: rawptr, path: cstring) -> i32 {
	context = runtime.default_context()
	t := (^Tx)(tx)
	if t == nil || path == nil {
		return ffi_err(.INVALID)
	}
	return ffi_err(tx_copy_file(t, string(path)))
}

// obolt_bucket_get returns the value for one key. A nil data pointer
// means the key is missing or names a sub-bucket. A non-nil data pointer
// with length 0 is a stored zero-length value. The bytes stay valid only
// while the transaction is open.
@(export)
obolt_bucket_get :: proc "c" (b: rawptr, key: rawptr, key_len: uint) -> C_Slice {
	context = runtime.default_context()
	bucket := (^Bucket)(b)
	if bucket == nil {
		return C_Slice{}
	}
	return ffi_slice(bucket_get(bucket, ffi_bytes(key, key_len)))
}

// obolt_bucket_put stores one key/value pair.
@(export)
obolt_bucket_put :: proc "c" (
	b: rawptr,
	key: rawptr,
	key_len: uint,
	val: rawptr,
	val_len: uint,
) -> i32 {
	context = runtime.default_context()
	bucket := (^Bucket)(b)
	if bucket == nil {
		return ffi_err(.INVALID)
	}
	return ffi_err(bucket_put(bucket, ffi_bytes(key, key_len), ffi_bytes(val, val_len)))
}

// obolt_bucket_delete removes one key.
@(export)
obolt_bucket_delete :: proc "c" (b: rawptr, key: rawptr, key_len: uint) -> i32 {
	context = runtime.default_context()
	bucket := (^Bucket)(b)
	if bucket == nil {
		return ffi_err(.INVALID)
	}
	return ffi_err(bucket_delete(bucket, ffi_bytes(key, key_len)))
}

// obolt_bucket_create creates a nested bucket and writes its handle to
// out_bucket.
@(export)
obolt_bucket_create :: proc "c" (
	b: rawptr,
	key: rawptr,
	key_len: uint,
	out_bucket: ^rawptr,
) -> i32 {
	context = runtime.default_context()
	bucket := (^Bucket)(b)
	if bucket == nil || out_bucket == nil {
		return ffi_err(.INVALID)
	}
	sub, err := bucket_create(bucket, ffi_bytes(key, key_len))
	if err != .NONE {
		return ffi_err(err)
	}
	out_bucket^ = rawptr(sub)
	return 0
}

// obolt_bucket_create_if_not_exists creates a nested bucket only when
// the name is missing and returns the existing one otherwise.
@(export)
obolt_bucket_create_if_not_exists :: proc "c" (
	b: rawptr,
	key: rawptr,
	key_len: uint,
	out_bucket: ^rawptr,
) -> i32 {
	context = runtime.default_context()
	bucket := (^Bucket)(b)
	if bucket == nil || out_bucket == nil {
		return ffi_err(.INVALID)
	}
	sub, err := bucket_create_if_not_exists(bucket, ffi_bytes(key, key_len))
	if err != .NONE {
		return ffi_err(err)
	}
	out_bucket^ = rawptr(sub)
	return 0
}

// obolt_bucket_get_bucket looks up a nested bucket. It returns nil when
// the name is missing.
@(export)
obolt_bucket_get_bucket :: proc "c" (b: rawptr, key: rawptr, key_len: uint) -> rawptr {
	context = runtime.default_context()
	bucket := (^Bucket)(b)
	if bucket == nil {
		return nil
	}
	return rawptr(bucket_get_bucket(bucket, ffi_bytes(key, key_len)))
}

// obolt_bucket_delete_bucket removes one nested bucket.
@(export)
obolt_bucket_delete_bucket :: proc "c" (b: rawptr, key: rawptr, key_len: uint) -> i32 {
	context = runtime.default_context()
	bucket := (^Bucket)(b)
	if bucket == nil {
		return ffi_err(.INVALID)
	}
	return ffi_err(bucket_delete_bucket(bucket, ffi_bytes(key, key_len)))
}

// obolt_bucket_next_sequence increments the bucket sequence and writes
// the new value to out_seq.
@(export)
obolt_bucket_next_sequence :: proc "c" (b: rawptr, out_seq: ^u64) -> i32 {
	context = runtime.default_context()
	bucket := (^Bucket)(b)
	if bucket == nil || out_seq == nil {
		return ffi_err(.INVALID)
	}
	seq, err := bucket_next_sequence(bucket)
	if err != .NONE {
		return ffi_err(err)
	}
	out_seq^ = seq
	return 0
}

// obolt_bucket_sequence returns the bucket sequence without incrementing.
@(export)
obolt_bucket_sequence :: proc "c" (b: rawptr) -> u64 {
	context = runtime.default_context()
	bucket := (^Bucket)(b)
	if bucket == nil {
		return 0
	}
	return bucket_sequence(bucket)
}

// obolt_bucket_set_sequence sets the bucket sequence to v.
@(export)
obolt_bucket_set_sequence :: proc "c" (b: rawptr, v: u64) -> i32 {
	context = runtime.default_context()
	bucket := (^Bucket)(b)
	if bucket == nil {
		return ffi_err(.INVALID)
	}
	return ffi_err(bucket_set_sequence(bucket, v))
}

// obolt_bucket_cursor opens one cursor and writes its handle to out.
@(export)
obolt_bucket_cursor :: proc "c" (b: rawptr, out_cursor: ^rawptr) -> i32 {
	context = runtime.default_context()
	bucket := (^Bucket)(b)
	if bucket == nil || out_cursor == nil {
		return ffi_err(.INVALID)
	}
	c, err := bucket_cursor(bucket)
	if err != .NONE {
		return ffi_err(err)
	}
	out_cursor^ = rawptr(c)
	return 0
}

// obolt_bucket_for_each visits every key/value pair. Return non-zero
// from fn to stop the walk and propagate the code back. Keys and values
// stay valid only while the transaction is open.
@(export)
obolt_bucket_for_each :: proc "c" (
	b: rawptr,
	fn: proc "c" (key: C_Slice, value: C_Slice, user_data: rawptr) -> i32,
	user_data: rawptr,
) -> i32 {
	context = runtime.default_context()
	bucket := (^Bucket)(b)
	if bucket == nil || fn == nil {
		return ffi_err(.INVALID)
	}
	pair := C_KV_Pair {
		fn        = fn,
		user_data = user_data,
	}
	return ffi_err(bucket_foreach(bucket, ffi_kv_adapter, &pair))
}

// obolt_bucket_for_each_bucket visits every nested bucket name. Return
// non-zero from fn to stop the walk and propagate the code back.
@(export)
obolt_bucket_for_each_bucket :: proc "c" (
	b: rawptr,
	fn: proc "c" (key: C_Slice, user_data: rawptr) -> i32,
	user_data: rawptr,
) -> i32 {
	context = runtime.default_context()
	bucket := (^Bucket)(b)
	if bucket == nil || fn == nil {
		return ffi_err(.INVALID)
	}
	pair := C_Key_Pair {
		fn        = fn,
		user_data = user_data,
	}
	return ffi_err(bucket_foreach_bucket(bucket, ffi_key_adapter, &pair))
}

// obolt_cursor_close releases one cursor. Closing a cursor twice is
// undefined.
@(export)
obolt_cursor_close :: proc "c" (c: rawptr) {
	context = runtime.default_context()
	cursor_close((^Cursor)(c))
}

// obolt_cursor_first moves to the first key. A nil key means the bucket
// is empty.
@(export)
obolt_cursor_first :: proc "c" (c: rawptr) -> C_KV {
	context = runtime.default_context()
	cur := (^Cursor)(c)
	if cur == nil {
		return C_KV{}
	}
	k, v := cursor_first(cur)
	return ffi_kv(k, v)
}

// obolt_cursor_last moves to the last key. A nil key means the bucket is
// empty.
@(export)
obolt_cursor_last :: proc "c" (c: rawptr) -> C_KV {
	context = runtime.default_context()
	cur := (^Cursor)(c)
	if cur == nil {
		return C_KV{}
	}
	k, v := cursor_last(cur)
	return ffi_kv(k, v)
}

// obolt_cursor_seek moves to the smallest key greater than or equal to
// the argument.
@(export)
obolt_cursor_seek :: proc "c" (c: rawptr, key: rawptr, key_len: uint) -> C_KV {
	context = runtime.default_context()
	cur := (^Cursor)(c)
	if cur == nil {
		return C_KV{}
	}
	k, v := cursor_seek(cur, ffi_bytes(key, key_len))
	return ffi_kv(k, v)
}

// obolt_cursor_next moves to the next key. Position the cursor with
// obolt_cursor_first, obolt_cursor_last or obolt_cursor_seek first. A nil
// key means the end of the bucket.
@(export)
obolt_cursor_next :: proc "c" (c: rawptr) -> C_KV {
	context = runtime.default_context()
	cur := (^Cursor)(c)
	if cur == nil {
		return C_KV{}
	}
	k, v := cursor_next(cur)
	return ffi_kv(k, v)
}

// obolt_cursor_prev moves to the previous key. Position the cursor
// first. A nil key means the start of the bucket.
@(export)
obolt_cursor_prev :: proc "c" (c: rawptr) -> C_KV {
	context = runtime.default_context()
	cur := (^Cursor)(c)
	if cur == nil {
		return C_KV{}
	}
	k, v := cursor_prev(cur)
	return ffi_kv(k, v)
}

// obolt_cursor_delete removes the key/value pair under the cursor in a
// writable transaction. Removing pairs during iteration may skip one
// pair on the next cursor move.
@(export)
obolt_cursor_delete :: proc "c" (c: rawptr) -> i32 {
	context = runtime.default_context()
	cur := (^Cursor)(c)
	if cur == nil {
		return ffi_err(.INVALID)
	}
	return ffi_err(cursor_delete(cur))
}

// obolt_compact copies the source database into the destination and
// reclaims free pages. A tx_max_size of 0 ignores size limits.
@(export)
obolt_compact :: proc "c" (dst: rawptr, src: rawptr, tx_max_size: i64) -> i32 {
	context = runtime.default_context()
	d := (^DB)(dst)
	s := (^DB)(src)
	if d == nil || s == nil {
		return ffi_err(.INVALID)
	}
	return ffi_err(compact(d, s, tx_max_size))
}

// obolt_error_string returns the static message for one error code. The
// pointer is valid for the whole program lifetime.
@(export)
obolt_error_string :: proc "c" (err: i32) -> cstring {
	e := Error(err)
	s := error_to_string(e)
	return cast(cstring)raw_data(s)
}
