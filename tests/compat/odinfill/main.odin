// Command oboltfill drives obolt for the obolt L4 compatibility tests.
// It replays a fixed op sequence into one database and can dump the
// database state (root bucket dump plus freelist ids) as JSON. The output
// format matches tests/compat/godriver.
package main

import "../../.."
import "core:encoding/hex"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"

op_fill :: "fill"
op_del :: "del"
op_mk :: "mk"
op_rm :: "rm"

pgid_no_freelist :: 0xFFFFFFFFFFFFFFFF

// Op mirrors one JSON entry of the shared ops file.
Op :: struct {
	kind:  string,
	index: int,
	count: int,
	name:  string,
}

// Ops_File is the decoded ops file.
Ops_File :: struct {
	ops: [dynamic]Op,
}

// Cmd mirrors one JSONL fuzz command.
Cmd :: struct {
	op:     string,
	bucket: string,
	key:    string,
	val:    string,
}

// Cmds is the decoded command file.
Cmds :: struct {
	cmds: [dynamic]Cmd,
}

// Entry mirrors one key-value pair of the state dump.
Entry :: struct {
	key: string,
	val: string,
}

// Bucket_Dump mirrors one bucket dump of the state.
Bucket_Dump :: struct {
	path:    [dynamic]string,
	entries: [dynamic]Entry,
}

// State mirrors the whole state dump, matching godriver's JSON layout.
State :: struct {
	root_pgid:     u64 `json:"root_pgid"`,
	root_sequence: u64 `json:"root_sequence"`,
	pgid:          u64 `json:"pgid"`,
	txid:          u64 `json:"txid"`,
	num_seeds:     u64 `json:"num_seeds"`,
	freelist_ids:  [dynamic]u64 `json:"freelist_ids"`,
	buckets:       [dynamic]Bucket_Dump `json:"buckets"`,
}

// main dispatches run and dump commands.
main :: proc() {
	if len(os.args) < 2 {
		fmt.eprintln("usage: oboltfill <run|dump|freelist|meta> <db> [ops.json|state.json]")
		os.exit(1)
	}
	cmd := os.args[1]
	if cmd == "run" {
		if len(os.args) != 4 && len(os.args) != 6 {
			fmt.eprintln("usage: oboltfill run <db> <ops.json> [page_size freelist]")
			os.exit(1)
		}
		ps := i64(4096)
		ft := obolt.Freelist_Type.Array
		if len(os.args) == 6 {
			n, cerr := strconv.parse_int(os.args[4], 10)
			if !cerr {
				fmt.eprintf("bad page size {}\n", os.args[4])
				os.exit(1)
			}
			ps = i64(n)
			if os.args[5] == "array" {
				ft = obolt.Freelist_Type.Array
			} else if os.args[5] == "hashmap" {
				ft = obolt.Freelist_Type.HashMap
			} else {
				fmt.eprintf("unknown freelist {}\n", os.args[5])
				os.exit(1)
			}
		}
		run(os.args[2], os.args[3], ps, ft)
	} else if cmd == "dump" {
		if len(os.args) != 4 {
			fmt.eprintln("usage: oboltfill dump <db> <state.json>")
			os.exit(1)
		}
		dump(os.args[2], os.args[3])
	} else if cmd == "fuzzrun" {
		if len(os.args) != 5 {
			fmt.eprintln("usage: oboltfill fuzzrun <db> <commands.jsonl> <states.jsonl>")
			os.exit(1)
		}
		fuzz_run(os.args[2], os.args[3], os.args[4])
	} else if cmd == "freelist" {
		if len(os.args) != 3 {
			fmt.eprintln("usage: oboltfill freelist <db>")
			os.exit(1)
		}
		show_freelist(os.args[2])
	} else if cmd == "meta" {
		if len(os.args) != 3 {
			fmt.eprintln("usage: oboltfill meta <db>")
			os.exit(1)
		}
		show_meta(os.args[2])
	} else {
		fmt.eprintf("unknown command {}\n", cmd)
		os.exit(1)
	}
}

