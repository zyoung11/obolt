package obolt

import "core:os"
import "core:sys/windows"

// mmap_map maps a database file read-only, mirroring bolt_windows.go's mmap
// with CreateFileMapping and MapViewOfFile. A writable database file is
// extended to the mapping size first and mapped at an explicit size; a
// read-only file maps at its current size with a zero mapping size.
mmap_map :: proc(
	f: ^os.File,
	sz: u64,
	extra_flags: u32,
	writable: bool,
) -> (
	region: Mmap_Region,
	err: Error,
) {
	handle := cast(windows.HANDLE)(os.fd(f))
	size_hi: u32 = 0
	size_lo: u32 = 0
	if writable {
		if terr := os.truncate(f, i64(sz)); terr != nil {
			return mmap_empty(), .INTERNAL
		}
		size_hi = u32(sz >> 32)
		size_lo = u32(sz)
	}
	h := windows.CreateFileMappingW(handle, nil, windows.PAGE_READONLY, size_hi, size_lo, nil)
	if cast(uintptr)(h) == 0 {
		return mmap_empty(), .INTERNAL
	}
	addr := windows.MapViewOfFile(h, windows.FILE_MAP_READ, 0, 0, 0)
	if cast(uintptr)(addr) == 0 {
		windows.CloseHandle(h)
		return mmap_empty(), .INTERNAL
	}
	if !windows.CloseHandle(h) {
		return mmap_empty(), .INTERNAL
	}
	return Mmap_Region{data = addr, size = sz}, .NONE
}

// mmap_unmap unmaps a region, mirroring bolt_windows.go's munmap.
mmap_unmap :: proc(region: ^Mmap_Region) -> Error {
	if region.data == nil {
		return .NONE
	}
	ok := windows.UnmapViewOfFile(region.data)
	region.data = nil
	region.size = 0
	if !ok {
		return .INTERNAL
	}
	return .NONE
}

// mmap_mlock has no Windows equivalent; bbolt panics there and obolt follows.
mmap_mlock :: proc(region: ^Mmap_Region, file_size: u64) -> Error {
	panic("mlock is supported only on UNIX systems")
}

// mmap_munlock has no Windows equivalent; bbolt panics there and obolt follows.
mmap_munlock :: proc(region: ^Mmap_Region, file_size: u64) -> Error {
	panic("munlock is supported only on UNIX systems")
}
