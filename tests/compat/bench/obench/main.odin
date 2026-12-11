// Command obench mirrors the bbolt bench workloads against obolt. It
// runs one write phase and one read phase and prints machine-readable
// throughput lines for tests/compat/bench/run.sh.
package main

import "../../../.."
import "core:fmt"
import "core:os"
import "core:slice"
import "core:time"

Batch_Ctx :: struct {
	batch:      i64,
	key_size:   int,
	value_size: int,
	rnd:        bool,
	seq_count:  i64,
	rng:        u64,
	keys:       ^[dynamic]u64,
}

Rnd_Read_Ctx :: struct {
	keys:     []u64,
	key_size: int,
	count:    i64,
}

main :: proc() {
	if len(os.args) < 9 {
		fmt.eprintln(
			"usage: obench <db> <write_mode> <read_mode> <count> <batch_size> <key_size> <value_size> <no_sync>",
		)
		os.exit(1)
	}
	db_path := os.args[1]
	write_mode := os.args[2]
	read_mode := os.args[3]
	count := str_to_i64(os.args[4])
	batch_size := str_to_i64(os.args[5])
	key_size := str_to_int(os.args[6])
	value_size := str_to_int(os.args[7])
	no_sync := os.args[8] != "0"
	initial_mmap: i64 = 0
	if len(os.args) > 9 {
		initial_mmap = str_to_i64(os.args[9])
	}

	if batch_size <= 0 {
		batch_size = count
	}
	rnd_write := write_mode == "rnd"
	collect_keys := read_mode == "rnd"

	opts := obolt.Options {
		no_sync           = no_sync,
		initial_mmap_size = initial_mmap,
	}
	db, err := obolt.db_open(db_path, os.Permissions{.Read_User, .Write_User}, &opts)
	if err != .NONE {
		fmt.eprintf("open failed: {}\n", err)
		os.exit(1)
	}

	keys: [dynamic]u64
	keys.allocator = context.allocator

	write_ctx := Batch_Ctx {
		batch      = batch_size,
		key_size   = key_size,
		value_size = value_size,
		rnd        = rnd_write,
		rng        = 0x2545F4914F6CDD1D,
		keys       = nil,
	}
	t0 := time.now()
	i: i64 = 0
	for i < count {
		batch := batch_size
		if i + batch > count {
			batch = count - i
		}
		write_ctx.batch = batch
		if collect_keys {
			write_ctx.keys = &keys
		}
		uerr := obolt.db_update(db, batch_cb, rawptr(&write_ctx))
		if uerr != .NONE {
			fmt.eprintf("write failed at {}: {}\n", i, uerr)
			os.exit(1)
		}
		i = i + batch
	}
	write_ns := i64(time.since(t0))

	read_ops: i64 = 0
	t1 := time.now()
	if read_mode == "seq" {
		for {
			verr := obolt.db_view(db, seq_read_cb, rawptr(&read_ops))
			if verr != .NONE {
				fmt.eprintf("read failed: {}\n", verr)
				os.exit(1)
			}
			if time.since(t1) >= time.Second {
				break
			}
		}
	} else {
		rctx := Rnd_Read_Ctx {
			keys     = keys[:],
			key_size = key_size,
		}
		for {
			verr := obolt.db_view(db, rnd_read_cb, rawptr(&rctx))
			if verr != .NONE {
				fmt.eprintf("read failed: {}\n", verr)
				os.exit(1)
			}
			if time.since(t1) >= time.Second {
				break
			}
		}
		read_ops = rctx.count
	}
	read_ns := i64(time.since(t1))

	derr := obolt.db_close(db)
	if derr != .NONE {
		fmt.eprintf("close failed: {}\n", derr)
		os.exit(1)
	}

	fmt.printf("WRITE {} {}\n", count, write_ns)
	fmt.printf("READ {} {}\n", read_ops, read_ns)
	delete(keys)
}

// batch_cb writes one batch of sequential or random keys.
batch_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	ctx := cast(^Batch_Ctx)(user_data)
	b, err := obolt.tx_create_bucket_if_not_exists(tx, str_to_bytes("bench"))
	if err != .NONE {
		return err
	}
	value := make([]u8, ctx.value_size)
	defer delete(value)
	for j in 0 ..< ctx.batch {
		ksrc: u32
		if ctx.rnd {
			ctx.rng = ctx.rng * 6364136223846793005 + 1442695040888963407
			ksrc = u32((ctx.rng >> 33) & 0xFFFFFFFF)
		} else {
			ctx.seq_count = ctx.seq_count + 1
			ksrc = u32(ctx.seq_count)
		}
		key := make_key(ctx.key_size, ksrc)
		perr := obolt.bucket_put(b, key, value)
		delete(key)
		if perr != .NONE {
			return perr
		}
		if ctx.keys != nil {
			append(ctx.keys, u64(ksrc))
		}
	}
	return .NONE
}

// seq_read_cb walks the bench bucket with a cursor and counts entries.
seq_read_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	ops := cast(^i64)(user_data)
	b := obolt.tx_bucket(tx, str_to_bytes("bench"))
	if b == nil {
		return .BUCKET_NOT_FOUND
	}
	c, cerr := obolt.bucket_cursor(b)
	if cerr != .NONE {
		return cerr
	}
	defer obolt.cursor_close(c)
	k, v, flags := obolt.cursor_first_raw(c)
	for k != nil {
		if (flags & obolt.BUCKET_LEAF_FLAG) == 0 && len(v) == 0 {
			fmt.eprintln("read: empty value\n")
			os.exit(1)
		}
		ops^ = ops^ + 1
		k, v, flags = obolt.cursor_next_raw(c)
	}
	return .NONE
}

// rnd_read_cb point-gets every collected key and counts them.
rnd_read_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	rctx := cast(^Rnd_Read_Ctx)(user_data)
	b := obolt.tx_bucket(tx, str_to_bytes("bench"))
	if b == nil {
		return .BUCKET_NOT_FOUND
	}
	for idx in 0 ..< len(rctx.keys) {
		key := make_key(rctx.key_size, u32(rctx.keys[idx]))
		v := obolt.bucket_get(b, key)
		delete(key)
		if v == nil {
			fmt.eprintln("read: missing key\n")
			os.exit(1)
		}
		rctx.count = rctx.count + 1
	}
	return .NONE
}

// make_key renders a big-endian u32 key inside a key_size buffer.
make_key :: proc(size: int, k: u32) -> []u8 {
	out: [dynamic]u8
	out.allocator = context.allocator
	append(&out, u8(k >> 24))
	append(&out, u8(k >> 16))
	append(&out, u8(k >> 8))
	append(&out, u8(k))
	for i in 4 ..< size {
		append(&out, 0)
	}
	return out[:]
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

// str_to_i64 parses a decimal integer.
str_to_i64 :: proc(s: string) -> i64 {
	v: i64 = 0
	for idx in 0 ..< len(s) {
		c := s[idx]
		if c < '0' || c > '9' {
			break
		}
		v = v * 10 + i64(c - '0')
	}
	return v
}

// str_to_bytes converts a string to a byte slice view.
str_to_bytes :: proc(s: string) -> []u8 {
	return slice.bytes_from_ptr(raw_data(s), len(s))
}
