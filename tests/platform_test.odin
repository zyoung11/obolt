package tests

import ".."
import "core:fmt"
import "core:os"
import "core:slice"
import "core:testing"
import "core:time"

@(test)
test_mmap_read_golden :: proc(t: ^testing.T) {
	f, oerr := os.open("tests/golden/empty.db", os.File_Flags{.Read})
	testing.expect(t, f != nil, fmt.aprintf("open golden db: {}", oerr))
	region, merr := obolt.mmap_map(f, 8192, 0, false)
	testing.expect(t, merr == .NONE, fmt.aprintf("mmap_map: {}", merr))
	data := slice.bytes_from_ptr(region.data, int(region.size))
	valid_count := 0
	for i in 0 ..< 2 {
		p := transmute(^obolt.Page)(rawptr(cast(uintptr)(region.data) + cast(uintptr)(i * 4096)))
		testing.expect_value(t, p.flags, u16(obolt.META_PAGE_FLAG))
		m := obolt.meta_decode(data, i * 4096 + obolt.PAGE_HEADER_SIZE)
		testing.expect_value(t, m.magic, u32(obolt.MAGIC))
		if obolt.meta_validate(&m) == .NONE {
			valid_count = valid_count + 1
		}
	}
	testing.expect(t, valid_count >= 1, "no valid meta page")
	uerr := obolt.mmap_unmap(&region)
	testing.expect(t, uerr == .NONE, fmt.aprintf("mmap_unmap: {}", uerr))
	testing.expect(t, region.data == nil, "region not cleared")
	os.close(f)
}

@(test)
test_flock_exclusive_timeout :: proc(t: ^testing.T) {
	path := fmt.aprintf("/tmp/obolt_flock_test_{}.db", os.get_pid())
	defer os.remove(path)
	f1, e1 := os.create(path)
	testing.expect(t, f1 != nil, fmt.aprintf("create {}: {}", path, e1))
	f2, e2 := os.open(path, os.File_Flags{.Read})
	testing.expect(t, f2 != nil, fmt.aprintf("open {}: {}", path, e2))
	err := obolt.file_flock(f1, true, 0)
	testing.expect(t, err == .NONE, fmt.aprintf("flock a: {}", err))
	err = obolt.file_flock(f2, true, 150 * time.Millisecond)
	testing.expect(t, err == .TIMEOUT, fmt.aprintf("flock b: expected timeout, got {}", err))
	ferr := obolt.file_funlock(f1)
	testing.expect(t, ferr == .NONE, fmt.aprintf("funlock a: {}", ferr))
	err = obolt.file_flock(f2, true, 0)
	testing.expect(t, err == .NONE, fmt.aprintf("flock b after release: {}", err))
	obolt.file_funlock(f2)
	os.close(f1)
	os.close(f2)
}

@(test)
test_flock_shared :: proc(t: ^testing.T) {
	path := fmt.aprintf("/tmp/obolt_shared_test_{}.db", os.get_pid())
	defer os.remove(path)
	f1, e1 := os.create(path)
	testing.expect(t, f1 != nil, fmt.aprintf("create {}: {}", path, e1))
	f2, e2 := os.open(path, os.File_Flags{.Read})
	testing.expect(t, f2 != nil, fmt.aprintf("open {}: {}", path, e2))
	err := obolt.file_flock(f1, false, 0)
	testing.expect(t, err == .NONE, fmt.aprintf("flock shared a: {}", err))
	err = obolt.file_flock(f2, false, 0)
	testing.expect(t, err == .NONE, fmt.aprintf("flock shared b: {}", err))
	obolt.file_funlock(f1)
	obolt.file_funlock(f2)
	os.close(f1)
	os.close(f2)
}

@(test)
test_fdatasync :: proc(t: ^testing.T) {
	f, err := os.create_temp_file("", "obolt_sync_*")
	testing.expect(t, f != nil, fmt.aprintf("create temp: {}", err))
	n, werr := os.write(f, str_to_bytes("hello obolt"))
	testing.expect(t, werr == nil, fmt.aprintf("write: {}", werr))
	testing.expect_value(t, n, 11)
	serr := obolt.file_fdatasync(f)
	testing.expect(t, serr == .NONE, fmt.aprintf("fdatasync: {}", serr))
	os.close(f)
}