// run replays the ops file into the database, one transaction per op.
run :: proc(db_path: string, ops_path: string, page_size: i64, ft: obolt.Freelist_Type) {
	ops := load_ops(ops_path)
	opts := obolt.Options {
		no_sync       = true,
		freelist_type = ft,
		page_size     = page_size,
	}
	db, err := obolt.db_open(db_path, os.Permissions{.Read_User, .Write_User}, &opts)
	if err != .NONE {
		fmt.eprintf("open failed: {}\n", err)
		os.exit(1)
	}
	for &op in ops.ops {
		uerr := obolt.db_update(db, op_cb, rawptr(&op))
		if uerr != .NONE {
			fmt.eprintf("update kind={} index={} failed: {}\n", op.kind, op.index, uerr)
			os.exit(1)
		}
	}
	derr := obolt.db_close(db)
	if derr != .NONE {
		fmt.eprintf("close failed: {}\n", derr)
		os.exit(1)
	}
}

// op_cb applies one op inside a writable transaction.
op_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	op := cast(^Op)(user_data)
	root, err := obolt.tx_create_bucket_if_not_exists(tx, str_to_bytes("root"))
	if err != .NONE {
		return err
	}
	if op.kind == op_fill {
		data, derr := obolt.bucket_create_if_not_exists(root, str_to_bytes("data"))
		if derr != .NONE {
			return derr
		}
		value := pattern_value()
		defer delete(value)
		for i in op.index ..< op.index + op.count {
			key := key_bytes(i)
			perr := obolt.bucket_put(data, key, value)
			delete(key)
			if perr != .NONE {
				return perr
			}
		}
	} else if op.kind == op_del {
		data := obolt.bucket_get_bucket(root, str_to_bytes("data"))
		if data == nil {
			return .BUCKET_NOT_FOUND
		}
		key := key_bytes(op.index)
		derr := obolt.bucket_delete(data, key)
		delete(key)
		return derr
	} else if op.kind == op_mk {
		_, merr := obolt.bucket_create(root, str_to_bytes(op.name))
		return merr
	} else if op.kind == op_rm {
		return obolt.bucket_delete_bucket(root, str_to_bytes(op.name))
	}
	return .NONE
}

// dump writes the database state as JSON matching godriver's layout.
dump :: proc(db_path: string, out_path: string) {
	opts := obolt.Options {
		read_only = true,
	}
	db, err := obolt.db_open(db_path, os.Permissions{.Read_User, .Write_User}, &opts)
	if err != .NONE {
		fmt.eprintf("open failed: {}\n", err)
		os.exit(1)
	}
	st := State{}
	st.freelist_ids.allocator = context.allocator
	st.buckets.allocator = context.allocator
	verr := obolt.db_view(db, dump_cb, rawptr(&st))
	if verr != .NONE {
		fmt.eprintf("view failed: {}\n", verr)
		os.exit(1)
	}
	derr := obolt.db_close(db)
	if derr != .NONE {
		fmt.eprintf("close failed: {}\n", derr)
		os.exit(1)
	}
	write_state_json(out_path, &st)
}

// dump_cb records the state inside a read-only transaction.
dump_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	st := cast(^State)(user_data)
	meta := tx.meta
	st.txid = u64(meta.txid)
	st.pgid = u64(meta.pgid)
	st.root_pgid = u64(meta.root.root)
	st.root_sequence = u64(meta.root.sequence)

	root := obolt.tx_bucket(tx, str_to_bytes("root"))
	if root == nil {
		return .BUCKET_NOT_FOUND
	}

	if meta.freelist != pgid_no_freelist {
		p := obolt.tx_page(tx, meta.freelist)
		ids, ferr := obolt.page_freelist_page_ids(p)
		if ferr != .NONE {
			return ferr
		}
		st.num_seeds = u64(len(ids))
		for id in ids {
			append(&st.freelist_ids, u64(id))
		}
	}

	dump_bucket(root, st, []string{"root"})
	return .NONE
}

