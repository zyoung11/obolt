// Command conc stress-tests the obolt database with concurrent writer,
// reader and batch threads. Writers own disjoint key ranges, readers
// verify value invariants and repeatable reads inside one snapshot, and
// the final pass verifies the exact committed state.
package main

import "../../.."
import "core:fmt"
import "core:os"
import "core:slice"
import "core:thread"

Worker :: struct {
	db:   ^obolt.DB,
	id:   int,
	n:    int,
	cur:  int,
	fail: bool,
}

Reader :: struct {
	db:    ^obolt.DB,
	iters: int,
	fail:  bool,
}

Batch_Ctx :: struct {
	db:   ^obolt.DB,
	t:    int,
	n:    int,
	cur:  int,
	fail: bool,
}

Config :: struct {
	db_path:       string,
	writers:       int,
	readers:       int,
	ops:           int,
	batch_threads: int,
	batch_ops:     int,
}

main :: proc() {
	if len(os.args) < 2 {
		fmt.eprintln("usage: conc <db> <writers> <readers> <ops> <batch_threads> <batch_ops>")
		os.exit(1)
	}
	cfg: Config
	cfg.db_path = os.args[1]
	cfg.writers = str_to_int(os.args[2])
	cfg.readers = str_to_int(os.args[3])
	cfg.ops = str_to_int(os.args[4])
	cfg.batch_threads = str_to_int(os.args[5])
	cfg.batch_ops = str_to_int(os.args[6])

	db, err := obolt.db_open(cfg.db_path, os.Permissions{.Read_User, .Write_User}, nil)
	if err != .NONE {
		fmt.eprintf("open failed: {}\n", err)
		os.exit(1)
	}
	uerr := obolt.db_update(db, init_cb, nil)
	if uerr != .NONE {
		fmt.eprintf("init failed: {}\n", uerr)
		os.exit(1)
	}

	workers: [dynamic]Worker
	workers.allocator = context.allocator
	reader_ctx: [dynamic]Reader
	reader_ctx.allocator = context.allocator
	batch_ctx: [dynamic]Batch_Ctx
	batch_ctx.allocator = context.allocator
	threads: [dynamic]^thread.Thread
	threads.allocator = context.allocator

	for w in 0 ..< cfg.writers {
		append(&workers, Worker{db = db, id = w, n = cfg.ops})
	}
	for r in 0 ..< cfg.readers {
		append(&reader_ctx, Reader{db = db, iters = 50})
	}
	for t in 0 ..< cfg.batch_threads {
		append(&batch_ctx, Batch_Ctx{db = db, t = t, n = cfg.batch_ops})
	}
	for w in 0 ..< cfg.writers {
		append(
			&threads,
			thread.create_and_start_with_data(
				rawptr(&workers[w]),
				writer_thread,
				nil,
				.Normal,
				false,
			),
		)
	}
	for r in 0 ..< cfg.readers {
		append(
			&threads,
			thread.create_and_start_with_data(
				rawptr(&reader_ctx[r]),
				reader_thread,
				nil,
				.Normal,
				false,
			),
		)
	}
	for t in 0 ..< cfg.batch_threads {
		append(
			&threads,
			thread.create_and_start_with_data(
				rawptr(&batch_ctx[t]),
				batch_thread,
				nil,
				.Normal,
				false,
			),
		)
	}
	for t in threads {
		thread.join(t)
		thread.destroy(t)
	}

	failed := false
	for w in workers {
		if w.fail {
			failed = true
		}
	}
	for r in reader_ctx {
		if r.fail {
			failed = true
		}
	}
	for b in batch_ctx {
		if b.fail {
			failed = true
		}
	}
	if !failed {
		uerr := obolt.db_view(db, final_cb, rawptr(&cfg))
		if uerr != .NONE {
			fmt.eprintf("final view failed: {}\n", uerr)
			failed = true
		}
	}
	derr := obolt.db_close(db)
	if derr != .NONE {
		fmt.eprintf("close failed: {}\n", derr)
		os.exit(1)
	}
	delete(workers)
	delete(reader_ctx)
	delete(batch_ctx)
	delete(threads)
	if failed {
		fmt.println("FAIL")
		os.exit(1)
	}
	fmt.println("PASS")
}

// init_cb creates the data and batch buckets.
init_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	_, e1 := obolt.tx_create_bucket_if_not_exists(tx, str_to_bytes("data"))
	if e1 != .NONE {
		return e1
	}
	_, e2 := obolt.tx_create_bucket_if_not_exists(tx, str_to_bytes("batch"))
	return e2
}

