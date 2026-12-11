package main

import ".."
import "core:fmt"
import "core:os"
import "core:slice"

// example_key and example_value are the sample record of the demo.
example_key :: "hello"
example_value :: "world"

// write_demo opens the database, writes a record and reads it back.
write_demo :: proc(path: string) -> obolt.Error {
	db, err := obolt.db_open(path, os.Permissions{.Read_User, .Write_User}, nil)
	if err != .NONE {
		fmt.eprintln("open failed: {}", obolt.error_to_string(err))
		return err
	}
	defer obolt.db_close(db)

	werr := obolt.db_update(db, write_tx_cb, nil)
	if werr != .NONE {
		fmt.eprintln("update failed: {}", obolt.error_to_string(werr))
		return werr
	}

	roerr := obolt.db_view(db, read_tx_cb, nil)
	if roerr != .NONE {
		fmt.eprintln("view failed: {}", obolt.error_to_string(roerr))
		return roerr
	}
	return .NONE
}

// write_tx_cb creates the bucket and stores the sample record.
write_tx_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	bkt, err := obolt.tx_create_bucket_if_not_exists(tx, obolt.str_to_bytes("greeting"))
	if err != .NONE {
		return err
	}
	return obolt.bucket_put(
		bkt,
		obolt.str_to_bytes(example_key),
		obolt.str_to_bytes(example_value),
	)
}

// read_tx_cb reads the sample record through a cursor.
read_tx_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	bkt := obolt.tx_bucket(tx, obolt.str_to_bytes("greeting"))
	if bkt == nil {
		fmt.eprintln("bucket missing")
		return obolt.Error.BUCKET_NOT_FOUND
	}

	c, err := obolt.bucket_cursor(bkt)
	if err != .NONE {
		return err
	}
	defer obolt.cursor_close(c)

	k, v := obolt.cursor_first(c)
	fmt.printf("cursor first: {} = {}\n", string(k), string(v))

	k, v = obolt.cursor_seek(c, obolt.str_to_bytes(example_key))
	if k == nil || !slice.equal(k, obolt.str_to_bytes(example_key)) {
		fmt.eprintln("seek failed")
		return obolt.Error.BUCKET_NOT_FOUND
	}
	fmt.printf("seek hit: {} = {}\n", string(k), string(v))
	return .NONE
}

// compact_demo compacts the database into a fresh file.
compact_demo :: proc(src_path: string, dst_path: string) -> obolt.Error {
	rs := ro_opts()
	src, err := obolt.db_open(src_path, os.Permissions{.Read_User, .Write_User}, &rs)
	if err != .NONE {
		fmt.eprintln("open src failed: {}", obolt.error_to_string(err))
		return err
	}
	defer obolt.db_close(src)

	_ = os.remove(dst_path)
	dst, derr := obolt.db_open(dst_path, os.Permissions{.Read_User, .Write_User}, nil)
	if derr != .NONE {
		fmt.eprintln("open dst failed: {}", obolt.error_to_string(derr))
		return derr
	}
	defer obolt.db_close(dst)

	cerr := obolt.compact(dst, src, 0)
	if cerr != .NONE {
		fmt.eprintln("compact failed: {}", obolt.error_to_string(cerr))
		return cerr
	}
	fmt.println("compact done")
	return .NONE
}

// check_demo runs the integrity check on a database.
check_demo :: proc(path: string) -> obolt.Error {
	rs := ro_opts()
	db, err := obolt.db_open(path, os.Permissions{.Read_User, .Write_User}, &rs)
	if err != .NONE {
		fmt.eprintln("open failed: {}", obolt.error_to_string(err))
		return err
	}
	defer obolt.db_close(db)

	msgs := obolt.db_integrity_check(db)
	if len(msgs) > 0 {
		for m in msgs {
			fmt.eprintln("integrity: {}", m)
		}
		return obolt.Error.INTERNAL
	}
	fmt.println("integrity check passed")
	return .NONE
}

// ro_opts returns read-only open options.
ro_opts :: proc() -> obolt.Options {
	opts: obolt.Options
	opts.read_only = true
	return opts
}

// main runs the full demo against one database file.
main :: proc() {
	path := "example.obolt"
	defer _ = os.remove(path)

	if write_demo(path) != .NONE {
		os.exit(1)
	}
	if check_demo(path) != .NONE {
		os.exit(1)
	}
	if compact_demo(path, "example_compact.obolt") != .NONE {
		os.exit(1)
	}
	defer _ = os.remove("example_compact.obolt")
	if check_demo("example_compact.obolt") != .NONE {
		os.exit(1)
	}
	fmt.println("example finished")
}
