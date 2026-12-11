# obolt

**中文版本**: [README_CN.md](README_CN.md)

obolt is a rewrite of [bbolt][bbolt], the embedded key/value store from etcd, in the Odin language.
The disk format is byte-for-byte identical, so databases interoperate with Go's bbolt in both directions.
It is a single-package library: a B+tree with snapshot transactions and copy-on-write reads.

[bbolt]: https://github.com/etcd-io/bbolt

## How it works

- One database is one file. The file is a B+tree of fixed-size pages, 4096 bytes by default.
- Two meta pages record the root, the freelist and the transaction id. Each commit alternates between them and carries a checksum.
- Only one read-write transaction runs at a time. Read-only transactions run concurrently and see the snapshot from when they started.
- Readers map the file read-only and return zero-copy byte slices into the mapping.
- Copy-on-write: a write transaction materializes touched pages into heap nodes and mutates them there. Mapped pages stay untouched until commit.
- Commit writes the dirty pages with `pwrite` and fsyncs, then writes the meta page and fsyncs again. A crash leaves the previous meta page valid.
- A freelist tracks free pages inside the file, with either a plain array or a hashmap backend.
- Keys inside a bucket are stored in byte-sorted order. Nested buckets are key to bucket-header entries in the parent bucket.
- The on-disk format is fixed little-endian and matches bbolt v1.5.0 byte for byte.

## Features

- Snapshot transactions: one writer, many concurrent readers, no blocking between them.
- Read-write, read-only, batch and manually managed transactions.
- Buckets with nesting and per-bucket autoincrementing sequences.
- Keys up to 32768 bytes and values up to 2147483646 bytes.
- Cursors: first, last, seek, next, prev and delete during iteration.
- Prefix scans, range scans and foreach iteration over keys or sub-buckets.
- Hot backup through `tx_copy` and `tx_copy_file`, defragmentation through `compact`.
- Integrity check covering double frees, unreachable pages and key order.
- Statistics with snapshot differencing through `db_stats_sub` and `tx_stats_sub`.
- Two freelist backends: `Array` and `HashMap`.
- Read-only mode with a shared file lock for multi-process readers.
- Strict mode that runs the integrity check on every commit.
- Fault injection points gated by the `BBOLT_FAILPOINT` environment variable.
- Linux and Windows.
- Measured throughput at or above bbolt on four workloads at 100000 keys: sequential write 1.38x, sequential cursor read 1.70x, random point read 1.15x to 1.7x, random write 2.0x.

## Build

Dependency: Odin dev-2026-10:84bc3fc21.

```bash
odin test tests               # run the 153 unit tests
odin build example -o:speed   # build the example program
```

The project uses relative imports and has no `odin.mod`.
`example/main.odin` is a complete program covering write, read, cursor, integrity check and compact.

## Usage

### Importing

```odin
import obolt "../obolt"
import "core:fmt"
import "core:os"
```

### Opening a database

The top-level object in obolt is a `DB`. It is one file on disk and holds a consistent snapshot of your data.

```odin
db, err := obolt.db_open("example.db", os.Permissions{.Read_User, .Write_User}, nil)
if err != .NONE {
	fmt.eprintln("open failed: {}", obolt.error_to_string(err))
	return
}
defer obolt.db_close(db)
```

Pass `nil` for the default options: OS page size (4096 on Linux/Windows x64), `Array` freelist, sync enabled.

```odin
opts := obolt.Options {
	page_size     = 4096,
	freelist_type = obolt.Freelist_Type.Array,
	no_sync       = true,
}
db, err := obolt.db_open("example.db", os.Permissions{.Read_User, .Write_User}, &opts)
```

### Options

| Option | Function |
|------|------|
| `page_size` | page size in bytes, 0 means the OS page size |
| `timeout` | `time.Duration` to wait for the file lock, 0 waits indefinitely |
| `no_sync` | skip fsync on commit |
| `no_grow_sync` | skip fsync when growing the file |
| `no_freelist_sync` | do not persist the freelist |
| `preload_freelist` | load the freelist on open, always enabled for read-write opens |
| `freelist_type` | `Array` or `HashMap`, default `Array` |
| `read_only` | open without write access |
| `mmap_flags` | extra flags for the mmap call |
| `initial_mmap_size` | pre-allocate the read mapping in bytes |
| `max_size` | reject growth beyond this size, 0 means unlimited |
| `alloc_size` | file growth step in bytes, default 16 MiB |
| `mlock` | lock the mapped memory |
| `max_batch_size` | batch trigger size, default 1000 |
| `max_batch_delay` | batch trigger delay, default 10ms |
| `logger` | message sink, see Logger |
| `no_statistics` | skip statistics collection |
| `strict_mode` | run the integrity check on every commit |