// writer_thread writes all of its keys, then deletes the first half.
writer_thread :: proc(data: rawptr) {
	w := cast(^Worker)(data)
	for j in 0 ..< w.n {
		w.cur = j
		uerr := obolt.db_update(w.db, put_cb, data)
		if uerr != .NONE {
			fmt.eprintf("writer {} put j={} failed: {}\n", w.id, j, uerr)
			w.fail = true
			return
		}
	}
	for j in 0 ..< w.n / 2 {
		w.cur = j
		uerr := obolt.db_update(w.db, del_cb, data)
		if uerr != .NONE {
			fmt.eprintf("writer {} del j={} failed: {}\n", w.id, j, uerr)
			w.fail = true
			return
		}
	}
}

// put_cb writes one key of the writer's disjoint range.
put_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	w := cast(^Worker)(user_data)
	b := obolt.tx_bucket(tx, str_to_bytes("data"))
	if b == nil {
		return .BUCKET_NOT_FOUND
	}
	key := worker_key(w.id, u64(w.cur))
	value := worker_value(w.id, u64(w.cur))
	defer delete(value)
	err := obolt.bucket_put(b, key, value)
	delete(key)
	return err
}

// del_cb deletes one key of the writer's first half.
del_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	w := cast(^Worker)(user_data)
	b := obolt.tx_bucket(tx, str_to_bytes("data"))
	if b == nil {
		return .BUCKET_NOT_FOUND
	}
	key := worker_key(w.id, u64(w.cur))
	err := obolt.bucket_delete(b, key)
	delete(key)
	return err
}

// reader_thread runs repeated read snapshots.
reader_thread :: proc(data: rawptr) {
	r := cast(^Reader)(data)
	for it in 0 ..< r.iters {
		uerr := obolt.db_view(r.db, view_cb, data)
		if uerr != .NONE {
			fmt.eprintf("reader view failed: {}\n", uerr)
			r.fail = true
			return
		}
	}
}

// view_cb walks the data bucket, checks the value invariant of every entry
// and re-reads every key inside the same snapshot.
view_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	r := cast(^Reader)(user_data)
	b := obolt.tx_bucket(tx, str_to_bytes("data"))
	if b == nil {
		return .BUCKET_NOT_FOUND
	}
	c, cerr := obolt.bucket_cursor(b)
	if cerr != .NONE {
		fmt.eprintf("reader cursor failed: {}\n", cerr)
		r.fail = true
		return cerr
	}
	defer obolt.cursor_close(c)
	k, v, flags := obolt.cursor_first_raw(c)
	for k != nil {
		if (flags & obolt.BUCKET_LEAF_FLAG) == 0 {
			wid, j, ok := parse_worker_key(k)
			if !ok {
				fmt.eprintf("reader: unexpected key len={}\n", len(k))
				r.fail = true
			} else {
				if len(v) == 0 || v[0] != value0(wid, j) {
					fmt.eprintf("reader: value invariant broken at key {}\n", string(k[:]))
					r.fail = true
				}
				v2 := obolt.bucket_get(b, k)
				if v2 == nil || !slice.equal(v[:], v2[:]) {
					fmt.eprintf("reader: repeatable read broken at key {}\n", string(k[:]))
					r.fail = true
				}
			}
		}
		k, v, flags = obolt.cursor_next_raw(c)
	}
	return .NONE
}

// batch_thread submits batch writes for its own key range.
batch_thread :: proc(data: rawptr) {
	bc := cast(^Batch_Ctx)(data)
	for j in 0 ..< bc.n {
		bc.cur = j
		uerr := obolt.db_batch(bc.db, batch_cb, data)
		if uerr != .NONE {
			fmt.eprintf("batch {} j={} failed: {}\n", bc.t, j, uerr)
			bc.fail = true
			return
		}
	}
}

// batch_cb writes one key of the batch thread's range.
batch_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	bc := cast(^Batch_Ctx)(user_data)
	b := obolt.tx_bucket(tx, str_to_bytes("batch"))
	if b == nil {
		return .BUCKET_NOT_FOUND
	}
	key := batch_key(bc.t, u64(bc.cur))
	value := batch_value(bc.t, u64(bc.cur))
	defer delete(value)
	err := obolt.bucket_put(b, key, value)
	delete(key)
	return err
}

