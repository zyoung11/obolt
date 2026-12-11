# obolt

obolt 是用 Odin 语言对 [bbolt][bbolt]（etcd 的嵌入式键值存储）的重写。
磁盘格式逐字节一致，数据库与 Go 的 bbolt 双向互通。
单包库：B+ 树、快照事务、写时复制读。

[bbolt]: https://github.com/etcd-io/bbolt

## 工作原理

- 一个数据库就是一整个文件。文件是定长页构成的 B+ 树，页大小默认 4096 字节。
- 两个 meta 页记录根节点、freelist 和事务 id。每次提交在两者间交替写入并带校验和。
- 写事务同一时刻只允许一个。读事务任意并发，各自看到事务开始时刻的快照。
- 读路径把文件映射为只读，返回指向映射的零拷贝字节切片。
- 写时复制：写事务把触碰到的页实体化为堆上节点并在节点中修改。映射页在提交前保持不变。
- 提交分两阶段：先写脏页并 fsync，再写 meta 页并 fsync。崩溃后旧 meta 页仍然有效。
- freelist 在文件内部跟踪空闲页，后端可选纯数组或哈希表。
- 桶内按键的字节序排序。嵌套桶在父桶中是键到桶头的条目。
- 磁盘格式固定小端，与 bbolt v1.5.0 逐字节一致。

## 功能

- 快照事务：一个写者、多个并发读者，互不阻塞。
- 读写事务、只读事务、批处理事务、手动管理事务。
- 桶支持嵌套，每个桶带自增序列。
- 键最大 32768 字节，值最大 2147483646 字节。
- 游标：first、last、seek、next、prev，支持迭代中删除。
- 前缀扫描、范围扫描、按键或子桶的 foreach 遍历。
- 热备份走 `tx_copy` 与 `tx_copy_file`，碎片整理走 `compact`。
- 完整性检查覆盖双重释放、不可达页、键序。
- 统计支持快照差分，走 `db_stats_sub` 与 `tx_stats_sub`。
- 两种 freelist 后端：`Array` 与 `HashMap`。
- 只读模式用共享文件锁，支持多进程读取。
- 严格模式每次提交都跑完整性检查。
- 故障注入点由 `BBOLT_FAILPOINT` 环境变量控制。
- 支持 Linux 与 Windows。
- 10 万键四项负载实测吞吐不低于 bbolt：顺序写 1.38 倍、游标顺序读 1.70 倍、点查随机读 1.15 至 1.7 倍、随机写 2.0 倍。

## 构建

依赖：Odin dev-2026-10:84bc3fc21。

```bash
odin test tests               # 运行 153 个单元测试
odin build example -o:speed   # 构建示例程序
```

项目用相对路径导入，没有 `odin.mod`。
`example/main.odin` 是完整示例，覆盖写入、读取、游标、完整性检查与 compact。

## 用法

### 导入

```odin
import obolt "../obolt"
import "core:fmt"
import "core:os"
```

### 打开数据库

obolt 的顶层对象是 `DB`。它就是磁盘上的一个文件，持有数据的一致快照。

```odin
db, err := obolt.db_open("example.db", os.Permissions{.Read_User, .Write_User}, nil)
if err != .NONE {
	fmt.eprintln("open failed: {}", obolt.error_to_string(err))
	return
}
defer obolt.db_close(db)
```

传 `nil` 走默认选项：OS 页大小（Linux/Windows x64 为 4096）、`Array` freelist、开启同步。

```odin
opts := obolt.Options {
	page_size     = 4096,
	freelist_type = obolt.Freelist_Type.Array,
	no_sync       = true,
}
db, err := obolt.db_open("example.db", os.Permissions{.Read_User, .Write_User}, &opts)
```

### 选项

