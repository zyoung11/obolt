package obolt

import "core:encoding/hex"
import "core:fmt"
import "core:strings"

// Check_Ctx carries the shared state of one integrity check run: the
// transaction, the reachable page set, the freed page set and the message
// list that collects every violation found.
Check_Ctx :: struct {
	tx:        ^Tx,
	reachable: map[Pgid]^Page,
	freed:     map[Pgid]bool,
	msgs:      ^[dynamic]string,
}

// tx_integrity_check runs a full consistency check on the database for the
// given transaction and returns every violation found as a message list. An
// empty list means the database is consistent.
tx_integrity_check :: proc(tx: ^Tx) -> [dynamic]string {
	return tx_check(tx, 0)
}

// tx_integrity_check_page runs the consistency check starting from a given
// page id instead of the whole database.
tx_integrity_check_page :: proc(tx: ^Tx, page_id: u64) -> [dynamic]string {
	return tx_check(tx, page_id)
}

// db_integrity_check opens a read-only transaction on the database and runs
// the full integrity check on it.
db_integrity_check :: proc(db: ^DB) -> [dynamic]string {
	msgs: [dynamic]string
	msgs.allocator = context.allocator

	tx, err := db_begin(db, false)
	if err != .NONE {
		append(
			&msgs,
			fmt.aprintf("integrity check could not begin transaction: {}", error_to_string(err)),
		)
		return msgs
	}

	msgs = tx_check(tx, 0)
	_ = tx_rollback(tx)
	return msgs
}

// tx_check_strict runs the full integrity check and aborts when any
// violation is found, mirroring the StrictMode commit path in tx.go.
tx_check_strict :: proc(tx: ^Tx) {
	msgs := tx_check(tx, 0)
	if len(msgs) > 0 {
		b, berr := strings.builder_make_none()
		if berr != nil {
			delete(msgs)
			panic("check fail")
		}
		strings.write_string(&b, "check fail: ")
		for i in 0 ..< len(msgs) {
			if i > 0 {
				strings.write_byte(&b, '\n')
			}
			strings.write_string(&b, msgs[i])
		}
		out := strings.to_string(b)
		delete(b.buf)
		delete(msgs)
		panic(out)
	}
	delete(msgs)
}

// tx_check mirrors Tx.check. It verifies that no page is double freed, that
// every page below the high water mark is reachable or freed, that each page
// is referenced once and that b-tree key order holds.
tx_check :: proc(tx: ^Tx, page_id: u64) -> [dynamic]string {
	msgs: [dynamic]string
	msgs.allocator = context.allocator

	db := tx.db
	if db.freelist == nil {
		_ = db_load_freelist(db)
	}

	freed := make(map[Pgid]bool)
	count := freelist_count(db.freelist)
	all := make([]Pgid, count)
	_ = freelist_copyall(db.freelist, all[:])
	for id in all {
		if id in freed {
			append(&msgs, fmt.aprintf("page {}: already freed", u64(id)))
		}
		freed[id] = true
	}
	delete(all)

	reachable := make(map[Pgid]^Page)
	reachable[0] = check_page(tx, 0)
	reachable[1] = check_page(tx, 1)
	if tx.meta.freelist != PGID_NO_FREELIST {
		flp := check_page(tx, tx.meta.freelist)
		for i in 0 ..< int(flp.overflow) + 1 {
			reachable[tx.meta.freelist + Pgid(i)] = flp
		}
	}

	ctx := Check_Ctx {
		tx        = tx,
		reachable = reachable,
		freed     = freed,
		msgs      = &msgs,
	}

	if page_id == 0 {
		recursively_check_bucket(tx.root, &ctx)
		for i := Pgid(0); i < tx.meta.pgid; i += 1 {
			if !(i in ctx.reachable) && !(i in freed) {
				append(&msgs, fmt.aprintf("page {}: unreachable unfreed", u64(i)))
			}
		}
	} else {
		if page_id < 2 || page_id >= u64(tx.meta.pgid) {
			append(
				&msgs,
				fmt.aprintf("page ID ({}) out of range [2, {})", page_id, u64(tx.meta.pgid)),
			)
			return msgs
		}
		recursively_check_page(Pgid(page_id), &ctx)
	}

	return msgs
}

