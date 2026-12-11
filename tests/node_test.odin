package tests

import ".."
import "base:runtime"
import "core:fmt"
import "core:testing"

// test_env is the minimal bucket/tx/db triple used by node tests,
// mirroring the hand-built structs in bbolt's node_test.go.
test_env :: struct {
	db:     obolt.DB,
	tx:     obolt.Tx,
	bucket: obolt.Bucket,
}

// new_test_env creates a test environment with meta pgid set to 1.
new_test_env :: proc(t: ^testing.T) -> ^test_env {
	env, aerr := new(test_env)
	testing.expect(t, aerr == nil, fmt.aprintf("new test_env: {}", aerr))
	m, merr := new(obolt.Meta)
	testing.expect(t, merr == nil, fmt.aprintf("new meta: {}", merr))
	m.pgid = obolt.Pgid(1)
	env.tx.meta = m
	env.tx.db = &env.db
	env.bucket.tx = &env.tx
	return env
}

// new_test_node creates a node attached to the test environment.
new_test_node :: proc(t: ^testing.T, env: ^test_env, is_leaf: bool) -> ^obolt.Node {
	n, aerr := new(obolt.Node)
	testing.expect(t, aerr == nil, fmt.aprintf("new node: {}", aerr))
	n.bucket = &env.bucket
	n.is_leaf = is_leaf
	return n
}

// free_test_env releases the meta and the env struct of a test environment.
free_test_env :: proc(t: ^testing.T, env: ^test_env) {
	if env.tx.meta != nil {
		runtime.mem_free(rawptr(env.tx.meta), context.allocator)
		env.tx.meta = nil
	}
	runtime.mem_free(rawptr(env), context.allocator)
}

// put_str inserts a key/value pair from strings.
put_str :: proc(t: ^testing.T, n: ^obolt.Node, key: string, value: string, flags: u32 = 0) {
	err := obolt.node_put(n, str_to_bytes(key), str_to_bytes(key), str_to_bytes(value), 0, flags)
	testing.expect(t, err == .NONE, fmt.aprintf("node_put({}): {}", key, err))
}

// expect_inode checks one inode against expected key and value strings.
expect_inode :: proc(
	t: ^testing.T,
	ctx_str: string,
	n: ^obolt.Node,
	index: int,
	key: string,
	value: string,
) {
	got_key := string(n.inodes[index].key)
	got_value := string(n.inodes[index].value)
	testing.expectf(
		t,
		got_key == key && got_value == value,
		"{}: inode {}: got <{},{}>, want <{},{}>",
		ctx_str,
		index,
		got_key,
		got_value,
		key,
		value,
	)
}

@(test)
test_node_put :: proc(t: ^testing.T) {
	env := new_test_env(t)
	n := new_test_node(t, env, false)
	put_str(t, n, "baz", "2")
	put_str(t, n, "foo", "0")
	put_str(t, n, "bar", "1")
	put_str(t, n, "foo", "3", u32(obolt.LEAF_PAGE_FLAG))
	testing.expect_value(t, len(n.inodes), 3)
	expect_inode(t, "put", n, 0, "bar", "1")
	expect_inode(t, "put", n, 1, "baz", "2")
	expect_inode(t, "put", n, 2, "foo", "3")
	testing.expect_value(t, n.inodes[2].flags, u32(obolt.LEAF_PAGE_FLAG))
	obolt.bucket_free_node(n)
	free_test_env(t, env)
}

@(test)
test_node_read_leaf_page :: proc(t: ^testing.T) {
	buf := make([]u8, 4096)
	testing.expect(t, buf != nil, "alloc page buffer")
	p := transmute(^obolt.Page)(rawptr(&buf[0]))
	p.flags = obolt.LEAF_PAGE_FLAG
	p.count = 2
	e0 := obolt.page_leaf_element(p, 0)
	e0.pos = 32
	e0.ksize = 3
	e0.vsize = 4
	e1 := obolt.page_leaf_element(p, 1)
	e1.pos = 23
	e1.ksize = 10
	e1.vsize = 3
	copy(buf[48:], str_to_bytes("barfoozhelloworldbye"))
	env := new_test_env(t)
	n := new_test_node(t, env, false)
	err := obolt.node_read(n, p)
	testing.expect(t, err == .NONE, fmt.aprintf("node_read: {}", err))
	testing.expect(t, n.is_leaf, "expected leaf")
	testing.expect_value(t, len(n.inodes), 2)
	expect_inode(t, "read", n, 0, "bar", "fooz")
	expect_inode(t, "read", n, 1, "helloworld", "bye")
	obolt.bucket_free_node(n)
	delete(buf)
	free_test_env(t, env)
}