| 选项 | 作用 |
|------|------|
| `page_size` | 页大小（字节），0 表示 OS 页大小 |
| `timeout` | 等待文件锁的时长（`time.Duration`），0 表示无限等待 |
| `no_sync` | 提交时跳过 fsync |
| `no_grow_sync` | 文件增长时跳过 fsync |
| `no_freelist_sync` | 不持久化 freelist |
| `preload_freelist` | 打开时加载 freelist，读写打开恒为启用 |
| `freelist_type` | `Array` 或 `HashMap`，默认 `Array` |
| `read_only` | 以只读方式打开 |
| `mmap_flags` | mmap 调用的附加标志 |
| `initial_mmap_size` | 预分配读映射的字节数 |
| `max_size` | 超过此尺寸拒绝增长，0 表示不限 |
| `alloc_size` | 文件增长步长（字节），默认 16 MiB |
| `mlock` | 锁定映射内存 |
| `max_batch_size` | 批处理触发大小，默认 1000 |
| `max_batch_delay` | 批处理触发延迟，默认 10ms |
| `logger` | 消息输出，见日志一节 |
| `no_statistics` | 跳过统计收集 |
| `strict_mode` | 每次提交都跑完整性检查 |

### 事务

obolt 同一时刻只允许一个写事务，只读事务数量不限。每个事务看到的都是事务开始时刻的数据一致视图。

单个事务及其派生对象（桶、游标）都不是线程安全的。多线程操作数据时，每个线程开一个事务，或用锁保证同一时刻只有一个线程访问事务。从 `DB` 创建事务是线程安全的。

事务之间不要相互依赖，同一线程里一般也不要同时开多个。写事务需要周期性重映射数据文件，只要还有只读事务打开就无法进行。嵌套的只读事务同样会造成死锁。

Odin 的过程不能捕获变量，所以回调都带 `user_data` 指针。状态通过 `user_data` 传递。

#### 读写事务

`db_update` 在一个可写事务内运行回调，成功后提交。

```odin
// write_cb stores one record
write_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	b, err := obolt.tx_create_bucket_if_not_exists(tx, obolt.str_to_bytes("users"))
	if err != .NONE {
		return err
	}
	return obolt.bucket_put(b, obolt.str_to_bytes("greeting"), obolt.str_to_bytes("world"))
}

err := obolt.db_update(db, write_cb, nil)
```

回调返回错误则事务回滚，`db_update` 返回该错误。必须检查返回错误，它报告的是导致事务无法完成的磁盘故障。

#### 只读事务

`db_view` 在一个只读事务内运行回调。视图一致，但不允许任何修改操作。可以取桶、取值、复制数据库。

```odin
// read_cb prints one record
read_cb :: proc(tx: ^obolt.Tx, user_data: rawptr) -> obolt.Error {
	b := obolt.tx_bucket(tx, obolt.str_to_bytes("users"))
	if b == nil {
		return obolt.Error.BUCKET_NOT_FOUND
	}
	v := obolt.bucket_get(b, obolt.str_to_bytes("greeting"))
	if v == nil {
		fmt.eprintln("greeting missing")
		return .NONE
	}
	fmt.printf("greeting = {}\n", string(v[:]))
	return .NONE
}

err := obolt.db_view(db, read_cb, nil)
```

#### 批处理事务

每次 `db_update` 都要等磁盘提交。`db_batch` 把并发提交合并成一个事务，攒满 `max_batch_size`（1000）或等满 `max_batch_delay`（10ms）触发，以此摊薄开销。只有多线程调用时才有意义。

```odin
err := obolt.db_batch(db, write_cb, nil)
```

代价是事务局部失败后，回调可能被执行多次。回调必须幂等，副作用只能在 `db_batch` 成功返回后生效。不要在回调里打印或发送消息。结果写进 `user_data` 传入的状态，`db_batch` 返回后再处理。

#### 手动管理事务

`db_view` 与 `db_update` 是 `db_begin` 的包装：开事务、执行回调、收尾关闭事务。这是推荐用法。直接用 `db_begin` 时必须提交或回滚事务。

```odin
tx, terr := obolt.db_begin(db, true)
if terr != .NONE {
	return terr
}
b, err := obolt.tx_create_bucket_if_not_exists(tx, obolt.str_to_bytes("users"))
if err != .NONE {
	obolt.tx_rollback(tx)
	return err
}
cerr := obolt.tx_commit(tx)
if cerr != .NONE {
	obolt.tx_rollback(tx)
	fmt.eprintln("commit failed: {}", obolt.error_to_string(cerr))
}
```

`db_begin(db, false)` 开只读事务。`tx_commit` 与 `tx_rollback` 收尾。

### 使用桶

桶是库内键值对的集合。桶内键唯一。

用 `tx_create_bucket` 建顶层桶。

