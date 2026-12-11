package obolt

import "core:os"
import "core:sys/windows"
import "core:time"

// flock_retry_timeout is the interval between lock retries.
flock_retry_timeout :: 50 * time.Millisecond

// file_flock acquires an advisory lock on a file, mirroring bolt_windows.go's
// LockFileEx loop with the -1..0 byte range.
file_flock :: proc(f: ^os.File, exclusive: bool, timeout: time.Duration) -> Error {
	handle := cast(windows.HANDLE)(os.fd(f))
	flags: u32 = windows.LOCKFILE_FAIL_IMMEDIATELY
	if exclusive {
		flags = flags | windows.LOCKFILE_EXCLUSIVE_LOCK
	}
	o: windows.OVERLAPPED
	o.OffsetFull = 0xFFFFFFFFFFFFFFFF
	start := time.now()
	for {
		ok := windows.LockFileEx(handle, flags, 0, 1, 0, &o)
		if ok {
			return .NONE
		}
		if windows.GetLastError() != windows.ERROR_LOCK_VIOLATION {
			return .INTERNAL
		}
		if timeout != 0 && time.since(start) > timeout - flock_retry_timeout {
			return .TIMEOUT
		}
		time.sleep(flock_retry_timeout)
	}
}

// file_funlock releases an advisory lock on a file.
file_funlock :: proc(f: ^os.File) -> Error {
	handle := cast(windows.HANDLE)(os.fd(f))
	o: windows.OVERLAPPED
	o.OffsetFull = 0xFFFFFFFFFFFFFFFF
	ok := windows.UnlockFileEx(handle, 0, 1, 0, &o)
	if !ok {
		return .INTERNAL
	}
	return .NONE
}

// file_fdatasync flushes written data to the file, mirroring bolt_windows.go
// which uses a full sync.
file_fdatasync :: proc(f: ^os.File) -> Error {
	serr := os.sync(f)
	if serr != nil {
		return .INTERNAL
	}
	return .NONE
}

// platform_open_error maps the error of a failed db_open onto the obolt error
// enum. A missing file reports FILE_NOT_FOUND so callers can tell it apart
// from a lock or permission failure.
platform_open_error :: proc "contextless" (e: os.Error) -> Error {
	if e == os.General_Error.Not_Exist {
		return .FILE_NOT_FOUND
	}
	return .INTERNAL
}

// posix_page_size returns the fixed page size on Windows.
posix_page_size :: proc "contextless" () -> i64 {
	return 4096
}
