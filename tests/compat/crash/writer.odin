// Command writer hammers the obolt database with committed transactions
// so an external harness can kill it at a random moment. Each iteration
// writes 100 keys plus one marker in a single transaction, so the marker
// value is the watermark of fully committed iterations.
package main

import "../../.."
import "core:fmt"
import "core:os"
import "core:slice"
import "core:time"

main :: proc() {
	if len(os.args) < 2 {
		fmt.eprintln("usage: writer <db> [iterations]")
		os.exit(1)
	}
	iters: int = 1000000
	if len(os.args) > 2 {
		iters = str_to_int(os.args[2])
	}
	db, err := obolt.db_open(os.args[1], os.Permissions{.Read_User, .Write_User}, nil)
	if err != .NONE {
		fmt.eprintf("open failed: {}\n", err)
		os.exit(1)
	}
	uerr := obolt.db_update(db, init_cb, nil)
	if uerr != .NONE {
		fmt.eprintf("init failed: {}\n", uerr)
		os.exit(1)
	}
	state: u64 = 0x9E3779B97F4A7C15
	i: u64 = 0
	for i < u64(iters) {
		uerr := obolt.db_update(db, write_cb, rawptr(&i))
		if uerr != .NONE {
			fmt.eprintf("update failed at {}: {}\n", i, uerr)
			os.exit(1)
		}
		state = state * 6364136223846793005 + 1442695040888963407
		delay := time.Duration((state >> 33) % 20 * 1000000)
		time.sleep(delay)
		i = i + 1
	}
	derr := obolt.db_close(db)
	if derr != .NONE {
		fmt.eprintf("close failed: {}\n", derr)
		os.exit(1)
	}
}

// init_cb creates the data and watermark buckets.
init_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	_, e1 := obolt.tx_create_bucket_if_not_exists(tx, str_to_bytes("data"))
	if e1 != .NONE {
		return e1
	}
	_, e2 := obolt.tx_create_bucket_if_not_exists(tx, str_to_bytes("wm"))
	return e2
}

// write_cb writes 100 keys and the iteration marker in one transaction.
write_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	i := cast(^u64)(user_data)
	data := obolt.tx_bucket(tx, str_to_bytes("data"))
	if data == nil {
		return .BUCKET_NOT_FOUND
	}
	wm := obolt.tx_bucket(tx, str_to_bytes("wm"))
	if wm == nil {
		return .BUCKET_NOT_FOUND
	}
	value := pattern_value()
	defer delete(value)
	for j in 0 ..< 100 {
		key := item_key(i^, u64(j))
		perr := obolt.bucket_put(data, key, value)
		delete(key)
		if perr != .NONE {
			return perr
		}
	}
	mval := int_text(i^)
	merr := obolt.bucket_put(wm, str_to_bytes("marker"), mval)
	delete(mval)
	return merr
}

// item_key renders 'k' plus 8-digit i plus 3-digit j.
item_key :: proc(i: u64, j: u64) -> []u8 {
	out: [dynamic]u8
	out.allocator = context.allocator
	append(&out, 'k')
	append_digits(&out, i, 8)
	append_digits(&out, j, 3)
	return out[:]
}

// int_text renders v as 8-digit decimal text.
int_text :: proc(v: u64) -> []u8 {
	out: [dynamic]u8
	out.allocator = context.allocator
	append_digits(&out, v, 8)
	return out[:]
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

// pattern_value returns the 64-byte value pattern shared with verify.
pattern_value :: proc() -> []u8 {
	v := make([]u8, 64)
	for t in 0 ..< 64 {
		v[t] = u8(t % 251)
	}
	return v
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