// check_page returns a page reference without the fast check, mirroring
// bbolt's Tx.page. The integrity check must report invalid pages instead of
// aborting on them.
check_page :: proc(tx: ^Tx, id: Pgid) -> ^Page {
	if tx.pages != nil {
		if p, ok := tx.pages[id]; ok {
			return p
		}
	}
	return db_page(tx.db, id)
}

// recursively_check_page checks the invariant properties and the bucket
// entries of one page.
recursively_check_page :: proc(pg_id: Pgid, ctx: ^Check_Ctx) {
	check_invariant_properties(pg_id, ctx)
	recursively_check_bucket_in_page(pg_id, ctx)
}

// recursively_check_bucket_in_page recurses into the bucket pages reachable
// from a single page.
recursively_check_bucket_in_page :: proc(pg_id: Pgid, ctx: ^Check_Ctx) {
	p := check_page(ctx.tx, pg_id)

	if page_is_branch_page(p) {
		for i in 0 ..< int(p.count) {
			elem := page_branch_element(p, u16(i))
			recursively_check_bucket_in_page(elem.pgid, ctx)
		}
		return
	}

	if page_is_leaf_page(p) {
		for i in 0 ..< int(p.count) {
			elem := page_leaf_element(p, u16(i))
			if leaf_element_is_bucket_entry(elem) {
				child_root := bucket_entry_child_root(leaf_element_value(elem))
				if child_root != 0 {
					recursively_check_bucket_root(child_root, ctx)
				}
			}
		}
		return
	}

	append(
		ctx.msgs,
		fmt.aprintf("unexpected page type (flags: {:x}) for pgId:{}", u16(p.flags), u64(pg_id)),
	)
}

// recursively_check_bucket mirrors Tx.recursivelyCheckBucket: it checks the
// root page of the bucket and recurses into every child bucket. Inline
// buckets are ignored, matching the Go RootPage() == 0 early return.
recursively_check_bucket :: proc(b: ^Bucket, ctx: ^Check_Ctx) {
	recursively_check_bucket_root(bucket_root_page(b), ctx)
}

// recursively_check_bucket_root checks the bucket tree rooted at pg_id and
// recurses into every child bucket stored on its leaf pages.
recursively_check_bucket_root :: proc(pg_id: Pgid, ctx: ^Check_Ctx) {
	if pg_id == 0 {
		return
	}
	check_invariant_properties(pg_id, ctx)
	check_page_children(pg_id, ctx)
}

// check_page_children recurses into the child buckets stored on the leaf
// pages of the page tree rooted at pg_id. It reads pages through check_page
// so corrupt pages are reported instead of aborting the walk.
check_page_children :: proc(pg_id: Pgid, ctx: ^Check_Ctx) {
	p := check_page(ctx.tx, pg_id)

	if page_is_branch_page(p) {
		for i in 0 ..< int(p.count) {
			elem := page_branch_element(p, u16(i))
			check_page_children(elem.pgid, ctx)
		}
		return
	}

	if page_is_leaf_page(p) {
		for i in 0 ..< int(p.count) {
			elem := page_leaf_element(p, u16(i))
			if !leaf_element_is_bucket_entry(elem) {
				continue
			}
			child_root := bucket_entry_child_root(leaf_element_value(elem))
			if child_root != 0 {
				recursively_check_bucket_root(child_root, ctx)
			}
		}
	}
}

// bucket_entry_child_root decodes the little-endian root page id from a
// serialized bucket entry value. Inline buckets return 0.
bucket_entry_child_root :: proc "contextless" (v: []u8) -> Pgid {
	if len(v) < 8 {
		return 0
	}
	root: u64 = 0
	for i in 0 ..< 8 {
		root = root + (u64(v[i]) << cast(u32)(i * 8))
	}
	return Pgid(root)
}

// check_invariant_properties checks the reachability of every page in the
// tree rooted at pg_id and the b-tree key order below it.
check_invariant_properties :: proc(pg_id: Pgid, ctx: ^Check_Ctx) {
	check_for_each_page(ctx.tx, pg_id, verify_page_reachable_cb, ctx)
	_ = recursively_check_page_key_order(pg_id, ctx)
}

