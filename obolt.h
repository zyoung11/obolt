/*
 * obolt.h — C ABI for the obolt embedded key/value store.
 *
 * obolt is an Odin rewrite of bbolt. The disk format is byte-for-byte
 * identical, so databases interoperate with Go's bbolt in both directions.
 *
 * Conventions:
 *   - Handles (obolt_db, obolt_tx, obolt_bucket, obolt_cursor) are opaque
 *     pointers. Functions return NULL where the C shape allows it.
 *   - Every function that can fail returns int32_t. 0 means success and
 *     the remaining values match the obolt.Error enum. Use
 *     obolt_error_string to get a static message.
 *   - Keys, values and names cross the boundary as a pointer plus a
 *     length. They are borrowed: no copy is made and the caller keeps
 *     ownership of the input bytes for the duration of the call.
 *   - Byte ranges returned from the library (obolt_slice, obolt_kv) are
 *     borrowed too. They stay valid only while the transaction is open.
 *     A value pointer of NULL means the key is missing or names a
 *     sub-bucket. A non-NULL pointer with length 0 is a stored
 *     zero-length value.
 *   - Options are optional. Pass NULL to obolt_db_open for defaults:
 *     OS page size, array freelist, sync enabled.
 *
 * Threading: one read-write transaction at a time, any number of
 * concurrent read-only transactions. A transaction and the handles
 * derived from it are not thread safe. Creating transactions from the
 * database handle is thread safe. obolt_db_batch is useful only when
 * several threads call it and its callback must be idempotent.
 */

#ifndef OBOLT_H
#define OBOLT_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Error codes. 0 means success. */
enum {
	OBOLT_OK                    = 0,
	OBOLT_DATABASE_NOT_OPEN     = 1,
	OBOLT_INVALID               = 2,
	OBOLT_INVALID_MAPPING       = 3,
	OBOLT_VERSION_MISMATCH      = 4,
	OBOLT_CHECKSUM              = 5,
	OBOLT_TIMEOUT               = 6,
	OBOLT_TX_NOT_WRITABLE       = 7,
	OBOLT_TX_CLOSED             = 8,
	OBOLT_DATABASE_READ_ONLY    = 9,
	OBOLT_FREE_PAGES_NOT_LOADED = 10,
	OBOLT_BUCKET_NOT_FOUND      = 11,
	OBOLT_BUCKET_EXISTS         = 12,
	OBOLT_BUCKET_NAME_REQUIRED  = 13,
	OBOLT_KEY_REQUIRED          = 14,
	OBOLT_KEY_TOO_LARGE         = 15,
	OBOLT_VALUE_TOO_LARGE       = 16,
	OBOLT_MAX_SIZE_REACHED      = 17,
	OBOLT_INCOMPATIBLE_VALUE    = 18,
	OBOLT_SAME_BUCKETS          = 19,
	OBOLT_DIFFERENT_DB          = 20,
	OBOLT_CYCLIC_BUCKET_MOVE    = 21,
	OBOLT_INTERNAL              = 22,
	OBOLT_NO_MEMORY             = 23,
	OBOLT_FAILPOINT             = 24,
	OBOLT_FILE_NOT_FOUND        = 25
};

/* Log levels passed to the log callback. */
enum {
	OBOLT_LOG_DEBUG = 0,
	OBOLT_LOG_INFO  = 1,
	OBOLT_LOG_WARN  = 2,
	OBOLT_LOG_ERROR = 3,
	OBOLT_LOG_FATAL = 4,
	OBOLT_LOG_PANIC = 5
};

/* Freelist backends for obolt_options.freelist_type. */
enum {
	OBOLT_FREELIST_ARRAY    = 0,
	OBOLT_FREELIST_HASHMAP  = 1
};

typedef struct obolt_db     obolt_db;
typedef struct obolt_tx     obolt_tx;
typedef struct obolt_bucket obolt_bucket;
typedef struct obolt_cursor obolt_cursor;

