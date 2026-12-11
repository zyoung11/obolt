// Command godriver drives bbolt for the obolt L4 compatibility tests.
// It replays a fixed op sequence into one database and can dump the
// database state (root bucket dump plus freelist ids) as JSON.
package main

import (
	"encoding/hex"
	"encoding/json"
	"fmt"
	"os"
	"reflect"
	"strconv"
	"strings"
	"unsafe"

	bolt "go.etcd.io/bbolt"
)

const opFill = "fill"
const opDel = "del"
const opMk = "mk"
const opRm = "rm"

const pageSize = 4096

type op struct {
	Kind  string `json:"kind"`
	Index int    `json:"index"`
	Count int    `json:"count"`
	Name  string `json:"name"`
}

type opsFile struct {
	Ops []op `json:"ops"`
}

type entry struct {
	Key string `json:"key"`
	Val string `json:"val"`
}

type bucketDump struct {
	Path    []string `json:"path"`
	Entries []entry  `json:"entries"`
}

type inBucket struct {
	root     uint64
	sequence uint64
}

type freelistHeader struct {
	count int
}

type state struct {
	Root_Pgid     uint64       `json:"root_pgid"`
	Root_Sequence uint64       `json:"root_sequence"`
	Pgid          uint64       `json:"pgid"`
	Txid          uint64       `json:"txid"`
	Num_Seeds     uint64       `json:"num_seeds"`
	Freelist_Ids  []uint64     `json:"freelist_ids"`
	Buckets       []bucketDump `json:"buckets"`
}

func fail(format string, args ...any) {
	fmt.Fprintf(os.Stderr, "godriver: "+format+"\n", args...)
	os.Exit(1)
}

func main() {
	if len(os.Args) < 2 {
		fail("usage: godriver <run|dump> <db> [ops.json|state.json]")
	}
	switch os.Args[1] {
	case "run":
		if len(os.Args) != 4 && len(os.Args) != 6 {
			fail("usage: godriver run <db> <ops.json> [page_size freelist]")
		}
		ps, ft := pageSize, bolt.FreelistArrayType
		if len(os.Args) == 6 {
			n, cerr := strconv.Atoi(os.Args[4])
			if cerr != nil {
				fail("bad page size %s", os.Args[4])
			}
			ps = n
			switch os.Args[5] {
			case "array":
				ft = bolt.FreelistArrayType
			case "hashmap":
				ft = bolt.FreelistMapType
			default:
				fail("unknown freelist %s", os.Args[5])
			}
		}
		runOpts(ps, ft, os.Args[2], os.Args[3])
	case "dump":
		if len(os.Args) != 4 {
			fail("usage: godriver dump <db> <state.json>")
		}
		dump(os.Args[2], os.Args[3])
	case "fuzzrun":
		if len(os.Args) != 5 {
			fail("usage: godriver fuzzrun <db> <commands.jsonl> <states.jsonl>")
		}
		fuzzrun(os.Args[2], os.Args[3], os.Args[4])
	case "meta":
		if len(os.Args) != 3 {
			fail("usage: godriver meta <db>")
		}
		showMeta(os.Args[2])
	default:
		fail("unknown command %s", os.Args[1])
	}
}

func showMeta(dbPath string) {
	db, err := bolt.Open(dbPath, 0644, &bolt.Options{
		PageSize:     pageSize,
		FreelistType: bolt.FreelistArrayType,
		ReadOnly:     true,
		Timeout:      0,
	})
	if err != nil {
		fail("open: %v", err)
	}
	defer db.Close()
	err = db.View(func(tx *bolt.Tx) error {
		meta := readMeta(tx)
		if meta == nil {
			return fmt.Errorf("meta unavailable")
		}
		fmt.Printf("txid=%d pgid=%d root=%d freelist=%d seq=%d\n",
			meta.txid, meta.pgid, meta.root.root, meta.freelist, meta.root.sequence)
		return nil
	})
	if err != nil {
		fail("view: %v", err)
	}
}

func run(dbPath, opsPath string) {
	runOpts(pageSize, bolt.FreelistArrayType, dbPath, opsPath)
}

// runOpts replays the ops file with an explicit page size and freelist type.
func runOpts(pageSize int, freelistType bolt.FreelistType, dbPath, opsPath string) {
	ops := loadOps(opsPath)
	db, err := bolt.Open(dbPath, 0644, &bolt.Options{
		PageSize:     pageSize,
		FreelistType: freelistType,
		NoSync:       true,
		Timeout:      0,
	})
	if err != nil {
		fail("open: %v", err)
	}
	for _, o := range ops.Ops {
		err := db.Update(func(tx *bolt.Tx) error {
			return apply(tx, o)
		})
		if err != nil {
			fail("update kind=%s index=%d: %v", o.Kind, o.Index, err)
		}
	}
	if err := db.Close(); err != nil {
		fail("close: %v", err)
	}
}

