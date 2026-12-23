# MetaWork 文件系统合同

> 状态：Foundation `fs` 族的承诺、不承诺、失败分类、崩溃后状态与平台依据的 source of truth

`fs` 族只补 std 没有、或者不能跨平台保证的文件系统能力。std 已经能完整做到的读写、列目录、取文件信息和一般的打开，不再包一层。Foundation 的定位与依赖规则见[高层架构](architecture.md)，源码 owner 见[工程结构与所有权](project-structure.md)。

## 1. 范围与原则

能力共 8 类：持久化的原子替换；独占发布与独占改名；流式写入后提交或放弃；改名、删除、建目录之后的目录项落盘；临时文件的命名与清扫；不跟随链接的打开；目录独占锁；单级名字校验。

- **只作用于给定目录。** 每个操作只接受调用方已打开的目录句柄加单级名字（§3），不接受路径，越不出给定的目录。
- **平台或卷不支持时明确失败。** 不退回普通改名、硬链接、复制或普通 `fsync`。
- **防范对象。** 防崩溃，防目录里的外来条目：链接、同名的目录或文件、别的程序留下的文件。不防同一用户的恶意竞争。
- **不保证的范围。** 网络文件系统，以及 FAT、exFAT 等非日志文件系统。
- **政策归调用方。** 文件格式、解码、隔离文件名和界面提示归各存储 owner，何时隔离以[数据存储规范](data-storage.md)为准；本族不生成隔离名，也不认识任何存储的格式。

## 2. Owner 与模块边界