/* obolt_slice is one borrowed byte range. */
typedef struct obolt_slice {
	const void *data;
	size_t      len;
} obolt_slice;

/* obolt_kv is one borrowed key and value pair. */
typedef struct obolt_kv {
	obolt_slice key;
	obolt_slice value;
} obolt_kv;

/* obolt_tx_stats holds per-transaction counters. */
typedef struct obolt_tx_stats {
	int64_t page_count;
	int64_t page_alloc;
	int64_t cursor_count;
	int64_t node_count;
	int64_t node_deref;
	int64_t rebalance;
	int64_t rebalance_time;
	int64_t split;
	int64_t spill;
	int64_t spill_time;
	int64_t write;
	int64_t write_time;
} obolt_tx_stats;

/* obolt_stats holds database-wide counters. */
typedef struct obolt_stats {
	obolt_tx_stats tx_stats;
	int64_t        free_page_n;
	int64_t        pending_page_n;
	int64_t        free_alloc;
	int64_t        freelist_inuse;
	int64_t        tx_n;
	int64_t        open_tx_n;
} obolt_stats;

/* obolt_info exposes the mapping address and the page size. */
typedef struct obolt_info {
	const void *data;
	int64_t     page_size;
} obolt_info;

/*
 * obolt_options configures obolt_db_open. Zero-initialize the struct and
 * set only the fields you need. All-zero fields select defaults.
 * Timeout and delay fields carry nanoseconds.
 */
typedef struct obolt_options {
	int64_t  timeout_ns;          /* 0 waits indefinitely for the file lock */
	int32_t  no_sync;             /* skip fsync on commit */
	int32_t  no_freelist_sync;    /* do not persist the freelist */
	int32_t  preload_freelist;    /* load the freelist on open */
	int32_t  freelist_type;       /* OBOLT_FREELIST_* */
	int32_t  read_only;           /* open without write access */
	uint32_t mmap_flags;          /* extra flags for the mmap call */
	int64_t  initial_mmap_size;   /* pre-allocate the read mapping */
	int64_t  page_size;           /* 0 means the OS page size */
	int64_t  max_size;            /* 0 means unlimited */
	int32_t  no_grow_sync;        /* skip fsync when growing the file */
	int64_t  alloc_size;          /* file growth step, default 16 MiB */
	int32_t  mlock;               /* lock the mapped memory */
	int32_t  max_batch_size;      /* batch trigger size, default 1000 */
	int64_t  max_batch_delay_ns;  /* batch trigger delay, default 10ms */
	void   (*log_fn)(void *user_data, int32_t level, const char *msg, size_t msg_len);
	void    *log_user_data;
	int32_t  no_statistics;       /* skip statistics collection */
	int32_t  strict_mode;         /* run the integrity check on every commit */
} obolt_options;

/* Callback shapes. Return 0 to continue, non-zero to stop and propagate. */
typedef int32_t (*obolt_tx_proc)(obolt_tx *tx, void *user_data);
typedef int32_t (*obolt_kv_proc)(obolt_slice key, obolt_slice value, void *user_data);
typedef int32_t (*obolt_key_proc)(obolt_slice key, void *user_data);
typedef int32_t (*obolt_bucket_proc)(obolt_slice name, obolt_bucket *bucket, void *user_data);
typedef int32_t (*obolt_write_proc)(const void *data, size_t len, void *user_data);

/* Database lifecycle. */

/* obolt_db_open opens or creates one database file. The mode argument
   carries POSIX permission bits, for example 0644. */
int32_t obolt_db_open(const char *path, uint32_t mode,
                      const obolt_options *opts, obolt_db **out_db);

/* obolt_db_close closes the database and releases the log callback
   resource. Do not call it twice on one handle. */
int32_t obolt_db_close(obolt_db *db);

