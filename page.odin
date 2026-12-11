package obolt

import "core:slice"

// Page header layout constants, mirroring bbolt's internal/common/page.go.
PAGE_HEADER_SIZE         :: 16
MIN_KEYS_PER_PAGE        :: 2
BRANCH_PAGE_ELEMENT_SIZE :: 16
LEAF_PAGE_ELEMENT_SIZE   :: 16
PGID_SIZE                :: 8

BRANCH_PAGE_FLAG   :: 0x01
LEAF_PAGE_FLAG     :: 0x02
META_PAGE_FLAG     :: 0x04
FREELIST_PAGE_FLAG :: 0x10

BUCKET_LEAF_FLAG :: 0x01

// Page is the on-file header of a database page. All access goes through
// pointers into the mmap region. The struct layout is native little-endian
// on every supported platform; readers validate the page magic before use.
Page :: struct {
    id:       Pgid,
    flags:    u16,
    count:    u16,
    overflow: u32,
}

// Branch_Page_Element is a node on a branch page.
Branch_Page_Element :: struct {
    pos:   u32,
    ksize: u32,
    pgid:  Pgid,
}

// Leaf_Page_Element is a node on a leaf page.
Leaf_Page_Element :: struct {
    flags: u32,
    pos:   u32,
    ksize: u32,
    vsize: u32,
}

// page_base returns the raw pointer of a page.
page_base :: #force_inline proc "contextless" (p: ^Page) -> rawptr {
    return rawptr(p)
}

// page_ptr returns the pointer at base plus a byte offset.
page_ptr :: #force_inline proc "contextless" (base: rawptr, off: int) -> rawptr {
    return rawptr(cast(uintptr)(base) + cast(uintptr)(off))
}

// page_typ returns a human-readable page type used for debugging.
page_typ :: proc "contextless" (p: ^Page) -> string {
    if page_is_branch_page(p) { return "branch" }
    if page_is_leaf_page(p)   { return "leaf" }
    if page_is_meta_page(p)   { return "meta" }
    if page_is_freelist_page(p) { return "freelist" }
    return "unknown"
}

// page_is_branch_page reports the branch page flag.
page_is_branch_page :: #force_inline proc "contextless" (p: ^Page) -> bool {
    return p.flags == BRANCH_PAGE_FLAG
}

// page_is_leaf_page reports the leaf page flag.
page_is_leaf_page :: #force_inline proc "contextless" (p: ^Page) -> bool {
    return p.flags == LEAF_PAGE_FLAG
}

// page_is_meta_page reports the meta page flag.
page_is_meta_page :: #force_inline proc "contextless" (p: ^Page) -> bool {
    return p.flags == META_PAGE_FLAG
}

// page_is_freelist_page reports the freelist page flag.
page_is_freelist_page :: #force_inline proc "contextless" (p: ^Page) -> bool {
    return p.flags == FREELIST_PAGE_FLAG
}

// page_is_valid checks that exactly one page-type flag is set.
page_is_valid :: proc "contextless" (p: ^Page) -> bool {
    return page_is_branch_page(p) ||
        page_is_leaf_page(p) ||
        page_is_meta_page(p) ||
        page_is_freelist_page(p)
}

// page_meta returns a pointer to the Meta section of a meta page.
page_meta :: #force_inline proc "contextless" (p: ^Page) -> ^Meta {
    return transmute(^Meta)(page_ptr(page_base(p), PAGE_HEADER_SIZE))
}

// page_fast_check verifies the page id and flags, mirroring bbolt's FastCheck.
page_fast_check :: proc "contextless" (p: ^Page, id: Pgid) -> Error {
    if p.id != id {
        return .INTERNAL
    }
    if !page_is_valid(p) {
        return .INTERNAL
    }
    return .NONE
}

// page_leaf_element retrieves the leaf page element at index.
page_leaf_element :: #force_inline proc "contextless" (p: ^Page, index: u16) -> ^Leaf_Page_Element {
    off := PAGE_HEADER_SIZE + int(index) * LEAF_PAGE_ELEMENT_SIZE
    return transmute(^Leaf_Page_Element)(page_ptr(page_base(p), off))
}

