# MiniOS / DOS-kernel

一个从零写起的 UEFI 操作系统：DOS 风格的命令行 + Windows 3.1 风格的图形界面。没有 Linux、没有现成内核、没有 libc。

```
MiniOS
 └─ 自己的 Shell（A:\ C:\ 双盘、路径解析、EDIT/DIR/TYPE）
 └─ 自己的程序格式（.COM + syscall 表）
 └─ 自己的 GUI（GOP 帧缓冲、8×16 点阵字、3D 窗口、对话框）
 └─ 自己的终端窗口（GUI 里跑 Shell，输出重定向到字符网格）
```

## 硬件与启动

| 项目 | 说明 |
|---|---|
| 形态 | x86_64 UEFI 应用（PE32+），由固件直接加载 |
| 启动介质 | 1.44 MB FAT12 软盘 `MiniOS.flp` |
| 系统盘 | `A:` 软盘，内含内核与 `BIN\` |
| 数据盘 | `C:` 64 MB FAT16 虚拟硬盘（MBR 分区表），支持持久化写入 |
| 内核体积 | 纯 Shell 约 12 KB；含 GUI 与网络约 54 KB |

## 已实现

**Shell**
- 双磁盘 `A:` / `C:`，盘符切换、`CD` 全路径解析（`..`、绝对路径、多级目录）
- `DIR/LS [path]`、`TYPE/CAT`、`EDIT`、`DEL`、`CLS`、`HELP`、`PWD`、`SYSINFO`、`REBOOT`
- 支持带路径的命令，如 `TYPE DOCS\WELCOME.TXT`

**文件系统**
- 通过 UEFI SimpleFileSystem 读写 FAT12/FAT16
- `EDIT` 支持多行录入、退格、以 `.` 结束保存
- 写入会真实落盘（可用宿主机解析 vmdk 验证）

**程序加载**
- 自制 `.COM` 格式（PE），`LoadImage` + `StartImage` 加载
- syscall 表（版本 3）：`puts/putc/newline/clear/setcolor/getc/gettime/exit/args/fscreate/fsdelete`
- `HELLO.COM`（示例）、`MBOX.COM`（BusyBox 风格多合一：`echo/date/ver`）

**图形界面**
- GOP 帧缓冲直接写像素，RGB/BGR 自动适配
- 自渲染 8×16 点阵字体（96 个字符，从 Consolas 导出）
- Windows 3.1 视觉：青色桌面、3D 凸起边框、深蓝标题栏、图标、模态对话框
- `Terminal` 图标打开 GUI 终端，输出经 `term_mode` 重定向到字符网格
- 键盘操作：方向键移动光标、Enter 点击、ESC 分层退出

**网络（实验）**
- `NETINFO` 探测网卡（SNP）、`NETTCP` 读 TCP4 状态
- `TCPSERVE` 监听、`TCPCONNECT <ip> <port>` 主动连接外部设备
- 基于 UEFI TCP4 协议；受固件实现限制，部分收发路径在特定环境下不稳定

**内核接管（实验）**
- `KERNELMODE`：构建自己的 IDT、切换到 RuntimeServicesData 栈、调用 `ExitBootServices`
- 退出固件后仍能在帧缓冲上绘制（验证接管成功）

## 构建

需要 [Zig 0.12.0](https://ziglang.org/download/)（x86_64-windows）。

```bash
# 编译内核 + 打包软盘
zig build-exe src/kernel.zig -target x86_64-uefi -O ReleaseSmall -femit-bin=build/BOOTX64.EFI
python build_floppy.py
```

或者直接双击 `build.bat`（会做完整流程）。

生成的 `MiniOS.flp` 挂到虚拟机的软驱即可启动。

## 目录

```
src/
  kernel.zig      内核主体：Shell、文件系统、程序加载、终端
  uefi.zig        从 Zig std 再导出的 UEFI 绑定
  syscalls.zig    syscall 表定义（内核与程序共用）
  gop.zig         帧缓冲图形层（像素/矩形/3D 边/文字）
  gui.zig         窗口系统（桌面、对话框、光标、事件循环）
  font8x16.zig    8×16 点阵字体（自动生成）
  boot.zig        ExitBootServices 接管（实验）
apps/
  hello.zig       示例程序
  mbox.zig        BusyBox 风格程序
tools/
  gen_font.py     用 GDI 渲染字体并导出 Zig 源码
build_floppy.py   构建 FAT12 软盘镜像
make_datadisk.py  生成 64 MB FAT16 数据盘（MBR 分区）
```

## 踩过的坑（也是这个项目的笔记）

- **UEFI open mode**：`WRITE`/`CREATE` 必须同时带 `READ`，否则 `EFI_INVALID_PARAMETER`；删除文件要先 `READ|WRITE` 打开再 `Delete()`
- **看门狗**：固件默认约 5 分钟看门狗，应用不喂狗会被硬复位，`main()` 开头必须 `setWatchdogTimer(0,0,0,null)`
- **CreateEvent 的 TPL**：不能传 0，必须是 4/8/16，否则事件无效、后续 `Transmit` 全部 `INVALID_PARAMETER`
- **字体**：8 像素宽的格子里放矢量字体必然失真，必须用等宽点阵（Consolas 8×16）
- **标量宽度**：`window_buffer` 这类静态大数组会被 Zig 零填充进 PE，内核从 12 KB 涨到 536 KB；改用 `allocatePool` 才对
- **ExitBootServices**：调用它会把 Boot Services 内存（包括应用栈）标记为空闲，必须先把栈搬到 `RuntimeServicesData`

## 许可

MIT
