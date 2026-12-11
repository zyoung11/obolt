// Command verify reopens a crashed obolt database, checks the watermark,
// verifies every key below the watermark, and runs the integrity check.
package main

import "../../.."
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strconv"

VResult :: struct {
	fail:   bool,
	marker: int,
}

main :: proc() {
	if len(os.args) < 2 {
		fmt.eprintln("usage: verify <db>")
		os.exit(1)
	}
	db, err := obolt.db_open(os.args[1], os.Permissions{.Read_User, .Write_User}, nil)
	if err != .NONE {
		fmt.eprintf("open failed: {}\n", err)
		os.exit(1)
	}
	res: VResult
	verr := obolt.db_view(db, verify_cb, rawptr(&res))
	if verr != .NONE {
		fmt.eprintf("view failed: {}\n", verr)
		os.exit(1)
	}
	derr := obolt.db_close(db)
	if derr != .NONE {
		fmt.eprintf("close failed: {}\n", derr)
		os.exit(1)
	}
	if res.fail {
		fmt.eprintf("FAIL marker={}\n", res.marker)
		os.exit(1)
	}
	fmt.printf("PASS marker={}\n", res.marker)
}

// verify_cb checks the watermark data and runs the integrity check.
verify_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	res := cast(^VResult)(user_data)
	data := obolt.tx_bucket(tx, str_to_bytes("data"))
	wm := obolt.tx_bucket(tx, str_to_bytes("wm"))
	marker: int = -1
	if wm != nil {
		m := obolt.bucket_get(wm, str_to_bytes("marker"))
		if m != nil {
			v, ok := strconv.parse_int(string(m[:]), 10)
			if ok {
				marker = v
			}
		}
	}
	res.marker = marker
	if marker >= 0 {
		if data == nil {
			fmt.eprintf("data bucket missing with marker present\n")
			res.fail = true
		} else {
			value := pattern_value()
			for i in 0 ..< marker + 1 {
				if res.fail {
					break
				}
				for j in 0 ..< 100 {
					key := item_key(u64(i), u64(j))
					got := obolt.bucket_get(data, key)
					delete(key)
					if got == nil {
						fmt.eprintf("missing iteration {} key j={}\n", i, j)
						res.fail = true
						break
					}
					if len(got) != 64 || got[0] != value[0] {
						fmt.eprintf("bad value at iteration {} key j={}\n", i, j)
						res.fail = true
						break
					}
				}
			}
			delete(value)
		}
	}
	msgs := obolt.tx_integrity_check(tx)
	for msg in msgs {
		fmt.eprintf("integrity: {}\n", msg)
		res.fail = true
	}
	delete(msgs)
	return .NONE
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

// pattern_value returns the 64-byte value pattern shared with writer.
pattern_value :: proc() -> []u8 {
	v := make([]u8, 64)
	for t in 0 ..< 64 {
		v[t] = u8(t % 251)
	}
	return v
}

// str_to_bytes converts a string to a byte slice view.
str_to_bytes :: proc(s: string) -> []u8 {
	return slice.bytes_from_ptr(raw_data(s), len(s))
}
