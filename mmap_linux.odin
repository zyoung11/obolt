package obolt

import "core:c"
import "core:os"
import "core:sys/posix"

// mmap_map maps a database file read-only with MAP_SHARED, mirroring
// bolt_unix.go's mmap including the MADV_RANDOM hint. The writable flag only
// matters on Windows where the file must reach the mapping size first.
mmap_map :: proc(
	f: ^os.File,
	sz: u64,
	extra_flags: u32,
	writable: bool,
) -> (
	region: Mmap_Region,
	err: Error,
) {
	raw_flags := i32(posix.MAP_SHARED) | i32(extra_flags)
	flags := transmute(posix.Map_Flags)(raw_flags)
	prot := posix.Prot_Flags{posix.Prot_Flag_Bits.READ}
	ptr := posix.mmap(nil, c.size_t(sz), prot, flags, posix.FD(os.fd(f)), 0)
	if ptr == posix.MAP_FAILED {
		return mmap_empty(), platform_error(posix.errno())
	}
	errno := posix.posix_madvise(ptr, c.size_t(sz), posix.MAdvice.RANDOM)
	if errno != posix.Errno.NONE && errno != posix.Errno(posix.ENOSYS) {
		posix.munmap(ptr, c.size_t(sz))
		return mmap_empty(), platform_error(errno)
	}
	return Mmap_Region{data = ptr, size = sz}, .NONE
}

// mmap_unmap unmaps a region, mirroring bolt_unix.go's munmap.
mmap_unmap :: proc(region: ^Mmap_Region) -> Error {
	if region.data == nil {
		return .NONE
	}
	r := posix.munmap(region.data, c.size_t(region.size))
	region.data = nil
	region.size = 0
	if r != posix.result.OK {
		return platform_error(posix.errno())
	}
	return .NONE
}

// mmap_mlock locks the mapped pages in memory, mirroring mlock_unix.go.
mmap_mlock :: proc(region: ^Mmap_Region, file_size: u64) -> Error {
	if region.data == nil {
		return .NONE
	}
	size_to_lock := file_size
	if size_to_lock > region.size {
		size_to_lock = region.size
	}
	r := posix.mlock(region.data, c.size_t(size_to_lock))
	if r != posix.result.OK {
		return platform_error(posix.errno())
	}
	return .NONE
}

// mmap_munlock unlocks the mapped pages, mirroring mlock_unix.go's munlock.
mmap_munlock :: proc(region: ^Mmap_Region, file_size: u64) -> Error {
	if region.data == nil {
		return .NONE
	}
	size_to_unlock := file_size
	if size_to_unlock > region.size {
		size_to_unlock = region.size
	}
	r := posix.munlock(region.data, c.size_t(size_to_unlock))
	if r != posix.result.OK {
		return platform_error(posix.errno())
	}
	return .NONE
}