/* obolt_db_begin starts one transaction. Pass non-zero for writable. */
int32_t obolt_db_begin(obolt_db *db, int32_t writable, obolt_tx **out_tx);

/* obolt_db_update runs fn in one read-write transaction and commits on
   success. If fn returns non-zero the transaction rolls back and that
   value is returned. */
int32_t obolt_db_update(obolt_db *db, obolt_tx_proc fn, void *user_data);

/* obolt_db_view runs fn in one read-only transaction. */
int32_t obolt_db_view(obolt_db *db, obolt_tx_proc fn, void *user_data);

/* obolt_db_batch merges concurrent submissions into shared transactions.
   It pays off only when several threads call it. The callback may run
   more than once and must be idempotent. */
int32_t obolt_db_batch(obolt_db *db, obolt_tx_proc fn, void *user_data);

/* obolt_db_stats fills out with a counter snapshot. */
void obolt_db_stats(obolt_db *db, obolt_stats *out);

/* obolt_db_info fills out with the mapping address and page size. */
void obolt_db_info(obolt_db *db, obolt_info *out);

/* obolt_db_set_logger installs a log callback. Pass NULL to discard all
   messages. The previous callback resource is released. */
int32_t obolt_db_set_logger(obolt_db *db,
                            void (*fn)(void *user_data, int32_t level,
                                       const char *msg, size_t msg_len),
                            void *user_data);

/* obolt_logger_stderr is a ready-made log callback that writes one line
   per message to standard error. */
void obolt_logger_stderr(void *user_data, int32_t level,
                         const char *msg, size_t msg_len);

/* Transactions. */

/* obolt_tx_commit persists the transaction. The handle stays allocated so a
 * second call reports OBOLT_TX_CLOSED instead of reading freed memory. */
int32_t obolt_tx_commit(obolt_tx *tx);

/* obolt_tx_rollback discards the transaction changes. A second call reports
 * OBOLT_TX_CLOSED. */
int32_t obolt_tx_rollback(obolt_tx *tx);

/* obolt_tx_bucket looks up a top-level bucket. NULL means missing. */
obolt_bucket *obolt_tx_bucket(obolt_tx *tx, const void *name, size_t name_len);

/* obolt_tx_create_bucket creates a top-level bucket. */
int32_t obolt_tx_create_bucket(obolt_tx *tx, const void *name, size_t name_len,
                               obolt_bucket **out_bucket);

/* obolt_tx_create_bucket_if_not_exists creates the bucket only when the
   name is missing and returns the existing one otherwise. */
int32_t obolt_tx_create_bucket_if_not_exists(obolt_tx *tx, const void *name,
                                             size_t name_len,
                                             obolt_bucket **out_bucket);

/* obolt_tx_delete_bucket removes one top-level bucket. */
int32_t obolt_tx_delete_bucket(obolt_tx *tx, const void *name, size_t name_len);

/* obolt_tx_for_each visits every top-level bucket. */
int32_t obolt_tx_for_each(obolt_tx *tx, obolt_bucket_proc fn, void *user_data);

/* obolt_tx_get_stats fills out with a transaction counter snapshot. */
void obolt_tx_get_stats(obolt_tx *tx, obolt_tx_stats *out);

/* obolt_tx_copy streams a consistent view of the database to fn. */
int32_t obolt_tx_copy(obolt_tx *tx, obolt_write_proc fn, void *user_data);

/* obolt_tx_copy_file writes a consistent view of the database to one
   file. Call it in a read-only transaction for a hot backup. */
int32_t obolt_tx_copy_file(obolt_tx *tx, const char *path);

/* Buckets. */

/* obolt_bucket_get returns the value for one key. See the borrowing
   rules at the top of this header for the return value shape. */
obolt_slice obolt_bucket_get(obolt_bucket *b, const void *key, size_t key_len);

/* obolt_bucket_put stores one key/value pair. A value length of 0 stores a
   zero-length value. It reads back as a non-NULL pointer with length 0,
   distinct from a missing key. */
