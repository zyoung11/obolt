package tests

import ".."
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:testing"

// Golden_Meta mirrors one meta page entry of the reference manifest.
Golden_Meta :: struct {
	page_id:     u64,
	valid:       bool,
	magic:       u32,
	version:     u32,
	page_size:   u32,
	flags:       u32,
	root_bucket: u64,
	root_seq:    u64,
	freelist:    u64,
	pgid:        u64,
	txid:        u64,
	checksum:    u64,
}

// Golden_Page mirrors one page header entry of the reference manifest.
Golden_Page :: struct {
	id:       u64,
	id_field: u64,
	flags:    u16,
	count:    u16,
	overflow: u32,
	hex_head: string,
}

// Golden_Entry is one key-value pair of a bucket dump.
Golden_Entry :: struct {
	key: string,
	val: string,
}

// Golden_Bucket is one bucket dump of a scenario.
Golden_Bucket :: struct {
	path:    []string,
	entries: []Golden_Entry,
}

// Golden_Scenario is one reference database scenario.
Golden_Scenario :: struct {
	name:          string,
	file:          string,
	file_size:     i64,
	freelist_type: string,
	metas:         [2]Golden_Meta,
	active_txid:   u64,
	pgid:          u64,
	pages:         []Golden_Page,
	freelist_ids:  []u64,
	buckets:       []Golden_Bucket,
}

// Golden is the whole reference manifest.
Golden :: struct {
	scenarios: []Golden_Scenario,
}

golden_dir :: "tests/golden"

// load_golden reads and decodes the reference manifest.
load_golden :: proc(t: ^testing.T) -> Golden {
	path := fmt.aprintf("{}/golden.json", golden_dir)
	data, err := os.read_entire_file(path, context.allocator)
	testing.expect(t, err == nil, fmt.aprintf("read {}: {}", path, err))
	g: Golden
	jerr := json.unmarshal(data, &g)
	testing.expect(t, jerr == nil, fmt.aprintf("unmarshal golden.json: {}", jerr))
	delete(data)
	return g
}

// read_db reads a whole database file.
read_db :: proc(t: ^testing.T, name: string) -> []u8 {
	path := fmt.aprintf("{}/{}", golden_dir, name)
	data, err := os.read_entire_file(path, context.allocator)
	testing.expect(t, err == nil, fmt.aprintf("read {}: {}", path, err))
	return data
}

// hex_to_bytes decodes a lowercase hex string.
hex_to_bytes :: proc(hex_str: string) -> []u8 {
	out := make([]u8, len(hex_str) / 2)
	for i in 0 ..< len(out) {
		hi := hex_digit(hex_str[i * 2])
		lo := hex_digit(hex_str[i * 2 + 1])
		out[i] = u8(hi * 16 + lo)
	}
	return out
}

// hex_digit decodes one hex digit.
hex_digit :: proc(c: u8) -> int {
	if c >= '0' && c <= '9' {return int(c - '0')}
	if c >= 'a' && c <= 'f' {return int(c - 'a') + 10}
	if c >= 'A' && c <= 'F' {return int(c - 'A') + 10}
	panic("bad hex digit")
}

// str_to_bytes converts a string to a byte slice view.
str_to_bytes :: proc(s: string) -> []u8 {
	return slice.bytes_from_ptr(raw_data(s), len(s))
}

// check_meta verifies one decoded meta against the manifest entry.
check_meta :: proc(t: ^testing.T, data: []u8, m: Golden_Meta) {
	page_size := int(m.page_size)
	got := obolt.meta_decode(data, int(m.page_id) * page_size + obolt.PAGE_HEADER_SIZE)
	testing.expect_value(t, got.magic, m.magic)
	testing.expect_value(t, got.version, m.version)
	testing.expect_value(t, got.page_size, m.page_size)
	testing.expect_value(t, got.flags, m.flags)
	testing.expect_value(t, u64(got.root.root), m.root_bucket)
	testing.expect_value(t, got.root.sequence, m.root_seq)
	testing.expect_value(t, u64(got.freelist), m.freelist)
	testing.expect_value(t, u64(got.pgid), m.pgid)
	testing.expect_value(t, u64(got.txid), m.txid)
	testing.expect_value(t, got.checksum, m.checksum)
	got_valid := obolt.meta_validate(&got) == .NONE
	testing.expect_value(t, got_valid, m.valid)
	if m.valid {
		testing.expect_value(t, obolt.meta_sum64(&got), m.checksum)
	}
}