// dump_bucket appends one bucket and recurses into child buckets.
dump_bucket :: proc(b: ^obolt.Bucket, st: ^State, path: []string) {
	d: Bucket_Dump
	d.path.allocator = context.allocator
	d.entries.allocator = context.allocator
	for p in path {
		append(&d.path, p)
	}
	children: [dynamic]string
	children.allocator = context.allocator
	walk_entries(b, &d, &children)
	append(&st.buckets, d)
	for i in 0 ..< len(children) {
		name := children[i]
		sub := obolt.bucket_get_bucket(b, str_to_bytes(name))
		if sub == nil {
			fmt.eprintf("child bucket missing: {}\n", name)
			os.exit(1)
		}
		new_path: [dynamic]string
		new_path.allocator = context.allocator
		for p in path {
			append(&new_path, p)
		}
		append(&new_path, name)
		dump_bucket(sub, st, new_path[:])
		delete(new_path)
	}
	delete(children)
}

// walk_entries copies every key/value pair into owned hex strings and
// collects the child bucket names. The cursor returns borrowed page
// memory, so hex_bytes owns every byte it hands over.
walk_entries :: proc(b: ^obolt.Bucket, d: ^Bucket_Dump, children: ^[dynamic]string) {
	c, cerr := obolt.bucket_cursor(b)
	if cerr != .NONE {
		fmt.eprintf("cursor failed: {}\n", cerr)
		os.exit(1)
	}
	defer obolt.cursor_close(c)
	k, v, flags := obolt.cursor_first_raw(c)
	for k != nil {
		if (flags & obolt.BUCKET_LEAF_FLAG) != 0 {
			name, nerr := strings.clone_from_bytes(k[:])
			if nerr != nil {
				fmt.eprintf("clone name failed\n")
				os.exit(1)
			}
			append(children, name)
			e: Entry
			e.key = hex_string(k)
			append(&d.entries, e)
		} else {
			e: Entry
			e.key = hex_string(k)
			e.val = hex_string(v)
			append(&d.entries, e)
		}
		k, v, flags = obolt.cursor_next_raw(c)
	}
}

// hex_string encodes b as lowercase hex into an owned string.
hex_string :: proc(b: []u8) -> string {
	if len(b) == 0 {
		return ""
	}
	enc, aerr := hex.encode(b)
	if aerr != nil {
		fmt.eprintf("hex encode failed\n")
		os.exit(1)
	}
	s, cerr := strings.clone_from_bytes(enc[:])
	if cerr != nil {
		fmt.eprintf("hex clone failed\n")
		os.exit(1)
	}
	delete(enc)
	return s
}

// show_freelist prints the freelist ids of the database.
show_freelist :: proc(db_path: string) {
	opts := obolt.Options {
		read_only = true,
	}
	db, err := obolt.db_open(db_path, os.Permissions{.Read_User, .Write_User}, &opts)
	if err != .NONE {
		fmt.eprintf("open failed: {}\n", err)
		os.exit(1)
	}
	defer obolt.db_close(db)
	tx, terr := obolt.db_begin(db, false)
	if terr != .NONE {
		fmt.eprintf("begin failed: {}\n", terr)
		os.exit(1)
	}
	defer obolt.tx_rollback(tx)
	meta := tx.meta
	if meta.freelist == pgid_no_freelist {
		fmt.println("no freelist")
		return
	}
	p := obolt.tx_page(tx, meta.freelist)
	ids, ferr := obolt.page_freelist_page_ids(p)
	if ferr != .NONE {
		fmt.eprintf("freelist read failed: {}\n", ferr)
		os.exit(1)
	}
	fmt.printf("count={}\n", len(ids))
	for id in ids {
		fmt.printf("{}\n", id)
	}
}