int32_t obolt_bucket_put(obolt_bucket *b, const void *key, size_t key_len,
                         const void *val, size_t val_len);

/* obolt_bucket_delete removes one key. */
int32_t obolt_bucket_delete(obolt_bucket *b, const void *key, size_t key_len);

/* obolt_bucket_create creates a nested bucket. */
int32_t obolt_bucket_create(obolt_bucket *b, const void *key, size_t key_len,
                            obolt_bucket **out_bucket);

/* obolt_bucket_create_if_not_exists creates a nested bucket only when
   the name is missing and returns the existing one otherwise. */
int32_t obolt_bucket_create_if_not_exists(obolt_bucket *b, const void *key,
                                          size_t key_len,
                                          obolt_bucket **out_bucket);

/* obolt_bucket_get_bucket looks up a nested bucket. NULL means missing. */
obolt_bucket *obolt_bucket_get_bucket(obolt_bucket *b, const void *key,
                                      size_t key_len);

/* obolt_bucket_delete_bucket removes one nested bucket. */
int32_t obolt_bucket_delete_bucket(obolt_bucket *b, const void *key,
                                   size_t key_len);

/* obolt_bucket_next_sequence increments the bucket sequence and returns
   the new value through out_seq. */
int32_t obolt_bucket_next_sequence(obolt_bucket *b, uint64_t *out_seq);

/* obolt_bucket_sequence returns the sequence without incrementing. */
uint64_t obolt_bucket_sequence(obolt_bucket *b);

/* obolt_bucket_set_sequence sets the sequence to v. */
int32_t obolt_bucket_set_sequence(obolt_bucket *b, uint64_t v);

/* obolt_bucket_cursor opens one cursor. Close it with
   obolt_cursor_close. */
int32_t obolt_bucket_cursor(obolt_bucket *b, obolt_cursor **out_cursor);

/* obolt_bucket_for_each visits every key/value pair. */
int32_t obolt_bucket_for_each(obolt_bucket *b, obolt_kv_proc fn,
                              void *user_data);

/* obolt_bucket_for_each_bucket visits every nested bucket name. */
int32_t obolt_bucket_for_each_bucket(obolt_bucket *b, obolt_key_proc fn,
                                     void *user_data);

/* Cursors. Keys are stored in byte-sorted order. */

/* obolt_cursor_close releases one cursor. */
void obolt_cursor_close(obolt_cursor *c);

/* obolt_cursor_first moves to the first key. A nil key means empty. */
obolt_kv obolt_cursor_first(obolt_cursor *c);

/* obolt_cursor_last moves to the last key. A nil key means empty. */
obolt_kv obolt_cursor_last(obolt_cursor *c);

/* obolt_cursor_seek moves to the smallest key greater than or equal to
   the argument. */
obolt_kv obolt_cursor_seek(obolt_cursor *c, const void *key, size_t key_len);

/* obolt_cursor_next moves to the next key. Position the cursor with
   first, last or seek first. A nil key means the end. */
obolt_kv obolt_cursor_next(obolt_cursor *c);

/* obolt_cursor_prev moves to the previous key. Position the cursor
   first. A nil key means the start. */
obolt_kv obolt_cursor_prev(obolt_cursor *c);

/* obolt_cursor_delete removes the pair under the cursor in a writable
   transaction. Removing pairs during iteration may skip one pair on the
   next cursor move. */
int32_t obolt_cursor_delete(obolt_cursor *c);

/* Maintenance. */

/* obolt_compact copies the source database into the destination and
   reclaims free pages. A tx_max_size of 0 ignores size limits. */
int32_t obolt_compact(obolt_db *dst, obolt_db *src, int64_t tx_max_size);

/* obolt_error_string returns the static message for one error code. */
const char *obolt_error_string(int32_t err);

#ifdef __cplusplus
}
#endif

#endif /* OBOLT_H */