### Transactions

obolt allows only one read-write transaction at a time but allows as many read-only transactions as you want at a time. Each transaction has a consistent view of the data as it existed when the transaction started.

Individual transactions and all objects created from them (buckets, cursors) are not thread safe. To work with data in multiple threads, start one transaction per thread or use locking to ensure only one thread accesses a transaction at a time. Creating a transaction from the `DB` is thread safe.

Transactions should not depend on one another and generally should not be open at the same time in the same thread. The read-write transaction needs to periodically re-map the data file but it cannot do so while any read-only transaction is open. Even a nested read-only transaction can deadlock this way.

Callbacks take a `user_data` pointer because Odin procedures cannot capture variables. Pass state through `user_data`.

#### Read-write transactions

`db_update` runs the callback inside one writable transaction and commits on success.

```odin
// write_cb stores one record
write_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	b, err := obolt.tx_create_bucket_if_not_exists(tx, obolt.str_to_bytes("users"))
	if err != .NONE {
		return err
	}
	return obolt.bucket_put(b, obolt.str_to_bytes("greeting"), obolt.str_to_bytes("world"))
}

err := obolt.db_update(db, write_cb, nil)
```

If the callback returns an error the transaction rolls back and `db_update` returns that error. Always check the returned error as it reports disk failures that keep the transaction from completing.

#### Read-only transactions

`db_view` runs the callback inside one read-only transaction. The view is consistent but no mutating operation is allowed. You can retrieve buckets and values and copy the database.

```odin
// read_cb prints one record
read_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	b := obolt.tx_bucket(tx, obolt.str_to_bytes("users"))
	if b == nil {
		return obolt.Error.BUCKET_NOT_FOUND
	}
	v := obolt.bucket_get(b, obolt.str_to_bytes("greeting"))
	if v == nil {
		fmt.eprintln("greeting missing")
		return .NONE
	}
	fmt.printf("greeting = {}\n", string(v[:]))
	return .NONE
}

err := obolt.db_view(db, read_cb, nil)
```

#### Batch read-write transactions

Each `db_update` waits for the disk to commit the writes. `db_batch` minimizes this overhead by combining concurrent submissions into one transaction when the batch reaches `max_batch_size` (1000) or `max_batch_delay` (10ms) elapses. It is only useful when several threads call it.

```odin
err := obolt.db_batch(db, write_cb, nil)
```

The trade-off is that `db_batch` can call the given callback multiple times if parts of the transaction fail. The callback must be idempotent and side effects must only take effect after a successful return from `db_batch`. Do not print or send messages from inside the callback. Store results in state passed through `user_data` and act on them after `db_batch` returns.

#### Managing transactions manually

`db_view` and `db_update` are wrappers around `db_begin`. They start the transaction, execute the callback and close the transaction afterwards. This is the recommended way to use transactions. When you use `db_begin` directly, commit or roll back the transaction without fail.

```odin
tx, terr := obolt.db_begin(db, true)
if terr != .NONE {
	return terr
}
b, err := obolt.tx_create_bucket_if_not_exists(tx, obolt.str_to_bytes("users"))
if err != .NONE {
	obolt.tx_rollback(tx)
	return err
}
cerr := obolt.tx_commit(tx)
if cerr != .NONE {
	obolt.tx_rollback(tx)
	fmt.eprintln("commit failed: {}", obolt.error_to_string(cerr))
}
```

`db_begin(db, false)` starts a read-only transaction. `tx_commit` and `tx_rollback` finalize it.

### Using buckets

Buckets are collections of key/value pairs within the database. All keys in a bucket must be unique.

Create a top-level bucket with `tx_create_bucket`.

```odin
b, err := obolt.tx_create_bucket(tx, obolt.str_to_bytes("users"))
```

Retrieve an existing bucket with `tx_bucket`. It returns `nil` when the name is missing.