- **合同成员 `metawork_fs_contract`**（`src/foundation/fs/contract.zig`）定义名字与前缀规则、临时文件名、`Error` 与它的数据投影 `Cause`、全为枚举的失败事实 `Diagnostic`，以及 `Files` 端口。它是纯合同，任何 owner 都可消费。`Staged` 等类型带有句柄字段，句柄始终归调用方；合同模块本身不持有任何状态或句柄。
- **引擎成员 `metawork_fs_engine`**（`src/foundation/fs/engine.zig`）实现 `Files` 端口。平台代码只在同目录的 `windows.zig`、`macos.zig` 中，其他目标在编译期拒绝。只有 Application 组合它。
- **Application** 创建唯一的引擎实例，为每个使用方分配客户端编号，并把 `files(client)` 返回的端口注入使用方。引擎在 `src/app.zig` 的启动路径上、各存储打开之前建立，退出时先 `close` 再 `deinit`；它由构建单独组合，没有步骤边界的故障点（`build.zig` 的 `app_fs_engine`）。客户端编号表是 `src/app/fs_clients.zig`，编号不复用；使用方依次是 Composer 草稿（`drafts`）、正式版身份迁移（`identity_migration`，只在正式版构建里使用，见[过渡兼容](transition-compatibility.md#正式版身份迁移)）、记忆存储（`memory`）、成果各版的副本（`outputs`）、所有用户配置（`config_files`）和消息缓存的目录（`message_cache`）；编号 0、3、4、6 原属用户设置、已退役的内置 Office 资源发布、MCP 配置隔离和本地网页的端口登记，不复用。用户配置都经 `src/product/config_file.zig` 读写：写用 `replace`，坏文件用一次 `move(.exclusive)` 改名另存，目标已被占用时两边都不动，不退回普通 rename、硬链接或复制。
- **业务 owner** 只经注入的端口调用，按[数据存储规范](data-storage.md)处理自己的格式、恢复与隔离。

## 3. 名字

### 3.1 单级名字

`validateName` 取 Windows 与 macOS 规则的并集。名字通过的条件：

- 非空，是合法 UTF-8，不超过 255 字节，换成 UTF-16 后不超过 255 个单元；
- 不是 `.` 或 `..`；
- 不含 `/`、`\`、NUL、0x01–0x1F、0x7F，也不含 `< > : " | ? *`；
- 不以空格或 `.` 结尾；
- 第一个点之前的部分（去掉尾随空格，不分大小写）不是 Windows 保留设备名：`CON`、`PRN`、`AUX`、`NUL`、`COM0–9`、`LPT0–9`、`COM¹²³`、`LPT¹²³`。Microsoft 列的是 1–9 与上标数字，0 是本族的保守补充；
- 第一个点之前的部分不含「`~` 后跟数字」，避免与 8.3 短名别名冲突。

所以名字不能有分隔符，也就越不出目录。不允许 `:`，排除了驱动器相对路径与备用数据流；不以 `.` 或空格结尾，Win32 规整后不会变成另一个名字。本族不依赖 std 的 `resolve_beneath`，它在不支持的平台上被静默忽略。

不在校验范围内：只差大小写的两个名字，在默认 NTFS 与 APFS 上是同一个条目；只差 Unicode 规范化的两个名字，在 APFS 上是同一个条目，在 NTFS 上是两个。独占操作可能因此得到 `AlreadyExists`。

### 3.2 前缀与临时文件名

- 前缀只允许 `[a-z0-9-]`，长度 1–32，不含点。
- 临时文件名是 `.` + 前缀 + `.` + 16 位小写十六进制 + `.tmp`；十六进制来自 `std.Io.randomSecure` 的 8 个字节。前缀不含点，所以名字只有一种拆法。

## 4. 失败分类

| `Error` | 含义 | 命名空间 |
|---|---|---|
| `InvalidName` | 名字不合 §3 | 不变 |
| `AlreadyExists` | 独占目标已被文件、目录或链接占用 | 不变 |
| `NotFound` | 源或目标不存在 | 不变 |
| `WrongKind` | 是名字代理（链接、junction），或类型不对；替换到目录上也算 | 不变 |
| `NotEmpty` | 删除非空目录，或替换到非空目录上 | 不变 |
| `InUse` | 被外部句柄暂时占用，可重试 | 不变 |
| `Busy` | 锁被另一个进程持有，或被本进程里不经引擎的另一个句柄持有 | 不变 |
| `HeldByThisProcess` | 这个引擎已经持有同一把锁 | 不变 |
| `Unsupported` | 命名空间改动**之前**就确定平台或卷不支持所需原语 | 不变 |
| `AccessDenied` | 权限不够；Windows 上也可能暂时如此 | 不变 |
| `NoSpace`、`CrossDevice`、`Cancelled` | 改动之前的确定失败 | 不变 |
| `Closed` | 引擎正在关闭或已关闭 | 不变 |
| `Failed` | 改动之前的其他确定失败，包括取不到随机数 | 不变 |
| `OutcomeUnknown` | 改动已经发生，但落盘失败；或者改动调用返回的错误说明不了结果 | 旧、新状态都有可能，断电后也一样，但不会出现半个文件 |

「不变」都不含清理不掉的临时文件，它们由清扫收口（§6.8）。

每个操作可以带一个 `?*Diagnostic` 出参，失败时填写操作、停下的步骤、那一步自己的 `Cause` 与 `Change`（`unchanged` 或 `unknown`）。四个字段都是枚举，结构上带不了路径、名字或内容。`Error` 与 `Cause` 两个类型一一对应。

改动已经发生之后某一步失败时，返回的错误是 `OutcomeUnknown`，`Change` 是 `unknown`，`Cause` 仍是那一步的原因，例如刷新父目录时目录被别的句柄占着是 `in_use`。调用方由此知道改动之后为什么没能落盘。改动调用本身说不清结果时，`Cause` 也是 `outcome_unknown`。

改动命名空间之前收到取消，报 `Cancelled` 并清理；改动之后不再接受取消，落盘那一步一定走完。

## 5. 落盘

| 平台 | 文件内容 | 改名 | 建目录、删除 |
|---|---|---|---|
| Windows（NTFS） | `NtFlushBuffersFile`（std 的 `File.sync`） | 带 `FILE_WRITE_THROUGH` 打开源，在同一句柄上改名，再刷新这个句柄和涉及的父目录 | 建目录带写穿；删除用写穿句柄加 POSIX 删除语义；之后都刷新父目录 |
| macOS（APFS） | `fcntl(F_FULLFSYNC)` | 完成后对涉及的父目录 `F_FULLFSYNC` | 完成后对父目录 `F_FULLFSYNC` |

刷新父目录时，Windows 以空名字相对原句柄重开同一个目录，取得 `FILE_ADD_FILE` 与 `FILE_ADD_SUBDIRECTORY` 权限后调用 `NtFlushBuffersFile`。

调用方长期持有的目录句柄，不拿来列这个目录；要列目录时另开一个句柄，用完立即关闭。在 Windows 上见过这样的情况：通过长期持有的句柄列过的目录，在这个句柄关闭之前，拒绝一切带添加条目或删除权限的打开，刷新父目录因此报 `InUse`。原因没有查明，在普通进程里也复现不出来。

依据：

- CreateFileW「Caching Behavior」：写穿请求让 NTFS 刷出这次请求造成的元数据变化，原文以改名为例。File Caching：要让元数据落盘，必须刷新文件或带写穿打开。NtFlushBuffersFileEx：标志为 0 时也让底层存储刷新缓存，只把 `FLUSH_FLAGS_FILE_DATA_SYNC_ONLY` 列为不适用于目录句柄。
- xnu `fsync.2`：fsync 只把数据交给磁盘，要写到介质须用 `F_FULLFSYNC`。xnu `fcntl.2`：`F_FULLFSYNC` 先做 fsync，再要求磁盘把缓冲刷到永久存储，在 HFS、FAT、UDF、APFS 上实现。

**不承诺：**

1. Windows 上「写穿请求刷出改名」用于 `SetInformation` 改名，是 CreateFileW 那句话的推论，File Caching 也支持，但不是原文点名。
2. Windows 上刷新源句柄能否同时覆盖父目录的索引项，没有文档；所以另外刷新父目录。
3. Windows 上建目录、删除的落盘只有推论：目录句柄可以刷新。CreateFileW 不能建目录，那句写穿的说法不适用；删除要到句柄关闭时生效。本族照做，但不承诺。凡依赖删除的协议，都要容忍被删的文件在重启后重新出现。
4. 用户关闭设备写缓存刷新这类策略时，不保证。
5. NTFS 与 APFS 以外的文件系统不保证。

**崩溃前后的改名原子性**依据文件系统，不依据 POSIX。POSIX `rename()` 只保证线程可见性；XBD §4.11「File System Cache」允许崩溃后只留下部分效果；xnu `rename.2` 只保证新名字一定存在。「崩溃后处在改名前或改名后」在 NTFS（下次启动用日志恢复一致性）与 APFS（Atomic Safe-Save 在单个事务里完成改名）上成立；其他文件系统上，新旧两个名字可能同时存在。

## 6. 操作

签名见 `contract.zig` 的 `Files`；下面写每个操作承诺什么、崩溃后磁盘上是什么样。

### 6.1 `replace`：持久化的原子替换

步骤：独占创建临时文件 → 写入 → 刷文件内容 → 改名为目标并替换 → 目录项落盘。

- 读者只会看到完整的旧内容或完整的新内容；成功返回时内容与目录项都已按 §5 落盘。
- 崩溃后：目标是完整的旧内容或完整的新内容，不会缺失或只有一半；可能多出一个临时文件。
- Windows 用 `FileRenameInformationEx`（`REPLACE_IF_EXISTS | POSIX_SEMANTICS | IGNORE_READONLY_ATTRIBUTE`），不支持时退回 `FileRenameInformation`，两者都保留原子与写穿。改名缓冲区的长度不短于 C 结构体对齐后的大小，否则 NTFS 报 `INFO_LENGTH_MISMATCH`。
- Windows 上源与目标在同一个目录句柄下时，改名不带 `RootDirectory`，这是 `FILE_RENAME_INFORMATION` 写明的同目录改名写法。带 `RootDirectory` 时，系统先以添加条目的权限另开目标目录，只共享读写；目录上另有句柄带删除权限，或不共享写，改名都会报 `SHARING_VIOLATION`（`InUse`）。不带它就不另开目录，前一种句柄不再挡改名；后一种句柄仍会让之后刷新父目录失败：改名已生效，报 `OutcomeUnknown`，`Cause` 是 `in_use`。

### 6.2 `create` 与 `move(.exclusive)`：独占

- `create` 与 `replace` 相同，只是改名不覆盖：目标存在时报 `AlreadyExists`，目标与源都不动。要落盘地独占创建空文件，用 `create(name, prefix, "")`。
- `move` 改名一个已有条目（文件或目录），不跟随链接，不复制：内容逐字节相同，还是原来那个对象；跨卷报 `CrossDevice`。`.replace` 模式可以替换已有目标。
- 崩溃后：处在移动前或移动后（§5 列出的文件系统上）。
- 「目标已存在」：Windows 认 `OBJECT_NAME_COLLISION`；目录改名到已有目录上可能报 `ACCESS_DENIED`，这时不跟随链接查一次目标，存在即 `AlreadyExists`。macOS 用 `renameatx_np(RENAME_EXCL)`，认 `EEXIST`、`ENOTEMPTY`；`EISDIR`、`ENOTDIR` 同样先查目标；卷不支持 `RENAME_EXCL` 时报 `Unsupported`。
- macOS 上 `move` 改名前先对父目录做一次 `F_FULLFSYNC` 预检，不支持就在改动前失败。

### 6.3 `stage`、`commit`、`discard`：流式写入

`stage` 建好临时文件并交给调用方写入；`commit` 完成 §6.1 的后三步，模式为替换或独占，不论成败都消耗临时文件；`discard` 关闭并删除临时文件，从不报错，引擎关闭后也照做。崩溃后的状态同 §6.1 或 §6.2。

### 6.4 `ensureDir`：建目录并落盘

名字不存在就建目录（POSIX 0700），让新目录项落盘后不跟随链接打开并返回。名字已是目录时直接打开，并再让父目录落盘一次，因为它可能是上次落盘前崩溃时留下的。名字被链接或文件占用时报 `WrongKind`。

### 6.5 `remove`：删除并落盘

删除文件、链接本身或空目录，再让目录项落盘；链接的目标不受影响。非空目录报 `NotEmpty`。Windows 上的落盘不承诺（§5 第 3 条）。

### 6.6 `flush`：刷调用方自己写的文件

让调用方自己写的文件达到 §5 的落盘标准；std 在 macOS 上只调 `fsync`，做不到这一点。

### 6.7 `openFile`、`openDir`：不跟随链接的打开

- 打开的是给定目录里这个名字的条目本身，不跟随名字代理。打开后用句柄核对类型，不符时关闭并报 `WrongKind`，所以没有先查后开的窗口。
- Windows 上句柄同步、不可继承，`File` 标志与句柄一致。std 不跟随链接打开文件时返回异步句柄、标志却是阻塞，本族不走那条路。不是名字代理的重解析点（去重文件、云文件占位符、应用执行别名）不改变指向：先记下文件号，再跟随它重新打开，文件号相同才接受。
- macOS 用 `O_NOFOLLOW`，遇到链接得到 `ELOOP`，即 `WrongKind`。
- 不承诺：打开 FIFO 或设备文件之前不会阻塞。

### 6.8 `sweep`：清扫临时文件

只删除给定目录本层、名字逐字节符合本前缀临时格式（十六进制只认小写）的普通文件。目录、链接和任何重解析点即使名字符合也跳过，不递归。删除不保证落盘。清扫失败不让调用方失败：删除失败计入 `failed`，列不出目录记为 `unreadable`。

调用前提：调用方对这个「目录 + 前缀」有写权（§6.9 的锁、单实例租约或同等保证），而且没有正在进行的写入；引擎不检查这一点。

### 6.9 `lock`、`unlock`：目录独占锁

- **范围**：每个「目录 + 前缀」一把锁，锁文件是 `.<前缀>.lock`：空文件，POSIX 上 0600，不存在就建，**永不删除**。删掉再重建，会让两个持有者各锁一个 inode。锁文件名不是任何前缀的临时文件名，清扫不会碰它。锁是建议性的：只约束经本族加锁的参与方，不阻止别的程序写这个目录。
- **加锁只尝试一次，不等待**，顺序是：不跟随链接地打开或新建锁文件 → 在句柄上取身份（macOS 取 `st_dev` 与 `st_ino`，Windows 取卷序列号与 128 位文件 ID）→ 在引擎的登记表互斥量下查身份 → 向系统加锁。本引擎已持有同一把锁报 `HeldByThisProcess`；系统拒绝报 `Busy`；锁文件名被链接或目录占用报 `WrongKind`。
- **系统锁**：macOS 用 `flock(LOCK_EX | LOCK_NB)`，锁属于打开的文件描述；Windows 用 `NtLockFile` 独占锁定第 0 字节、长度 1，立即失败，锁属于句柄。所以本进程里不经引擎另开的描述或句柄同样拿不到锁。macOS 不用 `O_EXLOCK`：原子的打开加锁在取得身份之前就会失败，分不出锁是本进程持有还是别的进程持有。
- **解锁**：`unlock` 与引擎的 `deinit` 都先显式解锁，再关闭句柄。macOS 上 fork 到 exec 之间子进程共享这个文件描述，只有 `LOCK_UN` 能对所有副本立即解锁；Windows 的 LockFileEx 也要求显式解锁，因为关闭或进程结束后系统多久解锁取决于可用资源。`unlock` 从不被拒绝，引擎关闭后也照做；过期的令牌不解任何锁。
- **不被子进程继承**：macOS 打开时带 `O_CLOEXEC`，Windows 句柄不可继承。
- **进程崩溃**：系统在进程退出、关闭句柄时释放锁。实测从持锁进程被强制结束到另一个进程拿到锁：

  | 平台 | 从发出结束到拿到锁（中位 / 最长） | 从进程被回收到拿到锁（中位 / 最长） |
  |---|---|---|
  | Windows 10（NTFS，本机） | 0.82–0.96 ms / 1.18–1.54 ms | 0.04–0.10 ms / 0.07–0.19 ms |
  | macOS 27.0.1 arm64（APFS） | 0.22–0.25 ms / 0.24–0.28 ms | 0.015–0.018 ms / 0.019–0.021 ms |

  每格是 3–4 次运行、每次 20 轮的范围；「从发出结束」包含结束并回收进程本身的时间。进程一被回收，第一次尝试基本就能拿到锁。LockFileEx 说进程结束后的释放时间取决于系统资源，所以这是实测而非承诺；调用方在启动时遇到 `Busy`，要不要重试、等多久，由它自己决定。
- **不承诺**：网络文件系统上的锁语义；锁文件被删除或替换后的互斥。


## 7. 引擎的生命周期与统计

- `init(io)` 不分配内存、不起线程、不做 I/O；`io` 只给引擎自己的等待用，各操作用调用方传入的 `Io`。
- 各操作在调用方线程上同步执行，可以并发调用。
- `close(deadline)` 之后新调用报 `Closed`，并在截止时间内等在途调用离开；没排空时返回 false，引擎留到进程退出。之后才 `deinit`：它对仍持有的锁先显式解锁，再关闭锁文件。
- `stats()` 按客户端编号给出每种操作的调用次数、每种操作 × 每种 `Cause` 的失败次数（按 `Diagnostic` 的 `Cause` 计）、清扫计数与最近一次失败事实，另给引擎级的 Windows 改名退回次数和当前持有的锁数；Application 在 `deinit` 前记下锁数，就知道有多少把锁是由引擎回收的。编号由 Application 分配，Foundation 不出现业务名字。
- 平台能力不缓存：同一进程里不同卷可以不同，每次当场判断。

## 8. 平台范围

| 平台 | 状态 |
|---|---|
| Windows | 支持。经 `std.os.windows.ntdll` 调用 `NtCreateFile`、`NtSetInformationFile`、`NtFlushBuffersFile`、`NtQueryInformationFile`、`NtLockFile`、`NtUnlockFile`，不自己声明 `extern` |
| macOS | 支持。自己声明的只有 `extern "c" fn renameatx_np`；`F_FULLFSYNC` 经 std 的 `fcntl`，锁经 std 的 `openat`、`fstat`、`flock`、`close` 绑定 |
| 其他 | 编译期拒绝 |

这些系统接口由 architecture guard 逐文件登记（`scripts/architecture-boundaries.test.mjs` 的 `foundationSystemSymbols` 与 `fsPlatformBindings`）。

## 9. 验证

`zig build test-foundation-fs` 在 Windows 与 macOS 上运行：

- 在每个步骤边界注入失败，核对错误类别、`Cause`、`Change` 与清理；在每个边界拍下目录快照作为断电时的磁盘，清扫后核对目标是完整的旧内容或新内容；
- 独占发布与独占改名在目标为文件、空目录、非空目录、链接时都报 `AlreadyExists` 且两边不动；两个线程同时独占改名到同一名字恰有一个成功；
- 清扫只删除完全符合格式的普通文件；
- 打开不跟随链接，句柄类型核对；
- 名字校验的各条边界；
- Windows 上目录另有一个带删除权限的句柄时，同目录的 `create`、`replace`、`move` 与 `remove` 照常完成，独占仍报 `AlreadyExists`；
- Windows 上目录另有一个不共享写的句柄时，`replace` 与 `remove` 的改动照常生效，刷新父目录失败，报 `OutcomeUnknown`，`Diagnostic` 的 `Cause` 是 `in_use`；
- Windows 上改名所用句柄的模式含 `FILE_WRITE_THROUGH`，目录句柄可以刷新；macOS 上 `F_FULLFSYNC` 接受文件与目录描述符；
- 同一引擎重复加锁报 `HeldByThisProcess`，同一进程里的另一个引擎报 `Busy`，锁文件是链接或目录时报 `WrongKind`，`deinit` 回收仍持有的锁；
- 跨进程（`tests/foundation/fs_process_test.zig` 与辅助程序 `tests/support/fs_fixture.zig`）：锁在两个进程之间互斥；持锁进程被强制结束后锁被释放，并测出释放时间（§6.9）；持锁期间启动的子进程不会让锁在父进程解锁后继续有效；辅助程序在 `replace`、`create`、`commit`、`move`、`remove`、`ensureDir` 的每个步骤边界停住并被强制结束，之后磁盘上恰是 §6 写的状态，最多多一个临时文件，清扫后不剩。

步骤边界的故障点只存在于测试构建和构建选项 `metawork_fs_options.fault_points` 为真的引擎中。只有测试与辅助程序链接的那份引擎打开它；architecture guard 断言每份引擎都显式给出这个选项，且 `src/` 下任何模块都不能导入打开了故障点的引擎。

断电后的持久性无法用单元测试证明，以 §5 的文档依据为准。Windows 文件符号链接需要特权，测试在拿不到特权时只用 junction 覆盖链接情形。

## 依据

- Microsoft：[LockFileEx](https://learn.microsoft.com/en-us/windows/win32/api/fileapi/nf-fileapi-lockfileex)、[NtLockFile](https://learn.microsoft.com/en-us/windows-hardware/drivers/ddi/ntifs/nf-ntifs-ntlockfile)、[CreateFileW · Caching Behavior](https://learn.microsoft.com/en-us/windows/win32/api/fileapi/nf-fileapi-createfilew#caching-behavior)、[File Caching](https://learn.microsoft.com/en-us/windows/win32/fileio/file-caching)、[FlushFileBuffers](https://learn.microsoft.com/en-us/windows/win32/api/fileapi/nf-fileapi-flushfilebuffers)、[NtFlushBuffersFileEx](https://learn.microsoft.com/en-us/windows-hardware/drivers/ddi/ntifs/nf-ntifs-ntflushbuffersfileex)、[FILE_RENAME_INFORMATION](https://learn.microsoft.com/en-us/windows-hardware/drivers/ddi/ntifs/ns-ntifs-_file_rename_information)、[FILE_DISPOSITION_INFORMATION_EX](https://learn.microsoft.com/en-us/windows-hardware/drivers/ddi/ntddk/ns-ntddk-_file_disposition_information_ex)、[FILE_INFORMATION_CLASS](https://learn.microsoft.com/en-us/windows-hardware/drivers/ddi/wdm/ne-wdm-_file_information_class)、[Naming Files, Paths, and Namespaces](https://learn.microsoft.com/en-us/windows/win32/fileio/naming-a-file)、[NTFS overview](https://learn.microsoft.com/en-us/windows-server/storage/file-server/ntfs-overview)
- Apple：xnu 手册 [fsync.2](https://github.com/apple-oss-distributions/xnu/blob/main/bsd/man/man2/fsync.2)、[fcntl.2](https://github.com/apple-oss-distributions/xnu/blob/main/bsd/man/man2/fcntl.2)、[rename.2](https://github.com/apple-oss-distributions/xnu/blob/main/bsd/man/man2/rename.2)、[open.2](https://github.com/apple-oss-distributions/xnu/blob/main/bsd/man/man2/open.2)、[flock.2](https://github.com/apple-oss-distributions/xnu/blob/main/bsd/man/man2/flock.2)；[APFS Guide · Features](https://developer.apple.com/library/archive/documentation/FileManagement/Conceptual/APFS_Guide/Features/Features.html)、[APFS Guide · FAQ](https://developer.apple.com/library/archive/documentation/FileManagement/Conceptual/APFS_Guide/FAQ/FAQ.html)
- POSIX：[rename()](https://pubs.opengroup.org/onlinepubs/9799919799/functions/rename.html)、[XBD §4.11 File System Cache](https://pubs.opengroup.org/onlinepubs/9799919799/basedefs/V1_chap04.html#tag_04_11)