```odin
b, err := obolt.tx_create_bucket(tx, obolt.str_to_bytes("users"))
```

用 `tx_bucket` 取已有桶，名字不存在时返回 `nil`。

```odin
b := obolt.tx_bucket(tx, obolt.str_to_bytes("users"))
```

`tx_create_bucket_if_not_exists` 只在不存在时建桶，否则返回已有桶。

```odin
b, err := obolt.tx_create_bucket_if_not_exists(tx, obolt.str_to_bytes("users"))
```

用 `tx_delete_bucket` 删顶层桶。

```odin
err := obolt.tx_delete_bucket(tx, obolt.str_to_bytes("users"))
```

常见做法是打开数据库后对所有顶层桶调用 `tx_create_bucket_if_not_exists`，保证以后的事务里它们都存在。

用 `tx_for_each` 遍历所有顶层桶：

```odin
// names_cb prints one top-level bucket
names_cb :: proc(name: []u8, b: ^obolt.Bucket, user_data: rawptr) -> obolt.Error {
	fmt.printf("bucket: {}\n", string(name[:]))
	return .NONE
}

err := obolt.tx_for_each(tx, names_cb, nil)
```

### 使用键值对

obolt 的键和值是原始字节切片（`[]u8`）。字符串用 `obolt.str_to_bytes` 转换。

```odin
err := obolt.bucket_put(b, key, value)
v := obolt.bucket_get(b, key)
err = obolt.bucket_delete(b, key)
```

`bucket_get` 不返回错误，因为取值在没有系统故障时保证成功。键下存值则返回字节切片，键不存在或键指向子桶则返回 `nil`。键下存零长度值与键不存在是两回事。

`bucket_get` 返回的字节切片只在事务存续期间有效。事务提交或回滚后，其指向的内存可能被复用或解除映射，再访问会出错。事务结束后还需要数据的话，提交前把字节复制到自己的缓冲区。

### 自增整数

每个桶带一个 64 位序列号。`bucket_next_sequence` 先自增再返回，可用来给键生成唯一 id。

```odin
seq, err := obolt.bucket_next_sequence(b)
cur := obolt.bucket_sequence(b)
err = obolt.bucket_set_sequence(b, 1000)
```

### 遍历键

obolt 桶内按键的字节序排序，顺序遍历很快。遍历用 `Cursor`。

```odin
c, err := obolt.bucket_cursor(b)
if err != .NONE {
	return err
}
defer obolt.cursor_close(c)

k, v := obolt.cursor_first(c)
for k != nil {
	fmt.printf("{} = {}\n", string(k[:]), string(v[:]))
	k, v = obolt.cursor_next(c)
}
```

游标先定位到键列表的某个位置，再逐键前进或后退。

| 函数 | 作用 |
|------|------|
| `cursor_first` | 移到第一个键 |
| `cursor_last` | 移到最后一个键 |
| `cursor_seek` | 移到大于等于参数的最小键 |
| `cursor_next` | 移到下一个键 |
| `cursor_prev` | 移到上一个键 |

每个函数返回 `(key, value)`。调用 `cursor_next` 或 `cursor_prev` 之前必须先用 `cursor_first`、`cursor_last` 或 `cursor_seek` 定位，否则返回 `nil` 键。走到桶尾时 `cursor_next` 返回 `nil` 键，游标停在最后一个元素。走到桶头时 `cursor_prev` 返回 `nil` 键，游标停在第一个元素。

键非 nil 但值是 nil 时，该键指向子桶而不是值。用 `bucket_get_bucket` 打开。

遍历中返回的键和值只在游标移动或事务结束前有效。

#### 前缀扫描

`cursor_seek` 配合前缀判断即可遍历键前缀。

```odin
import "core:slice"

prefix := obolt.str_to_bytes("user:")
k, v := obolt.cursor_seek(c, prefix)
for k != nil && len(k) >= len(prefix) && slice.equal(k[:len(prefix)], prefix) {
	fmt.printf("{} = {}\n", string(k[:]), string(v[:]))
	k, v = obolt.cursor_next(c)
}
```

#### 范围扫描

时间键用 RFC 3339 之类可排序的编码，在两个边界之间扫描。

