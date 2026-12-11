package obolt

// Mmap_Region is a read-only shared mapping of a database file. bbolt maps
// the file with PROT_READ only; dirty pages live in heap buffers and reach
// the file through pwrite, so the mapping never needs write protection.
Mmap_Region :: struct {
	data: rawptr,
	size: u64,
}

// mmap_empty returns an empty, unmapped region.
mmap_empty :: #force_inline proc "contextless" () -> Mmap_Region {
	return Mmap_Region{data = nil, size = 0}
}