@(test)
test_node_write_leaf_page :: proc(t: ^testing.T) {
	env := new_test_env(t)
	n := new_test_node(t, env, true)
	put_str(t, n, "susy", "que")
	put_str(t, n, "ricki", "lake")
	put_str(t, n, "john", "johnson")
	buf := make([]u8, 4096)
	testing.expect(t, buf != nil, "alloc page buffer")
	p := transmute(^obolt.Page)(rawptr(&buf[0]))
	err := obolt.node_write(n, p)
	testing.expect(t, err == .NONE, fmt.aprintf("node_write: {}", err))
	n2 := new_test_node(t, env, false)
	err = obolt.node_read(n2, p)
	testing.expect(t, err == .NONE, fmt.aprintf("node_read: {}", err))
	testing.expect_value(t, len(n2.inodes), 3)
	expect_inode(t, "write", n2, 0, "john", "johnson")
	expect_inode(t, "write", n2, 1, "ricki", "lake")
	expect_inode(t, "write", n2, 2, "susy", "que")
	obolt.bucket_free_node(n)
	obolt.bucket_free_node(n2)
	delete(buf)
	free_test_env(t, env)
}

@(test)
test_node_split :: proc(t: ^testing.T) {
	env := new_test_env(t)
	n := new_test_node(t, env, false)
	put_str(t, n, "00000001", "0123456701234567")
	put_str(t, n, "00000002", "0123456701234567")
	put_str(t, n, "00000003", "0123456701234567")
	put_str(t, n, "00000004", "0123456701234567")
	put_str(t, n, "00000005", "0123456701234567")
	nodes, err := obolt.node_split(n, 100)
	testing.expect(t, err == .NONE, fmt.aprintf("node_split: {}", err))
	parent := n.parent
	testing.expect(t, parent != nil, "expected parent")
	testing.expect_value(t, len(parent.children), 2)
	testing.expect_value(t, len(nodes), 2)
	testing.expect_value(t, len(parent.children[0].inodes), 2)
	testing.expect_value(t, len(parent.children[1].inodes), 3)
	delete(nodes)
	obolt.bucket_free_node(parent)
	free_test_env(t, env)
}

@(test)
test_node_split_min_keys :: proc(t: ^testing.T) {
	env := new_test_env(t)
	n := new_test_node(t, env, false)
	put_str(t, n, "00000001", "0123456701234567")
	put_str(t, n, "00000002", "0123456701234567")
	nodes, err := obolt.node_split(n, 20)
	testing.expect(t, err == .NONE, fmt.aprintf("node_split: {}", err))
	testing.expect_value(t, len(nodes), 1)
	testing.expect(t, n.parent == nil, "expected nil parent")
	delete(nodes)
	obolt.bucket_free_node(n)
	free_test_env(t, env)
}

@(test)
test_node_split_single_page :: proc(t: ^testing.T) {
	env := new_test_env(t)
	n := new_test_node(t, env, false)
	put_str(t, n, "00000001", "0123456701234567")
	put_str(t, n, "00000002", "0123456701234567")
	put_str(t, n, "00000003", "0123456701234567")
	put_str(t, n, "00000004", "0123456701234567")
	put_str(t, n, "00000005", "0123456701234567")
	nodes, err := obolt.node_split(n, 4096)
	testing.expect(t, err == .NONE, fmt.aprintf("node_split: {}", err))
	testing.expect_value(t, len(nodes), 1)
	testing.expect(t, n.parent == nil, "expected nil parent")
	delete(nodes)
	obolt.bucket_free_node(n)
	free_test_env(t, env)
}