// verify_page_reachable_cb adapts the page walk to verify_page_reachable.
verify_page_reachable_cb :: proc(p: ^Page, depth: int, pgidstack: []Pgid, user_data: rawptr) {
	ctx := cast(^Check_Ctx)(user_data)
	verify_page_reachable(p, ctx.tx.meta.pgid, pgidstack, ctx)
}

// verify_page_reachable mirrors verifyPageReachable: it reports out-of-bound
// pages, multiple references, reachable freed pages and invalid page types.
verify_page_reachable :: proc(p: ^Page, hwm: Pgid, stack: []Pgid, ctx: ^Check_Ctx) {
	if p.id > hwm {
		append(
			ctx.msgs,
			fmt.aprintf(
				"page {}: out of bounds: {} (stack: {})",
				u64(p.id),
				u64(hwm),
				pgid_stack_to_string(stack),
			),
		)
	}

	for i in 0 ..< int(p.overflow) + 1 {
		id := p.id + Pgid(i)
		if id in ctx.reachable {
			append(
				ctx.msgs,
				fmt.aprintf(
					"page {}: multiple references (stack: {})",
					u64(id),
					pgid_stack_to_string(stack),
				),
			)
		}
		ctx.reachable[id] = p
	}

	if p.id in ctx.freed {
		append(ctx.msgs, fmt.aprintf("page {}: reachable freed", u64(p.id)))
	} else if !page_is_branch_page(p) && !page_is_leaf_page(p) {
		append(
			ctx.msgs,
			fmt.aprintf(
				"page {}: invalid type: {} (stack: {})",
				u64(p.id),
				page_typ(p),
				pgid_stack_to_string(stack),
			),
		)
	}
}

// recursively_check_page_key_order starts the key order verification of the
// subtree rooted at pg_id.
recursively_check_page_key_order :: proc(pg_id: Pgid, ctx: ^Check_Ctx) -> []u8 {
	stack: [dynamic]Pgid
	stack.allocator = context.allocator
	append(&stack, pg_id)
	defer delete(stack)
	return recursively_check_page_key_order_internal(pg_id, nil, nil, &stack, ctx)
}

// recursively_check_page_key_order_internal mirrors the internal variant:
// every key in the subtree must be at or above min_key, below max_key and
// sorted. It returns the largest key found in the subtree.
recursively_check_page_key_order_internal :: proc(
	pg_id: Pgid,
	min_key: []u8,
	max_key: []u8,
	pages_stack: ^[dynamic]Pgid,
	ctx: ^Check_Ctx,
) -> []u8 {
	append(pages_stack, pg_id)
	defer pop(pages_stack)

	p := check_page(ctx.tx, pg_id)
	max_key_in_subtree: []u8 = nil

	if page_is_branch_page(p) {
		running_min := min_key
		count := int(p.count)
		for i in 0 ..< count {
			elem := page_branch_element(p, u16(i))
			verify_key_order(
				elem.pgid,
				"branch",
				i,
				branch_element_key(elem),
				running_min,
				max_key,
				pages_stack,
				ctx,
			)
			subtree_max := max_key
			if i < count - 1 {
				subtree_max = branch_element_key(page_branch_element(p, u16(i + 1)))
			}
			max_key_in_subtree = recursively_check_page_key_order_internal(
				elem.pgid,
				branch_element_key(elem),
				subtree_max,
				pages_stack,
				ctx,
			)
			running_min = max_key_in_subtree
		}
		return max_key_in_subtree
	}

	if page_is_leaf_page(p) {
		running_min := min_key
		count := int(p.count)
		for i in 0 ..< count {
			elem := page_leaf_element(p, u16(i))
			verify_key_order(
				pg_id,
				"leaf",
				i,
				leaf_element_key(elem),
				running_min,
				max_key,
				pages_stack,
				ctx,
			)
			running_min = leaf_element_key(elem)
		}
		if p.count > 0 {
			return leaf_element_key(page_leaf_element(p, p.count - 1))
		}
		return max_key_in_subtree
	}

	append(
		ctx.msgs,
		fmt.aprintf("unexpected page type (flags: {:x}) for pgId:{}", u16(p.flags), u64(pg_id)),
	)
	return max_key_in_subtree
}

