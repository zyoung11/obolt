package main

import (
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"hash/fnv"
	"os"
	"path/filepath"

	bolt "go.etcd.io/bbolt"
)

const magic = 0xED0CDAED
const formatVersion = 2
const pageSize = 4096
const pgidNoFreelist = ^uint64(0)

type metaInfo struct {
	PageID     uint64 `json:"page_id"`
	Valid      bool   `json:"valid"`
	Magic      uint32 `json:"magic"`
	Version    uint32 `json:"version"`
	PageSize   uint32 `json:"page_size"`
	Flags      uint32 `json:"flags"`
	RootBucket uint64 `json:"root_bucket"`
	RootSeq    uint64 `json:"root_seq"`
	Freelist   uint64 `json:"freelist"`
	Pgid       uint64 `json:"pgid"`
	Txid       uint64 `json:"txid"`
	Checksum   uint64 `json:"checksum"`
}

type pageInfo struct {
	ID       uint64 `json:"id"`
	IdField  uint64 `json:"id_field"`
	Flags    uint16 `json:"flags"`
	Count    uint16 `json:"count"`
	Overflow uint32 `json:"overflow"`
	HexHead  string `json:"hex_head"`
}

type entry struct {
	Key string `json:"key"`
	Val string `json:"val"`
}

type bucketDump struct {
	Path    []string `json:"path"`
	Entries []entry  `json:"entries"`
}

type scenario struct {
	Name     string           `json:"name"`
	File     string           `json:"file"`
	FileSize int64            `json:"file_size"`
	Freelist_Type string     `json:"freelist_type"`
	Metas         [2]metaInfo `json:"metas"`
	ActiveTx      uint64     `json:"active_txid"`
	Pgid          uint64     `json:"pgid"`
	Pages         []pageInfo `json:"pages"`
	Freelist_Ids  []uint64   `json:"freelist_ids"`
	Buckets       []bucketDump `json:"buckets"`
}

type manifest struct {
	Scenarios []scenario `json:"scenarios"`
}

func readMeta(data []byte, ps int, id uint64) metaInfo {
	off := int(id) * ps
	m := metaInfo{PageID: id}
	if off+16+64 > len(data) {
		return m
	}
	magicV := binary.LittleEndian.Uint32(data[off+16 : off+20])
	version := binary.LittleEndian.Uint32(data[off+20 : off+24])
	pageSizeV := binary.LittleEndian.Uint32(data[off+24 : off+28])
	flags := binary.LittleEndian.Uint32(data[off+28 : off+32])
	root := binary.LittleEndian.Uint64(data[off+32 : off+40])
	seq := binary.LittleEndian.Uint64(data[off+40 : off+48])
	freelist := binary.LittleEndian.Uint64(data[off+48 : off+56])
	pgid := binary.LittleEndian.Uint64(data[off+56 : off+64])
	txid := binary.LittleEndian.Uint64(data[off+64 : off+72])
	checksum := binary.LittleEndian.Uint64(data[off+72 : off+80])

	h := fnv.New64a()
	h.Write(data[off+16 : off+72])

	m.Magic = magicV
	m.Version = version
	m.PageSize = pageSizeV
	m.Flags = flags
	m.RootBucket = root
	m.RootSeq = seq
	m.Freelist = freelist
	m.Pgid = pgid
	m.Txid = txid
	m.Checksum = checksum
	m.Valid = magicV == magic && version == formatVersion && checksum == h.Sum64()
	return m
}

func readPageHeader(data []byte, ps int, id uint64) pageInfo {
	off := int(id) * ps
	p := pageInfo{ID: id}
	if off+16 > len(data) {
		return p
	}
	p.IdField = binary.LittleEndian.Uint64(data[off : off+8])
	p.Flags = binary.LittleEndian.Uint16(data[off+8 : off+10])
	p.Count = binary.LittleEndian.Uint16(data[off+10 : off+12])
	p.Overflow = binary.LittleEndian.Uint32(data[off+12 : off+16])
	head := data[off : off+64]
	if off+64 > len(data) {
		head = data[off:]
	}
	p.HexHead = hex.EncodeToString(head)
	return p
}