// final_cb verifies the exact committed state after all threads joined.
final_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	cfg := cast(^Config)(user_data)
	data := obolt.tx_bucket(tx, str_to_bytes("data"))
	batch := obolt.tx_bucket(tx, str_to_bytes("batch"))
	if data == nil || batch == nil {
		fmt.eprintf("final: bucket missing\n")
		return .BUCKET_NOT_FOUND
	}
	for w in 0 ..< cfg.writers {
		for j in cfg.ops / 2 ..< cfg.ops {
			key := worker_key(w, u64(j))
			v := obolt.bucket_get(data, key)
			delete(key)
			if v == nil || v[0] != value0(w, u64(j)) {
				fmt.eprintf("final: writer {} key j={} wrong\n", w, j)
				return .INTERNAL
			}
		}
		for j in 0 ..< cfg.ops / 2 {
			key := worker_key(w, u64(j))
			v := obolt.bucket_get(data, key)
			delete(key)
			if v != nil {
				fmt.eprintf("final: writer {} deleted key j={} still present\n", w, j)
				return .INTERNAL
			}
		}
	}
	for t in 0 ..< cfg.batch_threads {
		for j in 0 ..< cfg.batch_ops {
			key := batch_key(t, u64(j))
			v := obolt.bucket_get(batch, key)
			delete(key)
			if v == nil || v[0] != value0(t, u64(j) + 100000) {
				fmt.eprintf("final: batch {} key j={} wrong\n", t, j)
				return .INTERNAL
			}
		}
	}
	return .NONE
}

// worker_key renders 'w' plus 2-digit id plus 8-digit j.
worker_key :: proc(w: int, j: u64) -> []u8 {
	out: [dynamic]u8
	out.allocator = context.allocator
	append(&out, 'w')
	append_digits(&out, u64(w), 2)
	append(&out, 'k')
	append_digits(&out, j, 8)
	return out[:]
}

// batch_key renders 'b' plus 2-digit id plus 8-digit j.
batch_key :: proc(t: int, j: u64) -> []u8 {
	out: [dynamic]u8
	out.allocator = context.allocator
	append(&out, 'b')
	append_digits(&out, u64(t), 2)
	append(&out, 'k')
	append_digits(&out, j, 8)
	return out[:]
}

// parse_worker_key decodes a worker key and returns the id and index.
parse_worker_key :: proc(k: []u8) -> (w: int, j: u64, ok: bool) {
	if len(k) != 12 || k[0] != 'w' || k[3] != 'k' {
		return 0, 0, false
	}
	w = int(k[1] - '0') * 10 + int(k[2] - '0')
	j = 0
	for i in 4 ..< 12 {
		j = j * 10 + u64(k[i] - '0')
	}
	return w, j, true
}

// value0 returns the deterministic first value byte for id and index.
value0 :: proc(id: int, j: u64) -> u8 {
	return u8((id * 13 + int(j) * 7) % 251)
}

// worker_value returns the 64-byte value of a writer key.
worker_value :: proc(w: int, j: u64) -> []u8 {
	v := make([]u8, 64)
	first := value0(w, j)
	for t in 0 ..< 64 {
		v[t] = first
	}
	return v
}

// batch_value returns the 64-byte value of a batch key.
batch_value :: proc(t: int, j: u64) -> []u8 {
	v := make([]u8, 64)
	first := value0(t, j + 100000)
	for x in 0 ..< 64 {
		v[x] = first
	}
	return v
}

// append_digits appends v zero-padded to width digits.
append_digits :: proc(out: ^[dynamic]u8, v: u64, width: int) {
	digits: [dynamic]u8
	digits.allocator = context.allocator
	n := v
	if n == 0 {
		append(&digits, '0')
	}
	for n > 0 {
		append(&digits, u8('0' + n % 10))
		n = n / 10
	}
	for len(digits) < width {
		append(&digits, '0')
	}
	for k in 0 ..< len(digits) {
		append(out, digits[len(digits) - 1 - k])
	}
	delete(digits)
}

// str_to_int parses a non-negative decimal integer.
str_to_int :: proc(s: string) -> int {
	v: int = 0
	for idx in 0 ..< len(s) {
		c := s[idx]
		if c < '0' || c > '9' {
			break
		}
		v = v * 10 + int(c - '0')
	}
	return v
}

// str_to_bytes converts a string to a byte slice view.
str_to_bytes :: proc(s: string) -> []u8 {
	return slice.bytes_from_ptr(raw_data(s), len(s))
}
