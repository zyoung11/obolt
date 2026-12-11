package obolt

// BUCKET_HEADER_SIZE is the byte size of the serialized In_Bucket structure.
BUCKET_HEADER_SIZE :: 16

// In_Bucket is the on-file representation of a bucket. It is stored as the
// value of a bucket key. When the bucket is small enough, its root page is
// stored inline in the value after the header, and root is 0.
In_Bucket :: struct {
    root:     Pgid,
    sequence: u64,
}

// in_bucket_inc_sequence increments the monotonically increasing sequence.
in_bucket_inc_sequence :: #force_inline proc "contextless" (b: ^In_Bucket) {
    b.sequence += 1
}

// in_bucket_inline_page returns a pointer to the inline root page stored
// after the bucket header inside the bucket value.
in_bucket_inline_page :: proc "contextless" (v: []u8) -> ^Page {
    if len(v) < BUCKET_HEADER_SIZE + PAGE_HEADER_SIZE {
        return nil
    }
    base := rawptr(&v[BUCKET_HEADER_SIZE])
    return transmute(^Page)(base)
}