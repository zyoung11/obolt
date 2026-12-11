package obolt

// Error carries every failure condition of bbolt operations. The numeric
// values mirror the one-to-one mapping from bbolt's error variables.
Error :: enum int {
	NONE                 = 0,
	DATABASE_NOT_OPEN    = 1,
	INVALID              = 2,
	INVALID_MAPPING      = 3,
	VERSION_MISMATCH     = 4,
	CHECKSUM             = 5,
	TIMEOUT              = 6,
	TX_NOT_WRITABLE      = 7,
	TX_CLOSED            = 8,
	DATABASE_READ_ONLY   = 9,
	FREE_PAGES_NOT_LOADED = 10,
	BUCKET_NOT_FOUND     = 11,
	BUCKET_EXISTS         = 12,
	BUCKET_NAME_REQUIRED = 13,
	KEY_REQUIRED         = 14,
	KEY_TOO_LARGE        = 15,
	VALUE_TOO_LARGE      = 16,
	MAX_SIZE_REACHED     = 17,
	INCOMPATIBLE_VALUE   = 18,
	SAME_BUCKETS         = 19,
	DIFFERENT_DB         = 20,
	CYCLIC_BUCKET_MOVE   = 21,
	INTERNAL             = 22,
	NO_MEMORY            = 23,
	FAILPOINT            = 24,
	FILE_NOT_FOUND       = 25,
}

// error_to_string returns the human-readable message of an Error.
error_to_string :: proc "contextless" (e: Error) -> string {
	switch e {
	case .NONE:                  return "no error"
	case .DATABASE_NOT_OPEN:     return "database not open"
	case .INVALID:               return "invalid database"
	case .INVALID_MAPPING:       return "database isn't correctly mapped"
	case .VERSION_MISMATCH:      return "version mismatch"
	case .CHECKSUM:              return "checksum error"
	case .TIMEOUT:               return "timeout"
	case .TX_NOT_WRITABLE:       return "tx not writable"
	case .TX_CLOSED:             return "tx closed"
	case .DATABASE_READ_ONLY:    return "database is in read-only mode"
	case .FREE_PAGES_NOT_LOADED: return "free pages are not pre-loaded"
	case .BUCKET_NOT_FOUND:      return "bucket not found"
	case .BUCKET_EXISTS:         return "bucket already exists"
	case .BUCKET_NAME_REQUIRED:  return "bucket name required"
	case .KEY_REQUIRED:          return "key required"
	case .KEY_TOO_LARGE:         return "key too large"
	case .VALUE_TOO_LARGE:       return "value too large"
	case .MAX_SIZE_REACHED:      return "database reached maximum size"
	case .INCOMPATIBLE_VALUE:    return "incompatible value"
	case .SAME_BUCKETS:          return "the source and target are the same bucket"
	case .DIFFERENT_DB:          return "the source and target buckets are in different database files"
	case .CYCLIC_BUCKET_MOVE:    return "the target bucket is the same as or a descendant of the bucket being moved"
	case .INTERNAL:              return "internal inconsistency"
	case .NO_MEMORY:             return "out of memory"
	case .FAILPOINT:             return "injected failpoint error"
	case .FILE_NOT_FOUND:       return "file not found"
	}
	return "unknown error"
}