// page_leaf_elements retrieves all leaf page elements as a borrowed slice.
page_leaf_elements :: proc "contextless" (p: ^Page) -> []Leaf_Page_Element {
    if p.count == 0 {
        return nil
    }
    base := page_ptr(page_base(p), PAGE_HEADER_SIZE)
    return slice.from_ptr(transmute(^Leaf_Page_Element)(base), int(p.count))
}

// page_branch_element retrieves the branch page element at index.
page_branch_element :: #force_inline proc "contextless" (p: ^Page, index: u16) -> ^Branch_Page_Element {
    off := PAGE_HEADER_SIZE + int(index) * BRANCH_PAGE_ELEMENT_SIZE
    return transmute(^Branch_Page_Element)(page_ptr(page_base(p), off))
}

// page_branch_elements retrieves all branch page elements as a borrowed slice.
page_branch_elements :: proc "contextless" (p: ^Page) -> []Branch_Page_Element {
    if p.count == 0 {
        return nil
    }
    base := page_ptr(page_base(p), PAGE_HEADER_SIZE)
    return slice.from_ptr(transmute(^Branch_Page_Element)(base), int(p.count))
}

// page_element_size returns the element size implied by the page type.
page_element_size :: proc "contextless" (p: ^Page) -> int {
    if page_is_leaf_page(p) {
        return LEAF_PAGE_ELEMENT_SIZE
    }
    return BRANCH_PAGE_ELEMENT_SIZE
}

// branch_element_key returns the borrowed key bytes of a branch element.
branch_element_key :: proc "contextless" (e: ^Branch_Page_Element) -> []u8 {
    base := rawptr(e)
    return slice.bytes_from_ptr(page_ptr(base, int(e.pos)), int(e.ksize))
}

// leaf_element_key returns the borrowed key bytes of a leaf element.
leaf_element_key :: proc "contextless" (e: ^Leaf_Page_Element) -> []u8 {
    base := rawptr(e)
    return slice.bytes_from_ptr(page_ptr(base, int(e.pos)), int(e.ksize))
}

// leaf_element_value returns the borrowed value bytes of a leaf element.
leaf_element_value :: proc "contextless" (e: ^Leaf_Page_Element) -> []u8 {
    base := rawptr(e)
    off := int(e.pos) + int(e.ksize)
    return slice.bytes_from_ptr(page_ptr(base, off), int(e.vsize))
}

// leaf_element_is_bucket_entry reports whether the leaf element is a bucket.
leaf_element_is_bucket_entry :: #force_inline proc "contextless" (e: ^Leaf_Page_Element) -> bool {
    return e.flags & BUCKET_LEAF_FLAG != 0
}

// page_freelist_page_count returns the element index offset and the count of
// free page ids stored on a freelist page.
page_freelist_page_count :: proc "contextless" (p: ^Page) -> (idx: int, count: int, err: Error) {
    if !page_is_freelist_page(p) {
        return 0, 0, .INTERNAL
    }
    idx = 0
    count = int(p.count)
    if count == 0xFFFF {
        idx = 1
        base := page_ptr(page_base(p), PAGE_HEADER_SIZE)
        c := transmute(^Pgid)(base)
        count = int(c^)
        if count < 0 {
            return 0, 0, .INTERNAL
        }
    }
    return idx, count, .NONE
}

// page_freelist_page_ids returns the borrowed free page ids on a freelist page.
page_freelist_page_ids :: proc "contextless" (p: ^Page) -> (ids: []Pgid, err: Error) {
    if !page_is_freelist_page(p) {
        return nil, .INTERNAL
    }
    idx, count, cerr := page_freelist_page_count(p)
    if cerr != .NONE {
        return nil, cerr
    }
    if count == 0 {
        return nil, .NONE
    }
    off := PAGE_HEADER_SIZE + idx * PGID_SIZE
    base := page_ptr(page_base(p), off)
    return slice.from_ptr(transmute(^Pgid)(base), count), .NONE
}