func apply(tx *bolt.Tx, o op) error {
	root, err := tx.CreateBucketIfNotExists([]byte("root"))
	if err != nil {
		return err
	}
	switch o.Kind {
	case opFill:
		b, err := root.CreateBucketIfNotExists([]byte("data"))
		if err != nil {
			return err
		}
		val := make([]byte, 64)
		for i := range val {
			val[i] = byte(i % 251)
		}
		for i := o.Index; i < o.Index+o.Count; i++ {
			key := []byte(fmt.Sprintf("key%08d", i))
			if err := b.Put(key, val); err != nil {
				return err
			}
		}
	case opDel:
		b := root.Bucket([]byte("data"))
		if b == nil {
			return fmt.Errorf("data bucket missing")
		}
		key := []byte(fmt.Sprintf("key%08d", o.Index))
		if err := b.Delete(key); err != nil {
			return err
		}
	case opMk:
		if _, err := root.CreateBucket([]byte(o.Name)); err != nil {
			return err
		}
	case opRm:
		if err := root.DeleteBucket([]byte(o.Name)); err != nil {
			return err
		}
	default:
		return fmt.Errorf("unknown op kind %s", o.Kind)
	}
	return nil
}

func dump(dbPath, outPath string) {
	db, err := bolt.Open(dbPath, 0644, &bolt.Options{
		PageSize:     0,
		FreelistType: bolt.FreelistArrayType,
		ReadOnly:     true,
		Timeout:      0,
	})
	if err != nil {
		fail("open: %v", err)
	}
	st, err := viewState(db, dbPath)
	if err != nil {
		fail("view: %v", err)
	}
	if err := db.Close(); err != nil {
		fail("close: %v", err)
	}
	out, err := json.MarshalIndent(st, "", "  ")
	if err != nil {
		fail("marshal: %v", err)
	}
	if err := os.WriteFile(outPath, out, 0644); err != nil {
		fail("write %s: %v", outPath, err)
	}
}

// viewState snapshots the database state inside a read transaction.
func viewState(db *bolt.DB, dbPath string) (*state, error) {
	st := state{}
	err := db.View(func(tx *bolt.Tx) error {
		meta := readMeta(tx)
		if meta == nil {
			return fmt.Errorf("meta field unavailable")
		}
		st.Txid = meta.txid
		st.Pgid = meta.pgid
		st.Root_Pgid = meta.root.root
		freelistPgid := meta.freelist

		root := tx.Bucket([]byte("root"))
		if root == nil {
			return fmt.Errorf("root bucket missing")
		}
		st.Root_Sequence = root.Sequence()

		if freelistPgid != noFreelist {
			ids, err := readFreelistPage(dbPath, int(meta.pageSize), freelistPgid)
			if err != nil {
				return err
			}
			st.Num_Seeds = uint64(len(ids))
			st.Freelist_Ids = ids
		}

		dumpBucket(root, []string{"root"}, &st.Buckets)
		return nil
	})
	return &st, err
}

// readFreelistPage decodes the freelist ids stored in the freelist page.
// It mirrors freelist.Read for both the array and the hashmap backend.
func readFreelistPage(dbPath string, pageSize int, pgid uint64) ([]uint64, error) {
	data, err := os.ReadFile(dbPath)
	if err != nil {
		return nil, err
	}
	off := int(pgid) * pageSize
	if off+16 > len(data) {
		return nil, fmt.Errorf("freelist page out of range")
	}
	count := int(le16(data[off+10 : off+12]))
	idx := 0
	if count == 0xFFFF {
		idx = 1
		count = int(le64(data[off+16 : off+24]))
	}
	ids := make([]uint64, 0, count)
	base := off + 16 + idx*8
	for i := 0; i < count; i++ {
		o := base + i*8
		if o+8 > len(data) {
			break
		}
		ids = append(ids, le64(data[o:o+8]))
	}
	return ids, nil
}

const noFreelist = ^uint64(0)

func le16(b []byte) uint16 {
	return uint16(b[0]) | uint16(b[1])<<8
}

func le64(b []byte) uint64 {
	v := uint64(0)
	for i := 7; i >= 0; i-- {
		v = v<<8 | uint64(b[i])
	}
	return v
}

func dumpBucket(b *bolt.Bucket, path []string, out *[]bucketDump) {
	d := bucketDump{Path: path}
	err := b.ForEach(func(k, v []byte) error {
		d.Entries = append(d.Entries, entry{
			Key: hex.EncodeToString(k),
			Val: hex.EncodeToString(v),
		})
		return nil
	})
	if err != nil {
		fail("foreach: %v", err)
	}
	*out = append(*out, d)
	err = b.ForEachBucket(func(k []byte) error {
		sub := b.Bucket(k)
		if sub == nil {
			fail("bucket %s is nil", k)
		}
		dumpBucket(sub, append(path, string(k)), out)
		return nil
	})
	if err != nil {
		fail("foreach bucket: %v", err)
	}
}