@(test)
test_meta_pages :: proc(t: ^testing.T) {
	g := load_golden(t)
	for s in g.scenarios {
		data := read_db(t, s.file)
		for i in 0 ..< 2 {
			check_meta(t, data, s.metas[i])
		}
		delete(data)
	}
}

@(test)
test_page_headers :: proc(t: ^testing.T) {
	g := load_golden(t)
	for s in g.scenarios {
		data := read_db(t, s.file)
		page_size := int(s.metas[0].page_size)
		for pg in s.pages {
			off := int(pg.id) * page_size
			rd := obolt.le_reader {
				data = data,
				off  = off,
			}
			got_id := u64(obolt.read_u64(&rd))
			v := obolt.read_u32(&rd)
			got_flags := u16(v)
			got_count := u16(v >> 16)
			got_overflow := u32(obolt.read_u32(&rd))
			ok :=
				got_id == pg.id_field &&
				got_flags == pg.flags &&
				got_count == pg.count &&
				got_overflow == pg.overflow
			testing.expectf(
				t,
				ok,
				"{}: page {} header mismatch: got id={} flags={} count={} overflow={}, want id={} flags={} count={} overflow={}",
				s.name,
				pg.id,
				got_id,
				got_flags,
				got_count,
				got_overflow,
				pg.id,
				pg.flags,
				pg.count,
				pg.overflow,
			)
			want_head := hex_to_bytes(pg.hex_head)
			got_head := data[off:off + 64]
			testing.expect(
				t,
				slice.equal(got_head, want_head),
				fmt.aprintf("{}: page {} head bytes mismatch", s.name, pg.id),
			)
			delete(want_head)
		}
		delete(data)
	}
}

@(test)
test_freelist_pages :: proc(t: ^testing.T) {
	g := load_golden(t)
	for s in g.scenarios {
		data := read_db(t, s.file)
		page_size := int(s.metas[0].page_size)
		active := s.metas[0]
		if s.metas[1].valid && (!s.metas[0].valid || s.metas[1].txid > s.metas[0].txid) {
			active = s.metas[1]
		}
		if active.freelist == 0xFFFFFFFFFFFFFFFF {
			continue
		}
		off := int(active.freelist) * page_size
		page := transmute(^obolt.Page)(rawptr(&data[off]))
		ids, err := obolt.page_freelist_page_ids(page)
		testing.expect(
			t,
			err == .NONE,
			fmt.aprintf("{}: freelist page ids error: {}", s.name, err),
		)
		testing.expect_value(t, len(ids), len(s.freelist_ids))
		if len(ids) == len(s.freelist_ids) {
			for id, i in ids {
				testing.expect_value(t, u64(id), s.freelist_ids[i])
			}
		}
		delete(data)
	}
}

@(test)
test_inode_roundtrip :: proc(t: ^testing.T) {
	page_size := 4096
	buf := make([]u8, page_size)
	p := transmute(^obolt.Page)(rawptr(&buf[0]))
	p.id = 5
	p.flags = obolt.LEAF_PAGE_FLAG
	p.count = 3
	inodes := make(obolt.Inodes, 3)
	keys := []string{"alpha", "beta", "gamma"}
	vals := []string{"v1", "v2", "v3"}
	for i in 0 ..< 3 {
		inodes[i].key = str_to_bytes(keys[i])
		inodes[i].value = str_to_bytes(vals[i])
	}
	off, werr := obolt.write_inodes_to_page(inodes, p)
	testing.expect(t, werr == .NONE, fmt.aprintf("write_inodes_to_page: {}", werr))
	want_off := obolt.PAGE_HEADER_SIZE + 3 * obolt.LEAF_PAGE_ELEMENT_SIZE + 7 + 6 + 7
	testing.expect_value(t, off, u32(want_off))
	read_back, rerr := obolt.read_inodes_from_page(p)
	testing.expect(t, rerr == .NONE, fmt.aprintf("read_inodes_from_page: {}", rerr))
	for i in 0 ..< 3 {
		testing.expect(
			t,
			string(read_back[i].key) == keys[i],
			fmt.aprintf("inode {} key mismatch", i),
		)
		testing.expect(
			t,
			string(read_back[i].value) == vals[i],
			fmt.aprintf("inode {} value mismatch", i),
		)
	}
	used := obolt.used_space_in_page(read_back, p)
	testing.expect_value(t, used, off)
	delete(inodes)
	delete(read_back)
	delete(buf)
}