```odin
b := obolt.tx_bucket(tx, obolt.str_to_bytes("users"))
```

`tx_create_bucket_if_not_exists` creates the bucket only when missing and returns the existing one otherwise.

```odin
b, err := obolt.tx_create_bucket_if_not_exists(tx, obolt.str_to_bytes("users"))
```

Delete a top-level bucket with `tx_delete_bucket`.

```odin
err := obolt.tx_delete_bucket(tx, obolt.str_to_bytes("users"))
```

It is a common pattern to call `tx_create_bucket_if_not_exists` for all your top-level buckets after you open the database so they exist for future transactions.

You can iterate over all top-level buckets with `tx_for_each`:

```odin
// names_cb prints one top-level bucket
names_cb :: proc(name: []u8, b: ^obolt.Bucket, user_data: rawptr) -> obolt.Error {
	fmt.printf("bucket: {}\n", string(name[:]))
	return .NONE
}

err := obolt.tx_for_each(tx, names_cb, nil)
```

### Using key/value pairs

obolt stores keys and values as raw byte slices (`[]u8`). Convert strings with `obolt.str_to_bytes`.

```odin
err := obolt.bucket_put(b, key, value)
v := obolt.bucket_get(b, key)
err = obolt.bucket_delete(b, key)
```

`bucket_get` does not return an error because retrieval is guaranteed to work short of system failure. It returns the byte slice when the key holds a value and `nil` when the key is missing or names a sub-bucket. A zero-length value stored under a key is different from the key not existing.

Byte slices returned by `bucket_get` are only valid while the transaction is open. Once the transaction is committed or rolled back the memory they point to can be reused or unmapped and accessing it can fault. Copy the bytes into your own buffer before the transaction ends if you need them afterwards.

### Autoincrementing integer

Each bucket carries a 64-bit sequence. `bucket_next_sequence` increments and returns it, which generates unique ids for your keys.

```odin
seq, err := obolt.bucket_next_sequence(b)
cur := obolt.bucket_sequence(b)
err = obolt.bucket_set_sequence(b, 1000)
```

### Iterating over keys

obolt stores keys in byte-sorted order within a bucket, so sequential iteration is fast. Iteration uses a `Cursor`.

```odin
c, err := obolt.bucket_cursor(b)
if err != .NONE {
	return err
}
defer obolt.cursor_close(c)

k, v := obolt.cursor_first(c)
for k != nil {
	fmt.printf("{} = {}\n", string(k[:]), string(v[:]))
	k, v = obolt.cursor_next(c)
}
```

The cursor moves to a specific point in the list of keys and then forward or backward one key at a time.

| Function | Action |
|------|------|
| `cursor_first` | move to the first key |
| `cursor_last` | move to the last key |
| `cursor_seek` | move to the smallest key greater than or equal to the argument |
| `cursor_next` | move to the next key |
| `cursor_prev` | move to the previous key |

Each function returns `(key, value)`. You must position the cursor with `cursor_first`, `cursor_last` or `cursor_seek` before calling `cursor_next` or `cursor_prev`, otherwise they return a `nil` key. At the end of the bucket `cursor_next` returns a `nil` key and the cursor stays on the last element. At the beginning `cursor_prev` returns a `nil` key and the cursor stays on the first element.

When the key is non-nil but the value is nil, the key names a sub-bucket instead of a value. Use `bucket_get_bucket` to open it.

Keys and values returned during iteration are only valid until the cursor moves or the transaction ends.

#### Prefix scans

Combine `cursor_seek` with a prefix test to iterate over a key prefix.

```odin
import "core:slice"

prefix := obolt.str_to_bytes("user:")
k, v := obolt.cursor_seek(c, prefix)
for k != nil && len(k) >= len(prefix) && slice.equal(k[:len(prefix)], prefix) {
	fmt.printf("{} = {}\n", string(k[:]), string(v[:]))
	k, v = obolt.cursor_next(c)
}
```

#### Range scans

Use a sortable key encoding such as RFC 3339 for time keys and scan between two bounds.

```odin
import "core:mem"

end := obolt.str_to_bytes("user:m")
k, v := obolt.cursor_seek(c, obolt.str_to_bytes("user:a"))
for k != nil && mem.compare(k, end) < 0 {
	fmt.printf("{} = {}\n", string(k[:]), string(v[:]))
	k, v = obolt.cursor_next(c)
}
```