```odin
import "core:mem"

end := obolt.str_to_bytes("user:m")
k, v := obolt.cursor_seek(c, obolt.str_to_bytes("user:a"))
for k != nil && mem.compare(k, end) < 0 {
	fmt.printf("{} = {}\n", string(k[:]), string(v[:]))
	k, v = obolt.cursor_next(c)
}
```

#### ForEach

`bucket_foreach` 遍历所有键值对，`bucket_foreach_bucket` 只遍历子桶名。两者都是带 `user_data` 的回调。

```odin
// foreach_fn prints one key/value pair
foreach_fn :: proc(k: []u8, v: []u8, user_data: rawptr) -> obolt.Error {
	fmt.printf("{} = {}\n", string(k[:]), string(v[:]))
	return .NONE
}

err := obolt.bucket_foreach(b, foreach_fn, nil)

// foreach_bucket_fn prints one sub-bucket name
foreach_bucket_fn :: proc(k: []u8, user_data: rawptr) -> obolt.Error {
	fmt.printf("bucket: {}\n", string(k[:]))
	return .NONE
}

err = obolt.bucket_foreach_bucket(b, foreach_bucket_fn, nil)
```

回调中的键和值只在事务存续期间有效。

### 嵌套桶

桶里可以放桶。API 与 `Tx` 上的顶层桶管理一致。

在父桶上用 `bucket_create` 建嵌套桶。

```odin
admin, err := obolt.bucket_create(b, obolt.str_to_bytes("admin"))
```

用 `bucket_get_bucket` 查嵌套桶，不存在时返回 `nil`。

```odin
sub := obolt.bucket_get_bucket(b, obolt.str_to_bytes("admin"))
```

`bucket_create_if_not_exists` 只在不存在时建桶，`bucket_delete_bucket` 删嵌套桶。

```odin
sub, err := obolt.bucket_create_if_not_exists(b, obolt.str_to_bytes("admin"))
```

```odin
err := obolt.bucket_delete_bucket(b, obolt.str_to_bytes("admin"))
```

嵌套桶把数据隔离成逻辑分组，例如每个账号一个桶，内部再放 users 与 notes 桶。

### 在游标中删除

`cursor_delete` 在可写事务中删除当前键值对。

```odin
k, v := obolt.cursor_first(c)
for k != nil {
	derr := obolt.cursor_delete(c)
	if derr != .NONE {
		return derr
	}
	k, v = obolt.cursor_next(c)
}
```

迭代中删除可能不正确：每次删除后游标可能自动移到当前节点的下一个位置，随后的 `cursor_next` 会跳过一个键值对。见限制一节。

### 数据库备份

数据库是单个文件。`compact` 把源库复制到目标并回收空闲空间。`tx_max_size` 传 0 表示不限事务大小。

```odin
src, err := obolt.db_open("old.db", os.Permissions{.Read_User, .Write_User}, nil)
if err != .NONE {
	return err
}
defer obolt.db_close(src)

dst, err := obolt.db_open("new.db", os.Permissions{.Read_User, .Write_User}, nil)
if err != .NONE {
	return err
}
defer obolt.db_close(dst)

err = obolt.compact(dst, src, 0)
```

在只读事务中调用 `tx_copy_file` 可做热备份，写到指定路径且不阻塞其他读写。`tx_copy` 通过回调把同一份一致视图流式写出，例如可以走网络做备份。

### 统计

数据库持续累计内部操作计数。取两份快照做差分，得到其间的操作计数。

```odin
s := obolt.db_stats(db)
fmt.printf("pages: {} free: {} tx_n: {}\n", s.tx_stats.page_count, s.free_page_n, s.tx_n)

info := obolt.db_info(db)
fmt.printf("page size: {}\n", info.page_size)
```

`db_stats_sub` 与 `tx_stats_sub` 返回两份快照的差值。

### 只读模式

打开数据库时设 `read_only`。只读模式用共享锁，多个进程可以同时读同一个库，但任何进程都打不开读写模式。

```odin
opts := obolt.Options { read_only = true }
db, err := obolt.db_open("example.db", os.Permissions{.Read_User, .Write_User}, &opts)
```

### 日志

`Logger` 通过回调输出数据库消息。默认丢弃所有消息。赋值 `obolt.logger_default()` 输出到 stderr，或自己写过程。

