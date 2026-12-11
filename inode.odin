package obolt

import "core:slice"

// Inode represents an internal node inside of a page. It points to an
// element in a page || to an element that has not been added to a page yet.
// key_heap and value_heap mark heap-owned key/value buffers; borrowed views
// of page memory keep both flags false.
Inode :: struct {
	flags:      u32,
	pgid:       Pgid,
	key:        []u8,
	value:      []u8,
	key_heap:   bool,
	value_heap: bool,
}

// Inodes is an ordered list of Inodes sorted by key.
Inodes :: []Inode

// read_inodes_from_page reads all inodes from a page, mirroring bbolt's
// ReadInodeFromPage. Key and value slices borrow the page memory.
read_inodes_from_page :: proc(p: ^Page) -> (inodes: Inodes, err: Error) {
	made, aerr := make(Inodes, int(p.count))
	if aerr != nil {
		return nil, .NO_MEMORY
	}
	inodes = made
	is_leaf := page_is_leaf_page(p)
	for i in 0 ..< int(p.count) {
		inode := &inodes[i]
		if is_leaf {
			elem := page_leaf_element(p, u16(i))
			inode.flags = elem.flags
			inode.key = leaf_element_key(elem)
			inode.value = leaf_element_value(elem)
		} else {
			elem := page_branch_element(p, u16(i))
			inode.pgid = elem.pgid
			inode.key = branch_element_key(elem)
		}
		if len(inode.key) == 0 {
			delete(made)
			return nil, .INTERNAL
		}
	}
	return inodes, .NONE
}

// write_inodes_to_page writes all inodes to a page and returns the final
// byte offset, mirroring bbolt's WriteInodeToPage.
write_inodes_to_page :: proc "contextless" (inodes: Inodes, p: ^Page) -> (off: u32, err: Error) {
	elem_size := page_element_size(p)
	data_off := PAGE_HEADER_SIZE + elem_size * len(inodes)
	is_leaf := page_is_leaf_page(p)
	base := page_base(p)

	for item, i in inodes {
		if len(item.key) == 0 {
			return 0, .INTERNAL
		}
		sz := len(item.key) + len(item.value)
		b := slice.bytes_from_ptr(page_ptr(base, data_off), sz)
		elem_off := PAGE_HEADER_SIZE + i * elem_size

		if is_leaf {
			elem := page_leaf_element(p, u16(i))
			elem.pos = u32(data_off - elem_off)
			elem.flags = item.flags
			elem.ksize = u32(len(item.key))
			elem.vsize = u32(len(item.value))
		} else {
			elem := page_branch_element(p, u16(i))
			elem.pos = u32(data_off - elem_off)
			elem.ksize = u32(len(item.key))
			elem.pgid = item.pgid
			if elem.pgid == p.id {
				return 0, .INTERNAL
			}
		}
		copy(b, item.key)
		copy(b[len(item.key):], item.value)
		data_off += sz
	}
	return u32(data_off), .NONE
}

// used_space_in_page returns the byte offset where the next inode would end.
used_space_in_page :: proc "contextless" (inodes: Inodes, p: ^Page) -> u32 {
	off := u32(PAGE_HEADER_SIZE + page_element_size(p) * len(inodes))
	for item in inodes {
		off += u32(len(item.key) + len(item.value))
	}
	return off
}