// show_meta prints the active meta page fields.
show_meta :: proc(db_path: string) {
	opts := obolt.Options {
		read_only = true,
	}
	db, err := obolt.db_open(db_path, os.Permissions{.Read_User, .Write_User}, &opts)
	if err != .NONE {
		fmt.eprintf("open failed: {}\n", err)
		os.exit(1)
	}
	defer obolt.db_close(db)
	tx, terr := obolt.db_begin(db, false)
	if terr != .NONE {
		fmt.eprintf("begin failed: {}\n", terr)
		os.exit(1)
	}
	defer obolt.tx_rollback(tx)
	meta := tx.meta
	fmt.printf(
		"txid={} pgid={} root={} freelist={} seq={}\n",
		meta.txid,
		meta.pgid,
		meta.root.root,
		meta.freelist,
		meta.root.sequence,
	)
}

// load_ops decodes the ops file.
load_ops :: proc(path: string) -> Ops_File {
	data, rerr := os.read_entire_file(path, context.allocator)
	if rerr != nil {
		fmt.eprintf("read ops failed: {}\n", rerr)
		os.exit(1)
	}
	f: Ops_File
	f.ops.allocator = context.allocator
	jerr := json.unmarshal(data, &f)
	delete(data)
	if jerr != nil {
		fmt.eprintf("unmarshal ops failed: {}\n", jerr)
		os.exit(1)
	}
	return f
}

// fuzz_run replays one command per transaction and records the state
// snapshot after every command as one JSON line.
fuzz_run :: proc(db_path: string, cmds_path: string, states_path: string) {
	cmds := load_cmds(cmds_path)
	opts := obolt.Options {
		no_sync       = true,
		freelist_type = .Array,
		page_size     = 4096,
	}
	db, err := obolt.db_open(db_path, os.Permissions{.Read_User, .Write_User}, &opts)
	if err != .NONE {
		fmt.eprintf("open failed: {}\n", err)
		os.exit(1)
	}
	uerr := obolt.db_update(db, init_root_cb, nil)
	if uerr != .NONE {
		fmt.eprintf("init root failed: {}\n", uerr)
		os.exit(1)
	}
	f, oerr := os.create(states_path)
	if oerr != nil {
		fmt.eprintf("create states failed: {}\n", oerr)
		os.exit(1)
	}
	defer os.close(f)
	for &c in cmds.cmds {
		uerr := obolt.db_update(db, apply_cmd_cb, rawptr(&c))
		if uerr != .NONE {
			fmt.eprintf("apply op={} bucket={} key={} failed: {}\n", c.op, c.bucket, c.key, uerr)
			os.exit(1)
		}
		st: State
		st.freelist_ids.allocator = context.allocator
		st.buckets.allocator = context.allocator
		verr := obolt.db_view(db, dump_cb, rawptr(&st))
		if verr != .NONE {
			fmt.eprintf("view failed: {}\n", verr)
			os.exit(1)
		}
		data, merr := json.marshal(st)
		if merr != nil {
			fmt.eprintf("marshal state failed: {}\n", merr)
			os.exit(1)
		}
		_, werr := os.write(f, data)
		if werr != nil {
			fmt.eprintf("write state failed\n")
			os.exit(1)
		}
		os.write(f, str_to_bytes("\n"))
		delete(data)
		delete(st.buckets)
		delete(st.freelist_ids)
	}
	derr := obolt.db_close(db)
	if derr != .NONE {
		fmt.eprintf("close failed: {}\n", derr)
		os.exit(1)
	}
}

// init_root_cb creates the root bucket before the fuzz commands run.
init_root_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	_, err := obolt.tx_create_bucket_if_not_exists(tx, str_to_bytes("root"))
	return err
}