#### ForEach

`bucket_foreach` visits every key/value pair and `bucket_foreach_bucket` visits only sub-bucket names. Both are callbacks with `user_data`.

```odin
// foreach_fn prints one key/value pair
foreach_fn :: proc(k: []u8, v: []u8, user_data: rawptr) -> obolt.Error {
	fmt.printf("{} = {}\n", string(k[:]), string(v[:]))
	return .NONE
}

err := obolt.bucket_foreach(b, foreach_fn, nil)

// foreach_bucket_fn prints one sub-bucket name
foreach_bucket_fn :: proc(k: []u8, user_data: rawptr) -> obolt.Error {
	fmt.printf("bucket: {}\n", string(k[:]))
	return .NONE
}

err = obolt.bucket_foreach_bucket(b, foreach_bucket_fn, nil)
```

Keys and values in the callbacks are only valid while the transaction is open.

### Nested buckets

A bucket can hold buckets. The API mirrors the top-level bucket management on the `Tx`.

Create a nested bucket with `bucket_create` on the parent bucket.

```odin
admin, err := obolt.bucket_create(b, obolt.str_to_bytes("admin"))
```

Look up a nested bucket with `bucket_get_bucket`, which returns `nil` when missing.

```odin
sub := obolt.bucket_get_bucket(b, obolt.str_to_bytes("admin"))
```

`bucket_create_if_not_exists` creates only when missing and `bucket_delete_bucket` deletes a nested bucket.

```odin
sub, err := obolt.bucket_create_if_not_exists(b, obolt.str_to_bytes("admin"))
```

```odin
err := obolt.bucket_delete_bucket(b, obolt.str_to_bytes("admin"))
```

Nested buckets isolate data into logical groupings, for example one bucket per account holding users and notes buckets.

### Deleting inside a cursor

`cursor_delete` removes the current key/value pair in a writable transaction.

```odin
k, v := obolt.cursor_first(c)
for k != nil {
	derr := obolt.cursor_delete(c)
	if derr != .NONE {
		return derr
	}
	k, v = obolt.cursor_next(c)
}
```

Removing pairs during iteration may not work properly: the cursor may automatically move to the next position in the current node after each delete and a following `cursor_next` may skip one key/value pair. See the caveat in Limitations.

### Database backups

The database is a single file. `compact` copies the source database into the destination and reclaims free space. A `tx_max_size` of 0 ignores transaction size limits.

```odin
src, err := obolt.db_open("old.db", os.Permissions{.Read_User, .Write_User}, nil)
if err != .NONE {
	return err
}
defer obolt.db_close(src)

dst, err := obolt.db_open("new.db", os.Permissions{.Read_User, .Write_User}, nil)
if err != .NONE {
	return err
}
defer obolt.db_close(dst)

err = obolt.compact(dst, src, 0)
```

Call `tx_copy_file` inside a read-only transaction to take a hot backup to a path without blocking other reads and writes. `tx_copy` streams the same consistent view to any sink through a callback, which allows backup over a network for example.

### Statistics

The database keeps a running count of its internal operations. Grab two snapshots and diff them to see what happened in between.

```odin
s := obolt.db_stats(db)
fmt.printf("pages: {} free: {} tx_n: {}\n", s.tx_stats.page_count, s.free_page_n, s.tx_n)

info := obolt.db_info(db)
fmt.printf("page size: {}\n", info.page_size)
```

`db_stats_sub` and `tx_stats_sub` return the difference between two snapshots.

### Read-only mode

Set `read_only` when opening the database. Read-only mode uses a shared lock so multiple processes can read the same database at the same time, but it blocks any process from opening the database in read-write mode.

```odin
opts := obolt.Options { read_only = true }
db, err := obolt.db_open("example.db", os.Permissions{.Read_User, .Write_User}, &opts)
```

### Logger

`Logger` routes database messages through a callback. The default discards every message. Assign `obolt.logger_default()` to log to stderr, or supply your own procedure.

```odin
// my_logger prints one message
my_logger :: proc(user_data: rawptr, level: obolt.Log_Level, msg: string) {
	fmt.printf("[{}] {}\n", level, msg)
}

db.logger = obolt.Logger { write = my_logger, user_data = nil }
```

