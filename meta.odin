package obolt

import "core:slice"
import "core:time"

// Magic marks a file as a bolt database.
MAGIC :: 0xED0CDAED

// Format_Version is the on-disk data file format version.
FORMAT_VERSION :: 2

// PGID_NO_FREELIST marks a database whose freelist is not persisted.
PGID_NO_FREELIST :: Pgid(0xFFFFFFFFFFFFFFFF)

// MAX_MMAP_STEP is the largest step taken when remapping the mmap.
MAX_MMAP_STEP :: 1 << 30

// Default_Max_Batch_Size is the maximum number of batched writes.
DEFAULT_MAX_BATCH_SIZE :: 1000

// Default_Max_Batch_Delay is the maximum delay before a batch starts.
DEFAULT_MAX_BATCH_DELAY :: 10 * time.Millisecond

// Default_Alloc_Size is the default mmap allocation size.
DEFAULT_ALLOC_SIZE :: 16 * 1024 * 1024

// Max_Key_Size is the maximum length of a key in bytes.
MAX_KEY_SIZE :: 32768

// Max_Value_Size is the maximum length of a value in bytes.
MAX_VALUE_SIZE :: (1 << 31) - 2

// Pgid is a page identifier inside a database file.
Pgid :: distinct u64

// Txid is an internal transaction identifier.
Txid :: distinct u64

// Meta_Size is the byte size of the serialized Meta structure.
META_SIZE :: 64

// Meta_Checksum_Offset is the byte offset of the checksum field inside Meta.
META_CHECKSUM_OFFSET :: 56

// Meta is the on-file representation of database metadata. It lives at the
// start of page 0 and page 1, right after the 16-byte page header.
Meta :: struct {
    magic:     u32,
    version:   u32,
    page_size: u32,
    flags:     u32,
    root:      In_Bucket,
    freelist:  Pgid,
    pgid:      Pgid,
    txid:      Txid,
    checksum:  u64,
}

// meta_validate checks magic, version and checksum in the order bbolt uses.
meta_validate :: proc "contextless" (m: ^Meta) -> Error {
    if m.magic != MAGIC {
        return .INVALID
    }
    if m.version != FORMAT_VERSION {
        return .VERSION_MISMATCH
    }
    if m.checksum != meta_sum64(m) {
        return .CHECKSUM
    }
    return .NONE
}

// meta_is_freelist_persisted reports whether the freelist page is on disk.
meta_is_freelist_persisted :: proc "contextless" (m: ^Meta) -> bool {
    return m.freelist != PGID_NO_FREELIST
}

// meta_sum64 computes the FNV-1a checksum over all Meta fields except the
// checksum itself, mirroring bbolt's Meta.Sum64.
meta_sum64 :: proc "contextless" (m: ^Meta) -> u64 {
    base := rawptr(m)
    return fnv_64a(base, META_CHECKSUM_OFFSET)
}

// fnv_64a computes the FNV-1a 64-bit hash over len bytes at p.
fnv_64a :: proc "contextless" (p: rawptr, len: int) -> u64 {
    hash: u64 = 0xcbf29ce484222325
    data := slice.bytes_from_ptr(transmute(^u8)(p), len)
    for b in data {
        hash = (hash ~ u64(b)) * 0x100000001b3
    }
    return hash
}

// meta_decode reads a Meta from a little-endian byte buffer at offset.
meta_decode :: proc "contextless" (data: []u8, off: int) -> Meta {
    rd := le_reader {data = data, off = off}
    m: Meta
    m.magic           = read_u32(&rd)
    m.version         = read_u32(&rd)
    m.page_size       = read_u32(&rd)
    m.flags           = read_u32(&rd)
    m.root.root       = Pgid(read_u64(&rd))
    m.root.sequence   = read_u64(&rd)
    m.freelist        = Pgid(read_u64(&rd))
    m.pgid            = Pgid(read_u64(&rd))
    m.txid            = Txid(read_u64(&rd))
    m.checksum        = read_u64(&rd)
    return m
}

// meta_encode writes a Meta into a little-endian byte buffer at offset.
meta_encode :: proc "contextless" (m: Meta, data: []u8, off: int) {
    wr := le_writer {data = data, off = off}
    write_u32(&wr, m.magic)
    write_u32(&wr, m.version)
    write_u32(&wr, m.page_size)
    write_u32(&wr, m.flags)
    write_u64(&wr, u64(m.root.root))
    write_u64(&wr, m.root.sequence)
    write_u64(&wr, u64(m.freelist))
    write_u64(&wr, u64(m.pgid))
    write_u64(&wr, u64(m.txid))
    write_u64(&wr, m.checksum)
}

// meta_write validates and copies the meta onto a page, mirroring bbolt's
// Meta.Write. The page header id is derived from the transaction id.
meta_write :: proc "contextless" (m: ^Meta, p: ^Page) -> Error {
    if m.root.root >= m.pgid {
        return .INTERNAL
    }
    if m.freelist >= m.pgid && m.freelist != PGID_NO_FREELIST {
        return .INTERNAL
    }
    p.id = Pgid(m.txid % 2)
    p.flags = META_PAGE_FLAG
    m.checksum = meta_sum64(m)
    dest := slice.bytes_from_ptr(page_meta(p), META_SIZE)
    meta_encode(m^, dest, 0)
    return .NONE
}

// le_reader reads little-endian integers from a byte buffer.
le_reader :: struct {
    data: []u8,
    off:  int,
}

// read_u32 reads a little-endian u32 and advances the reader.
read_u32 :: #force_inline proc "contextless" (r: ^le_reader) -> u32 {
    v := u32(r.data[r.off]) | u32(r.data[r.off+1]) << 8 |
         u32(r.data[r.off+2]) << 16 | u32(r.data[r.off+3]) << 24
    r.off += 4
    return v
}

// read_u64 reads a little-endian u64 and advances the reader.
read_u64 :: #force_inline proc "contextless" (r: ^le_reader) -> u64 {
    lo := u64(read_u32(r))
    hi := u64(read_u32(r))
    return lo | hi << 32
}

// le_writer writes little-endian integers into a byte buffer.
le_writer :: struct {
    data: []u8,
    off:  int,
}

// write_u32 writes a little-endian u32 and advances the writer.
write_u32 :: #force_inline proc "contextless" (w: ^le_writer, v: u32) {
    w.data[w.off]   = u8(v)
    w.data[w.off+1] = u8(v >> 8)
    w.data[w.off+2] = u8(v >> 16)
    w.data[w.off+3] = u8(v >> 24)
    w.off += 4
}

// write_u64 writes a little-endian u64 and advances the writer.
write_u64 :: #force_inline proc "contextless" (w: ^le_writer, v: u64) {
    write_u32(w, u32(v))
    write_u32(w, u32(v >> 32))
}