// apply_cmd_cb applies one fuzz command inside a writable transaction.
apply_cmd_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	c := cast(^Cmd)(user_data)
	root := obolt.tx_bucket(tx, str_to_bytes("root"))
	if root == nil {
		return .BUCKET_NOT_FOUND
	}
	if c.op == "put" {
		b := obolt.bucket_get_bucket(root, str_to_bytes(c.bucket))
		if b == nil {
			return .BUCKET_NOT_FOUND
		}
		val, ok := hex.decode(str_to_bytes(c.val))
		if !ok {
			fmt.eprintf("bad hex val\n")
			os.exit(1)
		}
		defer delete(val)
		return obolt.bucket_put(b, str_to_bytes(c.key), val)
	} else if c.op == "get" {
		b := obolt.bucket_get_bucket(root, str_to_bytes(c.bucket))
		if b == nil {
			return .BUCKET_NOT_FOUND
		}
		v := obolt.bucket_get(b, str_to_bytes(c.key))
		if v == nil {
			fmt.eprintf("get: key {} missing in bucket {}\n", c.key, c.bucket)
			os.exit(1)
		}
		got := hex_string(v)
		if got != c.val {
			fmt.eprintf("get mismatch: got {} want {}\n", got, c.val)
			os.exit(1)
		}
		return .NONE
	} else if c.op == "delete" {
		b := obolt.bucket_get_bucket(root, str_to_bytes(c.bucket))
		if b == nil {
			return .BUCKET_NOT_FOUND
		}
		return obolt.bucket_delete(b, str_to_bytes(c.key))
	} else if c.op == "mk" {
		_, merr := obolt.bucket_create(root, str_to_bytes(c.bucket))
		return merr
	} else if c.op == "rm" {
		return obolt.bucket_delete_bucket(root, str_to_bytes(c.bucket))
	}
	return .INTERNAL
}

// load_cmds decodes one JSONL command file.
load_cmds :: proc(path: string) -> Cmds {
	data, rerr := os.read_entire_file(path, context.allocator)
	if rerr != nil {
		fmt.eprintf("read cmds failed: {}\n", rerr)
		os.exit(1)
	}
	f: Cmds
	f.cmds.allocator = context.allocator
	start: int
	for i in 0 ..< len(data) {
		if data[i] == '\n' || i == len(data) - 1 {
			stop := i + 1
			if stop > start {
				c: Cmd
				jerr := json.unmarshal(data[start:stop], &c)
				if jerr != nil {
					fmt.eprintf("unmarshal cmd failed: {}\n", jerr)
					os.exit(1)
				}
				append(&f.cmds, c)
			}
			start = stop
		}
	}
	delete(data)
	return f
}

// write_state_json encodes the state dump as JSON.
write_state_json :: proc(path: string, st: ^State) {
	data, merr := json.marshal(
		st^,
		json.Marshal_Options{pretty = true, use_spaces = true, indentation = 2},
	)
	if merr != nil {
		fmt.eprintf("marshal state failed: {}\n", merr)
		os.exit(1)
	}
	werr := os.write_entire_file_from_bytes(path, data)
	delete(data)
	if werr != nil {
		fmt.eprintf("write state failed: {}\n", werr)
		os.exit(1)
	}
}

// key_bytes renders key%08d, mirroring the Go driver's key format.
key_bytes :: proc(i: int) -> []u8 {
	out: [dynamic]u8
	out.allocator = context.allocator
	prefix := "key"
	for j in 0 ..< 3 {
		append(&out, prefix[j])
	}
	digits: [dynamic]u8
	digits.allocator = context.allocator
	n := i
	if n == 0 {
		append(&digits, '0')
	}
	for n > 0 {
		append(&digits, u8('0' + n % 10))
		n /= 10
	}
	for len(digits) < 8 {
		append(&digits, '0')
	}
	for k in 0 ..< len(digits) {
		append(&out, digits[len(digits) - 1 - k])
	}
	delete(digits)
	return out[:]
}

// pattern_value returns the 64-byte value pattern of the Go driver.
pattern_value :: proc() -> []u8 {
	v := make([]u8, 64)
	for i in 0 ..< 64 {
		v[i] = u8(i % 251)
	}
	return v
}

// str_to_bytes converts a string to a byte slice view.
str_to_bytes :: proc(s: string) -> []u8 {
	return slice.bytes_from_ptr(raw_data(s), len(s))
}