### Errors

Every exported function reports failure through the `obolt.Error` enum. `obolt.Error.NONE` means success.

```odin
if err != obolt.Error.NONE {
	fmt.eprintln(obolt.error_to_string(err))
}
```

Normal paths return errors and do not panic. The assertion hooks panic only when `BBOLT_VERIFY` is set.

### Interop with bbolt

Databases written by obolt open in Go's bbolt and vice versa. The format is byte-for-byte identical, verified by the compatibility harness in `tests/compat` which runs the same operation sequences on both sides and compares the resulting files byte for byte after stripping trailing zero padding.

Zero-length values are one deliberate exception. `bucket_put` stores them as zero-length values and every read path returns a non-nil empty slice, distinct from a missing key. bbolt's `Put(key, nil)` stores nil and a same-transaction `Get` returns nil. Database files are unaffected

## Configuration

`BBOLT_VERIFY` enables the internal assertion checks and makes violations panic.
`BBOLT_FAILPOINT` enables the fault injection points used by the test harnesses in `tests/compat`.

## Limitations

The following caveats are inherited from bbolt and apply unchanged because the semantics are frozen to bbolt.

- obolt is good for read intensive workloads. Sequential write performance is also fast but random writes can be slow. Use `db_batch` or add a write-ahead log to mitigate this.
- obolt uses a B+tree internally so there can be a lot of random page access. SSDs provide a significant performance boost over spinning disks.
- Avoid long running read transactions. obolt uses copy-on-write so old pages cannot be reclaimed while an old transaction is using them.
- Byte slices returned by obolt are only valid during a transaction. After commit or rollback the memory they point to can be reused or unmapped and accessing it can fault.
- obolt uses an exclusive write lock on the database file, so one read-write database cannot be shared by multiple processes. Read-only mode uses a shared lock.
- Be careful when using `fill_percent` on a bucket. A high fill percent with random inserts causes very poor page utilization.
- Use larger buckets in general. Small buckets cause poor page utilization once they grow beyond the page size, typically 4KB.
- Bulk loading random writes into a new bucket can be slow because pages do not split until the transaction commits. Inserting more than 100000 random key/value pairs into a single new bucket in one transaction is not advised.
- obolt uses a memory-mapped file so the operating system handles data caching. High memory usage is expected and the OS releases the memory as needed. Databases much larger than physical RAM work fine as long as the mapping fits the virtual address space, which can be a problem on 32-bit systems.
- The data file is endian specific. You cannot copy a database file from a little-endian machine to a big-endian machine and have it work. Most modern CPUs are little endian so this rarely matters.
- obolt cannot truncate the data file and return free pages to the disk. Free pages stay in a freelist inside the file and are reused by later transactions. Deleting large amounts of data does not shrink the file.
- Removing key/value pairs with a cursor during iteration may not work properly. The cursor may automatically move to the next position in the current node after each delete and a following `cursor_next` may skip one key/value pair. See [bbolt pull/611](https://github.com/etcd-io/bbolt/pull/611).

The following known issues are also inherited from bbolt.

- The database can be corrupted during the very first initialization phase by an abrupt power failure. Once the file is initialized this cannot occur. See [etcd issue #16596](https://github.com/etcd-io/etcd/issues/16596).
- Writing a value with a length of 0 always reads back as an empty value. See [bbolt issue #726](https://github.com/etcd-io/bbolt/issues/726#issuecomment-2061694802).
- On Linux the ext4 fast commit feature can corrupt the database through missed ftruncate tracking on kernels without the fixes. Fixed in 5.10.94+, 5.15.17+ and 5.15.27+. See [bbolt issue #562](https://github.com/etcd-io/bbolt/issues/562).

The following limitations are specific to obolt.

- Odin cannot recover panics, so a batch member callback panic terminates the process. bbolt recovers and continues.
- 6 of bbolt's 10 gofail injection points are ported, gated by `BBOLT_FAILPOINT`.
- 20 bbolt database tests are not ported: panic-recovery cases, goroutine-timing cases, 1GB-plus heavy-load cases and Windows-only cases.
- Filesystem-level power-failure testing (dm-flakey, ext4/XFS commit intervals) is not ported.

## License

MIT
