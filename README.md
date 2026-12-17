# tinyos-script

[中文](#中文) | [English](#english)

## 中文

面向 TinyOS 脚本的独立 RIR8 编译器 / 虚拟机工具链。

什么是 RIR8？它是一种基于寄存器的中间表示（IR）。它最初叫 RIR，后来改名为
RIR2；再后来命名规则改为按指令长度命名，例如 RIR8 指 8 字节定长指令
（旧的 RIR2/RIR3 为 20 字节）。

```text
source.c --csc--> RIR8 image --rvm--> run (small, portable VM)
                              \--rcc--> native ELF/LZ4TOS (RV32 / Thumb-2 / Thumb-1)
```

本项目有意独立于 TinyOS 的构建矩阵，以便语言、IR、寄存器分配器和原生后端能在
宿主机上快速迭代。TinyOS 树中只保留一份锁定同步的副本/移植和板级配置。

TinyOS 现在可以**直接运行 RIR8 程序**（内核会自动调用 `/bin/rvm` 进行解释执行）。
RIR8 程序也可以通过 `rcc` 命令编译成 ELF 可执行文件——这些二进制更大，但运行更快。

### 目录结构

```text
src/csc.c            AST -> RIR8 编译器（流式读取，按函数编译）
src/rvm.c            可移植 RIR8 解释器
src/rcc/             RIR8 -> 原生后端：rcc.c、rv32.inc、thumb2.inc、thumb1.inc
src/rir8.h           RIR8 记录打包/解包公共辅助函数
include/lib.h        宿主机构建用的 TinyOS 用户 API 兼容层（仅桌面端）
docs/                csc.md、rvm.md、rcc.md、rir8.md（工具链与格式说明）
tests/               C 测试程序和黄金结果
tools/               test.py、check_docs.py、check_target_build.py、check_tos.py
port/tinyos/         TinyOS 集成说明和锁定配置
```

### 构建与测试

在 Windows 或任意带 Python 3 和 C 编译器的宿主机上：

```sh
python tools/test.py
```

或使用 make：

```sh
make
make test
```

C 测试会写出无扩展名的镜像，由 `rvm` 根据 `RIR8` magic 自动识别；不要求也不检查
`.rir` / `.bin` 后缀。

### 当前状态

- 源码通过重填缓冲区（refill buffer + `lseek`）读取，因此源码大小不受固定输入数组上限限制。
- AST 和 IR 按函数处理；函数签名与全局布局在整个程序范围内保留。
- 调用使用显式函数表中的 function id，因此前向调用不需要在流式编译时回填调用点。
- 语言子集：`int` / `float`（Q16.16）、结构体（嵌套字段、参数传递和返回）、结构体数组、
  数组、UFCS、函数/递归、`if`/`while`/`for`、`printf`/`puts`、GPIO/ADC/PWM/sleep/uptime。
- 运算符：`+ - * / %`、`< > == != <= >=`、短路 `&&`/`||`、一元 `!` 和 `-`；
  整数常量折叠覆盖算术、比较和逻辑形式。
- 优化器：整数和 Q16.16 常量折叠、直线代码复制传播、不可达尾部与 fallthrough 分支清理、
  无用纯定义删除、NOP 压缩与分支重映射、`while`/`for` 整数边界提升到循环外、
  仿射循环归纳变量强度削减、循环不变量常量/立即数提升，以及无出口且常量边界为偶数的
  规范循环 2x/4x 展开（内部循环体分支会被重定向）。
- `tests/benchfib.c` / `tests/benchloop.c` 是手动上板速度基准（基于 `uptime()`），
  不属于黄金测试运行器。
- `src/rcc/rcc.c` 将 RIR8 编译为 TinyOS 可加载的原生 ELF，并封装为存储式 LZ4TOS
  信封，支持 RV32、Thumb-2 和 Thumb-1。它既能运行在板上（`user/rcc.c`），也能运行在
  宿主机；`tools/test.py` 也会原生汇编并验证每个黄金测试。调用参数在 `csc` 生成单个连续
  `ARG` 组时使用寄存器传递（RV32 的 `a0..a7` 最多 8 个，Thumb 的 `r0..r3` 最多 4 个）；
  更长的参数列表和非规范镜像回退到 `data_argbuf`。RV32 还会把单参数设置和最终返回生产者
  直接折入 `a0..a7`/`a0`，在临时值已死亡时把尾调用结果留在 `a0`，用 `tp` 保存 `data_g`
  并生成单指令 tp 相对数据地址，折叠常量乘除/零分支 peephole，消除数组边界检查，并对
  带结束指针条件的规范索引循环把 `tp + i*4` 保存在临时寄存器 `t4`；它会把循环常量除法
  的倒数 magic 提升到循环外，压缩最小栈帧，在 prologue 前返回简单参数检查，并在双返回
  函数的提前返回处内联 epilogue。Thumb-2 后端直接使用 `r4..r10`/`r12`、以 `r11` 作为
  固定数据基址，消除规范数组边界检查，旋转/对齐热点循环，融合调用参数/返回/调用结果/
  加载消费者序列，对循环常量除法使用倒数 `umull` magic（当循环体 scratch 安全时把 magic
  和除数提升到 `r0`/`r1`），并把送入 `ADD` 的常量取模折叠为 `add + mls`。
- 字符串：`char[]` 字节数组和 `string` 变量位于 1 KiB 可变 arena 中，支持 `strlen`、
  `strcmp`、`strlcpy`、`strlcat`、`atoi`、`print` 和 `printf("%s")`。支持字符串参数和
  字符串返回。
- `rvm` 保持小巧：1024 个全局字、2 KiB 字符串、1 KiB arena、32 个 spill slot、
  512 个函数和 44 层调用帧；指令从镜像中分页读入（header 上限 65,536）。需要原生代码的
  程序走 `rcc`。
- 最终 TinyOS 工具链为 `csc` + `rvm` + `rcc`。

### 性能对比（Raspberry Pi Pico 2 / RP2350，150 MHz）

基准使用 TinyOS 的 `bench/bench.c` 四个整数内核，同样逻辑分别写在
`bench/bench.py` 和 `bench/bench_native.py` 中（MicroPython 一侧）。四个校验和必须逐次
完全一致，才会进入比较：`fib=46368`、`loop=999850000`、`array=225792000`、`div=599994`。

- 测量对象：当前 `main`（提交 `2fd284f`，2026-12-17）构建的 `csc/rvm/rcc`；
  `clang 23.1.4`（TinyOS 用户程序默认 `-O2`，另测 `-Oz`）；TinyGo `0.42.0`
  （`-target=pico2`，默认 `-opt=z`，另测 `-opt=2`）；MicroPython `v1.29.0` 官方
  `RPI_PICO2` 固件（2026-08-24）。
- 同一块 Pico 2 上，通过重新刷写 Cortex-M33（Thumb-2）和 Hazard3（RV32）镜像完成两组
  测量；每个配置重复 7 次（MicroPython 各 5 次），取校准后均值，单位 ms。
- **时基校准**：本轮的设备时间源都相对于宿主机的单调墙钟进行了实测校准（各用 2–3 个
  5 秒忙等区间，记录设备时间增量 / 宿主墙钟增量 `R`）：

| 平台 / 时间源 | 实测 `R = 设备时间 / 宿主墙钟` |
|---|---:|
| TinyOS M33 `uptime()`（`clang`/`rcc`/`rvm`） | 0.9999 |
| TinyOS RV32 `uptime()`（`clang`/`rcc`/`rvm`） | 0.9998 |
| MicroPython M33 `time.ticks_ms()` | 1.0003 |
| TinyGo M33 `time.Now()` | 1.0003 |

所有比值与 1.0 的偏差都不超过 0.06%；下表的毫秒值已按“原始设备毫秒 / `R`”修正。
因为各设备端毫秒 API 的分辨率为 1 ms，TinyGo 的基准运行期参数通过 volatile 读取，避免
优化器把 `fib` 常折叠或提升到计时区之外；校验和逐次核对。TinyGo 的 `-opt=2` 在同样
封装下测得（防止循环提升后）仍保持相同工作负载。

#### Cortex-M33（Thumb-2，150 MHz）

| 内核 | `rcc` Thumb-2 | `clang -O2` | TinyGo `-opt=z`（默认） | MicroPython | MicroPython `@native` | `rvm` Thumb-2 |
|---|---:|---:|---:|---:|---:|---:|
| `fib(24)` | 15.0 | 13.0 | **12.0** | 1096.9 | 634.8 | 167.3 |
| `loop`（300,000 次） | 13.0 | **9.0** | 14.0 | 1219.9 | 530.1 | 187.6 |
| `array`（256×1000×2） | 16.6 | **9.7** | 24.0 | 2014.7 | 1148.5 | 378.7 |
| `div`（200,000 次 `% 7`） | **10.0** | 33.0 | 18.0 | 695.0 | 367.3 | 133.3 |

替代优化级别（同样校准后的 ms 均值，顺序为 `fib / loop / array / div`）：

- `clang -Oz`：14.0 / 14.0 / 27.0 / 20.0
- TinyGo `-opt=2`：11.0 / 8.0 / 7.0 / 26.0

速度关系：

- 相对 `clang -O2`，`rcc` 在 `fib`/`loop`/`array` 上分别慢约 1.15×/1.44×/1.71×，
  在 `div` 上快 3.3×。
- 相对 TinyGo 默认 `-opt=z`，`rcc` 在 `fib` 上慢约 1.25×，在
  `loop`/`array`/`div` 上快 1.08×/1.45×/1.80×；若 TinyGo 使用 `-opt=2`，则 TinyGo
  在 `fib`/`loop`/`array` 上更快（`rcc` 慢约 1.36×/1.63×/2.37×），但 `rcc` 在
  `div` 上快 2.6×。
- 相对 MicroPython 字节码，`rcc` 在四个内核上快 73×/94×/122×/70×；相对
  `@micropython.native` 快 42×/41×/69×/37×。
- 相对 RIR8 解释器 `rvm`，`rcc` 快 11.2×/14.4×/22.9×/13.3×。

#### Hazard3（RV32IMAC，150 MHz）

| 内核 | `rcc` RV32 | `clang -O2` | `rvm` RV32 |
|---|---:|---:|---:|
| `fib(24)` | 14.6 | 14.6 | 166.9 |
| `loop`（300,000 次） | **10.7** | 15.3 | 188.3 |
| `array`（256×1000×2） | 16.1 | **15.3** | 387.0 |
| `div`（200,000 次 `% 7`） | **9.9** | 20.3 | 151.0 |

`clang -Oz` 的 RV32 数值为 15.0 / 15.1 / 19.0 / 33.2 ms。相对 `clang -O2`，`rcc`
在 `fib` 上基本持平，`loop` 快 1.43×，`array` 慢约 1.05×，`div` 快 2.06×；相对
`rvm` 快 11.5×/17.6×/24.0×/15.3×。

> **适用性说明**：MicroPython 和 TinyGo 的官方 RP2350 / Pico 2 目标是 Cortex-M33
> （Thumb-2），本表没有对应的 Hazard3 RV32 固件或目标，所以不填写推测数字。

#### 历史 ESP32-C3 基线（非本轮复测）

以下是更早提交在 ESP32-C3（160 MHz）上的历史结果，本轮 RP2350 对比没有重新测量它们：

| 工作负载 | `csc + rvm` | 原生 `rcc` |
|---|---:|---:|
| 递归 `fib(24)` | 205 ms | 18 ms |
| 10,000,000 次循环 | 4256 ms | 327 ms |

`tests/benchfib.c` 和 `tests/benchloop.c` 是这些手动基准的源码。当时原生 `rcc` 在递归上
约快 11×、紧凑循环约快 13×；紧凑循环把整数边界提升到循环外，并且每轮只需要一次被执行的
RV32 分支（±4 KiB 范围内的目标会从反向分支越过 `JAL` 松弛为直接 `Bcc`）；递归调用则把
参数放在 `a0`、折叠参数/返回生产者、保留第二次递归调用在 `a0` 中的结果并省略死的
`main` argc 读取和叶子 `ra` 保存。同板 A/B 曾测得 `benchloop` 458 → 327 ms、
`fib(24)` 49 → 18 ms（宿主机构建镜像）；TinyOS `bench/bench.c` 在 C3 上当时测得
`fib` 18、`loop` 15-16、`array` 32、`div` 17 ms（循环展开之前）。历史 `rvm` 数据包含
lazy-PC/chunk-local dispatch、解码期分支目标预计算、热点 loop/call/return 序列单遍融合
（包括 field-packed full `JGE + ADD+INC+JMP` loop tail 和 `JGE_I+RET` base cases）、
拆分的 reg/spill frame arrays 和 packed chunk-offset return addresses，并通过
`user/rvm/opt` 以 `-O2` 构建；更早的 lazy-PC 提交为 309/8576 ms，远端 `335cb8e` cleanup
为 306/9529 ms，再之前同板为 390/15647 ms。

### 路线图

1. `rcc`：RIR8 -> 原生 ELF/LZ4TOS。板上 C 实现在 `src/rcc/rcc.c`，后端覆盖 RV32、
   Thumb-2 和 Thumb-1。`rvm` 继续作为差分测试的参考实现（oracle）。
2. 可选的 XIP / 分页：当原生代码必须超过任务窗口时使用。

---

## English

Standalone RIR8 compiler/VM toolchain for TinyOS scripting.

What is RIR8? It is a register-based intermediate representation (IR). It was
originally named RIR, then renamed RIR2. Later, the naming convention switched
to instruction length: for example, RIR8 refers to 8-byte fixed-length
instructions (the old RIR2/RIR3 were 20 bytes).

```text
source.c --csc--> RIR8 image --rvm--> run (small, portable VM)
                              \--rcc--> native ELF/LZ4TOS (RV32 / Thumb-2 / Thumb-1)
```

The project is deliberately independent of the TinyOS build matrix so the
language, IR, register allocator and native backends can iterate quickly on the
host. The TinyOS tree carries only a pinned copy/port and the board configs.

TinyOS can now run RIR8 programs directly (the kernel automatically invokes
`/bin/rvm` for interpretation). RIR8 programs can also be compiled into ELF
executables with the `rcc` command — these binaries are larger, but run faster.

### Layout

```text
src/csc.c            AST -> RIR8 compiler (streaming, per function)
src/rvm.c            portable RIR8 interpreter
src/rcc/             RIR8 -> native backends: rcc.c, rv32.inc, thumb2.inc, thumb1.inc
src/rir8.h           shared RIR8 record pack/unpack helpers
include/lib.h        host shim for the TinyOS user API (desktop only)
docs/                csc.md, rvm.md, rcc.md, rir8.md (toolchain and format notes)
tests/               C programs and golden results
tools/               test.py, check_docs.py, check_target_build.py, check_tos.py
port/tinyos/         TinyOS integration notes and pinned configuration
```

### Build and test

On Windows or any host with Python 3 and a C compiler:

```sh
python tools/test.py
```

or with make:

```sh
make
make test
```

The C tests write extensionless images and let `rvm` detect them by the
`RIR8` magic; no `.rir`/`.bin` suffix is required or checked.

### Status

- Source is read through a refill buffer, so source size is not capped by a
  fixed input array.
- AST and IR are per function; function signatures and global layout are kept
  for the whole program.
- Calls use function ids from an explicit function table, so forward calls do
  not need call-site backpatching while streaming.
- Language subset: int/float (Q16.16), structs (nested fields, parameters and
  returns), struct arrays, arrays, UFCS, functions/recursion, if/while/for,
  printf/puts, GPIO/ADC/PWM/sleep/uptime.
- Operators: `+ - * / %`, `< > == != <= >=`, short-circuit `&&`/`||`,
  unary `!` and `-`; integer constant folding covers the arithmetic,
  comparison and logical forms.
- Optimizer: integer and Q16.16 constant folding, straight-line copy
  propagation, unreachable-tail and fallthrough-branch cleanup, dead pure
  definitions, NOP compaction with branch remap, while/for-loop integer-bound
  hoisting, affine loop-induction strength reduction, loop-invariant
  constant/immediate hoisting, and 2x/4x unrolling of canonical loops with
  even constant bounds and no exits (internal body branches are retargeted).
- `tests/benchfib.c` / `tests/benchloop.c` are manual on-board speed
  benchmarks (uptime-based), not part of the golden runner.
- `src/rcc/rcc.c` compiles RIR8 to a TinyOS-loadable native ELF and a stored-
  LZ4TOS envelope for RV32, Thumb-2 and Thumb-1. It runs on the board
  (`user/rcc.c`) and on the host; every golden test is also assembled natively
  by `tools/test.py`. Calls use register arguments when `csc` emits one
  contiguous `ARG` group before the call (up to 8 in RV32 `a0..a7`, 4 in Thumb
  `r0..r3`); larger lists and non-canonical images use `data_argbuf`. RV32
  also folds single-argument setup and final return producers directly into
  `a0..a7`/`a0`, keeps tail call results in `a0` when the temp is dead, holds
  `data_g` in `tp` with one-instruction tp-relative data addresses, folds
  constant-multiply/divide/zero-branch peepholes, elides array bounds checks
  and keeps `tp + i*4` in scratch `t4` for canonical indexed loops with an
  end-pointer condition, hoists loop-constant reciprocal magic out of loops,
  packs minimal stack frames, returns simple argument guards before the
  prologue, and inlines the epilogue at the early return of two-return
  functions. The Thumb-2 backend uses `r4..r10`/`r12` directly with `r11` as
  a fixed data base, elides canonical array bounds checks, rotates/aligns hot
  loops, fuses call-argument/return/call-result/load-consumer sequences and
  uses reciprocal `umull` magic for loop constant division, hoisting the magic
  and divisor into `r0`/`r1` when the loop body is scratch-safe, and folds a
  modulo feeding an `ADD` into `add + mls`.
- Strings: `char[]` byte arrays and `string` variables in a 1 KiB mutable
  arena, with `strlen`, `strcmp`, `strlcpy`, `strlcat`, `atoi`, `print` and
  `printf("%s")`. String parameters and string returns are supported.
- `rvm` is intentionally small: 1024 global words, 2 KiB strings, 1 KiB arena,
  32 spill slots, 512 functions and 44 frames; instructions are paged in from
  the image (header cap 65,536). Programs that need native code go through
  `rcc`.
- Final TinyOS toolchain is `csc` + `rvm` + `rcc`.

### Performance comparison (Raspberry Pi Pico 2 / RP2350, 150 MHz)

The benchmark uses the four integer kernels in TinyOS `bench/bench.c`; the
same logic is also written in `bench/bench.py` and `bench/bench_native.py` for
MicroPython. Every run must produce identical checksums before it is eligible
for comparison: `fib=46368`, `loop=999850000`, `array=225792000`, `div=599994`.

- Measured code: current `main` (`2fd284f`, 2026-12-17) `csc`/`rvm`/`rcc`;
  `clang 23.1.4` (TinyOS user-program default `-O2`, plus `-Oz`); TinyGo
  `0.42.0` (`-target=pico2`, default `-opt=z`, plus `-opt=2`); MicroPython
  `v1.29.0` official `RPI_PICO2` firmware (2026-08-24).
- The same Pico 2 board was reflashed between the Cortex-M33 (Thumb-2) and
  Hazard3 (RV32) images. Each configuration was run 7 times (5 for each
  MicroPython engine); values are calibrated means in milliseconds.
- **Time-base calibration**: every device time source was calibrated against
  the host's monotonic wall clock using 2–3 five-second busy-wait intervals,
  measuring `R = device elapsed / host wall elapsed`:

| Platform / time source | Measured `R = device / host` |
|---|---:|
| TinyOS M33 `uptime()` (`clang`/`rcc`/`rvm`) | 0.9999 |
| TinyOS RV32 `uptime()` (`clang`/`rcc`/`rvm`) | 0.9998 |
| MicroPython M33 `time.ticks_ms()` | 1.0003 |
| TinyGo M33 `time.Now()` | 1.0003 |

All ratios are within 0.06% of 1.0; the millisecond values below are corrected
as `raw device milliseconds / R`. Device millisecond APIs have 1 ms resolution,
so repeated means are used to reduce quantization. The TinyGo benchmark reads
its runtime argument through volatile so the optimizer cannot constant-fold
`fib` or hoist the workload out of the timed region; checksums are verified on
every run. TinyGo `-opt=2` was measured with the same anti-hoisting harness.

#### Cortex-M33 (Thumb-2, 150 MHz)

| Kernel | `rcc` Thumb-2 | `clang -O2` | TinyGo `-opt=z` (default) | MicroPython | MicroPython `@native` | `rvm` Thumb-2 |
|---|---:|---:|---:|---:|---:|---:|
| `fib(24)` | 15.0 | 13.0 | **12.0** | 1096.9 | 634.8 | 167.3 |
| `loop` (300,000 iters) | 13.0 | **9.0** | 14.0 | 1219.9 | 530.1 | 187.6 |
| `array` (256x1000x2) | 16.6 | **9.7** | 24.0 | 2014.7 | 1148.5 | 378.7 |
| `div` (200,000 `% 7`) | **10.0** | 33.0 | 18.0 | 695.0 | 367.3 | 133.3 |

Alternative optimization levels (calibrated mean ms in `fib / loop / array / div`
order):

- `clang -Oz`: 14.0 / 14.0 / 27.0 / 20.0
- TinyGo `-opt=2`: 11.0 / 8.0 / 7.0 / 26.0

Speed relationships:

- Against `clang -O2`, `rcc` is about 1.15x/1.44x/1.71x slower on
  `fib`/`loop`/`array` and 3.3x faster on `div`.
- Against TinyGo default `-opt=z`, `rcc` is about 1.25x slower on `fib` and
  1.08x/1.45x/1.80x faster on `loop`/`array`/`div`. With TinyGo `-opt=2`,
  TinyGo is faster on `fib`/`loop`/`array` (`rcc` is about 1.36x/1.63x/2.37x
  slower), while `rcc` is 2.6x faster on `div`.
- Against MicroPython bytecode, `rcc` is 73x/94x/122x/70x faster on the four
  kernels; against `@micropython.native` it is 42x/41x/69x/37x faster.
- Against the RIR8 interpreter `rvm`, `rcc` is 11.2x/14.4x/22.9x/13.3x faster.

#### Hazard3 (RV32IMAC, 150 MHz)

| Kernel | `rcc` RV32 | `clang -O2` | `rvm` RV32 |
|---|---:|---:|---:|
| `fib(24)` | 14.6 | 14.6 | 166.9 |
| `loop` (300,000 iters) | **10.7** | 15.3 | 188.3 |
| `array` (256x1000x2) | 16.1 | **15.3** | 387.0 |
| `div` (200,000 `% 7`) | **9.9** | 20.3 | 151.0 |

With `clang -Oz` the RV32 values are 15.0 / 15.1 / 19.0 / 33.2 ms. Against
`clang -O2`, `rcc` is essentially tied on `fib`, 1.43x faster on `loop`, about
1.05x slower on `array`, and 2.06x faster on `div`; against `rvm` it is
11.5x/17.6x/24.0x/15.3x faster.

> **Applicability**: the official MicroPython and TinyGo RP2350 / Pico 2
> targets are Cortex-M33 (Thumb-2). There is no corresponding Hazard3 RV32
> firmware or target in this comparison, so no speculative numbers are shown.

#### Historical ESP32-C3 baseline (not re-measured in this round)

These are historical results from earlier commits on an ESP32-C3 (160 MHz);
they were not re-run for the current RP2350 comparison:

| Workload | `csc + rvm` | native `rcc` |
|---|---:|---:|
| recursive `fib(24)` | 205 ms | 18 ms |
| 10,000,000-iteration loop | 4256 ms | 327 ms |

`tests/benchfib.c` and `tests/benchloop.c` are the manual benchmark sources.
At that time native `rcc` was about 11x faster on recursion and 13x faster on
the tight loop. The tight-loop case hoisted its integer loop bound outside the
loop and used a single taken RV32 branch per iteration (targets within ±4 KiB
relax from an inverted branch over `JAL` to one direct `Bcc`). The recursive
case passed its argument in `a0`, folded argument/return producers, kept the
second recursive call's result in `a0`, and omitted the dead `main` argc load
and leaf `ra` saves. A same-board A/B measured `benchloop` 458 -> 327 ms and
`fib(24)` 49 -> 18 ms (host-built images); TinyOS `bench/bench.c` on the same
C3 measured `fib` 18, `loop` 15-16, `array` 32 and `div` 17 ms before the
loop-unroll pass. The historical `rvm` figures included lazy-PC/chunk-local
dispatch, decode-time branch-target precompute, single-pass fusion of hot
loop/call/return sequences (including the field-packed full
`JGE + ADD+INC+JMP` loop tail and `JGE_I+RET` base cases), split reg/spill
frame arrays and packed chunk-offset return addresses, with TinyOS building
`rvm` at `-O2` via `user/rvm/opt`. The previous lazy-PC commit measured
309/8576 ms, the remote `335cb8e` cleanup measured 306/9529 ms, and before
that the same board measured 390/15647 ms.

### Roadmap

1. `rcc`: RIR8 -> native ELF/LZ4TOS. The board-side C implementation is
   `src/rcc/rcc.c`; the backend covers RV32, Thumb-2 and Thumb-1. `rvm` stays
   the differential-test oracle.
2. Optional XIP/paging if native code must exceed the task window.