@(test)
test_freelist_allocate_basic :: proc(t: ^testing.T) {
	types := []obolt.Freelist_Type{obolt.Freelist_Type.Array, obolt.Freelist_Type.HashMap}
	names := []string{"array", "hashmap"}
	for tpe, i in types {
		tname := names[i]
		f, err := obolt.new_freelist(tpe)
		testing.expect(t, err == .NONE, fmt.aprintf("{}: new_freelist: {}", tname, err))
		ids, _ := make([]obolt.Pgid, 6)
		ids[0] = 2
		ids[1] = 3
		ids[2] = 4
		ids[3] = 10
		ids[4] = 11
		ids[5] = 20
		ierr := obolt.freelist_init(f, ids)
		testing.expect(t, ierr == .NONE, fmt.aprintf("{}: init: {}", tname, ierr))
		testing.expect_value(t, obolt.freelist_count(f), 6)
		pid, aerr := obolt.freelist_allocate(f, 1, 3)
		testing.expect(t, aerr == .NONE, fmt.aprintf("{}: allocate: {}", tname, aerr))
		testing.expect_value(t, u64(pid), 2)
		// array backend takes the lowest id; hashmap takes the exact-size span first
		want_single := u64(10)
		if tpe == obolt.Freelist_Type.HashMap {
			want_single = 20
		}
		pid, aerr = obolt.freelist_allocate(f, 1, 1)
		testing.expect(t, aerr == .NONE, fmt.aprintf("{}: allocate single: {}", tname, aerr))
		testing.expect_value(t, u64(pid), want_single)
		pid, aerr = obolt.freelist_allocate(f, 1, 100)
		testing.expect(t, aerr == .NONE, fmt.aprintf("{}: oversize allocate: {}", tname, aerr))
		testing.expect_value(t, u64(pid), 0)
		obolt.freelist_close(f)
	}
}

@(test)
test_freelist_free_rollback :: proc(t: ^testing.T) {
	f, err := obolt.new_freelist(obolt.Freelist_Type.Array)
	testing.expect(t, err == .NONE, fmt.aprintf("new_freelist: {}", err))
	ids, _ := make([]obolt.Pgid, 3)
	ids[0] = 2
	ids[1] = 3
	ids[2] = 4
	obolt.freelist_init(f, ids)
	pid, _ := obolt.freelist_allocate(f, 1, 2)
	testing.expect_value(t, u64(pid), 2)
	testing.expect_value(t, obolt.freelist_count(f), 1)

	page_buf := make([]u8, obolt.PAGE_HEADER_SIZE)
	fp := transmute(^obolt.Page)(rawptr(&page_buf[0]))
	fp.id = 10
	fp.flags = obolt.LEAF_PAGE_FLAG
	fp.count = 0
	fp.overflow = 1
	err = obolt.freelist_free(f, 5, fp)
	testing.expect(t, err == .NONE, fmt.aprintf("free: {}", err))
	testing.expect_value(t, obolt.freelist_pending_count(f), 2)
	err = obolt.freelist_rollback(f, 5)
	testing.expect(t, err == .NONE, fmt.aprintf("rollback: {}", err))
	testing.expect_value(t, obolt.freelist_pending_count(f), 0)
	delete(page_buf)
	obolt.freelist_close(f)
}
