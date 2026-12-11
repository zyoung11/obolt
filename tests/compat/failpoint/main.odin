// Command failpoint drives obolt under injected faults. The fault is
// selected by the BBOLT_FAILPOINT environment variable read at db_open.
// Subcommands print OK and exit 0 on success, ERR and exit 1 on failure.
package main

import "../../.."
import "core:fmt"
import "core:os"
import "core:slice"

Fill_Ctx :: struct {
	n:     int,
	vsize: int,
}

main :: proc() {
	if len(os.args) < 3 {
		fmt.eprintln("usage: failpoint <open|fill|check> <db> [keys] [vsize]")
		os.exit(1)
	}
	cmd := os.args[1]
	db_path := os.args[2]
	if cmd == "open" {
		db, err := obolt.db_open(db_path, os.Permissions{.Read_User, .Write_User}, nil)
		if err != .NONE {
			fmt.eprintf("ERR open: {}\n", err)
			os.exit(1)
		}
		derr := obolt.db_close(db)
		if derr != .NONE {
			fmt.eprintf("ERR close: {}\n", derr)
			os.exit(1)
		}
		fmt.println("OK")
	} else if cmd == "fill" {
		if len(os.args) < 5 {
			fmt.eprintln("usage: failpoint fill <db> <keys> <vsize>")
			os.exit(1)
		}
		ctx := Fill_Ctx {
			n     = str_to_int(os.args[3]),
			vsize = str_to_int(os.args[4]),
		}
		db, err := obolt.db_open(db_path, os.Permissions{.Read_User, .Write_User}, nil)
		if err != .NONE {
			fmt.eprintf("ERR open: {}\n", err)
			os.exit(1)
		}
		uerr := obolt.db_update(db, fill_cb, rawptr(&ctx))
		if uerr != .NONE {
			fmt.eprintf("ERR fill: {}\n", uerr)
			derr := obolt.db_close(db)
			if derr != .NONE {
				fmt.eprintf("ERR close: {}\n", derr)
				os.exit(1)
			}
			os.exit(1)
		}
		derr := obolt.db_close(db)
		if derr != .NONE {
			fmt.eprintf("ERR close: {}\n", derr)
			os.exit(1)
		}
		fmt.println("OK")
	} else if cmd == "check" {
		db, err := obolt.db_open(db_path, os.Permissions{.Read_User, .Write_User}, nil)
		if err != .NONE {
			fmt.eprintf("ERR open: {}\n", err)
			os.exit(1)
		}
		tx, terr := obolt.db_begin(db, false)
		if terr != .NONE {
			fmt.eprintf("ERR begin: {}\n", terr)
			os.exit(1)
		}
		msgs := obolt.tx_integrity_check(tx)
		failed := len(msgs) > 0
		for m in msgs {
			fmt.println(m)
		}
		delete(msgs)
		obolt.tx_rollback(tx)
		derr := obolt.db_close(db)
		if derr != .NONE {
			fmt.eprintf("ERR close: {}\n", derr)
			os.exit(1)
		}
		if failed {
			os.exit(1)
		}
		fmt.println("OK")
	} else {
		fmt.eprintln("unknown command {}\n", cmd)
		os.exit(1)
	}
}

// fill_cb writes n keys of vsize bytes into the data bucket.
fill_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	ctx := cast(^Fill_Ctx)(user_data)
	b, err := obolt.tx_create_bucket_if_not_exists(tx, str_to_bytes("data"))
	if err != .NONE {
		return err
	}
	value := make([]u8, ctx.vsize)
	for i in 0 ..< ctx.vsize {
		value[i] = u8(i % 251)
	}
	defer delete(value)
	for i in 0 ..< ctx.n {
		key := item_key(i)
		perr := obolt.bucket_put(b, key, value)
		delete(key)
		if perr != .NONE {
			return perr
		}
	}
	return .NONE
}

// item_key renders key plus 8-digit index.
item_key :: proc(i: int) -> []u8 {
	out: [dynamic]u8
	out.allocator = context.allocator
	prefix := "key"
	for j in 0 ..< 3 {
		append(&out, prefix[j])
	}
	append_digits(&out, u64(i), 8)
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