// verify_key_order mirrors verifyKeyOrder: it reports keys that are out of
// order against their ancestors or against the previous element.
verify_key_order :: proc(
	pg_id: Pgid,
	page_type: string,
	index: int,
	key: []u8,
	previous_key: []u8,
	max_key_open: []u8,
	pages_stack: ^[dynamic]Pgid,
	ctx: ^Check_Ctx,
) {
	if index == 0 && previous_key != nil && compare_keys(previous_key, key) > 0 {
		append(
			ctx.msgs,
			fmt.aprintf(
				"the first key[{}]=(hex){} on {} page({}) needs to be >= the key in the ancestor ({}). Stack: {}",
				index,
				hex_to_string(key),
				page_type,
				u64(pg_id),
				hex_to_string(previous_key),
				pgid_stack_to_string(pages_stack^[:]),
			),
		)
	}
	if index > 0 {
		cmp_ret := compare_keys(previous_key, key)
		if cmp_ret > 0 {
			append(
				ctx.msgs,
				fmt.aprintf(
					"key[{}]=(hex){} on {} page({}) needs to be > (found <) than previous element (hex){}. Stack: {}",
					index,
					hex_to_string(key),
					page_type,
					u64(pg_id),
					hex_to_string(previous_key),
					pgid_stack_to_string(pages_stack^[:]),
				),
			)
		}
		if cmp_ret == 0 {
			append(
				ctx.msgs,
				fmt.aprintf(
					"key[{}]=(hex){} on {} page({}) needs to be > (found =) than previous element (hex){}. Stack: {}",
					index,
					hex_to_string(key),
					page_type,
					u64(pg_id),
					hex_to_string(previous_key),
					pgid_stack_to_string(pages_stack^[:]),
				),
			)
		}
	}
	if max_key_open != nil && compare_keys(key, max_key_open) >= 0 {
		append(
			ctx.msgs,
			fmt.aprintf(
				"key[{}]=(hex){} on {} page({}) needs to be < than key of the next element in ancestor (hex){}. Pages stack: {}",
				index,
				hex_to_string(key),
				page_type,
				u64(pg_id),
				hex_to_string(previous_key),
				pgid_stack_to_string(pages_stack^[:]),
			),
		)
	}
}

// check_for_each_page mirrors Tx.forEachPage using unchecked page access.
check_for_each_page :: proc(
	tx: ^Tx,
	pg_id: Pgid,
	fn: proc(p: ^Page, depth: int, pgidstack: []Pgid, user_data: rawptr),
	user_data: rawptr,
) {
	stack: [dynamic]Pgid
	stack.allocator = context.allocator
	append(&stack, pg_id)
	check_for_each_page_internal(tx, &stack, fn, user_data)
	delete(stack)
}

// check_for_each_page_internal recurses over branch page children.
check_for_each_page_internal :: proc(
	tx: ^Tx,
	stack: ^[dynamic]Pgid,
	fn: proc(p: ^Page, depth: int, pgidstack: []Pgid, user_data: rawptr),
	user_data: rawptr,
) {
	p := check_page(tx, stack[len(stack) - 1])
	fn(p, len(stack) - 1, stack^[:], user_data)
	if page_is_branch_page(p) {
		for i in 0 ..< int(p.count) {
			elem := page_branch_element(p, u16(i))
			append(stack, elem.pgid)
			check_for_each_page_internal(tx, stack, fn, user_data)
			pop(stack)
		}
	}
}

// hex_to_string encodes bytes to their lower-case hex representation.
hex_to_string :: proc(v: []u8) -> string {
	res, err := hex.encode(v)
	if err != nil {
		return ""
	}
	s := string(res)
	delete(res)
	return s
}

// pgid_stack_to_string formats a page id stack the way the Go diagnostics
// print them.
pgid_stack_to_string :: proc(stack: []Pgid) -> string {
	b, berr := strings.builder_make_none()
	if berr != nil {
		return "[]"
	}
	defer delete(b.buf)
	strings.write_byte(&b, '[')
	for i, id in stack {
		if i > 0 {
			strings.write_byte(&b, ' ')
		}
		strings.write_string(&b, fmt.aprintf("{}", u64(id)))
	}
	strings.write_byte(&b, ']')
	return strings.to_string(b)
}