func readFreelistPage(data []byte, ps int, pgid uint64) []uint64 {
	off := int(pgid) * ps
	if off+16 > len(data) {
		return nil
	}
	count := int(binary.LittleEndian.Uint16(data[off+10 : off+12]))
	idx := 0
	if count == 0xFFFF {
		idx = 1
		count = int(binary.LittleEndian.Uint64(data[off+16 : off+24]))
	}
	ids := make([]uint64, 0, count)
	base := off + 16 + idx*8
	for i := 0; i < count; i++ {
		o := base + i*8
		if o+8 > len(data) {
			break
		}
		ids = append(ids, binary.LittleEndian.Uint64(data[o:o+8]))
	}
	return ids
}

func dumpBucket(b *bolt.Bucket, path []string, out *[]bucketDump) {
	d := bucketDump{Path: path}
	err := b.ForEach(func(k, v []byte) error {
		d.Entries = append(d.Entries, entry{Key: hex.EncodeToString(k), Val: hex.EncodeToString(v)})
		return nil
	})
	if err != nil {
		fail("foreach: %v", err)
	}
	*out = append(*out, d)
	err = b.ForEachBucket(func(k []byte) error {
		dumpBucket(b.Bucket(k), append(path, string(k)), out)
		return nil
	})
	if err != nil {
		fail("foreach bucket: %v", err)
	}
}

func fail(format string, args ...any) {
	fmt.Fprintf(os.Stderr, "refgen: "+format+"\n", args...)
	os.Exit(1)
}

func build(name string, flType bolt.FreelistType, setup func(tx *bolt.Tx) error) scenario {
	path := filepath.Join(outDir, name+".db")
	os.Remove(path)
	db, err := bolt.Open(path, 0o644, &bolt.Options{
		PageSize:     pageSize,
		FreelistType: flType,
		Timeout:      0,
	})
	if err != nil {
		fail("open %s: %v", name, err)
	}
	if setup != nil {
		err = db.Update(setup)
		if err != nil {
			fail("update %s: %v", name, err)
		}
	}
	err = db.Close()
	if err != nil {
		fail("close %s: %v", name, err)
	}

	data, err := os.ReadFile(path)
	if err != nil {
		fail("read %s: %v", name, err)
	}
	st, err := os.Stat(path)
	if err != nil {
		fail("stat %s: %v", name, err)
	}

	s := scenario{
		Name:     name,
		File:     name + ".db",
		FileSize: st.Size(),
		Freelist_Type: string(flType),
	}
	s.Metas[0] = readMeta(data, pageSize, 0)
	s.Metas[1] = readMeta(data, pageSize, 1)

	active := s.Metas[0]
	if s.Metas[1].Valid && (!active.Valid || s.Metas[1].Txid > active.Txid) {
		active = s.Metas[1]
	}
	s.ActiveTx = active.Txid
	s.Pgid = active.Pgid

	for id := uint64(2); id < active.Pgid; id++ {
		s.Pages = append(s.Pages, readPageHeader(data, pageSize, id))
	}
	if active.Freelist != pgidNoFreelist {
		s.Freelist_Ids = readFreelistPage(data, pageSize, active.Freelist)
	}

	rdb, err := bolt.Open(path, 0o644, &bolt.Options{
		PageSize:     pageSize,
		FreelistType: flType,
		ReadOnly:     true,
	})
	if err != nil {
		fail("reopen %s: %v", name, err)
	}
	err = rdb.View(func(tx *bolt.Tx) error {
		root := tx.Bucket([]byte("root"))
		if root == nil {
			return nil
		}
		dumpBucket(root, []string{"root"}, &s.Buckets)
		return nil
	})
	if err != nil {
		fail("view %s: %v", name, err)
	}
	err = rdb.Close()
	if err != nil {
		fail("close ro %s: %v", name, err)
	}
	return s
}

func putN(b *bolt.Bucket, n int, vsize int) error {
	val := make([]byte, vsize)
	for i := range val {
		val[i] = byte(i % 251)
	}
	for i := 0; i < n; i++ {
		key := []byte(fmt.Sprintf("key%08d", i))
		err := b.Put(key, val)
		if err != nil {
			return err
		}
	}
	return nil
}

var outDir = "tests/golden"