```odin
// my_logger prints one message
my_logger :: proc(user_data: rawptr, level: obolt.Log_Level, msg: string) {
	fmt.printf("[{}] {}\n", level, msg)
}

db.logger = obolt.Logger { write = my_logger, user_data = nil }
```

### 错误

所有导出函数通过 `obolt.Error` 枚举报告失败。`obolt.Error.NONE` 表示成功。

```odin
if err != obolt.Error.NONE {
	fmt.eprintln(obolt.error_to_string(err))
}
```

正常路径只返回错误不 panic。断言钩子仅在设置了 `BBOLT_VERIFY` 时 panic。

### 与 bbolt 互通

obolt 写出的数据库能用 Go 的 bbolt 打开，反之亦然。格式逐字节一致，由 `tests/compat` 的兼容测试组验证：同一操作序列在两侧执行，去掉尾部零填充后逐字节对比产物文件。

零长度值是一处有意的偏差。`bucket_put` 存零长度值，所有读路径返回非 nil 空切片，与缺失键可区分。bbolt 的 `Put(key, nil)` 存 nil，同一事务的 `Get` 读回 nil。数据库文件不受影响

## 配置

`BBOLT_VERIFY` 启用内部断言检查，断言失败时 panic。
`BBOLT_FAILPOINT` 启用 `tests/compat` 测试组用的故障注入点。

## 限制

以下注意事项继承自 bbolt，因为语义冻结到 bbolt，所以原样适用。

- obolt 适合读密集负载。顺序写也快，但随机写慢。用 `db_batch` 或加预写日志缓解。
- obolt 内部用 B+ 树，随机页访问多。SSD 明显优于机械盘。
- 避免长事务读。写时复制下，旧事务还在用的旧页无法回收。
- obolt 返回的字节切片只在事务内有效。提交或回滚后其指向的内存可能被复用或解除映射，再访问会出错。
- obolt 对数据库文件用排他写锁，一个读写库不能多进程共享。只读模式用共享锁。
- 谨慎使用桶的 `fill_percent`。随机插入配高填充率会让页利用率很差。
- 一般用大桶。小桶一旦超过页大小（通常 4KB），页利用率会变差。
- 向新桶批量导入随机写会慢，因为页要到事务提交才分裂。单事务向单个新桶随机插入超过 100000 个键值对不可取。
- obolt 用内存映射文件，数据缓存交给操作系统。内存占用高是正常的，OS 会按需释放。库远大于物理内存也能工作，只要映射装得进虚拟地址空间，32 位系统可能有问题。
- 数据文件与字节序相关。小端机器上的库文件复制到大端机器不能用。现代 CPU 是小端，一般不构成问题。
- obolt 不能截断数据文件把空闲页还给磁盘。空闲页留在文件内的 freelist 里供后续事务复用。删除数据也不会缩小文件。
- 游标迭代中删除键值对可能不正确。每次删除后游标可能自动移到当前节点的下一个位置，随后的 `cursor_next` 会跳过一个键值对。见 [bbolt pull/611](https://github.com/etcd-io/bbolt/pull/611)。

以下已知问题同样继承自 bbolt。

- 初始化阶段突然断电可能损坏数据库。文件初始化完成后不会再发生。见 [etcd issue #16596](https://github.com/etcd-io/etcd/issues/16596)。
- 写入长度为 0 的值，读回的永远是空值。见 [bbolt issue #726](https://github.com/etcd-io/bbolt/issues/726#issuecomment-2061694802)。
- Linux 上 ext4 fast commit 特性在未修复的内核上会因 ftruncate 追踪缺失损坏数据库。5.10.94+、5.15.17+、5.15.27+ 已修复。见 [bbolt issue #562](https://github.com/etcd-io/bbolt/issues/562)。

以下限制是 obolt 特有。

- Odin 不能恢复 panic，批处理成员回调 panic 会终止进程。bbolt 能恢复并继续。
- bbolt 的 10 个 gofail 注入点移植了 6 个，由 `BBOLT_FAILPOINT` 控制。
- 20 个 bbolt 数据库测试未移植：panic 恢复类、goroutine 时序类、大于 1 GB 的重负载类、Windows 专属类。
- 文件系统级断电测试（dm-flakey、ext4/XFS 提交间隔）未移植。

## 许可证

MIT
