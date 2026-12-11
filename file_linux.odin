package obolt

import "core:os"
import "core:sys/posix"
import "core:time"

// LOCK_SH is the shared flock operation flag.
LOCK_SH :: 1

// LOCK_EX is the exclusive flock operation flag.
LOCK_EX :: 2

// LOCK_NB makes flock return immediately instead of blocking.
LOCK_NB :: 4

// LOCK_UN releases an advisory lock.
LOCK_UN :: 8

// flock_retry_timeout is the interval between flock retries.
flock_retry_timeout :: 50 * time.Millisecond

foreign import libc "system:c"

foreign libc {
	flock :: proc(fd: i32, operation: i32) -> i32 ---
}

// platform_error maps a posix errno onto the obolt error enum.
platform_error :: proc "contextless" (e: posix.Errno) -> Error {
	return .INTERNAL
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

// file_flock acquires an advisory flock on a file descriptor, mirroring
// bolt_unix.go's flock.
file_flock :: proc(f: ^os.File, exclusive: bool, timeout: time.Duration) -> Error {
	fd := i32(os.fd(f))
	flag: i32 = LOCK_NB
	if exclusive {
		flag = flag | LOCK_EX
	} else {
		flag = flag | LOCK_SH
	}
	start := time.now()
	for {
		r := flock(fd, flag)
		if r == 0 {
			return .NONE
		}
		err := posix.errno()
		if err != posix.Errno.EWOULDBLOCK {
			return platform_error(err)
		}
		if timeout != 0 && time.since(start) > timeout - flock_retry_timeout {
			return .TIMEOUT
		}
		time.sleep(flock_retry_timeout)
	}
}

// file_funlock releases an advisory lock on a file descriptor.
file_funlock :: proc(f: ^os.File) -> Error {
	r := flock(i32(os.fd(f)), LOCK_UN)
	if r != 0 {
		return platform_error(posix.errno())
	}
	return .NONE
}

// file_fdatasync flushes written data to the file descriptor. Linux uses
// fdatasync, mirroring bolt_linux.go.
file_fdatasync :: proc(f: ^os.File) -> Error {
	r := posix.fdatasync(posix.FD(os.fd(f)))
	if r != posix.result.OK {
		return platform_error(posix.errno())
	}
	return .NONE
}

// posix_page_size returns the OS page size.
posix_page_size :: proc "contextless" () -> i64 {
	return i64(posix.sysconf(posix.SC._PAGESIZE))
}