func main() {
	if len(os.Args) > 1 {
		outDir = os.Args[1]
	}
	err := os.MkdirAll(outDir, 0o755)
	if err != nil {
		fail("mkdir: %v", err)
	}

	scenarios := []struct {
		name   string
		flType bolt.FreelistType
		setup  func(tx *bolt.Tx) error
	}{
		{"empty", bolt.FreelistArrayType, nil},
		{"small_array", bolt.FreelistArrayType, func(tx *bolt.Tx) error {
			b, err := tx.CreateBucketIfNotExists([]byte("root"))
			if err != nil {
				return err
			}
			return putN(b, 100, 8)
		}},
		{"multilevel_array", bolt.FreelistArrayType, func(tx *bolt.Tx) error {
			b, err := tx.CreateBucketIfNotExists([]byte("root"))
			if err != nil {
				return err
			}
			return putN(b, 20000, 300)
		}},
		{"freed_array", bolt.FreelistArrayType, func(tx *bolt.Tx) error {
			b, err := tx.CreateBucketIfNotExists([]byte("root"))
			if err != nil {
				return err
			}
			if err := putN(b, 2000, 64); err != nil {
				return err
			}
			for i := 0; i < 2000; i += 2 {
				key := []byte(fmt.Sprintf("key%08d", i))
				if err := b.Delete(key); err != nil {
					return err
				}
			}
			return nil
		}},
		{"small_hashmap", bolt.FreelistMapType, func(tx *bolt.Tx) error {
			b, err := tx.CreateBucketIfNotExists([]byte("root"))
			if err != nil {
				return err
			}
			return putN(b, 100, 8)
		}},
		{"freed_hashmap", bolt.FreelistMapType, func(tx *bolt.Tx) error {
			b, err := tx.CreateBucketIfNotExists([]byte("root"))
			if err != nil {
				return err
			}
			if err := putN(b, 2000, 64); err != nil {
				return err
			}
			for i := 0; i < 2000; i += 3 {
				key := []byte(fmt.Sprintf("key%08d", i))
				if err := b.Delete(key); err != nil {
					return err
				}
			}
			return nil
		}},
		{"inline_buckets", bolt.FreelistArrayType, func(tx *bolt.Tx) error {
			root, err := tx.CreateBucketIfNotExists([]byte("root"))
			if err != nil {
				return err
			}
			for i := 0; i < 100; i++ {
				name := []byte(fmt.Sprintf("sub%03d", i))
				sub, err := root.CreateBucketIfNotExists(name)
				if err != nil {
					return err
				}
				for j := 0; j < 3; j++ {
					key := []byte(fmt.Sprintf("k%d", j))
					err = sub.Put(key, []byte("v"))
					if err != nil {
						return err
					}
				}
			}
			return nil
		}},
		{"overflow", bolt.FreelistArrayType, func(tx *bolt.Tx) error {
			b, err := tx.CreateBucketIfNotExists([]byte("root"))
			if err != nil {
				return err
			}
			big := make([]byte, 100*1024)
			for i := range big {
				big[i] = byte(i % 199)
			}
			if err := b.Put([]byte("big"), big); err != nil {
				return err
			}
			return putN(b, 50, 16)
		}},
		{"nested", bolt.FreelistArrayType, func(tx *bolt.Tx) error {
			root, err := tx.CreateBucketIfNotExists([]byte("root"))
			if err != nil {
				return err
			}
			l1, err := root.CreateBucketIfNotExists([]byte("level1"))
			if err != nil {
				return err
			}
			l2, err := l1.CreateBucketIfNotExists([]byte("level2"))
			if err != nil {
				return err
			}
			if err := putN(root, 10, 16); err != nil {
				return err
			}
			if err := putN(l1, 10, 16); err != nil {
				return err
			}
			return putN(l2, 10, 16)
		}},
	}

	m := manifest{}
	for _, sc := range scenarios {
		s := build(sc.name, sc.flType, sc.setup)
		m.Scenarios = append(m.Scenarios, s)
		fmt.Printf("built %s: %d bytes, pgid=%d, txid=%d\n", sc.name, s.FileSize, s.Pgid, s.ActiveTx)
	}

	out, err := json.MarshalIndent(m, "", "  ")
	if err != nil {
		fail("marshal: %v", err)
	}
	err = os.WriteFile(filepath.Join(outDir, "golden.json"), out, 0o644)
	if err != nil {
		fail("write manifest: %v", err)
	}
	fmt.Printf("wrote %s/golden.json\n", outDir)
}