// metaPage mirrors the layout of common.Meta. The magic field must land at
// byte offset 16, right after the 16-byte page header of the meta page.
type metaPage struct {
	magic    uint32
	version  uint32
	pageSize uint32
	flags    uint32
	root     inBucket
	freelist uint64
	pgid     uint64
	txid     uint64
	checksum uint64
}

// readMeta reads the private meta field of tx via reflection and returns
// the meta struct reinterpreted with the mirrored layout metaPage.
func readMeta(tx *bolt.Tx) *metaPage {
	f := reflect.ValueOf(tx).Elem().FieldByName("meta")
	if !f.IsValid() || f.IsNil() {
		return nil
	}
	p := reflect.NewAt(f.Type(), unsafe.Pointer(f.UnsafeAddr())).Elem()
	return (*metaPage)(unsafe.Pointer(p.Pointer()))
}

func init() {
	// sanity: the mirrored struct must start at the magic field.
	if unsafe.Offsetof(metaPage{}.magic) != 0 {
		panic("metaPage layout mismatch")
	}
}

func loadOps(path string) opsFile {
	data, err := os.ReadFile(path)
	if err != nil {
		fail("read ops: %v", err)
	}
	var f opsFile
	if err := json.Unmarshal(data, &f); err != nil {
		fail("unmarshal ops: %v", err)
	}
	return f
}

// cmd is one fuzz command line.
type cmd struct {
	Op     string `json:"op"`
	Bucket string `json:"bucket"`
	Key    string `json:"key"`
	Val    string `json:"val"`
}

// fuzzrun replays a command file one transaction per command and
// records the state snapshot after every command as one JSON line.
func fuzzrun(dbPath, cmdsPath, statesPath string) {
	cmds := loadCmds(cmdsPath)
	db, err := bolt.Open(dbPath, 0644, &bolt.Options{
		PageSize:     pageSize,
		FreelistType: bolt.FreelistArrayType,
		NoSync:       true,
		Timeout:      0,
	})
	if err != nil {
		fail("open: %v", err)
	}
	err = db.Update(func(tx *bolt.Tx) error {
		_, e := tx.CreateBucketIfNotExists([]byte("root"))
		return e
	})
	if err != nil {
		fail("init root: %v", err)
	}
	f, err := os.Create(statesPath)
	if err != nil {
		fail("create states: %v", err)
	}
	for _, c := range cmds {
		err := db.Update(func(tx *bolt.Tx) error {
			return applyCmd(tx, c)
		})
		if err != nil {
			fail("apply op=%s bucket=%s key=%s: %v", c.Op, c.Bucket, c.Key, err)
		}
		st, err := viewState(db, dbPath)
		if err != nil {
			fail("state: %v", err)
		}
		line, err := json.Marshal(st)
		if err != nil {
			fail("marshal: %v", err)
		}
		if _, err := f.Write(append(line, '\n')); err != nil {
			fail("write state: %v", err)
		}
	}
	if err := f.Close(); err != nil {
		fail("close states: %v", err)
	}
	if err := db.Close(); err != nil {
		fail("close: %v", err)
	}
}

func applyCmd(tx *bolt.Tx, c cmd) error {
	root := tx.Bucket([]byte("root"))
	if root == nil {
		return fmt.Errorf("root bucket missing")
	}
	switch c.Op {
	case "put":
		b := root.Bucket([]byte(c.Bucket))
		if b == nil {
			return fmt.Errorf("bucket %s missing", c.Bucket)
		}
		val, err := hex.DecodeString(c.Val)
		if err != nil {
			return err
		}
		return b.Put([]byte(c.Key), val)
	case "get":
		b := root.Bucket([]byte(c.Bucket))
		if b == nil {
			return fmt.Errorf("bucket %s missing", c.Bucket)
		}
		v := b.Get([]byte(c.Key))
		if hex.EncodeToString(v) != c.Val {
			return fmt.Errorf("get mismatch: got %x want %s", v, c.Val)
		}
		return nil
	case "delete":
		b := root.Bucket([]byte(c.Bucket))
		if b == nil {
			return fmt.Errorf("bucket %s missing", c.Bucket)
		}
		return b.Delete([]byte(c.Key))
	case "mk":
		_, err := root.CreateBucket([]byte(c.Bucket))
		return err
	case "rm":
		return root.DeleteBucket([]byte(c.Bucket))
	default:
		return fmt.Errorf("unknown op %s", c.Op)
	}
}

func loadCmds(path string) []cmd {
	data, err := os.ReadFile(path)
	if err != nil {
		fail("read cmds: %v", err)
	}
	var cmds []cmd
	for _, line := range strings.Split(string(data), "\n") {
		if strings.TrimSpace(line) == "" {
			continue
		}
		var c cmd
		if err := json.Unmarshal([]byte(line), &c); err != nil {
			fail("unmarshal cmd: %v", err)
		}
		cmds = append(cmds, c)
	}
	return cmds
}
