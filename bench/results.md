# goc vs C-Script 基准对比（本机实测）

测量时间：2026-10-03（第 7 节为同日第二批）　机器：DESKTOP-P2JDMFV（Windows，x86-64）

- goc：`C:\Users\SONG\Documents\Projects\goc\bin\goc.exe`（HEAD `5041a3c`），产出原生 PE32+
- C-Script：`csc.exe`（C → RIR8 字节码）+ `rvm.exe`（解释执行）
- 基准源码（两端同一份，输出锚点逐字节一致）：`b_loop.c`、`b_fib.c`、`b_sort.c`

| 基准 | 工作量 | 输出锚点 |
|---|---|---|
| b_loop | `while (i<200000000) s=s+i*3;` 2 亿次迭代 | `loop=-1935385344` |
| b_fib | 朴素递归 `fib(34)`，约 1140 万次调用 | `fib=5702887` |
| b_sort | 全局 `int a[300]` 降序，2000 趟冒泡（约 9000 万次比较） | `sort=301` |

> 口径提示：§1–§7 的表格是当时的尺寸（loop 25×200M、loopv 13×200M、fib 47×34、sort 35000 趟），
> 保留作历史记录。**§8.32 起四个基准已放大到所有编译器单次 ≥1 s**（loop 56×200M、loopv 26×200M、
> fib 52×34、sort 50000 趟），新锚点见 §8.32(2)，新基线见 §8.32(4)。

## 1. 速度：内核纯计算时间（ms）

口径：程序内部计时（goc 用 `clock()` CPU 时间，csc 用 `uptime()` 墙钟毫秒），**不含进程启动**；
每项跑 8 次，丢弃首轮，取后 7 次中位数。

| 基准 | goc -O0 | goc -O1 | goc -O2 | goc -Os | csc+rvm | rvm / goc -O2 |
|---|---|---|---|---|---|---|
| b_loop | 188 | 140 | 140 | 140 | **622** | **4.4×** |
| b_fib | 47 | 32 | 31 | 31 | **125** | **4.0×** |
| b_sort | 172 | 94 | 94 | 93 | **729** | **7.8×** |

## 2. 速度：端到端墙钟（ms，含进程启动）

同一批次、同一 .NET Process 计时器、8 次去首轮取中位。

| 基准 | goc -O2 | csc+rvm | 倍数 |
|---|---|---|---|
| b_loop | 160.3 | 642.6 | 4.0× |
| b_fib | 62.1 | 151.6 | 2.4× |
| b_sort | 120.1 | 768.6 | 6.4× |

启动底噪实测：`rvm` 跑空程序 17.6 ms，goc 编译出的空程序约 10 ms；goc 侧 b_fib 墙钟 62 ms 中约 31 ms 是进程启动/调度噪声。

> **更正（见 §7.7）**：表 1／表 2 的 rvm 侧用的是带 `uptime()` 计时的 `r_*.c`。同样的循环换回干净的 `b_loop.c`
> 后 rvm 要 1,117 ms（不是 642 ms），因为 rvm 的超级指令融合是否命中取决于热循环在 IR 里的位置。
> fib 不受影响（133 ms）；sort 是双峰（699–831 ms，中位 765）。以干净源码为准时，loop 上 goc -O2 相对 rvm 是 **7.8×**，不是 4.0×。

## 3. 体积

产物形态不同：goc 是静态链接的独立 PE（OS 直接加载）；csc 产出 RIR8 字节码镜像，必须由 `rvm.exe` 解释才可运行。
`rcc` 的 `.tos` 为 RV32 原生 ELF+LZ4，仅作"真正原生代码"的体积参考，x86 宿主不可运行。

| 基准 | goc -O0 exe | goc -O2 exe | goc -O2 `.text` | csc `.ir` | rcc `.tos`（RV32） |
|---|---|---|---|---|---|
| b_loop | 7,680 | 6,144 | 4,771 | 227 | 720 |
| b_fib | 7,680 | 6,144 | 4,825 | 188 | 704 |
| b_sort | 8,192 | 6,656 | 5,212 | 651 | 1,331 |

（goc 另会在源文件旁生成 `.asm`，-O2 下 17.6–19.4 KB，属中间产物，不计入交付体积。）

工具链本体：

| 工具 | 体积 |
|---|---|
| `goc.exe`（单文件，含前端+后端+链接） | 7,303,680 B（6.97 MiB） |
| `csc.exe` | 121,807 B（119.0 KB） |
| `rvm.exe`（运行时，程序必须有它） | 54,065 B（52.8 KB） |
| `csc + rvm` 合计 | 175,872 B（171.8 KB） |
| `rcc.exe`（可选，交叉编译到 RV32） | 105,919 B（103.4 KB） |

## 4. 编译耗时（ms，8 次去首轮中位）

| 基准 | goc -O2 | csc |
|---|---|---|
| b_loop | 731.4 | 28.4 |
| b_fib | 789.1 | 25.7 |
| b_sort | 768.0 | 24.8 |

`csc` 的进程启动底噪实测 11.5 ms（编译空程序），即净编译约 14–17 ms；goc 侧无独立底噪测量，量级 ~700–800 ms。

## 5. 结论

1. **速度：原生编译快 2.8–7.8 倍**（端到端、干净源码；见 §7.7 对表 2 的更正）。差距随基准特征变化：纯算术循环 7.8×、内存/分支密集的排序 6.6×，函数调用密集的 fib 最小（2.8×），说明 rvm 的每次指令派发与调用帧开销是主要成本。
2. **体积：字节码镜像小 8–30 倍**（227 B vs 6,144 B 起），但这是不同物类——`.ir` 没有可执行头、重定位和链接开销，代价是必须常驻 `rvm`；把运行时算进去，C-Script 侧总计约 172 KB，仍比 6.97 MiB 的 goc 单文件小约 42 倍。
3. **编译速度：csc 快约 25–30 倍**（约 15 ms vs 约 750 ms，主要差在 goc 自己要做代码生成+PE 链接）。
4. **goc 的 -O1/-O2/-Os 在这三个基准上完全打平**，-O0 到 -O2 只有 1.3–1.8× 提升：这三个程序都太小、太规整，缺少内联/向量化可发挥的空间；要体现 goc 优化器的价值需要更大或更"真实"的基准。

## 复现

```
cd C:\Users\SONG\Documents\Projects\C-Script\bench
powershell -File run_internal.ps1     # 表 1（内部计时）
powershell -File run_wall.ps1         # 表 2（墙钟）
powershell -File run_compiletime.ps1  # 表 4（编译耗时）
```

体积：`objdump -h <exe>` 取 `.text`；`.ir`/`.tos` 直接取文件长度。
原始数据：`bench_internal.csv`、`bench_raw.csv`。

## 6. rcc 原生路径 vs rvm（真板实测）

x86 宿主跑不了 `rcc` 产物（RV32/Thumb ELF），所以改在真板上做同一台机器的对比：
板子上跑 `csc → .ir`，再分别用 `rvm` 解释、用 `rcc → .tos` 原生执行，程序自报 `uptime()` 毫秒。
每项跑 3 次，结果完全稳定（下表为中位）。脚本 `bench/board/`，原始数据 `bench/board/board_raw.csv`。

| 板子 / CPU | 基准 | rvm 解释 | rcc 原生 | 加速比 |
|---|---|---:|---:|---:|
| ESP32-C3（rv32imc 160 MHz） | loop 2M | 1571 ms | 78 ms | **20.1×** |
| ESP32-C3 | fib(25) | 332 ms | 29 ms | **11.4×** |
| ESP32-C3 | sort 300×100 | 8158 ms | 883 ms | **9.2×** |
| Pico 2 / RP2350（M33 150 MHz） | loop 2M | 1280 ms | 106 ms | **12.1×** |
| Pico 2 | fib(25) | 274 ms | 25 ms | **11.0×** |
| Pico 2 | sort 300×100 | 6707 ms | 1058 ms | **6.3×** |

结论：**“rcc 比 rvm 快 10 倍以上”在 ESP32-C3 上对算术语义成立（loop 20×、fib 11×）**，Pico 2 的算术语义
也有 11–12×；但内存/分支密集的排序只有 9.2×（C3）和 6.3×（Pico 2）——数组下标与交换这类访问模式是
原生后端的短板，也是后面最值得看的地方。

两块板产物都验证了输出锚点（`loop=-72312512`/`fib=75025`/`sort=301`），逐字节一致。

第三块板（ESP32-C6）只带试验用的 `auto_rvm/auto_rcc`，同一 loop 上 `auto_rvm` 报 9789 ms（C3 同频
CPU 只要 1571 ms），明显是未优化的对照物，**不作为数据**。

### 附：RV32 QEMU 上为什么测不出来

先用 TinyOS 的 rv32 QEMU 镜像试过一次，结果相反（rvm 645 ms、原生 3038 ms）。原因不在 rcc：
同环境下与 rcc 无关的内建 `/bin/bench` 也只有约 0.25 MIPS，而 C3 真板上同一个 2M 循环的原生版本
78 ms 就跑完（约 25.6M 次迭代/秒），差三个数量级；`rcc` 产物反汇编本身正常（循环 4 次展开、每轮 5 条指令）。且 `tos build -config configs/rv32-rir.conf`
报 `boot/stage1.S loads 212 sectors (106 KiB) but KernelSectors = 180`，说明现成 `kernel-rv32.elf`
比当前源码树旧、与 `memprot: on` 的内核不配套。**该镜像不能用于性能对比**，数据以第 6 节真板为准。

## 7. Zig 版编译器 `zsc`（`zig/`）：能用，但后端还是原型的原型

### 7.1 它是什么

`C-Script/zig/` 是同一套 C 子集的**重写版工具链**，Zig 0.17.1 实现，源码约 570 KB（`lower.zig` 215 KB、`parser.zig` 121 KB、
`interp.zig` 76 KB、`pp.zig` 50 KB、`x64.zig` 35 KB），`zig build` 直接出 `zig-out/bin/zsc.exe`（ReleaseSafe 4,236,288 B，Debug 6,145,536 B）。
和 `csc` 不同，它是**自成一体的宿主侧编译器**，四个子命令：

| 子命令 | 作用 |
|---|---|
| `zsc pp <a.c>...` | 预处理（真 `#include`、对象式 `#define`、条件编译）后输出源码 |
| `zsc ir <a.c>...` | 输出带类型的 SSA IR（`%n op : i32 %x, %y` 形式） |
| `zsc interp <a.c>...` | 直接解释 IR，退出码 = `main()` 返回值 |
| `zsc asm <a.c>... out.s` | 生成 **x86-64 Win64 汇编（GAS Intel 语法）** |

多文件各自预处理／解析成独立 TU，再统一 lower 成一个 Program（`static/internal` 按 TU 隔离，`extern` 跨 TU 解析）。

### 7.2 能用：端到端跑通了

```
zsc asm b_loop.c b_loop.s            # 21 ms
gcc b_loop.s -o b_loop.exe           # 155 ms（GAS Intel → PE）
```

三个基准的输出锚点与 goc／rvm **逐字节一致**（`loop=-1935385344`、`fib=5702887`、`sort=301`）。
另外用一段更"现代"的源码验证了前端能力：

```c
#include <stdio.h>
#include <stdlib.h>
struct P { int x; int y; };
static int add(int a, int b) { return a + b; }
int main() {
    struct P p; p.x = 20; p.y = 22;
    int arr[4]; for (int i = 0; i < 4; i++) arr[i] = i * i;
    printf("%d %d %d\n", add(p.x, p.y), arr[3], (int)sizeof(struct P));
    return add(p.x, p.y) - 42;
}
```
→ 输出 `42 9 8`，退出码 0。即 `#include <stdio.h>/<stdlib.h>`（内置头）、struct、static 函数、函数内数组、`sizeof`、
**多参数 printf（真 Win64 varargs）** 都支持——这几项正是 `csc` 缺的（`csc` 无 `#include`、printf 只收 1 个参数）。

自带回归：`zig/tools/test.py` 对 91 个用例做三方对拍（`zsc interp` 的退出码+stdout == `zsc asm→gcc` 的 == `gcc -O2` 的），
本机 **91 PASS / 0 FAIL**（`zig 0.17.1` + `gcc 16.2.0`，`python tools/test.py`）。

### 7.3 速度：五方同机对比（墙钟，含进程启动，7 次中位，干净源码）

| 基准 | gcc -O2 | goc -O2 | **zsc asm→gcc** | rvm 解释 | zsc interp |
|---|---:|---:|---:|---:|---:|
| b_loop（2 亿次） | 58.6 | 143.5 | **581.4** | 1,117 | 18,296 |
| b_fib（fib 34） | 21.0 | 47.1 | **75.2** | 133 | 1,710 |
| b_sort（300×2000） | 57.4 | 115.2 | **410.0** | 765 | 12,932 |

（rvm 的 sort 是双峰分布：699–831 ms 两簇，取 15 次样本中位 765；loop 957–1,156 ms，中位 1,117。）

倍数（同列对同列）：

| 对比 | loop | fib | sort |
|---|---:|---:|---:|
| zsc 原生 vs goc -O2 | **4.05× 慢** | **1.60× 慢** | **3.56× 慢** |
| zsc 原生 vs gcc -O2 | 9.92× 慢 | 3.58× 慢 | 7.14× 慢 |
| rvm vs goc -O2 | 7.78× 慢 | 2.82× 慢 | 6.64× 慢 |
| zsc interp vs rvm | 16.4× 慢 | 12.9× 慢 | 16.9× 慢 |
| zsc 原生 vs rvm | 1.92× 快 | 1.77× 快 | 1.87× 快 |

**这张表最值得注意的是最后一行**：zsc 已经生成真机码，却只比**解释器** `rvm` 快 1.8–1.9×——因为它的后端
"把每个 SSA 值都放栈槽"，生成的循环体基本是「load、load、乘、store、load、加、store」，没有寄存器分配，
也就没有把 `i`、`s` 留在寄存器里的机会。生成的 `main` 开头是 `sub rsp, 688`，之后每个临时值一个
`[rbp-8]`/`[rbp-16]`… 槽位：

```asm
.L0_1:
  mov rax, qword ptr [rbp - 8]      ; 取 i 的地址
  mov eax, dword ptr [rax]
  mov dword ptr [rbp - 40], eax     ; i 存回槽位
  mov dword ptr [rbp - 48], 200000000
  mov eax, dword ptr [rbp - 40]
  mov ecx, dword ptr [rbp - 48]
  cmp eax, ecx
  setl al
  movzx eax, al
  mov dword ptr [rbp - 56], eax     ; 比较结果也占一个槽
```

`x64.zig` 文件头自己写明了这一点：*"Values live in frame slots"*。另外每个函数入口有一段 4 KiB 步进的栈探测循环
（`sub rsp, 4096` 逐步压栈），对 fib 这种调用密集的程序是额外固定开销——这也解释了为什么 fib 上 zsc 反而最接近 goc（1.6×）。

### 7.4 体积

| 基准 | zsc `.text` | goc -O2 `.text` | gcc -O2 `.text` | zsc exe | goc exe |
|---|---:|---:|---:|---:|---:|
| b_loop | 4,064 | 4,771 | 3,840 | 38,022 | 6,144 |
| b_fib | 4,064 | 4,825 | 4,720 | 38,040 | 6,144 |
| b_sort | 5,296 | 5,212 | 4,016 | 40,582 | 6,656 |

`.text` 上 zsc 和 goc 基本同级（loop/fib 甚至更小，因为"全走内存"反而省掉了寄存器调度指令）；但 exe 大 6 倍，
因为 zsc 的产物要靠 `gcc` 链到 msvcrt／CRT 上，goc 是自己出无 CRT 的独立 PE。

### 7.5 编译耗时

| 阶段 | zsc | goc -O2 | csc |
|---|---:|---:|---:|
| 前端+IR+代码生成 | **21 ms** | 666 ms（含后端+链接） | 15–17 ms（净） |
| 汇编+链接 | 155 ms（gcc） | — | — |

zsc 的 21 ms 是纯 Zig 单进程、无外部依赖；`gcc` 那 155 ms 里绝大部分是 msys 的进程启动与 CRT 链接，不是编译。

### 7.6 结论（对"goc 太慢"的直接回答）

- **能用**：`zsc` 已经是一个可端到端交付的可执行编译器（91/91 用例三方对拍通过），前端能力比 `csc` 强一档。
- **但它的原生后端现在打不过 goc**：落后 1.6–4.1×；也打不过 gcc 3.6–9.9×。原因是纯结构性的——缺寄存器分配、
  缺局部化简，不是调参能补的。
- **它的解释器（`zsc interp`）比 `rvm` 慢 13–17×**，属于原型级 IR 遍历，暂时没有实用价值。
- 所以"goc 慢"的结论不变，但**慢在编译期（666 ms）与优化质量（比 gcc 慢 2.0–2.5×）**，而不是慢在运行时；
  真要找一个已经跑得比 rvm 快、体积又小的 C 工具链，`zsc` 的 x86 后端补上寄存器分配后是最有希望的那条路。

### 7.7 顺带查出来的 rvm 性能悬崖（对第 1、2 节的更正）

同一份源码，只因为多声明了两个**没用到**的局部变量，rvm 跑同一个 2 亿次循环的时间从 **619 ms 变成 986–1,117 ms**（1.6–1.8×，
交替复测 3 轮稳定复现）：

| 版本 | 源码差异 | `.ir` | rvm |
|---|---|---:|---:|
| x1 | `b_loop` + 两次 `uptime()` | 171 B | 619 ms |
| x2 | `b_loop` 原样 | 227 B | 1,117 ms |
| x3 | 加两个未使用局部变量，无调用 | 227 B | 986 ms |
| x4 | 加一个局部并赋值 | 155 B | 621 ms |

`rvm.c:340` 的注释是 *"Fuse hot sequences in one pass"*，`DCHUNK` 为 128——它在解码每个 chunk 时把
`ADD; INC; JMP` 之类的热序列融合成超级指令，而融合是否命中取决于热循环在 IR 中的位置与槽位分配，于是出现
"改两行源码、慢 1.8 倍"的悬崖。第 1、2 节 rvm 侧用的是带计时的 `r_*.c`（正好落在快的一侧），所以 loop 的 622/642 ms 偏乐观；
以干净的 `b_*.c` 为准应为 1,117 ms。fib（133 ms）不受影响；sort 双峰（699–831 ms，中位 765）。

### 7.8 复现

```
powershell -File bench\zig_bench.ps1          # 构建 zsc（ReleaseSafe）+ 五方速度/体积/编译耗时
set ZIG=C:\msys64\opt\zig-0.17.1\zig.exe
set CC=C:\msys64\ucrt64\bin\gcc.exe
python zig\tools\test.py                      # 91 个用例三方对拍
```

## 8. zsc 自有后端（`asmz.zig` + `coff.zig` + `pe.zig`）：不再调用 gcc / as / msvcrt

### 8.1 是什么

`zsc` 现在自带完整后端，一条命令从 `.c` 直接到 `.exe`：

```
zsc hello.c -o hello.exe        # 前端 → IR → x64 汇编 → 自有汇编器 → COFF → 自有链接器 → PE32+
zsc -c a.c -o a.o               # 只要目标文件
zsc a.c b.c c.c -o app.exe      # 多文件：多个 TU 合成一个 Program 再链接
zsc a.c lib.o -o app.exe        # 可与外部 .o 混合链接
zsc -S a.c -o a.s               # 只出汇编
```

外部进程只调 `zsc.exe` 一个：汇编器（约 1.2k 行 Zig）、COFF 写出、PE 链接器、17 字节入口 stub、
`FF 25 disp32` 的 IAT thunk、REL32/ADDR64 重定位全在进程内完成；运行时是自托管的 `runtime.c`
（自己也用 zsc 编译成 object 再链进去），只向 `kernel32.dll` 导入 5 个函数
（`GetStdHandle` / `WriteFile` / `VirtualAlloc` / `ExitProcess` 及一个备用），不碰 msvcrt、不碰 CRT 启动代码。

### 8.2 正确性：两道对拍

| 关卡 | 方法 | 结果 |
|---|---|---|
| 指令编码 | `tools/cmp_flow.py`：同一份 `.s` 分别由 GNU as 和自有汇编器成 `.o`，解码后比指令流（分支目标归一为下标、`call` 只比助记符） | **111 / 111 ALL MATCH，0 SKIP** |
| 端到端 | `tools/e2e.ps1`：`zsc x.c -o x.exe` 与 `zsc interp x.c` 比退出码 + stdout 字节 | **91 passed / 0 failed** |

字节级相等做不到（也不该追求）：GNU as 会把 `jmp .L` 收成 `eb rel8`、`shr rax,1` 收成 `D1 /5`，
单遍发射不做 relax，所以我们固定 4 字节位移，指令流等价才是正确口径。

### 8.3 体积

| 程序 | zsc（自有后端） | gcc -O2 | 倍数 |
|---|---:|---:|---:|
| nop（空 main） | 89 KB | 37 KB | 2.4× |
| b_loop | 89 KB | 37.3 KB | 2.4× |
| b_fib | 89 KB | 38.4 KB | 2.3× |
| b_sort | 92 KB | 37.3 KB | 2.5× |

体积差主要是**自包含运行时**：`runtime.c` 里的 printf 格式化（含 `%f/%e/%g` 的定点与科学计数、
大数定点展开）、`strto*`、`qsort`、数学函数全部编进 `.text`；gcc 那份把这些都甩给了 msvcrt 的 DLL。
空程序和 b_sort 只差 3 KB，说明代码生成本身没有明显膨胀，膨胀来自固定运行时。

### 8.4 速度（同机实测，5 次取均、减去空程序基线）

| 基准 | zsc 总墙钟 | gcc -O2 总墙钟 | 总比 | 扣启动后 zsc | 扣启动后 gcc | 纯计算比 |
|---|---:|---:|---:|---:|---:|---:|
| 空程序基线 | 25.3 ms | 27.1 ms | — | — | — | — |
| b_loop（2 亿次循环） | 599.6 | 70.5 | 8.5× | 574.3 | 43.4 | **13.2×** |
| b_fib（fib 34） | 100.2 | 30.7 | 3.3× | 74.9 | 3.6 | **20.7×** |
| b_sort | 435.9 | 67.7 | 6.4× | 410.6 | 40.6 | **10.1×** |

看起来比 7.3 节"3.6–9.9×"更难看了，原因是口径：7.3 节比的是**含进程启动的总墙钟**，而本表把
~25 ms 的启动开销扣掉后，gcc 的 3.6 ms 级 fib 只剩几个毫秒，比值自然被放大。**同一个 zsc 产物**，
绝对值 574 / 75 / 411 ms 与 7.3 节的 581 / 75 / 410 ms 完全一致，退化只发生在比值上，不发生在产物上。

差距的来源没变，仍然是结构性的一条：`x64.zig` 每个 SSA 值一个 8 字节栈槽、不做寄存器分配，
循环里每次 `s = s + i*3` 都要落到内存再读回。

### 8.5 编译耗时

| 阶段 | zsc（自有后端，Debug 构建） | gcc -O2 |
|---|---:|---:|
| b_loop 全流程 | 142.7 ms | 230.1 ms |
| b_fib 全流程 | 142.7 ms | 241.6 ms |
| b_sort 全流程 | 147.6 ms | 227.4 ms |

自有后端反而**比 gcc 快 1.5–1.7×**（同一台机、同一份源码）：没有 msys 的进程启动，也没有 CRT 链接。
注意这是 `-Doptimize=Debug` 的 zsc，换成 ReleaseFast 还会更快。

### 8.6 仍然没做的

- **`.pdata`/`.xdata` 展开信息没实现**：所以产物在带沙箱 detour 的宿主里会崩，
  `tools/e2e.ps1` 必须用 WMI 起进程绕开；正常桌面环境直接双击运行没问题。
- 只导入 kernel32 的 5 个函数，运行时边界是"无文件 IO、无 `sscanf`、数学函数自实现"。
- `.reloc` 只做 REL32/ADDR64，没有 `.pdata` 所需的基于节的重定位。

### 8.7 分离编译：`-c` 出 `.o`、多文件、再链接

`zsc` 的命令行与常规编译器对齐，`-c` / `-S` / `-o` / 默认链接模式全部走同一套后端：

```
zsc -c one.c two.c            # 每个源文件各自出一个 .o（不能用 -o 指定共同输出，会报错）
zsc a.o b.o -o app.exe        # 链接多个 .o
zsc a.c b.o -o app.exe        # 源码与 .o 混合
zsc -S a.c -o a.s             # 只出 GAS-Intel 汇编
```

跨目标文件的符号解析已闭环：

| 引用方（另一个 `.o`） | 机制 | 验证 |
|---|---|---|
| `int foo(int);` 后调用 | 未定义符号 → `REL32` 重定位 by name | `123`，exit 0 |
| `extern int gvar;` / `extern int garr[3];` | 全局定义作为 COFF `.data` 符号导出（`objdump -t` 可见 `gvar` @0x8、`garr` @0xc），引用方出 `IMAGE_REL_AMD64_REL32 gvar/garr` | `42 9`，exit 5 |
| `extern IntOp cb;` 函数指针变量 | 同上 + 函数地址 `ADDR64` | `42`，exit 0 |
| 函数内块作用域 `extern int a[];` | 在 `-c` 模式下退化为外部声明（不再要求本程序内已有定义） | `extarr` 单测通过 |
| 两个 `.o` 各有一个 `static helper` | `static` 函数发射为**局部符号**（不走 `.globl`，COFF `C_STAT`），同名互不冲突 | `multi1` 三文件通过 |

对拍口径扩了一档：`tools/e2e.ps1 -Separate` 把同一批 91 个用例改成"每个源文件独立 `-c` 成 `.o`，
再链接 `.o`"的路径跑一遍，**91 passed / 0 failed**，与单次编译路径等价。

同时修掉三个只有分离编译才会暴露的老问题：块作用域 `extern` 误报、`static` 函数按 TU 序号改名
但仍是全局符号导致 `duplicate symbol '__st0_xxx'`、以及 Phase 4 把**无函数体的原型**当定义去 lower
（返回结构体的原型会报 `non-void function must return a value`）。

### 8.8 复现

```
cd zig
C:\msys64\opt\zig-0.17.1\zig.exe build -Doptimize=Debug
$env:OBJDUMP='C:\msys64\ucrt64\bin\objdump.exe'; python -u tools\cmp_flow.py
powershell -NoProfile -File tools\e2e.ps1
powershell -NoProfile -File tools\e2e.ps1 -Separate   # 分离编译路径
powershell -NoProfile -File ..\bench\zb_backend_bench.ps1   # 本节速度/体积/编译耗时
```

### 8.9 文本级窥孔优化器（`src/peep.zig`）：四个 pass，循环 40→17 条指令

`x64.zig` 的代码生成约定是"每个 SSA 值一个 8 字节栈槽，每次使用都重新载入"，
所以裸输出里全是 `mov [slot], eax` / `mov eax, [slot]` 的往返。`peep.zig` 在汇编文本上做四个
pass（都不改 IR，纯后处理，可逐个关掉做 A/B）：

| pass | 做什么 | 开关 |
|---|---|---|
| 1 drop / move | 同一基本块内 `eax` 已持有某槽的值时，删掉重载；换个目标寄存器时改写成 `mov r2, r1` | `--peep-no-drop` / `--peep-no-move` |
| 2 fold | 帧地址折叠（`lea rax,[rsp+K]` 被 `.alloca` 用来取局部变量地址，直接折成 `[rbp-M]`，`lea` 根本不发射）+ 立即数折叠（`mov [slot],imm` 折进消费指令） | `--peep-no-fold` |
| 3 DSE | 函数内**从未被读**的值槽，其写入整条删除（后端给每个 SSA 值独立槽，这类存储不可观测） | `--peep-no-dse` |
| 4 branch + layout | `cmp/setcc/movzx/test/jnz` → `cmp`+`jcc`；`jcc L1; jmp L2; L1:` → `j!cc L2; L1:`；`jmp` 目标就是下一条标签时删掉 | `--peep-no-branch` |

`b_loop` 热循环：裸输出 40 条 → 折叠后 22 条 → 加 DSE 与分支折叠后 **17 条**（整个 `.s` 92 → 57 行）。

**速度与体积**（同机、同一份源码、5 次取均、扣掉 ~24 ms 进程基线）：

| 基准 | 裸后端 | 仅 drop+move | 全部 pass | 裸→全部 | gcc -O2（扣启动） | 对 gcc |
|---|---:|---:|---:|---:|---:|---:|
| b_loop（2 亿次） | 565.8 ms | 563.7 | **182.9** | **3.09×** | 41.8 | 4.4× |
| b_fib（fib 34） | 71.1 ms | 60.8 | **44.1** | **1.61×** | 4.5 | 10.4× |
| b_sort | 405.0 ms | 407.7 | **224.7** | **1.80×** | 41.8 | 5.5× |
| nop 体积 | 89 KB | 79.5 | **57.5** | **−35%** | 37.0 | 1.55× |
| b_sort 体积 | 92 KB | 82 | **60** | **−35%** | 37.3 | 1.6× |

b_loop 从 13.5× 降到 4.4×，是这一轮的主要收益；b_fib 只降到 10.4×，因为它靠递归调用，
瓶颈是调用序列而不是指令数，窥孔够不着。

**这一轮修掉的真实 bug（都由 e2e 抓出来，不是拍脑袋改的）**：

1. `regInfo()` 把 `r8d/r9d` 算成 id 16/17（`'8'-'0'+8`），越界后 `regName()` 退化成 `eax`，
   于是 `mov r8d, [slot]` 被改写成 `mov eax, eax`，整批用例误编译。
2. 帧地址折叠时，折叠掉一次使用后把"寄存器里还存着这个地址"的事实一起清了。
   `vararg` 的 `mov rcx,[ap]; mov rax,[rcx]; ...; mov [rcx],rax` 于是丢掉了 `rcx` 的定义，
   在野指针上写 —— 表现为 `exit -1073741819`。现在折叠不再清除该事实，只有真正写到该寄存器才清。
3. `call` 前没物化挂起的 `lea`，参数丢失（`echochar` 零输出）。
4. 上一轮的极性反转事故：批量把 `no_fold` 改名时 `!no_fold` 变成 `!fold`，折叠静默失效。

**已知天花板**：17 条指令/迭代已经跑在 ~3.2 cycles/iter（IPC≈5.3），是吞吐受限而不是延迟受限了。
剩下的差距是"每个值都要落一次内存"，要继续就只能动后端——基本块内寄存器分配 / mem2reg
（IR 目前没有 phi，局部变量一律 alloca+load/store）。窥孔到这里基本榨干了。

**代价**：四个 pass 让编译慢了一点（Debug 构建，同一份源码）：
b_loop 155.2 → 194.0 ms、b_fib 146.5 → 183.3 ms、b_sort 145.0 → 187.4 ms（约 +40 ms，仍在 gcc 的 ~230 ms 之下）。

复现（含逐项 A/B）：

```
cd zig
.\zig-out\bin\zsc.exe -S ..\bench\b_loop.c -o loop.s        # 看折叠后的汇编
.\zig-out\bin\zsc.exe --peep-trace -S ..\bench\b_loop.c -o loop.s   # 打印被删的死存储
powershell -NoProfile -File ..\bench\zb_backend_bench.ps1 --peep-no-fold   # 只开 drop+move
powershell -NoProfile -File ..\bench\zb_backend_bench.ps1 --no-peep        # 裸后端
```

### 8.10 三方对比：zsc vs gcc -O2 vs clang -O2

clang 是 `C:\msys64\ucrt64\bin\clang.exe`（23.1.4，target `x86_64-w64-windows-gnu`），
命令行与 gcc 一致：`clang -O2 -include stdio.h`。同一台机、同一批源码、5 次取均、扣空程序基线。
脚本：`bench\zb_three_way_bench.ps1`。

| 基准 | zsc | gcc -O2 | clang -O2 | zsc/gcc | zsc/clang |
|---|---:|---:|---:|---:|---:|
| b_loop（2 亿次，常量上界） | 181.7 ms | 43.5 | **−2.0**（被编译期算掉） | 4.2× | 不适用 |
| b_loopv（**volatile 上界**） | 270.7 ms | 55.0 | 57.6 | 4.9× | **4.7×** |
| b_fib（fib 34） | 47.5 ms | 6.5 | 12.5 | 7.4× | **3.8×** |
| b_sort | 227.8 ms | 44.0 | 39.9 | 5.2× | **5.7×** |
| nop 体积 | 57.5 KB | 37.0 | 36.2 | 1.55× | 1.59× |
| 编译耗时（b_loop） | 185 ms | 225 | 198 | — | — |

三个 exe 的输出逐字节一致（`loop=-1935385344`、`fib=5702887`、`sort=301`，exit 0），
所以差异只在速度上，不在正确性上。

**必须说明的两个"编译期魔法"**（都用 objdump 核过）：

1. **clang 把 b_loop 整段算掉了**：`main` 里只剩
   `mov $0x8ca45d00,%edx` + `call printf`，一行循环都没有。所以 b_loop 对 clang **完全无效**，
   那个 −2.0 ms 就是"什么都没算"。这也是我新加 `b_loopv.c`（上界放在 `volatile int N`）的原因：
   谁都没法在编译期折叠，三个编译器才站到同一条起跑线上。
2. **b_fib 的 gcc 6.5 ms 也不是调用开销**：gcc 把朴素递归改成了迭代（`fib` 体内无自调用）；
   clang 没那么激进，只做了浅层内联（`fib` 体 28 行、1 处自调用），所以 12.5 ms。

**结论**

- 公平口径下（b_loopv / b_sort），我们比 **clang 慢 4.7–5.7×**，比 gcc 慢 4.9–5.2×，
  即 clang 和 gcc 在这两个基准上基本同档（b_sort 上 clang 还快 10%）。
- 体积上 clang（36.2 KB）和 gcc（37.0 KB）几乎一样，我们多出的 20 KB 全在自包含运行时。
- 编译耗时三家打平（180–240 ms），我们甚至还快一点。
- 差距的性质和 8.9 节一致：不是"clang 更会选指令"，是它们都做了**寄存器分配 + 循环规范化**，
  而我们还是"每个值一个栈槽 + 每次使用重新载入"。这正是 `bench\perf-plan.md` 里 P1–P4 要补的。

### 8.11 P1：IR 级寻址折叠（`.gep` 不再落槽，b_sort 228 → 187 ms）

**改了什么**（`src/x64.zig`，开关 `--no-gep-fold`）

`.gep` 原来固定发射 6 条（`mov rax,[base]` / `mov ecx,[idx]` / `movsxd` / `shl|imul` /
`add` / `mov [dst],rax`），消费它的 `load`/`store` 再 2 条从槽里把地址取回来。现在在
`prepFold()` 里先扫一遍函数：某个 `.gep` 的值**只有一个使用者、且该使用者把它当 load/store 的地址**
时，这条链整段不发射，改由使用者在操作数里直接算出来：

| 情形 | 折叠后的形状 | 指令数 |
|---|---|---|
| 运行期下标 `a[j]` | `lea rax,[.Lglobals+8]` / `mov ecx,[j]` / `movsxd rcx,ecx` / `mov eax,[rax+rcx*4]` | 4（原 9） |
| 常量下标 `a[299]`、`s->field` | `lea rax,[.Lglobals+8]` / `mov eax,[rax+1196]` | 2（原 9） |
| 基址本身是 `gaddr`（全局数组） | 直接 `lea rax,[rip+.Lglobals+K]`，`gaddr` 那条也省掉 | 再省 2 |

规则很保守：`uses==1`、使用者必须是 `load`/`store` 且读的是 `a` 字段；基址折叠成 `gaddr`/`gsym`
还要求基址只有这一个使用者；常量下标折成位移后位移必须在 ±2³¹ 内。任一条件不满足就退回原路径。

**过程中挖出两个真 bug**

1. **`asmz.zig` 根本没有 SIB**：`Mem` 结构里只有 base/disp，`[rax + rcx*4]` 里的 `rcx*4`
   被当成位移解析失败后**静默变成 `[rax]`**——一旦生成这种操作数就是静默错码（下标被丢掉）。
   已给 `Mem` 加 `index/scale`，`parseMem` 认 `reg*N` 和 `[base+index]`，`emitMem` 按
   ModRM.rm=100 + SIB 编码（含 `[rbp/r13+idx*s]` 的 disp8 特例、`[idx*s+disp32]` 无基址形式）。
   是 `tools\cmp_flow.py` 抓到的：14 个用例指令数相同、操作数不同。
2. **`peep.zig` 把"延迟发射的 `lea`"丢了**：它把 frame 地址记在 `regfa[]` 里、`pend[]=true`，
   等消费者用 `[rax]` 时直接折成 `[rbp-K]`。我新产生的 `[rax + 4]` 走不到那条折叠，
   而"写目标寄存器就丢弃 pending"的分支又误判成"反正寄存器被覆盖了"，于是 `lea` 永远不发射
   ——`rax` 里留着上一条指令的值（实测是 printf 的格式串指针），17 个用例 `0xC0000005`。
   修法：写目标寄存器之前，若该寄存器在源操作数里仍被点名（`mov eax, dword ptr [rax + 4]`），
   先 `matOne()` 把 `lea` 发射出来。

**A/B 实测**（同一台机、同一个 `bench\zb_backend_bench.ps1`、5 次取均、扣空程序基线）

| 基准 | `--no-gep-fold` | 默认（折叠） | 变化 |
|---|---:|---:|---:|
| b_sort | 228.2 ms | **187.0 ms** | **−18%（1.22×）** |
| b_loop | 182.5 | 182.8 | 持平（循环体里没有寻址） |
| b_fib | 45.8 | 46.0 | 持平（全是调用） |
| nop 体积 | 57.5 KB | **55.5 KB** | −3.5% |
| b_sort 体积 | 58 KB | 58 KB | 持平 |
| 编译耗时（b_sort，10 次均值） | 31.0 ms | 29.7 ms | 无回归（peep 输入变短） |

三方口径（`zb_three_way_bench.ps1`）：b_sort zsc 227.8 → **187.9 ms**，对 gcc 从 5.2× 收到
**4.7×**、对 clang 从 5.7× 收到 **4.7×**；b_loopv 267.3 / gcc 52.9 / clang 56.2（5.0× / 4.8×，
与折叠无关，等 P4 循环优化）。

**三道关卡全绿**：`cmp_flow` 111/111（`ALL MATCH (0 skipped)`）、`e2e` 91/0、`e2e -Separate` 91/0。
另外单独验证过 `--no-peep` 下的折叠版本也是 91/0——即折叠本身与 peek 无关，两个 bug 都在
"折叠 × peep" 和 "折叠 × 汇编器" 的接缝上。

**内层循环现在长什么样**（b_sort 的 `if (a[j] > a[j+1])`）

```
mov eax,[j]              ; j 从槽里读
mov [tmp1],eax           ; 再存回去
lea rax,[.Lglobals+8]
mov ecx,[tmp1]
movsxd rcx,ecx
mov eax,[rax+rcx*4]      ; a[j]
mov [tmp2],eax
... 同样的 7 条取 a[j+1] ...
mov eax,[tmp2] / mov ecx,[tmp3] / cmp eax,ecx
```

寻址已经压到 4 条，剩下的全是**值槽往返**（`mov [tmp],eax` 紧跟 `mov ecx,[tmp]`）和
**循环变量每次从栈上重读**——这正是 P2（块内寄存器分配）/P3（mem2reg）要解决的，
不是指令选择问题。gcc 在同一个循环里是 `mov eax,[a+j*4] / cmp eax,[a+j*4+4] / jle`。

### 8.12 P2 第一刀：索引寻址合并 + 槽转发（b_sort 187 → 151 ms）

P1 把地址落槽消掉之后，内层剩下的第一条浪费是"索引值也被搬来搬去"：`gep` 的索引是一个
i32 值，先 `mov ecx,[slot]` 再 `movsxd rcx,ecx`（两条），而且这个 slot 刚被上一条指令写过，
本该直接拿寄存器。

**改了两处**

1. `src/x64.zig`：折叠路径里的索引改成一条 `movsxd rcx, dword ptr [rbp - N]`（`movsxd`
   的源可以是内存，两条合一条），并且**先发索引、后发基址**——基址那条 `lea rax, [.Lglobals+K]`
   会清掉 rax 的缓存，放最后就不会隔断"刚写过这个 slot"的相邻关系。
   非折叠的 `.gep` 也顺手换成单条形式。
2. `src/peep.zig`：新增 `movsxd r64, dword ptr [rbp-N]` 的转发——若该 slot 此刻正缓存在某个
   32 位寄存器里，就直接 `movsxd rcx, eax`（少一次内存读）；若缓存的已是 64 位（说明早已
   符号扩展过），整条 `movsxd` 直接删掉。

**效果**：b_sort 内层 compare 段 **19 条 → 15 条**（`.L0_11` 实测）：

```
mov eax,[j] / movsxd rcx,eax / lea rax,[.Lglobals+8] / mov eax,[rax+rcx*4]
mov [t2],eax
mov eax,[j] / add eax,1 / movsxd rcx,eax / lea rax,[.Lglobals+8] / mov eax,[rax+rcx*4]
mov [t4],eax / mov eax,[t2] / mov ecx,[t4] / cmp eax,ecx / jg
```

**实测**（5 次取均、扣基线，同一 harness）

| 基准 | P1 | P2a | gcc | clang |
|---|---:|---:|---:|---:|
| b_sort | 187.0 | **150.8 ms** | 40.6（3.7×） | 37.8（4.0×） |
| b_loopv | 267.3 | 267.7 | 47.2（5.7×） | 48.7（5.5×） |
| b_fib | 48.8 | 44.1 | 6.7 | 11.4 |
| nop 体积 | 55.5 KB | **55.0 KB** | 37.0 | 36.2 |

P1+P2a 合计：b_sort **227.8 → 150.8 ms（1.51×）**，对 gcc 从 5.2× 收到 **3.7×**、对 clang 从
5.7× 收到 **4.0×**。三道关卡仍全绿（cmp_flow 111/111、e2e 91/0、e2e -Separate 91/0）。

**还没解决的**（内层 15 条里的三块，都不是"再合并一下指令"能碰的）：

- `mov [t2],eax` … `mov eax,[t2]` 一对：值在中间被第二条数组访问冲掉，要真正消掉必须让
  load 的结果直接落到一个跨指令存活的自定义寄存器（`r10/r11`，本后端完全没用过）。
- `mov eax,[j]` 出现两次：循环变量是内存对象，要提升到寄存器是 P3（mem2reg）。
- `lea rax,[.Lglobals+8]` 出现两次：全局数组基址每次重算，需要"常量基址常驻寄存器"
  或 P4 的循环不变量外提。

### 8.13 反例记录：ALU 直接读内存是**负优化**（勿重试）

按"指令数更少"的直觉，把二元运算的右操作数改成内存形式（`add eax, dword ptr [rbp - N]`、
`imul eax, dword ptr [rbp - N]`、`cmp eax, dword ptr [rbp - N]`），省掉每次一条 `mov ecx, [slot]`。
三道关卡全绿（cmp_flow 111/111、e2e 91/0），但实测**大幅退化**：

| 基准 | P2a | 改成内存操作数 | gcc |
|---|---:|---:|---:|
| b_loop | 180.9 ms | **313.3 ms（+73%）** | 44.9 |
| b_sort | 150.8 ms | **188.7 ms（+25%）** | 41.7 |
| b_fib | 42.2 ms | 52.6 ms | 4.8 |

**原因**：这个改动把操作数从"寄存器 + 可被 peep 折叠的槽"降级成"每次真的读内存"。
peep 的 `tryFoldImm` 原来会把 `mov [t], 3` + `mov ecx, [t]` + `add eax, ecx` 折成
`add eax, 3`（立即数编码，无内存访问）；改内存形式后这条链断了，每次常量运算都变成
一次**存储转发读**（刚写过的槽立刻读），延迟从 1 个周期变成 4–5 个周期，而且
`mov [t], 3` 也不再被 DSE 清掉。b_loop 的循环体里 `i * 3`、`i + 1` 全是常量，
所以退化最明显。

**结论**：在本后端里，"少发一条 mov"不等于"更快"，因为 peep 的槽/立即数折叠是
建立在"先落寄存器、再由文本级 pass 合并"之上的。**任何把操作数改成内存形式的改动，
都必须先 A/B 实测**，不能只数指令。已回退，代码里留了注释原因。

### 8.14 P2c/P2d：单次使用值搬到使用点（b_loop 181 → 97 ms，b_loopv 268 → 119 ms）

8.13 那个反例说明"值必须待在寄存器里"，于是这一刀不再动发射形式，而是**干脆不落槽**：
一个值如果全局只有一个使用者，而它的计算（负载 / 小算术）可以安全地在使用点重算，
就把这段计算搬到使用者那里，生产者本身不再发射。省掉的是每个二元运算都白付的
`mov [t], eax` + `mov [t2], eax` 这对往返。

**规则（`src/x64.zig: prepInline/inlDepthOf/emitValInto`，开关 `--no-load-inline`）**

- 候选生产者：i32 的 `.load`；或者 `.add/.sub/.mul/.and/.or/.xor/.shl/.shr/.sar/.neg/.not/.bnot`
  且右操作数是图标常数（`t = i * 3`）；链深 ≤ 3。**不上场**：`.iconst`（peep 已经把它折成
  立即数，搬到寄存器反而更差）、除法/取模/移位消费（cl、rdx 被硬件钉住）。
- 位置条件：生产者与使用者**同属一个基本块**，且两者之间没有 `.store/.call/.printf/.memcpy`
  等任何可能写内存的指令——否则把 load 搬晚会读到新值。
- 寄存器约定：左操作数在 `eax` 里重建（scratch 用 `rax` + `rcx`）；右操作数在 `r10d` 里
  重建（scratch 用 `rdx` + `rcx`），因为此时 `eax` 已被左值占用、而 `rcx` 是共享的索引。
  `r10` 在此之前整个后端只在 >4KB 帧的探栈序言里用过，是干净的 scratch。
- 连带处理：生产者被搬走后，链上的中间值如果也只有这一个读者，一并标 `skip`
  （否则会留下一条"死 load"）；若本身被搬进别人处的指令又被当作消费者标过记，
  则用不动点把那批标记清掉，避免它自己的操作数槽没人写。

**b_loop 循环体演进（每轮）**

```
基线 P2a（15 条）                      现在 P2d（9 条）
mov eax,[i]      ; t0=load i           mov r10d,[i]
mov [t0],eax                           imul r10d,r10d,3
mov eax,[i]      ; t1=i*3              mov eax,[s]
imul eax,eax,3                         add eax,r10d
mov [t1],eax                           mov [s],eax
mov eax,[t0]                           mov eax,[i]
mov ecx,[t1]                           add eax,1
add eax,ecx                            mov [i],eax
mov [s],eax                            jmp .L0_1
mov eax,[i]      ; i=i+1
add eax,1
mov [i],eax
jmp .L0_1
```

**实测（同一二进制，5 次取均、扣空程序基线；三轮独立运行）**

| 基准 | P2a | P2c（只搬 load） | P2d（+算术链） | gcc -O2 | clang -O2 |
|---|---:|---:|---:|---:|---:|
| b_loop | 180.9 | 137.2 | **97.0 / 97.3** | 41–43 | 整段常量化 |
| b_loopv | 267.7 | — | **118.6 / 119.3** | 50–54 | 50–57 |
| b_sort | 150.8 | 118.4 | **120.3 / 122.6** | 41 | 40–41 |
| b_fib | 42.2 | 42.1 | 45.3 / 47.9 | 3.6–6.6 | 12.6–16.0 |
| nop 体积 | 55.0 KB | 53.5 KB | 53.5 KB | 37.0 | 36.2 |

- **b_loop 1.86×、b_loopv 2.25×、b_sort 1.25×**；对 gcc 从 4.4×/5.7×/3.7× 收窄到
  **2.4×/2.3×/2.9×**。b_loopv 现在是三基准里对 clang 最接近的（2.1–2.4×）。
- b_fib 的"退化"不可信：gcc 本身在 3.6–6.6 ms 之间跳（fib 只有几十 ms，量级太小），
  zsc 的 42–48 ms 波动同属噪声；b_sort 的 118→121 是 ±3% 的测量抖动（内层 12 条没变，
  变的是初始化循环），不当作退化。
- 三道关卡：cmp_flow `ALL MATCH (0 skipped)`、e2e 91/0、e2e `-Separate` 91/0，
  三次改动各跑一遍全绿。

**已知取舍**：本 pass 只在同一基本块内搬 load，跨块（如循环前置头的 load）一律不动，
所以 `volatile` 读之间不会被跨越重排；代价是循环不变量仍每轮重读一次（b_loop 里
`i` 被读两次）。

**剩下的浪费（b_sort 内层 12 条里）**：索引值自己的 `mov [t],eax` + `movsxd rcx,[t]`
（2 条，因为左值搬走后不再相邻，peep 的槽转发失效）、`lea rax,[.Lglobals+8]` 重复（1 条）。
这两块要么靠把索引 load 也搬进 `movIdx`，要么靠常量基址常驻寄存器，属于 P3/P4 的活。

### 8.15 P3-lite：标量局部变量进 callee-saved 寄存器（b_loop 97 → 57 ms）

8.14 之后局部变量仍然是"`lea [rbp-K]` 取地址 + 每次读写都过内存"，本刀解决这一层：
**地址从未被取过**的 i32 标量局部变量，整条生命周期住进 callee-saved 寄存器。

**pass（`prepLocals`，开关 `--no-locals`）**

1. 候选：`.alloca` 的 dst 打标；
2. 否决：这个地址出现在任何非"直接 i32 load/store"的位置（`.gep`、调用实参、`.args`、
   `.store` 的值、`.ret` 的值……）→ 立刻放弃，数组/结构体/取过址的一律留在栈上；
3. 分配：按指令顺序发池 `r12/r13/r14/r15/rbx/rsi/rdi`（r10/r11 是后端 scratch，
   rcx/rdx/r8/r9 是实参），池满就放弃；
4. 保存/恢复：序言 `sub rsp` 之后存、每个 `.ret` 的 `leave` 之前取，槽位落在帧尾 pad 里。

**连带的三把小刀**

- `cmp` 直接吃提升后的寄存器：`cmp r12d, 200000000`（cmp 不写左操作数，所以不用先拷进 rax）；
- 左操作数是提升寄存器时，`imul dst, reg, imm` / `lea dst, [reg + imm]` 一条顶两条
  （`imul r10d, r12d, 3` 替掉 `mov eax,r12d; imul eax,3`）；
- 调用实参：单次使用、纯寄存器链的 i32 实参直接建进 ABI 寄存器
  （`lea ecx, [r12 - 1]` 替掉 `mov eax,r12d; sub eax,1; mov ecx,eax`，fib 每次调用省 2 条）；
- 某个 binop 的唯一读者是"存进提升局部"的 `.store` 且紧随其后 → binop 直接写那个寄存器
  （`add r13d, r10d`），store 自己不再发射。

**帧 pad：512 字节改成按需（本刀里最意外的一条）**

`frame_size = 8*nvals + 8*nmem + 512`。那个 512 不是余量，它在替两件事兜底：

- 静态 alloca 的地址被硬编码成 `lea rax, [rsp + 32 + 160 + 8*size]`（锚在 `rsp+192`）；
- 出参在 `[rsp + 32 + 8*(k-nregs)]`（32 字节 shadow + 第 5 个起入栈）。

把 pad 直接砍到 64 时 **61 例 e2e 崩（0xC0000005）**，因为出参写进了值槽、alloca 落到了
帧外（实测有 `[rbp-936]` 配 176 字节帧）。正确条件：**函数里有"没被提升的 alloca"才保留 512**，
否则用 `40 + 8*(max_args-2) + 56 + 16`（shadow + 出参 + 7 个保存槽）。
fib 帧从 640 收到 240，单这一项 **48.1 → 40.9 ms**——call 密集负载的帧大小是真金白银。

**b_loop 循环体（每轮，9 → 6 条）**

```
P2d（9 条）                    现在（6 条）
mov r10d,[i]                  cmp  r12d, 200000000
imul r10d,r10d,3              jge  .L0_3
mov eax,[s]                   imul r10d, r12d, 3
add eax,r10d                  add  r13d, r10d
mov [s],eax                   add  r12d, 1
mov eax,[i]                   jmp  .L0_1
add eax,1
mov [i],eax
jmp .L0_1
```

gcc -O2 是 5 条（`lea edx,[rax+rax*2]; add eax,1; add ecx,edx; cmp; jl`），差的就是
P4 的强度削减（`i*3` 变独立累加）和循环旋转（省掉 `jmp`）。

**实测（同一二进制，5 次取均、扣空程序基线）**

| 基准 | P2d | P3-lite | 变化 | gcc -O2 | clang -O2 |
|---|---:|---:|---:|---:|---:|
| b_loop | 97.0 | **57.2** | −41% | 40.6–43.7 | 整段常量化 |
| b_loopv | 118.6 | **96.3** | −19% | 52.4–55.7 | 49.2–52.8 |
| b_sort | 120.3 | **89.9** | −25% | 40.9–43.4 | 40.0–40.4 |
| b_fib | 45.3 | **38.3** | −15% | 6.0（见下） | 11.9 |
| nop 体积 | 53.5 KB | **52.0** | −1.5 KB | 37.0 | 36.2 |

- 对 gcc 的倍数：b_loop 2.4× → **1.4×**、b_loopv 2.3× → **1.8×**、b_sort 2.9× → **2.2×**。
- `--no-locals` 同场对照（同一会话，其它全开）：b_loop 93.3、b_loopv 118.0、b_fib 44.3、
  b_sort 122.5、nop 53.5 KB —— 即这一刀本身贡献 −39% / −18% / −14% / −27%。
- 三道关卡：cmp_flow `ALL MATCH (0 skipped)`、e2e 91/0、e2e `-Separate` 91/0，全绿。

**试过、没用、已回退：调用结果进寄存器**

想法：`t = f(n-1)` 的唯一读者是后面的 binop 时，把 `rax` 直接搬进池寄存器，
省掉 `mov [t],eax` + `mov ecx,[t]` 这对"存储转发"（它的延迟正好压在 `fib` 的关键路径上）。
代码形状确实变好了（fib 体 8 → 6 条），但**三组同场对照测不出差别**：

| 轮次 | 默认（结果进寄存器） | `--no-callreg` |
|---|---:|---:|
| 1 | 40.6 | 44.7 |
| 2 | 45.9 | 44.2 |
| 3 | 44.9 | 41.2 |

原因很清楚：省下 2 条转载的代价是序言/尾声多存取 2 个寄存器，正好抵掉；fib 是
~15 cycles/call 的短函数，这套账在噪声里看不见。整块机制已删（`crv` 表、`callRegOf`、
`prepCallResults`、`--no-callreg`），不留"关着但还在维护"的死代码。

**b_fib 的口径必须说清楚**：gcc -O2 与 clang -O2 都把 `fib` 的递归识别成了循环
（`gcc` 用 `xor r14d,r14d / and 0xfffffffe` 之类把它摊成的两两相加），所以 6.0 / 11.9 ms
不是"同类代码更快"，而是"换了算法"。同形状对照（-O0，仍保留递归）：

| fib(34) | zsc | gcc -O0 | clang -O0 | gcc -O2 | clang -O2 |
|---|---:|---:|---:|---:|---:|
| net ms | 39.0 | 20.8 | 23.4 | 1.9 | 9.1 |

即**同等递归形状下我们慢 1.7–1.9×**，这才是 b_fib 该看的数。剩下的差在调用序列
（每调用 4 条序言 + 4 条尾声 + 两次结果转载），属 P5。

**b_sort 内层仍是 12 条**（没变）：`mov [264],eax` + `movsxd rcx,[264]` 的索引往返
（左值搬走后与 store 不再相邻，peep 的槽转发失效）、`lea rax,[.Lglobals+8]` 每条访问重算一次。
要再往前走得靠"同一全局基址常驻一个寄存器"（P3-full / P4 的循环不变量外提）。

### 8.16 对 goc -O2 的同场对照：zsc 已在四个基准上全部反超

同一套计量（`bench\zb_goc_bench.ps1`：单条 cmd 内连跑 n 次、WMI 起进程、扣除各自 nop 基线），
goc 用 `C:\Users\SONG\Documents\Projects\goc\bin\goc.exe`（7.30 MB，2026-12-10，HEAD 5041a3c），
两侧都由**当前** `bench\*.c` 现场重编，四个输出锚点逐字节一致
（`loop=-1935385344`、`loopv=-1935385344`、`fib=5702887`、`sort=301`）。

三轮独立复测（5 / 7 / 15 次取均，每轮重算基线）：

| 基准 | goc -O2 | zsc（三轮） | zsc / goc | 结论 |
|---|---:|---|---:|---|
| b_loop | 131.6–136.6 | 46.9 / 50.8 / 52.1 | **0.36–0.39** | 快 **2.6–2.8×** |
| b_loopv | 133.2–137.0 | 88.8 / 89.4 / 92.2 | **0.65–0.68** | 快 **1.5×** |
| b_fib | 36.6–49.9 | 28.1 / 34.6 / 35.3 | **0.71–0.81** | 快 **1.2–1.4×** |
| b_sort | 106.4–110.3 | 84.7 / 88.4 / 88.5 | **0.79–0.83** | 快 **1.2–1.3×** |

（goc 侧 `-O0` 更慢：loop 188.1、loopv 193.2、fib 63.8、sort 156.3 ms，所以 -O2 是它的最好档位，
拿 -O2 比不存在"挑了软柿子"的问题。b_fib 的 goc 波动最大，单次 36.6–49.9，故只看区间。）

**这就是 8.15 那一刀的直接后果**：同一套口径下 zsc 之前是 loop 4.05× / fib 1.60× / sort 3.56×
**滞后**（results.md §7.3 旧表，那时还是"每个 SSA 值一个栈槽"），现在变成 1.2–2.8× **领先**。
原因不是 goc 退步，是 goc 的 b_loop 一直是 131–137 ms 没动过，而我们把 182 → 47。

**体积：exe 仍是 goc 的 8.7 倍，但增量几乎全是那份固定 runtime**

| 基准 | zsc exe | goc exe | zsc `.text` | goc `.text` | zsc 程序自身 `.text` |
|---|---:|---:|---:|---:|---:|
| nop | 52.0 KB | 1.5 KB | 46,816 | 81 | 0 |
| b_loop | 52.0 KB | 6.0 KB | 46,944 | 4,771 | 128 B |
| b_sort | 54.0 KB | 6.5 KB | 47,344 | 5,212 | 528 B |

zsc 的 `.text` 里 46.8 KB 是**整份内嵌 runtime**（printf 家族 + memcpy/memset 等），
无论程序多小都全量链进去；goc 是按需发射（nop 只要 81 B，用到 printf 才带 4.7 KB）。
即：**程序自己的代码我们更小（128 B vs 4.7 KB），只是不裁剪 runtime**。
把 runtime 改成"按符号可达性收录"，exe 可直接落到 6–8 KB，与 goc 同级——这是体积上唯一的大杠杆。

**编译速度：仍快 4 倍**（同一台机、同源、7 次取均）

| 基准 | zsc | goc -O2 |
|---|---:|---:|
| b_loop | 171 ms | 691 ms |
| b_sort | 169 ms | 701 ms |

goc 的 700 ms 花在自己的代码生成 + PE 链接上；zsc 是 前端 → 自己的 x64 后端 → 汇编 → COFF → 链接，
但只有 171 ms。注意这个数字几乎**全是固定开销**：编译空程序同样是 168.3 ms，
即这几个基准的正文只占约 3 ms ——瓶颈不在编译任何一个具体函数，而在"每次都把整份
46.8 KB runtime 汇编 + 链接一遍"（与上面体积的结论是同一件事）。

### 8.17 体积：52 KB → 11.5 KB（函数级裁剪 + 浮点按需 + 缓冲按需）

8.16 的结论是"增量几乎全是那份固定 runtime"，于是这一轮只做一件事：**把链接进去的东西
变成"这个程序真的用得到的那些"**。三个杠杆，全部做在链接器/运行库，编译器前中后端一行没改。

**杠杆一：函数级可达性裁剪（`pe.zig` `gcObjects()`）**

`.text` 按符号切成 `[start,end)` 的区间（符号名不以 `.` 开头的 text 符号才算函数），
从 `main` 加上**所有指向代码的 `.data` 重定位**出发做闭包，只保留被走到的函数，
按 16 字节对齐重新打包，并同步重映射符号地址和所有重定位偏移。`.data` 整段保留
（它是单一符号 `.Lglobals`，内部偏移全是对它的 addend，符号级 data GC 做不到——见下）。

效果：`b_loop` 的 `.text` 从 46,944 → 8,224 B（out_ch 改成按需分配后又涨到 8,864 B，
见杠杆三）；nop 的可达集合在杠杆一后只剩 `main`（128 B）。
带 `--gc-report` 时逐函数打印保留大小，`--no-gc` 可回到旧行为做对照。

**杠杆二：浮点格式化按需链接（存根 retarget）**

裁掉函数之后最大的一块是浮点输出（`fmt_float` 3,287 + `fmt_sci` 2,495 +
`fmt_fixed` 2,364 + `big_fixed` 2,035 + `atan/pow/exp/log/fmod` 一套 ≈ 10.7 KB），
而绝大多数程序只是 `printf("%d")`。

- `runtime.c`：`fmt_float` 改名全局 `zsc_ffmt_impl`，printf 走全局函数指针
  `static void (*ffmt)(...) = zsc_ffmt_impl`；另加一个 297 B 的全局存根
  `zsc_ffmt_none(...)`，打印 `<float?>` 并保留宽度/左对齐。
- `pe.zig`：`scanNeedsFloat()` 扫用户 TU 的 `.data`（跳过 `runtime.c` 那个对象），
  找格式串里的浮点转换说明（`hasFloatConv`：跳过 `%%`、flags/width/prec/长度修饰符）。
  不需要时**不把指向 `zsc_ffmt_impl` 的 data 重定位当根**，改把 `zsc_ffmt_none` 当根，
  并在重建时把这条重定位**改指存根**（`retarget[]` 表）。
- 开关：`--float-fmt`（强制保留）、`--no-float-fmt`（强制存根）。

效果：`b_loop` 保留浮点要 22,528 B，自动裁掉后 11,776 B —— 这一刀单独值 10.7 KB。

**杠杆三：stdout 缓冲改成首次使用时 `VirtualAlloc`**

`.data` 一共 4.5 KB，其中 4,096 B 是一块 `static char obuf[4096]`——连 nop 都背着这 4 KB 零。
改成 `static char *obuf;` + 首次输出时 `VirtualAlloc(0, 4096, 0x3000, 4)`，
分配失败就直接单字节 `WriteFile`（把 `&c` 的低字节写出去，不额外占内存）。
代价是每个输出字节多一条可预测的判空分支，`VirtualAlloc` 已是 runtime 允许的导入。
效果：每个 exe 的 `.data` 固定 −4,096 B；代价是 `out_ch` 变大，而且像 nop 这种"完全不输出"
的程序，`--gc-report` 里会多留 `os_flush`/`out_ch`/`w_*`（`.text` 128 → 2,048 B）。
净值仍然是赚的：nop 6,656 → 4,608、b_loop 14,848 → 11,776。

**四档体积（字节，同一台机、现场重编）**

| 基准 | ① 改前 | ② +函数 GC | ③ +浮点自动裁剪 | ④ +缓冲按需（现状） | 对① |
|---|---:|---:|---:|---:|---:|
| nop | 53,248 | 6,656 | 6,656 | **4,608** | **−91%** |
| b_loop | 53,248 | 14,848 | 14,848 | **11,776** | **−78%** |
| b_loopv | 53,248 | 14,848 | 14,848 | **11,776** | −78% |
| b_fib | 53,248 | 14,848 | 14,848 | **11,776** | −78% |
| b_sort | 55,296 | 16,384 | 16,384 | **13,824** | −75% |

② 和 ③ 在这四个基准上相同，是因为它们本来就没有浮点格式串；把浮点强制留下
（`--float-fmt`）就是这条杠杆单独的价格：

| 基准 | 默认（自动裁） | `--float-fmt` | 省下 |
|---|---:|---:|---:|
| b_loop | 11,776 | 22,528 | 10.7 KB |
| b_sort | 13,824 | 24,576 | 10.5 KB |

**横向对照（同一台机）**

| 基准 | zsc（现状） | goc -O2 | gcc -O2 | clang -O2 |
|---|---:|---:|---:|---:|
| nop | 4.5 KB | 1.5 KB | 37.0 KB | 36.2 KB |
| b_loop | 11.5 KB | 6.0 KB | 37.0 KB | 36.2 KB |
| b_sort | 13.5 KB | 6.5 KB | 37.0 KB | 36.2 KB |

即从"goc 的 8.7 倍"变成"goc 的 1.9–2.1 倍"，同时仍是 gcc/clang 的 1/3。
`bench\tools\e2e.ps1` 的 91 个产物体积：平均 16.1 → **12.5 KB**、最小 8.5 → 4.5、最大 39.5 → 36.0
（21/91 例带浮点格式串，所以平均降幅比基准小）。

**剩下的钱在哪（现状 b_loop，`.text` 8,864 / `.rdata` 192 / `.data` 480）**

- `.text` 里 `fmt_run` 4,286 + `fmt_uint` 2,145 = 72%，是格式化器的解析循环。
  它不是"多了什么"，是我们的代码密度（每个 SSA 值一个栈槽的余味）在这两个大函数上没吃到
  P2/P3 的池化——属于代码生成质量，不是结构问题。
- `.data` 480 B：`exit_handlers[32]` 256 B + 指针/计数器，已无可观空间；
  要再往下压得做 `.bss`（零值不占文件），但 `.Lglobals` 是单一符号，所有引用和导出符号的
  偏移都绑在它上面，等于给每个全局重选基址，改动面大，暂不做。
- 真要再砍一半，得砍 `fmt_*` 的代码密度（P2-full/P6）或让 printf 家族按转换说明再细分。

**关卡（全绿）**：`cmp_flow.py` `ALL MATCH (0 skipped)`、`e2e.ps1` 91/0、`e2e.ps1 -Separate` 91/0。
浮点行为逐字符对照 gcc：`%.3f %e %g %.4f %.2f` → `3.142|1.234500e+03|0.0001|   -2.50|1.500000`；
`--no-float-fmt` 下静态 `%f` 打印 `<float?>`（5 处全对）。

**编译时间没变**：nop 172.6 ms、b_loop 167.7 ms（`Measure-Command` 5 次取均），与 8.16 的 168/171 同档——
裁剪只减文件体积，**每次仍把那 46.7 KB runtime 重新汇编一遍**，所以 8.16 说的"固定开销"
要靠"runtime 预编译成 `.o` 缓存"才动得了，那是下一项。

**两个坑（都已修）**：① `zsc_ffmt_impl` 的真实符号不带 `fn_` 前缀，`--gc-report` 里能直接看到；
② 最初的实现是"把指针槽清零 + `if (ffmt)` 判空"，打印乱码——**编译器对函数指针全局做
`if (p)` 判断取的是地址而不是值**（用 `if (p) r = p(41)` 也区分不出来），所以改成
"重定位改指存根、去掉判空"。改指那一步如果忘了把存根加进根集合，就是
`undefined reference to 'zsc_ffmt_impl'`。

**顺带发现一个与体积无关的既存缺陷**：动态格式串 + `double` 实参（`char f[]="%f"; printf(f,1.5)`）
打印乱码，`--float-fmt` 下一样乱；静态 `%f` 正常、动态 `%d/%s` 正常。说明可变参数 double 的
传递（或 `al` 计数）只在字面量格式串的路径上是对的，属前端/调用约定的 bug，待单独修。

---

### 8.18 三个"看起来该有收益"的杠杆，实测两个是负的（gbase / 循环对齐 / 常量左操作数）

这一轮的输入是"再快一点"。选的三个方向都是"教科书里写着有用"的，所以都按 A/B 实测走，
结论反而主要是否定项——否定项也是数据，写下来免得下次重试。

**口径先修正**：8.16/8.17 的编译耗时数字都是 `-Doptimize=Debug` 的 `zig-out`。按
`docs/ir-opt-roadmap.md` 附录 B 的要求重做 `zig build -Doptimize=ReleaseFast --prefix zig-out-rel`
（zsc.exe 4,570,624 B）后，**产物逐字节完全相同**，而编译 b_loop 从 **173.1 ms → 78.5 ms**（2.2×）。
以后所有编译时间口径以 `zig-out-rel` 为准。

#### (1) P3b：把 `.Lglobals` 基址常驻 rdi（`--gbase`）——中性偏负，默认关闭

思路：所有全局访问都是 `[rip+disp]` + 一条 `lea` 取基址，把它换成一条常驻 rdi + `[rdi+rcx*4+8]`。
实现：`gbaseMem()` 折叠进 `.load`/`.store`/内联加载三处，序言存调用者 rdi、尾声恢复。
b_sort 内层从 12 条降到 9 条（`mov r10d,[rdi+rcx*4+8]` 单条）。

| 基准 | gbase | --no-gbase | 变化 |
|---|---|---|---|
| b_loop | 88.5 | 46.8 | +89% |
| b_loopv | 87.4 | 89.6 | −2.5% |
| b_fib | 25.1 | 26.4 | −4.9% |
| b_sort | 82.3 | 84.7 | −2.8% |

`-Swap` 反序复测 b_loop 仍是 +98.6%，排除顺序偏差。但 `objdump -d` 显示两个 b_loop 的热循环
**字节完全相同**（cmp/imul/add/add/jmp），只是整体位移 14 字节（0x1061 → 0x106f）——所以那不是
"gbase 变慢"，是**指令落点彩票**：

| imul 落点 | 6 次平均 |
|---|---|
| 0x1400010a5 | 78.8 ms |
| 0x1400010b2 | 129.4 ms |
| 0x1400010bf | 122.4 ms |
| 0x1400010cb | 127.7 ms |

同一个 29 字节循环，最大差 1.6×。**结论：29 字节级的小循环，单次对照不能作为结论依据。**
`gbase` 因此保留为 opt-in（`--gbase`，默认 `no_gbase = true`）。

**踩过的坑**：最初的序言是"先 `lea rdi,[rip+.Lglobals]` 再存 rdi"，被调函数会把自己的 base
还给调用者；用户 TU 与 runtime TU 的 `.Lglobals` 链接后偏移不同，于是 main 里后续字符串字面量
全错、只打印第一行（e2e 44 例 FAIL）。必须**先存调用者的 rdi，再加载自己的 base**。

#### (2) 循环头对齐（`--align=N`）——16 字节对齐是**负优化**，默认关闭

为验证"落点彩票能不能用对齐消除"，在 GAS 层先做对照：往同一份 `.s` 的热循环标签前插
`.p2align 4`，再用 gcc 汇编链接。

| 变体 | 未对齐 | 对齐 16 |
|---|---|---|
| pad0 | 66.0 ms | 66.0 ms |
| pad7 | 63.6 ms | 64.0 ms |
| pad15 | 105.6 ms | 110.3 ms |
| pad23 | 104.5 ms | **64.4 ms** |

对齐只把"踩坑的那一个"救回来，其余不动。做进产物后（`asmz` 新增 GAS 兼容的 `.p2align`，
`.text` 用 0x90 填充；`x64` 按 CFG 反边识别循环头；`cmp_flow.py` 改为**先过滤 nop 再给指令编号**，
否则 GAS 的多字节 nop 与我们单字节 0x90 条数不同会让分支目标序号错位）实测：

| 基准 | 无对齐 | 16 B | 32 B | 64 B |
|---|---|---|---|---|
| b_loop | 52.3 | **97.6** | 57.2 | 57.5 |
| b_loopv / b_fib / b_sort（16 B vs 无） | — | −1.6% / −4.4% / −0.8% | 中性 | 中性 |

16 字节对齐让 b_loop 直接慢 1.9×：29 字节的体从 16 边界起跑，必然**跨过 64 字节缓存行**，
而"运气好"的未对齐落点恰好整段落在一行内。所以默认 `no_align = true`，`--align=4/5/6` 留作实验旋钮。

**这一节的真正结论**：对齐不是杠杆，"落点"才是；要稳定吃到它得按 64 字节对齐**且**循环体 ≤ 64 B，
收益上限也就 1.3–1.6×，成本是每个循环头最多 63 字节填充。低优先级。

#### (3) 常量左操作数直接进寄存器（保留）

`a[i] = 300 - i` 这类"字面量在左"的二元运算没有立即数形式，之前走
`mov [t],0x12c` → `mov eax,[t]` → `sub eax,r10d` 三条（还带一次存储转发）。
现在 `emitBin` 发现左操作数是 `iconst` 就直接 `mov eax,0x12c`，配合 `dsePass` 把常量槽存储一起删掉：

```
- mov DWORD PTR [rbp-0x60],0x12c      ; 常量落槽
- mov eax,DWORD PTR [rbp-0x60]        ; 再读回来
+ mov eax,0x12c
  sub eax,r10d
```

每个这样的表达式省 2 条指令 + 一次存储转发。**实测对四个基准的热循环无影响**（它是初始化循环里的
形态），只算代码质量项，保留。

#### (4) 当前横评（本轮同一台机器，各 6 次、已扣 nop 基线；zsc 行取 goc 场、gcc 行取 gcc 场）

| 基准 | zsc | goc -O2 | 比 goc | gcc -O2 | 比 gcc |
|---|---|---|---|---|---|
| b_loop | 50.5 | 132.5 | **0.38×** | 45.2 | 1.12× |
| b_loopv | 92.4 | 135.4 | **0.68×** | — | — |
| b_fib | 35.0 | 42.3 | **0.83×** | 7.6 | 4.6× |
| b_sort | 85.1 | 107.1 | **0.79×** | 45.2 | 1.88× |

体积仍是 4.5 / 11.5 / 11.5 / 13.5 KB（goc 1.5 / 6 / 6 / 6.5 KB，gcc 37 KB）。

对 goc 的全面反超没变（0.38–0.83×）。对 gcc 剩下的两个大洞是 **b_fib 4.6×**（gcc 的 fib 是 830 B 的递归展开，一次调用吃掉好几级递归，我们每级都是一次完整调用）
和 **b_sort 1.9×**（无 IVS/LICM），微优化已经榨不动了，下一步必须是 P4：归纳变量强度削弱 +
循环不变量外提，这两项都在 `perf-plan.md` 的 P4 里，一次能同时动 b_sort 与 b_loopv。

**关卡（全绿）**：`cmp_flow.py` `ALL MATCH (0 skipped)`、`e2e.ps1` 91/0、`e2e.ps1 -Separate` 91/0。
新增脚本：`bench/zb_align_ab.ps1`（对齐 A/B，`-Runs/-Rounds/-Swap`）。

**新增的两个坑**：
① `Win32_Process.Create` 起的 cmd **工作目录是 System32**，计时脚本里给它的 exe 路径和回写文件
必须是绝对路径，用相对路径会一直等不到 `.code` 文件（表现为 `-1`）。
② `cmp_flow` 的 `stream()` 原来先给指令编号再滤 nop，加了 `.p2align` 之后必须反过来，
否则 GAS 的 `nop WORD PTR [rax+rax*1+0x0]` / `data16 cs nop …` / `xchg ax,ax` 这类多字节 nop
会让两个对象的分支目标序号系统性地差 1。

---

## 8.19 P4 第一刀：循环不变量外提（LICM）与块内存储转发（fwd）——**两者都不是杠杆**

上一节把 P4 定为下一根杠杆（IVS + LICM）。这一轮先把 LICM 做出来，顺手做了块内 store→load 转发。
结论先给：**LICM 在本 IR 上是负优化（b_sort +2%），默认关闭；fwd 中性偏正（−1%），默认开启。**
根因是同一个，也是整个 P4 的真实障碍：值住在帧槽里，任何"少算一次"的外提都只能把 ALU 运算换成循环头里的一次内存读。

### (1) LICM 的实现（`src/licm.zig`，约 300 行）

- 循环识别：以反边（`bb -> h`，`h <= bb`）为种子，从 latch 沿前驱反 DFS 直到 header；块号不连续就放弃。
- preheader：只接受**唯一的循环外前驱**，不新建 preheader（新建要拆边、改 IR，收益不匹配）。
- 候选：纯整数 ALU / 比较，或 `.load`（指针直接是 alloca、该 alloca 未取址、循环内未写）。
  常量**不搬**（搬了 `add eax,1` 会退化成槽读），但视为不变量。
- 安全检查：def 的全部使用都必须在循环内（循环一次都不执行时，外部不会读到未定义值）。
- 搬法：从链上摘下，插到 preheader 终止符之前，同时维护 `prv[]`。

外提对 b_sort 是有效的：内层循环头 `mov ecx,[..]; mov eax,0x12b; sub eax,r10d` 三条变两条，
`299-i` 只在每个外层迭代算一次。指令数也是这么走的。

### (2) 块内存储转发（`src/fwd.zig`，约 170 行）

`int j = i;` 之后同块再读 `j`，现在会生成 `mov [rbp-x],eax` + `movsxd rcx,[rbp-x]` 这一对。
fwd 在同一基本块内把"store 到未取址 alloca + 之后 load 同一 alloca"直接改写成使用被存的值，
并删掉死掉的 load。限制三条：同块、中间无 call、store 与 load 的 IR 类型必须相同（不吃隐式宽度）。
直线上真的有效：`a=7; b=a+3; c=b*2; d=c-a;` 四个局部变量，整程序 2009 → 2005 条指令。

### (3) 实测：四个变体交替跑（同一会话、round-robin、8 次/轮 × 3 轮，已扣 nop）

b_sort，`out-cmp/ab_sort.ps1`：

| 变体 | 静态指令 | min | avg | max |
|---|---|---|---|---|
| base（`--no-licm --no-fwd`） | 2076 | 76.6 | 79.9 | 86.1 |
| licm（`--no-fwd`） | 2083 | 78.2 | 81.6 | 88.1 |
| fwd（`--no-licm`） | 2077 | 74.8 | 79.0 | 86.1 |
| both | 2084 | 77.3 | 81.8 | 88.9 |

LICM 稳定 +1.7 ms（+2%），三轮同向；fwd −0.9 ms（−1%），在噪声内偏正。
**指令更少但更慢**，机制很清楚：外提后的不变量必须落一个帧槽，循环头从
`mov eax,0x12b / sub eax,r10d`（2 条 ALU，0 次访存）变成 `mov ecx,[rbp-0xf0]`（1 条，1 次访存）。
比起省下的 1 条 ALU，多出来的 L1 命中延迟更贵。

这和 gbase（8.18）是同一个教训的第二次出现：**槽式 IR 上所有"减少运算次数"的优化，都在偷偷把
计算搬进内存**。只要值不能跨块驻留寄存器，P4 的任何形态都拿不到真收益。

### (4) 处理与默认值

- LICM **默认关闭**，`--licm` 显式打开（`--no-licm` 保留为兼容写法）。
- fwd **默认开启**，`--no-fwd` 关闭；它对热循环无影响，但直线代码少 4 条/这种片段，零风险。
- 顺带修掉一个协作 bug：fwd 删掉死 load 后 `f.ninst` 里留了空洞，LICM 的 `outside_use`
  遍历平铺数组时 `bof[i] == NO_BLOCK` 越界 panic（`gcd` 用例 `index out of bounds: 4294967295`）。
  现在遍历前先跳过已被摘下的指令。

### (5) 内嵌 runtime TU 上的 LICM：已知会坏，暂不启用

对 runtime 也开 LICM 时 22/91 个 e2e 用例的浮点输出丢失（`printf("%.2f")` 打印空白），
根因在 runtime 的指针型循环里，具体是哪个 alloca 被误判不变量还没定位。现在 `compileText`
走独立开关 `runtime_enabled`（默认 false，`--licm-runtime` 打开），用户 TU 不受影响。
浮点路径的 `char buf[512] / char body[512]` 都是取址的局部数组，理论上被 `at[]` 挡住了；
最小复现 `printf("%.2f %d\n", s, i)` 在 runtime 关闭 LICM 时输出正确的 `4.50 3`。

### (6) 当前横评（默认配置：fwd 开、LICM 关，各 6 次、已扣 nop）

| 基准 | zsc | goc -O2 | 比 goc | 体积 |
|---|---|---|---|---|
| b_loop | 60.3 | 135.1 | **0.45×** | 11.5 KB |
| b_loopv | 89.9 | 135.3 | **0.66×** | 11.5 KB |
| b_fib | 33.2 | 44.9 | **0.74×** | 11.5 KB |
| b_sort | 87.2 | 111.6 | **0.78×** | 13.5 KB |

b_loop 的 0.45 不能当趋势读：29 字节的热循环对落点极敏感，同一份代码跨会话在 40–80 ms 之间跳
（8.18 已记录 1.6× 落点彩票）。b_sort 87.2 与上一节 85.1 的差也在该噪声内。

**关卡（全绿）**：`cmp_flow.py` `ALL MATCH (0 skipped)`、`e2e.ps1` 91/0、`e2e.ps1 -Separate` 91/0。
新增开关：`--licm` / `--no-licm` / `--licm-runtime`、`--no-fwd`。

### (7) 下一步：P4 剩下的部分必须先有 mem2reg

b_sort 内层每轮的访存账已经是明账：`j` 这一轮存一次读四次（`mov [rbp-0x108],eax` 之后
`movsxd rcx,[rbp-0x108]` 出现在循环尾和下一轮头部），`i` 在外层不动的次数也一样。
IVS（`j*4` 强度削弱）能省一条 `movsxd`+`lea`，但只要被削弱的归纳变量本身还在槽里，
省下来的就又变成一次槽读写——和这一节的 LICM 同构。

所以 P4 的正确顺序是 **mem2reg（给 IR 加 phi，值跨块驻留寄存器）→ 再 IVS / 外提 / 展开**。
mem2reg 是这一轮之前所有"负优化"的共同解药，也是 gbase、对齐、LICM 三次失败反复指向的同一处。
它是结构性改动（要建支配树、支配边界、插 phi、改 x64 的寄存器分配假设），单独排一轮做。

---

## 8.20 值驻留寄存器第一刀：`%v = load A` 直接命名 A 的寄存器（vloc）——**b_sort −20%**

8.19 的结论是"槽式 IR 上任何外提都只是把计算搬进内存，解药是 mem2reg"。这一轮先做 mem2reg 里
最便宜、收益最直接的一片：**提升到寄存器的局部变量，它的 `load` 结果就不再需要走槽**。

### (1) 之前的浪费

`x64` 已经把 i32 标量局部变量提升进 callee-saved（`prepLocals`，池子 `r12/r13/r14/r15/rbx/rsi/rdi`），
b_sort 的 `i`、`j`、`t`、`reps` 都在寄存器里。但每次读它们仍然要：

```
mov  eax, r13d              ; 读局部变量（寄存器 → eax）
mov  [rbp - 0x108], eax     ; load 结果落自己的槽
...
movsxd rcx, [rbp - 0x108]   ; 读者再从槽读回来（store-forwarding 延迟 ~5 周期）
```

内层循环 15 条里有 3 条是这个往返，而且它压在地址计算的关键路径上。

### (2) 做法（`x64.zig`：`vloc` 表，`prepLocals` 第 4 步）

`prepLocals` 在发完寄存器之后再扫一遍：当

- `%v = load A`，且 A 被提升（`locOf(A) != null`）、`ty == .i32`；
- `%v` **只有一个使用者**，且与 load 同块；
- 该使用是"能直接命名操作数寄存器"的形态（整数二元运算、`gep` 索引、`store` 值、`brcond`、`ret`）；
- 从 load 到该使用之间**没有对 A 的 store**（否则寄存器里已经不是当时的值）；

就记 `vloc[v] = 寄存器号+1`。之后 `vload()` 与 `movIdx()` 读到这个值直接发
`mov ecx, r13d` / `movsxd rcx, r13d`，不再访存。默认开启，`--no-vloc` 可关。

### (3) 踩到的坑：不能连 load 本身一起删

第一版为了再省 2 条，把 vloc 命中的 `.load` 整个不发射（槽里就不写了）。e2e 立刻挂 6 例
（`arrparam / extarr / multidim / ptrmulti / ptrstruct / uchararr`，全是数组/指针，表现为访问违例或错值）：
`gep` 有**两条发射路径**——被消费者折叠时走 `movIdx`，独立发射时直接 `movsxd rcx, [rbp-x]` 读槽，
后者没被补丁，于是读到一个从未写过的槽。

修法：槽照写（保证任何未补丁的读法都正确），只让**能命名寄存器的读者**改读寄存器。
代价是每个这样的 load 仍留一条死 store，收益却几乎全在（见下），因为它消掉的是
store→load forwarding 的往返延迟，而不是那一条存储指令。

### (4) 实测

b_sort，同会话交替、8 次/轮 × 4 轮、已扣 nop（`out-cmp/ab_sort2.ps1`）：

| 变体 | 静态指令 | min | avg | max |
|---|---|---|---|---|
| `--no-vloc` | 2077 | 76.9 | 80.3 | 88.5 |
| vloc（默认） | 2063 | 59.4 | **65.0** | 72.0 |

四件套（各 6 次、扣 nop、同一会话）：

| 基准 | `--no-vloc` | vloc | 变化 | goc -O2 | 比 goc |
|---|---|---|---|---|---|
| b_loop | 52.9 | 51.9 | — | 135.3 | 0.38× |
| b_loopv | 92.5 | 94.4 | — | 138.0 | 0.68× |
| b_fib | 37.3 | 36.9 | — | 45.3 | 0.82× |
| b_sort | 90.9 | **72.5** | **−20%** | 109.4 | **0.66×（原 0.83×）** |

b_sort 对 gcc 也从 1.88× 收到 **1.60×**（gcc 45.2 ms）。另外三项中性，说明改动只作用在
"局部变量被反复读"的形态上，没有副作用。体积不变（b_sort 13.5 KB）。

**关卡（全绿）**：`cmp_flow` ALL MATCH (0 skipped)、`e2e` 91/0、`e2e -Separate` 91/0。
新增开关：`--no-vloc`。

### (5) 内层循环现在的样子

```
.L0_x:  mov  r10d, r12d        ; i
        mov  eax, 0x12b
        sub  eax, r10d         ; 299-i
        mov  ecx, eax
        cmp  r13d, ecx         ; j < 299-i
        jge  exit
        mov  eax, r13d         ; j
        add  eax, 1
        movsxd rcx, eax
        lea  rdx, [rip+A]
        mov  r10d, [rdx+rcx*4] ; a[j+1]
        movsxd rcx, r13d       ; ← 原 movsxd rcx,[rbp-0x108]
        lea  rax, [rip+A]
        mov  eax, [rax+rcx*4]  ; a[j]
        cmp  eax, r10d
        jg   swap
```

剩下的冗余很具体，也是下一轮的三件小事：① 同一个全局基址两次 `lea`（`rdx`/`rax`）——需要
块内基址 CSE；② `mov ecx, eax` 紧跟 `cmp`，可折成 `cmp r13d, eax`；③ 循环头的 `299-i`
每个外层只算一次即可（8.19 的 LICM 做过，但它是负优化，因为外提的值落槽；现在有了 vloc，
外提后的值可以被 `cmp` 直接命名，LICM 值得重测一次）。

## 8.21 `i+1` 折进位移 + `movIdx` 直接命名提升局部变量——b_sort 落到 ~62 ms，`vloc` 退居 opt-in

8.20 结尾列了内层循环剩下的三处冗余：同一个全局基址两次 `lea`、`mov ecx,eax` 紧跟 `cmp`、
`299-i` 每个外层只算一次。这一轮动手前先发现**第四处、也是最大的一处**：`a[j+1]` 的 `j+1`
是独立算出来的（`add eax,1` + `movsxd rcx,eax`），而它完全可以折进寻址位移。

### (1) 做法 A：`gep` 的 `i + const` 折成 `disp`（`x64.zig` `prepGepFold`）

`%b = add/sub %i, C`（`%b` 单使用、`i32`、元素尺寸 1/2/4/8）时，令
`idx = i`、`disp = ±C * scale`：`a[j+1]` 直接变成 `[base + rcx*4 + 4]`，`add` 与随后的
`movsxd` 一起消失。开关 `--no-idx-disp`（默认开）。

同时补了一个**既存缺陷**：三条带索引的内存操作数发射路径（`emitLoadBody`、`.load`、`.store`）
在拼 `[base + rcx*scale]` 时都**丢掉了 `fd.disp`**，位移只在"纯位移"分支里才有。
新加 `idxMem()` 统一拼 `[base + rcx*scale ± disp]`，三处共用。

### (2) 踩坑：`movIdx` 读的槽可能从来没写过（e2e 挂 5 例）

折完之后 e2e 立刻挂 5 例：`fconverts / fedge / fformat / fround / strcopy`
（`fround` 直接访问违例，`strcopy` 少打一个字符，浮点格式化多/少最后一位）。
`--no-idx-disp` 全绿，确认是新折叠的锅。

根因：`movIdx` 是**从帧槽**读索引值的，而折进来的 `i` 常常是"单使用的 `load`"——
这种 load 会被 `prepInline` 整个内联掉（不发射、不写槽），或者被本 pass 早先的
`skip[]` 标记掉，于是 `movIdx` 读到的是**上一个写这个槽的值**（往往是 0）。`strcopy`
里 `dst[i-1]` 变成 `dst[-1]` 就是这么来的。

修法两层：
- 折叠时要求 `!skip[id.a]`，并把 `uses[id.a]` 抬到 2，逼它的生产者把值落槽、不被内联；
- 更根本的一层见 (3)。

### (3) 做法 B：`movIdx` 直接命名提升局部变量的寄存器（本轮真正的收益）

`movIdx` 原本只在 `vloc[]` 命中时才读寄存器。这一轮把它放宽成：只要索引值形如
`%i = load A`、且 `A` 已被提升进 callee-saved（`promotedLoadReg`），就直接
`movsxd rcx, r13d`，**不再看 `vloc` 表**。

这条比 vloc 更准：`a[i]` / `a[i+1]` 的索引永远是"load 一个局部变量"这个形状，
而且它连带解决了 (2)——即使 load 被内联、槽里是旧值，索引也照样正确。
8.20 里 vloc 的 −18% 其实就是这条的效果；现在它成了常开的基本行为。

### (4) 实测：2×2 因子（`out-cmp/ab_fold.ps1`）

b_sort，同会话交替、8 次/轮 × 4 轮、已扣 nop：

| 变体 | 静态指令 | min | avg | max |
|---|---|---|---|---|
| plain（`--no-vloc --no-idx-disp`） | 2068 | 58.2 | 61.7 | 69.1 |
| field（`--no-vloc`，默认） | 2056 | 61.1 | 63.7 | 69.9 |
| vloc（`--vloc --no-idx-disp`） | 2063 | 55.8 | 59.9 | 69.5 |
| both（`--vloc`） | 2051 | 62.0 | 65.7 | 72.2 |

四个变体在 **60–66 ms** 内互相交错，min 差 6 ms、max 差 3 ms——已经落进 29 字节循环的
落点噪声（8.18 实测 1.6× 摆幅）里，**分辨不出真假**。能确定的是这一轮的净效果：
8.20 的 65.0（vloc）/ 80.3（no-vloc） → 现在全场 60–66，no-vloc 那条从 80 掉到 62（−23%）。

### (5) 四件套（各 6 次、扣 nop、同会话交替两遍）

| 基准 | field（默认） | vloc-only | goc -O2 | 比 goc |
|---|---|---|---|---|
| b_loop | 51.0 / 58.6 | 62.5 / 60.0 | 135–139 | 0.38–0.43× |
| b_loopv | 92.4 / 92.0 | 93.2 / 89.8 | 135–141 | 0.64–0.69× |
| b_fib | 35.8 / 35.6 | 36.6 / 34.4 | 45 | 0.77–0.81× |
| b_sort | 69.9 / 69.0 | 70.1 / 69.0 | 110 | 0.63–0.64× |

（`zb_goc_bench.ps1` 这条链上 b_sort 稳定在 ~69 ms，比 `ab_fold.ps1` 的 ~62 ms 高 8%，
两个脚本各自的 nop 基线和启动方式不同，只用来看比值与趋势，不与 ab_fold 的绝对值混用。）

b_loop 是唯一能分出胜负的一项（field 51–58 vs vloc-only 60–62），其余三项两遍都在噪声内。

### (6) 结论与默认值

- 默认保持 **`idx-disp` 开、`vloc` 关**：索引折叠稳定少 12 条静态指令、b_loop 不退化；
  vloc 的收益已被 (3) 的窄化寄存器命名吸收，留着只是多一次代码落点重排（`--vloc` 可开）。
- 8.19 的 LICM 重测（2×2，`ab_fact.ps1`）：`plain 77.5 / vloc 63.3 / licm 80.1 / both 63.6 ms`
  ⇒ **即便有 vloc，LICM 也只值 +0.3 ms**，"有了 vloc 后 LICM 值得做"的假设被证伪，继续默认关。
- 内层循环现在是（`--no-idx-disp` 时多 `add eax,1` / `movsxd rcx,eax` 两步）：

```
        mov  eax, r13d
        movsxd rcx, r13d       ; j（提升局部变量，直接读寄存器）
        lea  rdx, [rip+A]
        mov  r10d, [rdx+rcx*4+4] ; a[j+1]
        movsxd rcx, r13d
        lea  rax, [rip+A]
        mov  eax, [rax+rcx*4]  ; a[j]
        cmp  eax, r10d
        jg   swap
```

剩下两处仍在：① 同一个全局基址两次 `lea`（`rdx`/`rax`）；② `mov ecx,eax` 紧跟 `cmp`
（循环头那一对）。③ 的 `299-i` 已被 LICM 实验否掉，不再尝试。

### (7) 关卡

`cmp_flow` ALL MATCH (0 skipped)、`e2e` 91/0、`e2e -Separate` 91/0（`out_f6_*.txt`）。
体积不变：b_loop/b_loopv/b_fib 11.5 KB，b_sort 13 KB。

## 8.22 循环头 `cmp` 吃上一条的 eax、常量比较变立即数——**内层循环 10 → 8 条，但速度已进噪声底**

8.21 结尾剩下的两处冗余：① 同基址两次 `lea`；② `mov ecx,eax` 紧跟 `cmp`。这一轮做掉 ②
和一处伴随的死代码，① 留给 mem2reg 之后再说。

### (1) `cmp` 直接用上一条指令留在 eax 里的结果

`%c = slt %j, %t`（`%t = sub 299, %i`）以前是：`%t` 自己发射一次落槽 → `vload("ecx")` 再从槽里
搬到 ecx → `cmp r13d, ecx`。在 `emitBin` 的"比较可以直接命名提升局部变量寄存器"那条分支里加一层：

- `%t` 的定义指令就是**紧邻的上一条** IR（`defs[b] == ii - 1`）、未被 `skip`、`dl` 未命中；
- 它的 `src_ty != i64`，且 op 是整数二元运算或 `.load`（这两种一定把结果落在 eax）；

就直接 `cmp r13d, eax`，省掉 `mov ecx, eax`。

### (2) 踩坑：常量不走 eax，判断条件漏了它

第一版把 `%c = iconst 300` 也算作"上一条在 eax 里"。但常量被 peep 折成立即数，**根本不会写 eax**，
于是 `cmp r12d, eax` 拿到的是上一次循环残留的值——b_sort 编译出来的程序瞬间跑完、一行都不打印
（`exit=0`、stdout 空）。修法就是上面那条 op 白名单；顺手的好处是常量比较直接变成立即数
（`cmp r12d, 299`，这个形状以前会被 `mov ecx,eax` 挡住）。

### (3) 清掉只为折叠索引存在的死 `load`

`%i = load j` 常常只喂给几个 `gep`，而这些 `gep` 折叠后索引是从 j 的寄存器直读（`movIdx` +
`promotedLoadReg`），load 的 `mov eax, r13d` 就成了纯死代码（槽写已被 peep 的 DSE 干掉）。
新增 `dropFoldedIdxLoads`（`prepLocals` 之后跑）：若某个 `gep` 已折叠、且 `fd.idx == g.b`、
`g.b` 是提升局部变量的 load、`uses[g.b] == 1`，就把这个 load 标 `skip`。
b_sort 内层两条这样的 `mov eax,r13d` 去掉了一条（另一条被两个 `gep` 共用、`uses == 2`，暂留）。

### (4) 现在的内层循环（8 条 + 跳转，原 10 条）

```
.L0_10:                        ; j < 299 - i
        mov  r10d, r12d
        mov  eax, 299
        sub  eax, r10d
        cmp  r13d, eax         ; ← 原来这里是 mov ecx,eax / cmp r13d,ecx
        jge  .L0_12
.L0_11:
        mov  eax, r13d         ; 死代码（共用索引的 load，见 §3）
        movsxd rcx, r13d
        lea  rdx, [rip+A]
        mov  r10d, [rdx+rcx*4+4]
        movsxd rcx, r13d
        lea  rax, [rip+A]
        mov  eax, [rax+rcx*4]
        cmp  eax, r10d
        jg   .L0_13
```

### (5) 实测：四个变体的顺序已经不可信

b_sort，同会话交替、8 次/轮 × 4 轮、扣 nop（`out-cmp/ab_fold.ps1`）：

| 变体 | 静态指令 | min | avg | max |
|---|---|---|---|---|
| plain | 2066 | 56.8 | 60.2 | 68.0 |
| field（默认） | 2054 | 62.3 | 65.8 | 71.8 |
| vloc | 2061 | 62.1 | 64.5 | 71.0 |
| both | 2049 | 62.3 | 64.9 | 72.1 |

今天同一个 2×2 跑了三次，`field` 相对 `plain` 分别是 **−17 ms → +2 ms → +5.6 ms**，符号都翻了。
同一个二进制在四轮之内的 min–max 就能差 11 ms（±10%），而 `Measure-Runs` 是 5 ms 轮询、
b_sort 单次净耗时只有 60–70 ms——**这一层的分辨力已经用完了**。

四件套（默认配置，两遍，`zb_goc_bench.ps1`）：

| 基准 | zsc | goc -O2 | 比 goc | 体积 |
|---|---|---|---|---|
| b_loop | 60.3 / 56.0 | 141.0 / 146.3 | 0.38–0.43× | 11.5 KB |
| b_loopv | 91.8 / 96.3 | 141.0 / 138.6 | 0.65–0.69× | 11.5 KB |
| b_fib | 35.7 / 37.2 | 47.4 / 48.0 | 0.75–0.78× | 11.5 KB |
| b_sort | 70.8 / 70.8 | 112.5 / 112.3 | 0.63× | 13 KB |

### (6) 结论

- 循环形状确定性地变好了（10 → 8 条、静态指令 −12、常量比较立即数），但**测不出来**。
- 要在这条线继续往上推，得先把测量本身做硬：把 b_sort 单次拉到 ~300 ms（提高趟数）再测，
  否则所有 ±5% 以内的改动都是掷骰子。
- 结构性收益只剩 mem2reg（值不落槽），它同时能吃掉剩下的那条死 `mov` 和两次 `lea` 里的
  一次（基址 CSE 需要"值驻留在寄存器"的前提）。

### (7) 关卡

`cmp_flow` ALL MATCH (0 skipped)、`e2e` 91/0、`e2e -Separate` 91/0（`out_f7_*.txt`）。体积不变。

## 8.23 先把尺子做硬：b_sort 8×、1 ms 轮询、配对 A/B——**回头把 8.20/8.21 的 −20% 修正成 ±1.5%**

8.22 的结论是"改得对但测不出来"。这一轮不碰编译器，只修测量，然后用新尺子把之前的结论复核一遍。

### (1) 原来的三个毛病

| 毛病 | 后果 |
|---|---|
| `b_sort` 单次只有 60–70 ms | 进程启动 ~20 ms 与之同量级，抖动放大 |
| 退出码用 `Start-Sleep -Milliseconds 5` 轮询 | 每次测量自带 ±5 ms 量化 |
| 同一变体只在"轮内平均"，变体之间跨轮比较 | 频率/后台负载漂移被算进差异里 |

### (2) 三处改动

- `b_sort.c` 外层趟数 **2000 → 8000**，单次净耗时 ~250 ms；输出不变（`sort=301`，第 1 趟之后
  数组已有序，后续趟只比较不交换）。
- 两个计时脚本的轮询 5 ms → **1 ms**。
- 新增 `zig/out-cmp/ab_pair.ps1`：每轮把 4 个变体**连着测一遍**，逐轮求与基线的差，
  报 mean / min / 配对差值 / 标准误 / 95% 半宽。漂移在配对里抵消。

### (3) 用新尺子复核 `--no-idx-disp` 与 `--vloc`（16 轮 × 3 次/轮）

| 变体 | 静态指令 | mean | min | 相对 plain | 95% 半宽 |
|---|---|---|---|---|---|
| plain | 2066 | 256.6 | 251.6 | — | — |
| field（默认，idx-disp） | 2054 | 259.4 | 253.3 | **+2.9 ms（+1.1%）** | ±2.46 |
| vloc | 2061 | 258.7 | 253.1 | +2.1 ms（+0.8%） | ±2.61 |
| both | 2049 | 260.1 | 253.0 | **+3.5 ms（+1.4%）** | ±2.64 |

结论：**两个开关在 b_sort 上都是"慢 1% 左右"，而不是 8.20 记的 −20%、8.21 记的 −17%。**

### (4) 那些"−20%"是怎么来的

8.20 的 80.3 → 65.0、8.21 的 80 → 60，都是在 **70 ms 级、5 ms 轮询、跨轮比较**的条件下，
对一条 29 字节的内层循环做的对照。那条循环的落点（是否跨 32B 取指边界）能造成 1.6× 摆幅
（8.18 已实测），而每次改动都会挪动落点。也就是说：**当时测到的是"这次编译落点更好"，
不是"这个变换更好"。** 把工作量放大 8 倍、改成配对以后，真实效应只有 ±1.5%。

这不等于这些改动没用——它们确实让形状更接近常规后端（指令更少、常量比较成立即数、
索引直接读寄存器），只是**在 b_sort 这条负载上换不来速度**。是否继续保留，按代码形态和
其他负载决定，不再按 b_sort 的毫秒数决定。

### (5) 新基线（长版 b_sort，默认配置）

| 基准 | zsc | goc -O2 | 比 goc | gcc -O2 | 比 gcc |
|---|---|---|---|---|---|
| b_loop | 52–55 | 134.8 | 0.40× | 44.2 | 1.2× |
| b_loopv | 91.9 | 139.5 | 0.66× | — | — |
| b_fib | 37.0 | 48.2 | 0.76× | 4.2（常量折叠） | 8.7× |
| b_sort | 248–252 | 411.2 | 0.60× | 169.4 | 1.5× |

体积不变（11.5 / 11.5 / 11.5 / 13 KB）。本轮只动基准源和计时脚本，编译器未改；
e2e/flow 用的是 `zig/tests/` 下的用例，不经过 `bench/`，`out_f7_*` 的三关仍然有效。

### (6) 规矩

从这一节起：**任何 <5% 的改动都必须用 `ab_pair.ps1` 配对测，报 95% 半宽；只写"能分辨"的结论。**
单轮平均值、跨会话绝对值一律不作为证据。

## 8.24 四个基准全部拉到 1 秒以上

8.23 把 `b_sort` 拉到 250 ms 后，另外三个还是 37–92 ms——同一套"配对 + 1 ms 轮询"用在那三个上
依然会被进程基线（~23 ms）和落点抖动吃掉。这一节把四件套全部推到 **1 s 以上**，并且**输出的
三个编译器逐字节一致**。

### (1) 怎么拉长：不能简单放大循环上界

`b_loop` / `b_loopv` 的计数器是 `int`，200M × 20 就溢出 2^31；`b_fib` 只能按 1.618 的倍数跳档。
所以：

| 基准 | 改法 | 为什么不会被执行器优化掉 |
|---|---|---|
| `b_loop` | 外层 `r < 25` 重复，内层仍是 200M 次，累加进全局 `acc` | 每一趟都进 `acc`，且最终打印，删任何一趟都改结果 |
| `b_loopv` | 同上，外层上界是 `volatile int REPS = 13` | volatile 读让趟数在编译期不可知 |
| `b_fib` | `volatile int REPS = 47`，循环 47 次 `fib(34)` 累加 | 递归深度、调用形态与旧版完全一致，只重复 |
| `b_sort` | 趟数 8000 → 35000（输出仍 `sort=301`） | 第一趟后数组已有序，加趟只加比较 |

### (2) 冷启动 vs 背靠背

单次单跑（含冷启动）zsc 1.21–1.26 s；`Measure-Runs` 里一个 cmd 连跑 5 次的净耗时
**1.08–1.14 s**（后面这张表都用后者，它才是真正被用作证据的口径）。

### (3) 输出一致性（改基准后必须重新钉住的期望值）

| 基准 | 新期望输出 | zsc / gcc / goc |
|---|---|---|
| b_loop | `loop=-1139993344` | 三者一致 |
| b_loopv | `loopv=609794304` | 三者一致 |
| b_fib | `fib=268035689` | 三者一致 |
| b_sort | `sort=301`（未变） | 三者一致 |

### (4) 新基线（net，5 次/组，扣进程基线）

| 基准 | zsc | goc -O2 | vs goc | gcc -O2 | vs gcc |
|---|---|---|---|---|---|
| b_loop | 1088.6 | 3252.9 | **0.33×** | 450.4 | 2.4×（SIMD） |
| b_loopv | 1137.1 | 1610.5 | 0.71× | 698.0 | 1.63×（标量对等） |
| b_fib | 1077.7 | 1398.9 | 0.77× | 281.1 | 3.8× |
| b_sort | 1081.6 | 1761.2 | 0.61× | 738.2 | 1.5× |

**b_loop 的 2.4× 不是标量代码生成差距**：5e9 次迭代 450 ms ≈ 11 G iter/s，标量不可能，
gcc 把这个求和自动向量化了（`b_loopv` 因为上界 volatile 挡掉了向量化，1.63× 才是同口径）。
以后对外报"循环类"差距一律用 `b_loopv`，`b_loop` 只用来跑自家前后对比。

### (5) 1 秒之后，配对复核 `idx-disp` / `vloc` 的结论

12 轮 × 3 次（单轮 ~1.1 s × 4 变体）：

| 变体 | 指令 | mean | 相对 plain | 95% 半宽 |
|---|---|---|---|---|
| plain | 2066 | 1098.0 | — | — |
| field | 2054 | 1091.6 | **−0.6%** | ±1.1% |
| vloc | 2061 | 1105.3 | **+0.7%** | ±1.5% |
| both | 2049 | 1099.8 | **+0.2%** | ±1.2% |

8.23 记的是 +0.8% / +1.1% / +1.4%（都"略慢"），现在符号翻了、量级也回到零——**正确结论是
中性**：这两个变换在 b_sort 上既不赚也不亏。这也再次说明 8.20/8.21 的 −20% 是落点彩票。

### (6) 分辨率没变的那个坏消息

单次从 250 ms 拉到 1100 ms，绝对误差随之放大到 ±12 ms，**相对误差仍是 ~1%**——因为漂移
（频率、核心迁移、邻居负载）是随时间累积的，不是每次测量固定加一个常数。所以：

- 1 s 的收益是：定时器量化从 4%（5 ms / 250 ms 级）降到 0.09%，进程基线从 ~30% 降到 2%，
  **跨编译器的比值**终于可信；
- 但要分辨 0.5% 的自家前后差异，仍需把轮数从 12 提到 ~40（半宽 ∝ 1/√n）。

### (7) 规矩（在 8.23 基础上加一条）

- 任何 <5% 的改动必须 `ab_pair.ps1` 配对测并报 95% 半宽；
- **基准单次耗时必须 ≥1 s**；新增基准先过这一步，否则不进对照表。

## 8.25 内层瘦身：两条新变换都是中性，外加一次 LICM 正确性事故

### (1) 这一轮加的两个变换

| 开关 | 默认 | 做什么 |
|---|---|---|
| `--no-rip-mem` | 开 | 无索引的全局/外部符号访问直接发 `[rip + sym ± disp]`，省掉 `lea base,...` |
| `--no-acc-reuse` | 开 | 相邻两条 `a[j]` / `a[j+1]`（同基址、同索引源寄存器、其间无发射）复用上一条留下的 `rdx`/`rcx`，省掉 `movsxd` + `lea` |

b_sort 内层：11 条 40 字节 → **9 条 30 字节**（`movsxd rcx`、第二条 `lea` 消失）。
全程序 2062 → 2054 条指令。三道关卡全绿（`ALL MATCH` / 91 passed / 91 passed）。

### (2) 先看一个"−23%"的假信号

`ab_flag.ps1` 配对 8 轮（每轮两次各 3 遍），开 vs 关：

| 变体 | 参数 | mean |
|---|---|---|
| A | 默认（两者都开） | 1088.6 |
| B | `--no-acc-reuse` | 1415.9 |

差 −327 ms / **−23%**，se 2.5。但 A 与改前基线（1081–1098）持平、B 反而比基线慢 30%，
方向与"少两条指令"的预期相反——按 8.23 的规矩必须查。

**三路对照**（同一 cmd 背靠背，3 遍/组）：

| 变体 | 参数 | net |
|---|---|---|
| A | 默认 | 1114.7 |
| B | `--no-acc-reuse` | 1424.9 |
| C | `--no-acc-reuse --no-rip-mem`（= 改前行为） | **1108.5** |

关键：**C 才是改前的代码**，它和 A 一样快。所以真实结论是 **A vs C = +0.6%（噪声内），中性**；
B 的 1425 ms 是"只关一半"这个特定二进制落点不好。

**落点证据**：把 `--align` 从 0（关）到 7 全扫一遍，每档 2 遍：

| | align0 | 1 | 2 | 3 | 4 | 5 | 6 | 7 | min |
|---|---|---|---|---|---|---|---|---|---|
| A | 1144 | 1154 | 1136 | 1128 | 1126 | 1131 | 1135 | 1144 | **1126** |
| B | 1478 | 1465 | 1473 | 1471 | 1470 | 1464 | 1463 | 1469 | **1463** |

A 与 B 的热点循环是**同一段 13 条指令**，只是起始地址差 13 字节（0x140001183 vs 0x140001176，
`cmp` 前的 `movsxd/lea` 位置不同）——耗时差 29%，且对 8 档对齐都不敏感。这就是 8.18 记过的
落点效应，跟指令数无关。

结论：`directMem` / `accReuse` 都保留（代码更小、形式更正规），但**不记性能收益**。

### (3) 事故：`--licm` 会算错，而 b_sort 抓不住

排查中发现 8.19–8.22 依赖的 `--licm` 一直是**错的**，只是没人用它对过答案。

复现器 `zig/out-cmp/t_sort2.c`（2 趟冒泡 + 权重校验和 `Σ (i+1)·a[i]`，置换敏感）：

| 编译器 | 输出 |
|---|---|
| zsc 默认 | `0 1 2 8999900` |
| gcc -O2 | `0 1 2 8999900` |
| zsc `--licm` | `0 3 4 8690109` ❌ |

**为什么一直没发现**：`b_sort.c` 的校验和是 `Σ a[i]`，**对置换不变**——排序结果错了也照样
打印 `sort=301`。三方对账（verify_bench.ps1）因此全绿。

**根因**（反汇编定位）：LICM 把 `%b = 299 - i` 提到内层 preheader，`emitBin` 里
`prev_in_eax` 只判 "def 索引 = use 索引 − 1"，跨块搬动之后这个条件仍然成立，于是循环头
`cmp r13d, eax` 复用了一个 eax——但循环体会把 eax 清掉，第二趟起比较的就是垃圾。

```
113b: mov  r10d,r12d      ; preheader: 299 - i
113e: mov  eax,0x12b
1144: sub  eax,r10d
1147: jmp  1155
1155: cmp  r13d,eax       ; 第一趟对
115e: mov  eax,r13d       ; 循环体把 eax 盖掉
...
11da: jmp  1155           ; 第二趟起比较的是垃圾
```

**修法**：`prev_in_eax` 增加"同块"条件 `e.blk[ins.b] == e.blk[ii]`。修完：

| 编译 | t_sort2 输出 | t_sortchk（3500 趟 + 有序性检查） |
|---|---|---|
| 默认 | `0 1 2 8999900` | `ok 1 300` |
| `--licm` | `0 1 2 8999900` ✅ | `ok 1 300` ✅ |

### (4) 修好之后：LICM 仍然不赚，而且更慢

| 基准 | 默认 | `--licm` |
|---|---|---|
| t_sortchk（3500 趟） | 154 ms | 188 ms（+22%） |
| b_sort（35000 趟） | 1113 ms | 1445 ms（+30%） |

原因如旧记录：提升出去的值只能落在 frame slot，循环头变成 `mov ecx,[rbp-x]` + `cmp`，
正好抵消省下的两条 ALU。**8.19 记的 "+2%" 作废**（那是在错误代码上量的），但方向对：
"提升到槽"必然不赚。`--licm` 保持默认关。

### (5) 当前基线（Release，5 次/组，同一 session）

| 基准 | zsc | goc -O2 | vs goc | gcc -O2 | vs gcc |
|---|---|---|---|---|---|
| b_loop | 1097.1 | 3256.2 | **0.34×** | 450.2 | 2.4×（SIMD） |
| b_loopv | 1121.5 | 1602.1 | 0.70× | — | — |
| b_fib | 1068.1 | 1494.3 | 0.71× | 278.8 | 3.8× |
| b_sort | 1066.3 | 1756.3 | **0.61×** | 711.4 | 1.5× |

b_sort 从 1081.6 → 1066.3（−1.4%，在 ±1% 分辨率边缘，只能算"没退步"）。

### (6) 下一步只剩一条路：跨迭代驻留寄存器

内层循环头现在的开销（每轮）：

```
mov  r10d,r12d      ; 拷 i
mov  eax,299
sub  eax,r10d       ; 299 - i
cmp  r13d,eax       ; j < 299-i
```

gcc 是 `add rax,4 / cmp rax,r10 / jne` 三条（指针步进）。要追平只有两条路，且都需要
"跨迭代驻留寄存器"：

1. LICM 把 `299-i` 提升**到池寄存器**（而不是槽），并在循环区间内把这个寄存器从空闲池摘掉；
2. 或者做指针归纳变量：`p = &a[j]`、`e = &a[299-i]`，循环体里 `add p,4 / cmp p,e`。

现在的 IR 是"每个值一个帧槽"，两者都落不了地——这正是 mem2reg（或等价的"值驻留"）
要解决的事。**别再在"少一条指令"上打转**：本轮已经证明 2 条指令的差别被落点噪声完全淹没。

### (7) 新增工具

- `zig/tools/ab_flag.ps1`（原 `zig/out-cmp/`，已随版本控制移到 `tools/`）：两变体配对（`-ArgsA/-ArgsB/-Src/-Runs/-Rounds`），报 se 与 95% 半宽；产物落到 `-Work`（默认 `zig/out-cmp`，已忽略）；
- `zig/out-cmp/combo.ps1`：一组参数组合逐个测（`-Combos 'a;b;c'`），带 nop 基线；
- `zig/out-cmp/placement_sweep.ps1`：`--align 0..7` 全扫取 min，用来分离落点噪声；
- `zig/out-cmp/three_way.ps1`：默认 / 只关一半 / 全关 三路对照；
- `bench/zb_goc_bench.ps1`、`bench/zb_backend_bench.ps1` 增加 `-Zsc <path>`（原来硬编码 Debug 版，
  用它测速会拿到旧二进制的数——本轮就是这么发现 b_sort 有两个"基线"的）。

## 8.26 把 `299 - i` 重写成 `(j + i) < 299`：形状对了，毫秒数没动

### (1) 做了什么

新增 IR 遍 `src/reassoc.zig`（`--no-reassoc` 关闭，默认开）：把

```
%b = sub C, %x       ; C 是 iconst
%c = slt %y, %b
```

改成 `%b = add %y, %x` + `%c = slt %b, C`。条件：`%b` 只有一个读者（就是这个比较）、
两者同块、`%y != %x`。另外在 `emitBin` 里补一刀：右操作数若是"提升局部变量的 `load`"，
直接点它的寄存器（`add eax, r12d`），不再 `mov r10d, r12d` 中转（`--no-promoted-b` 关闭）。

b_sort 内层循环头：

```
改前: mov r10d,r12d / mov eax,299 / sub eax,r10d / cmp r13d,eax     (4 条)
改后: mov eax,r13d  / add eax,r12d / cmp eax,299                    (3 条)
```

三道关卡全绿；`t_sort2.c`（置换敏感指纹）与 `t_sortchk.c`（有序性检查）结果与 gcc 一致。

### (2) 配对结果：中性

`ab_flag.ps1`，8 轮 × 3 遍，同一份源码：

| 对照 | A mean | B mean | Δ | 95% 半宽 |
|---|---|---|---|---|
| 重结合开 vs 关 | 1074.1 | 1072.5 | +1.6 ms（+0.2%） | ±4.3 |
| promoted-b 开 vs 关 | 1071.6 | 1070.4 | +1.1 ms（+0.1%） | ±3.5 |
| 两个都开 vs 两个都关（4 条 vs 3 条） | 1071.7 | 1065.6 | +6.1 ms（+0.6%） | ±7.0 |

**结论：b_sort 内层根本不是前端/指令数受限**。把循环头的 4 条压成 3 条、把 `sub` 换成
`add`，在这个循环里一分钱都不值。之前 8.20–8.22 那几轮"少一条指令 = 快 15%"的记录，
除了落点因素，还有一层是"本来就量不出来"。

### (3) 那 1.5× 的差距在哪

把内层按块摊开（`zsc -S b_sort.c`，循环体 = 4 个块）：

```
.L_hdr:  mov eax,r13d / add eax,r12d / cmp eax,299 / jge .L_exit
.L_body: mov eax,r13d / movsxd rcx,r13d / lea rdx,[rip+8]
         mov r10d,[rdx+rcx*4+4] / mov eax,[rdx+rcx*4] / cmp eax,r10d
         jg .L_swap
         jmp .L_latch        <-- 无条件跳
.L_swap: ...（3 条地址计算 + 2 条 store）
.L_latch: add r13d,1
          jmp .L_hdr         <-- 无条件跳
```

gcc 的同段是**指针步进 + 单条回边**：`mov edx,[rax] / mov ecx,[rax+4] / cmp / jle`，
`add rax,4 / cmp rax,r10 / jne .L5`，交换块直接落在 fall-through 后面。

也就是说差距不在"指令条数"，而在**每轮两个 taken 跳转 + 索引寻址（movsxd + lea）**。
这两件事都需要块级布局（让热后继 fall-through）和指针归纳变量，属于 mem2reg 之后的活。

### (4) 当前基线（Release，5 次/组，同一 session）

| 基准 | zsc | goc -O2 | vs goc | gcc -O2 | vs gcc |
|---|---|---|---|---|---|
| b_loop | 1076.5 | 3236.7 | **0.33×** | 451.7 | 2.4×（SIMD） |
| b_loopv | 1127.5 | 1594.0 | 0.71× | — | — |
| b_fib | 1074.6 | 1485.7 | 0.72× | 284.4 | 3.8× |
| b_sort | 1059.1 | 1740.9 | **0.61×** | 710.6 | 1.5× |

### (5) 排期修正（重要）

从现在起，b_sort 上**不再接受"少 N 条指令"作为优化理由**。这条循环已经是访存 + 分支
受限；要让数字动，只有三条：

1. **块布局**：热后继 fall-through，把每轮的两个 `jmp` 干掉（预期最大，先做这个）；
2. **指针归纳变量**：`p = &a[j]`、`e = &a[299-i]`，去掉 `movsxd`+`lea`（需要循环携带寄存器）；
3. **mem2reg**：前两条的前提。

新增开关：`--no-reassoc`、`--no-promoted-b`；新增源码 `src/reassoc.zig`。

---

## 8.27 块布局（P4 第二刀）：b_sort 追平 gcc，b_loopv 从 1.6× 到 1.2×

### (1) 改了什么

`src/x64.zig` 新增 `blockOrder()`：`emitProgram` 不再按 IR 顺序发块，而是沿一条"轨迹"发，
让每个条件块的热后继紧跟在后面，另一个后继靠单条条件跳转到达。

启发式（无 profile 数据）：

1. **循环头**走 `then` 后继（循环体每轮跑，出口只跑一次）；
2. **其它块**走 `else` 后继（`if (...) { ... }` 之后的续块）；
3. 两个后继都已发过，就从最小的未发块开新轨迹。

配套的跳转消除**早就有**：`peep.zig` 的 `layoutPass` 会把 `jcc L1 / jmp L2 / L1:` 折成
`j!cc L2`，并把"目标是下一个标签"的 `jmp` 直接删掉。以前它拿不到素材——IR 顺序把
循环出口排在循环体后面，所以 `jg swap` 后面那条跳过 latch 的 `jmp` 谁也没法删。

开关：`--no-layout`（回到 IR 顺序）。

### (2) 内层循环的前后对照

```
改前（IR 顺序）                          改后（块布局）
.L_hdr:  cmp / jge .L_exit               .L_hdr:  cmp / jge .L_exit
.L_body: ... cmp eax,r10d                .L_body: ... cmp eax,r10d
         jg .L_swap                               jg .L_swap
         jmp .L_latch     <-- 每轮 taken      .L_latch: add r13d,1
.L_swap: ...                                     jmp .L_hdr   <-- 回边
.L_latch: add r13d,1
          jmp .L_hdr      <-- 回边
```

每轮 taken 跳转从 2 条降到 1 条（与 gcc 同构），`b_sort.exe` 的 `jmp` 总数 8 → 5、
`jcc` 13 → 10，代码 5380 → 5342 字节（.s 文本）。

### (3) 配对测量（ab_flag.ps1，3 次/组 × 10 轮，交替）

| 基准 | 默认（布局） | `--no-layout` | 差 | 95% 半宽 |
|---|---|---|---|---|
| b_sort | **741.0 ms** | 1071.8 ms | **−30.9%** | ±2.8 ms |
| b_loopv | **876.7 ms** | 1133.5 ms | **−22.7%** | ±3.5 ms |
| b_fib | 1061.7 ms | 1072.3 ms | −1.0% | ±3.3 ms |

b_sort / b_loopv 的收益比 §8.25–8.26 那四个"中性"改动加起来还大一个量级，
而且**可复现**（10 轮每轮同号，不是落点彩票）：这三条对比的每轮差值都在
−330±5 ms / −256±6 ms / −10.6±1 ms 的量级内。

### (4) 对 gcc -O2 与 goc -O2（Release，5 次/组，同一 session）

| 基准 | zsc | gcc -O2 | vs gcc | goc -O2 | vs goc | 体积 zsc/gcc/goc |
|---|---|---|---|---|---|---|
| b_loop | 1074.8 | 451.6 | 2.4×（SIMD 差） | 3229.8 | **0.33×** | 11 / 37.3 / 6 KB |
| b_loopv | **866.4** | 721.2 | **1.20×** | 1600.1 | **0.54×** | 11 / 37.4 / 6 KB |
| b_fib | 1060.0 | 286.1 | 3.7× | 1489.8 | 0.71× | 11 / 38.4 / 6 KB |
| b_sort | **729.8** | 711.2 | **1.03×** | 1742.3 | **0.42×** | 13 / 37.3 / 6.5 KB |

§8.26(5) 定的第一目标——"b_sort 追平 gcc"——已达成（1.03×）。
scalar 循环基准 b_loopv 也从 1.63× 压到 1.20×。四个基准全部快于 goc（0.33–0.71×），
体积仍是 gcc 的 1/3 左右。

### (5) 三条关卡

`cmp_flow` 111 例 `ALL MATCH (0 skipped)`；`e2e.ps1` 91/0；`e2e.ps1 -Separate` 91/0。
本轮二进制（Release）全绿。块重排只改发射顺序、不改标号语义，风险面集中在
"块末尾没有终结指令时会顺落到下一个块"——现有 IR 每个块都有 `br/brcond/ret`，未触发。

### (6) 下一个目标

- **b_fib 3.7×** 现在是最大短板：纯递归，差距在调用约定（每次调用 6 条现场保存 + 
  帧 8 字节/值）。这条要动 prologue/epilogue 与调用者保存寄存器分配，不是块布局能救的。
- **b_sort / b_loopv 的剩余 1.0–1.2×** 在 `movsxd + lea`（索引寻址）上：
  指针归纳变量需要循环携带寄存器，仍然卡在 mem2reg。

---

## 8.28 先把 fib 的口径修对：3.7× 是 gcc 的算法变换，不是我们的调用约定

§8.27(6) 把 b_fib 的 3.7× 记成"最大短板、差距在调用约定"。这一条是错的，先纠正。

### (1) 事实

`gcc -O2` 的 `b_fib.exe` 里 `fib` **只有 2 个 `call fib` 点**，但汇编是

```
andl $-2, %edx ; subl %edx, %r15d ; ... ; xorl %r14d, %r14d
```

这不是朴素双递归的形状——gcc 把其中一条递归折成了循环（一半的调用被换成迭代）。
用 537M 次调用反算它 311 ms 的耗时是 **0.58 ns/次 ≈ 2.4 个周期**，`call`+`ret` 本身就
要 4–5 个周期，物理上不可能。所以 **311 ms 那个数字不是同一个算法的耗时**。

### (2) 找个同算法的 gcc 基线

| gcc 写法 | `call fib` 点数 | 耗时 | 说明 |
|---|---|---|---|
| `-O2` | 2 | 311.3 ms | 双递归被折成循环（+IPA 常量传播） |
| `-O2 -fno-optimize-sibling-calls` | 15 | 31.8 ms | 反而把整棵递归**常量折叠**了 |
| `-O2 -fno-optimize-sibling-calls -fno-tree-tail-merge -fno-inline` | 3 | **976.3 ms** | 真·朴素递归，可作基线 |

**同场（同一 session，`out-cmp\time_exe.ps1`，5 次/组）：**

| 版本 | 耗时 | 每次调用 |
|---|---|---|
| zsc 默认 | 1,107.1 ms | 2.06 ns |
| zsc `--peep-dead-mov` | 1,085.9 ms | 2.02 ns |
| gcc -O2（朴素递归基线） | 976.3 ms | 1.82 ns |
| gcc -O2（变换后） | 311.3 ms | — 不同算法 |

**结论：fib 的真实差距是 1.13×，不是 3.7×。** 和 b_sort 一样，这条已经不是短板；
对外报 fib 一律用"gcc 朴素递归基线 976 ms"，并注明 `-O2` 的 311 ms 是算法变换。
体积 11.0 KB vs 37.4 KB。

### (3) `--align=N` 从加进来那天起就是空操作（真 bug，已修）

`x64.no_align` 默认 `true`，而 `--align=N` 只写了 `align_loops`，没清 `no_align`：

```zig
} else if (std.mem.startsWith(u8, a, "--align=")) {
    x64.align_loops = ...;      // 就这一行
```

⇒ **8.18 那句"循环头 16 B 对齐再慢 1.9×"、以及之后所有 `--align` 扫描（含
`placement_sweep.ps1` 的 8 档全扫）测的都是"没对齐"。** 现已补 `x64.no_align = false`，
`--align=N` 真的会出 `.p2align`（`b_loop.c --align=4` 现在有 2 处 `.p2align 4`）。

### (4) 对齐真的打开之后：还是彩票，而且更贵

`b_loopv` 的内层循环体（`imul r10d,r12d,3`）在三个二进制里的落点与实际耗时：

| 变体 | 循环体地址 | mod 16 | mod 32 | 耗时 |
|---|---|---|---|---|
| 默认（对齐前） | 0x1400010A8 | 8 | 8 | **880 ms** |
| 默认（dead-mov 之后） | 0x140001093 | 3 | 19 | 1,163 ms |
| `--align=4` | 0x1400010B6 | 6 | 22 | 1,150 ms |
| `--align=5` | — | 0 | 0 | 876 ms |

同一段 17 字节的循环（`cmp/jge` + `imul/add/add/jmp`），**只因为前移 9 字节就慢 32%**；
16 B 对齐修不回来（1150），32 B 对齐能（876）。四个基准在两种对齐下的对照：

| 基准 | 不对齐 | `--align=4`（16 B） | `--align=5`（32 B） |
|---|---|---|---|
| b_loop | 1,103.6 | 1,100.1 | 1,098.8 |
| b_loopv | 900.8 | **1,146.7（+27%）** | 876.3 |
| b_sort | 759.2 | 764.2 | 759.0 |
| b_fib | 1,087.0 | 1,089.9 | 1,088.2 |

**判定：填充对齐不是稳定的杠杆，只是换一张彩票。** 默认继续 `no_align`，`--align=N`
保留为实验开关（现在真的生效），不再把 padding 当性能手段。要根治只能让循环变短
——见 (6)。

### (5) 新增 `deadMovPass`（默认关，`--peep-dead-mov` 开）

消两类寄存器级冗余，`peep.zig` 里新写一遍（`foldPass` 的缓存只管槽位，不管寄存器）：

```
mov r12d, 0        ; locals 给每个 alloca 补零初始化
mov eax, ecx
mov r12d, eax      <- 第一条是死写

mov eax, ecx
mov r12d, eax      ; 两条操作数都没被动过
mov eax, ecx       <- 同一条复制再算一遍
```

规则：`mov reg, imm` 挂起，之后若先写同一寄存器（无读）就丢掉；`mov A, B` 记成事实，
在 A、B 都没被写过时再遇到同一条就丢。块内有效，标签/分支/调用/`mul`/`div` 等都flush。
`fib` 每次调用少 3 条（22 → 19），`--peep-trace` 能看到每处命中。

配对测量（3 次/组 × 10 轮）：

| 基准 | 开 | 关 | 差 | 95% 半宽 |
|---|---|---|---|---|
| b_fib | 1,035.5 | 1,063.1 | **−2.6%** | ±2.9 ms |
| b_sort | 741.6 | 742.4 | −0.1% | ±10.5 ms |
| b_loop | 2,168.1 | 1,092.0 | **+98.5%** | ±19.3 ms |
| b_loopv | 1,140.5 | 879.7 | **+29.6%** | ±10.2 ms |

收益是真的，代价也是真的：删掉的 3 条指令把两个小循环整体前移 9 字节，正好落在
(4) 那张表里最坏的一格。**所以默认关**——不能为了 fib 的 2.6% 让 loop/loopv 慢 30–98%。
关掉之后默认产物的 `.s` 与上一版**逐字节相同**（已用 `Compare-Object` 验证），
三条关卡在新二进制上照旧全绿（111 flow / 91 e2e / 91 分离）。

### (6) 下一步：循环旋转（把 17 字节的循环压到 15 字节、每轮少 1 条 taken 分支）

现在每条内层循环的形状是

```
.L_hdr: cmp r12d, r10d
         jge .L_exit      ; 每轮 1 条未 taken
.L_body: imul / add / add
         jmp .L_hdr       ; 每轮 1 条 taken（可省）
```

旋转后

```
         jmp .L_test
.L_body: imul / add / add / add r12d,1
.L_test: cmp r12d, r10d
         jl .L_body       ; 每轮 1 条 taken，回边即出口
```

每轮少一条 taken `jmp`，循环体从 17 字节降到 15 字节，而且**不再依赖落点**：
体 + 测试在 32 B 窗口里放得下。这是把 (4) 的彩票彻底关掉的唯一做法，比继续调
padding 或删单条 `mov` 都值钱。前置：`blockOrder()` 已经知道回边，`lhdr` 已经标了
循环头，旋转只需要在"头块只有测试、latch 唯一回边"这一种形状上做特例。

## 8.29 循环旋转：机制对，收益是彩票（默认关，`--rotate` 开）

8.28 定的下一步是"把 `cmp/jcc + 体 + jmp` 旋转成 `体 + cmp/jcc`，每轮少一条
taken 分支"。实现是纯重排，不加指令、不复制指令：`blockOrder()` 末尾调
`rotateLoops()`，把一个循环的头块整体挪到它的 latch 之后。

```
之前                                   之后
.L0_4: cmp r12d, N     ; 头            .L0_5: imul r10d, r12d, 3   ; 体
       jge .L0_6       ; 未 taken             add  r13d, r10d
.L0_5: imul r10d, r12d, 3                     add  r12d, 1
       add  r13d, r10d                 .L0_4: cmp  r12d, N
       add  r12d, 1                           jl   .L0_5           ; 回边 = 唯一 taken
       jmp  .L0_4       ; taken               jmp  .L0_6
```

latch 的 `jmp .L0_4` 落到下一个标签，被 `peep.layoutPass` 删掉；头块的
`jnz body / jmp exit` 折成 `j!cc exit`。整圈从 30 B 降到 27 B，每轮执行的分支
从 2 条（1 taken + 1 未 taken）降到 1 条（1 taken）。

门控（只做最省事的一种形状，其余一律不动）：头块末尾必须是 `brcond`；按**布局位置**
找回边——`br h` 且排在头块之后的块恰好一个（排在头块之前的是 preheader，它的
`jmp` 依旧显式存在，旋转后照样正确）。两次写错都栽在门控上：第一次要求"全函数只有
一条 `br` 指向头块"，但 preheader 本身也是 `br h`（df = 2）⇒ 永不命中；第二次把
"已经旋转过"判成 `ih == il + 1`（方向反了）⇒ 永远跳过。**判据必须是"排在后面的那条
边"，不是"总共几条边"。**

配对 8 轮（`ab_flag.ps1`，Runs=3，折叠已开）：

| 基准 | 旋转开 | 旋转关 | Δ | 95% 半宽 |
|---|---:|---:|---:|---:|
| b_sort | 762.0 | 739.3 | **+3.1%** | ±5.75 ms |
| b_loopv | 577.3 | 571.9 | +0.9% | ±4.26 ms |
| b_fib | 1,060.7 | 1,064.8 | −0.4% | ±4.16 ms |
| b_loop | 1,076.4 | 1,083.3 | −0.6% | ±6.09 ms |

**结论：默认关。** 少一条 taken 分支在纸面上是对的，在这四个 17–33 B 的循环上量不出来，
b_sort 反而慢了 3.1%（半宽只有它的 1/4，显著）。更值得记的是：同样的对比在折叠落地
**之前**测出来是 sort −2.4% / loopv +8.3%，折叠一落地两个数就各自换边——±3–8% 的
"旋转收益/损失"全是取指窗口彩票，不是机制。开关：`--rotate`（默认关）。

## 8.30 标量全局的 `.gaddr` 直折叠：b_loopv −34%，反超 gcc

写 8.29 的时候顺手反汇编了 b_loopv 的循环，看到一个更贵的东西：

```
.L0_4: lea rax, [rip + .Lglobals + 8]   ; 7 B  ┐
       mov rdx, rax                     ; 3 B  ├ 每轮 13 B / 3 uops，只为读一个全局
       mov r10d, dword ptr [rdx]        ; 3 B  ┘
       cmp r12d, r10d
       jge .L0_6
```

`x64.zig` 的地址折叠（`prepGepFold`）只认 `.gep`：`a[j]`、`s->f` 这类经 `.gep` 的访问
能折成 `[base + idx*4 + d]`。但**标量全局**（`volatile int N`、`int g;`）在 IR 里是
裸 `.gaddr` 直接喂给 load/store，没有 `.gep` 中间值 ⇒ 永不折叠，每次访问都先
`lea` 出地址、再 `mov` 到另一个寄存器、再按 `[rdx]` 读。而 `directMem()` 本来就支持
`[rip + .Lglobals + d]`，只是没人给它机会。

修法（`prepGaddrFold`，11 行）：地址值单用途、且唯一消费是 load/store 的 `a` 操作数，
就把 `.gaddr`/`.gsym` 折进消费方的内存操作数，并 `skip` 掉那条 `lea`。

```
.L0_4: mov r10d, dword ptr [rip + .Lglobals + 8]   ; 6 B / 1 uop
       cmp r12d, r10d
       jge .L0_6
```

测试块 18 B → 10 B，整圈 30 B → 17 B，每轮少 2 uops / 7 B。

2×2（b_loopv，每次 3 run、四组各四轮，已扣 21.8 ms 进程基线）：

| 变体 | 四次实测 | 均值 |
|---|---|---:|
| 不折叠 + 不旋转（8.28 口径） | 903.0 / 889.5 / 885.8 / 880.8 | 889.8 |
| 不折叠 + 旋转 | 973.0 / 958.8 / 956.7 / 958.3 | 961.7 |
| **折叠 + 不旋转（默认）** | 608.4 / 585.4 / 581.1 / 584.5 | **589.9** |
| 折叠 + 旋转 | 621.8 / 605.6 / 577.1 / 578.6 | 595.8 |

**折叠单独 −33.7%**（889.8 → 589.9），是本轮唯一真收益，比 8.29 的旋转大一个数量级。
副作用只有一个：b_loop 的循环头是 `cmp r12d, 200000000`（上界是编译期常量），没有全局
可折，中性；b_sort 的 `j % 300`、`a[j]` 路径本就走 `.gep`，也中性。

### 合并结果（Release，同一 session，已扣进程基线）

| 基准 | zsc | gcc -O2 | 比 | goc -O2 | 比 | zsc 体积 | gcc 体积 | goc 体积 |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| b_loop | 1,077.6 | 453.7 | 2.37× 慢 | 3,221.2 | **0.33×** | 11 KB | 37.3 KB | 6 KB |
| **b_loopv** | **565.8** | 672.7 | **0.84×（我们快 1.19×）** | 1,586.8 | **0.36×** | 11 KB | 37.4 KB | 6 KB |
| b_fib | 1,055.9 | 282.0（算法已变）/ 976.3（同算法） | 3.74× / **1.08×** | 1,485.4 | **0.71×** | 11 KB | 38.4 KB | 6 KB |
| b_sort | 730.3 | 708.0 | 1.03× 平 | 1,740.4 | **0.42×** | 12.5 KB | 37.3 KB | 6.5 KB |

两个独立脚本（`zb_backend_bench.ps1` 与 `zb_goc_bench.ps1`）测的 zsc 四件套互相吻合到
0.5% 以内（1,077.6 vs 1,073.1 等），可以作为同一口径交叉验证。

要点：

1. **b_loopv 从"慢 1.20×"翻成"快 1.19×"**，这是自有后端第一次在纯标量循环上反超 gcc -O2。
2. b_loop 的 2.4× 仍然是**自动向量化**差（gcc 每轮 2 条指令处理多个元素，引擎没有 SIMD），
   与 8.24 的判定一致，不是本轮目标。
3. b_fib 的 3.74× 是"gcc 把双递归折成循环"的口径差；同算法基线 976.3 ms ⇒ 真实 1.08×。
4. 体积 11–12.5 KB 对 37–38 KB，仍是 3.0–3.5× 小；对 goc 是 1.7–2.1× 大（goc 6 KB 靠的是
   不带浮点格式化那一整套）。

关卡：`cmp_flow` **111 例 ALL MATCH**、`e2e` **91 passed**、`e2e -Separate` **91 passed**，
全部在新二进制上跑过（折叠改变了所有全局访问的发射形状，因此这一步的关卡不能省）。

### 开关

- `--no-gaddr-fold`：关掉 8.30 的标量全局折叠（对照用）。
- `--rotate` / `--no-rotate`：循环旋转，默认关。

### 下一刀

1. **短跳转松弛**（`asmz`）：所有 `jcc` 现在都是 6 B 近跳（`0f 8x`），这些 17–33 B 的循环里
   一条能缩到 2 B。纯体积 + 取指窗口收益，不改语义，但要小心落点彩票（必须配对测）。
2. **指针归纳变量**（`p = &a[j]` 走加 4，`e = &a[299-i]` 走减 4）——仍是 b_sort 唯一
   没吃下的结构性差距，前置是 mem2reg。
3. **值驻留寄存器 / mem2reg**：b_sort 内层每轮仍在 `[rbp-..]` 上存取临时量。

**口径说明（8.23 立的规矩"单次 ≥1 s"）**：8.30 把 b_loopv 提速 34% 之后，它的单次已经降到
0.57 s（b_sort 0.73 s），低于 1 s。本轮没有改基准源，因为改了就作废上面整张对照表；
所有数据点都按"3–5 次连跑再扣 21 ms 进程基线"测（单点 ≥1.7 s），配对 A/B 的半宽也只有
±4–6 ms（0.7%），噪声已经被压住。**下一轮第一件事**：b_loopv 外层 13 → 26、
b_sort 35000 → 60000 趟，把这个口径重新拉回 ≥1 s，同时更新 `verify_bench.ps1` 的期望值。

## 8.31 短跳转松弛 + 循环旋转的二次判定（顺带修了两个测量 bug）

### (1) 短跳转松弛：`jcc` 6 B → 2 B（默认开，`--no-relax` 关）

`asmz` 里每条条件跳转一律发近形式（`0f 8x` + disp32 = 6 B）、`jmp` 发 `e9`（5 B）。这些
17–33 B 的小循环里，一条近跳就吃掉 1/6 的循环体积；sort 的内层回边同样是 6 B。

做法（`asmz.backRel8`）：**只对向后跳**在发射时就决定用短形式。向后距离在发射那一刻就是
终值——目标与当前之间的字节已经全部出去了，后面的代码再怎么变也影响不到它——所以不需要
两遍扫描、不需要搬动已发射的字节、`.text` 里任何偏移（重定位、符号、标签）都不受影响。
向前跳保持近形式（它的距离要等全部发射完才知道，做真正的松弛得整体重排，风险远大于收益）。
另加保护：目标标签必须属于当前函数（`.globl` 时重置 `fn_base`），避免跨函数同名标签误命中。

效果（loopv / sort 内层，`objdump` 实测）：

```
; b_loopv 内层：旋转 + 松弛后 22 B，整段落进一个 32 B 取指窗口
140001086: imul  r10d,r12d,0x3
14000108a: add   r13d,r10d
14000108d: add   r12d,0x1
140001091: mov   r10d,[rip+0x3f70]      ; 全局 N，单条
140001098: cmp   r12d,r10d
14000109b: 7c e9  jl 0x140001086        ; 2 B（原来 6 B）
```

排序内层 52 B → 48 B，回边 `e9` (5 B) 变 `7c` (2 B)。近跳 6 B 的 `jg`（退出）仍在循环里，
但退出边只走一次。

配对 8 轮（`ab_flag.ps1`，四基准）：

| 基准 | 松弛开 | 松弛关 | Δ | 95% 半宽 |
|---|---:|---:|---:|---:|
| b_loop | 1,100.0 | 1,103.0 | −0.3% | ±13.1 ms |
| b_loopv | 576.9 | 577.3 | −0.1% | ±3.8 ms |
| b_sort | 738.2 | 740.8 | −0.4% | ±6.4 ms |
| b_fib | 1,061.5 | 1,065.1 | −0.3% | ±4.7 ms |

四项都在噪声内，但**方向和量级完全一致（4/4 略快）**，且只减字节不加指令，所以留作默认开。
它的价值不在这一两个百分点，而在把内层循环压进单个 32 B 窗口——这是 8.28/8.29 反复碰的
"落点彩票"唯一的结构性解法。

### (2) 循环旋转：开启（8.29 的"默认关"作废）

8.29 判旋转"量不出收益"时，分支还是 6 B 近跳，旋转后的循环 27 B，仍在窗口边界上打转。
松弛之后旋转后的循环是 22 B，能整段放进一个 32 B 窗口，结论就变了。配对（松弛开）：

| 基准 | 旋转开 | 旋转关 | Δ | 95% 半宽 |
|---|---:|---:|---:|---:|
| b_sort | 768.6 | 810.3 | **−5.1%** | ±8.1 ms |
| b_loopv | 576.1 | 572.1 | +0.7% | ±3.0 ms |
| b_loop | 1,077.7 | 1,085.8 | −0.7% | ±6.6 ms |
| b_fib | 1,073.0 | 1,068.5 | +0.4% | ±12.9 ms |

b_sort 的这一刀在三块独立测量里重复到 −5.8% / −3.5% / −5.1%（第三块已用交替次序的
`ab_flag`），b_loopv 的 +0.7% 在两块里重复。折算：sort 省 ~40 ms、loopv 赔 ~4 ms，
净正。默认开，`--no-rotate` 关。

### (3) 两个测量 bug（这一轮真正的教训）

1. **`ab_flag.ps1` 有次序偏差**：每轮都是 A 先跑、B 后跑。只要机器在这 4 秒里有单调漂移
   （升温、后台任务爬坡），A 就系统性占便宜，偏差量级刚好就是 3–5%——正是这一轮在追的
   效应大小。已改成奇偶轮交换先后，输出里给 `(B first)` 标记。
   后果：8.29 里"sort −2.4% / loopv +8.3%"与 8.30 里"sort +3.1%"这两组互相矛盾的结论，
   有相当一部分是这个偏差 + 落点，不是机制。
2. **整机会漂**：连续跑 40 分钟之后，同一批二进制整体慢 8–17%（zsc 的 b_sort 从 730 到
   790–810，gcc 的 b_loopv 从 672 到 764–798，前后差 19%）。跨块的绝对值不可比，
   **只有同一块内的比值可比**。为此新增 `bench\zb_pair.ps1`：zsc 与 gcc/goc 在同一轮里
   交错测（不是先测 5 次 zsc 再测 5 次 gcc），输出逐轮比值、比值中位数、95% 半宽和
   **min 口径**（受干扰时 min 最接近空载真值）。
   `zb_backend_bench.ps1` 的"5 次 zsc 然后 5 次 gcc"是旧口径，保留做交叉验证，但结论以
   `zb_pair` 为准。

### (4) 最终表（同一块内交错，min 口径，已扣进程基线）

| 基准 | zsc | gcc -O2 | 比 | goc -O2 | 比 | 体积 zsc / gcc / goc |
|---|---:|---:|---:|---:|---:|---|
| b_loop | 1,087.5 | 475.2 | 2.29× 慢 | 3,258.2 | **0.34×** | 11.0 / 37.3 / 6.0 KB |
| **b_loopv** | **585.4** | 676.1 | **0.87×（我们快 1.15×）** | 1,626.1 | **0.36×** | 11.0 / 37.4 / 6.0 KB |
| b_fib | 1,067.5 | 307.1（换算法）/ 976.3（同算法） | 3.48× / **1.09×** | 1,506.4 | **0.72×** | 11.0 / 38.4 / 6.0 KB |
| b_sort | 772.9 | 737.9 | 1.05× 平 | 1,784.8 | **0.44×** | 12.5 / 37.3 / 6.5 KB |

绝对值比 8.30 那轮高 3–5%（loopv 565.8 → 585.4），但同块内 gcc 也同步变慢
（loopv 672.7 → 676.1 以外，sort 708.0 → 737.9、fib 282.0 → 307.1 都变慢了），
是整机状态而非代码退化——代码这一轮只减了不少字节。b_sort 从 8.30 的 1.03× 走到 1.05×
也在这个 8–17% 的块间波动里，所以它仍按"打平（1.0–1.07×）"记录，不写成"超过 gcc"。

关卡：`cmp_flow` **111 ALL MATCH**、`e2e` **91 passed**、`e2e -Separate` **91 passed**。
松弛改的是最终字节，`cmp_flow` 会逐条比对 objdump 的指令流，这一步必须过。

### 开关一览（本轮新增）

- `--no-relax`：关掉短跳转松弛（对照用）。
- `--rotate` / `--no-rotate`：循环旋转，**现在默认开**。
- `--no-gaddr-fold`：关掉 8.30 的标量全局折叠。

### 下一刀（不变）

1. **指针归纳变量** + **mem2reg**：b_sort 内层仍在 `[rbp-..]` 上存取临时量
   （`add r13d,1` / `mov eax,r13d` / `add eax,r12d`），这是它和 gcc 之间最后的实质差距。
2. 基准口径回 ≥1 s：`b_loopv` 外层 13 → 26、`b_sort` 35000 → 60000 趟，同步更新
   `verify_bench.ps1` 的期望值（8.30 那条待办的正式执行）。
3. 向前跳的真松弛（两遍重排）——只有在 1、2 都做完、且确实还缺字节时才值得动。

## 8.32 口径重修：把四个基准都拉到 ≥1 s（gcc 侧也够）

### (1) 为什么必须改

8.31 的教训是"3–5% 的效应和噪声同量级"。往下查，噪声的一个确定来源是**样本太短**：
`b_loop` 的 gcc 参考只要 475 ms、`b_fib` 的 gcc 参考（它把递归折成循环）只要 307 ms。
单次几百毫秒时，5 ms 的启动轮询、1 ms 的定时器粒度、以及一轮里偶发的调度抖动，
占样本的比例已经是百分之一到百分之几——正好盖住要测的东西。

规矩定为：**每个编译器在这个基准上的单次运行都必须 ≥1 s**。为了不靠"跑两遍取平均"
糊过去（那只平掉随机误差，不解决"单次样本短于定时器分辨率"），直接放大工作量。

### (2) 新尺寸与新锚点

| 基准 | 旧 | 新 | 谁决定这个数 | 新锚点 |
|---|---|---|---|---|
| b_loop | `r<25` × 200M | **`r<56`** × 200M | 最快者是 gcc（475 ms @25），×2.24 后 ~1.06 s | `loop=-1007396864` |
| b_loopv | `REPS=13` | **`REPS=26`** | 最快者是 gcc（676 ms @13），×2 后 ~1.35 s | `loopv=1219588608` |
| b_fib | `REPS=47` | **`REPS=52`** | 同算法 gcc ~1.14 s；zsc 1.18 s | `fib=296550124` |
| b_sort | 35000 趟 | **50000 趟** | zsc 1.10 s、gcc 1.06 s | `sort=301`（未变） |

锚点全部用定点重算并三方核对（`int` 溢出是模 2^32，用 Wolfram 算 `Mod[k*(3*200M*199999999/2), 2^32]`
再按有符号读；25 趟回代得 -1139993344，与旧锚点一致，说明式子对）。

例外只有一处：**gcc 的 `b_fib`**——它把双递归折成循环，同工作量下只需 0.35 s，任何"同尺寸"方案都没法
让它单次过 1 s（`REPS` 再翻三倍会把 zsc 拖到 3.5 s）。处理办法是给它 `-Runs 3`（同一样本连跑 3 次
求平均，样本跨度 1.0 s），并在表里明确标注这是**算法不同**的参考值；真正的同算法对照用
`gcc -O2 -fno-optimize-sibling-calls -fno-tree-tail-merge -fno-inline`，它在新尺寸下是 1.14 s。

`zig\out-cmp\verify_bench.ps1` 已重写：修掉了默认指向 Debug 目录的旧路径（`zig-out` → `zig-out-rel`），
并把四个锚点写进 `$EXPECTED`、把"每次 ≥1 s"写成断言。当前结果：

```
b_loop   zsc 2567 ms / gcc 1063 ms / goc 7310 ms   loop=-1007396864   out OK
b_loopv  zsc 1291 ms / gcc 1420 ms / goc 3316 ms   loopv=1219588608   out OK
b_fib    zsc 1351 ms / gcc  423 ms / goc 1773 ms   fib=296550124      out OK
b_sort   zsc 1244 ms / gcc 1137 ms / goc 2644 ms   sort=301           out OK
```

（这是单次冷跑，`gcc b_fib` 那行就是上面说的例外，其余都 ≥1 s。）

### (3) 噪声：半宽从 3–5% 掉到 0.5–2%

同一批二进制、`zb_pair.ps1` 六轮交错，逐轮比值 95% 半宽：

| 基准 | vs gcc 半宽 | vs goc 半宽 |
|---|---:|---:|
| b_loop | ±0.010（2.46 ± 0.4%） | ±0.006 |
| b_loopv | ±0.021 | ±0.005 |
| b_sort | ±0.011 | ±0.009 |
| b_fib | ±0.027 | ±0.006 |

`b_loop` 的逐轮比值在 2.443–2.481 之间（老口径下同类测量能跨到 ±0.1 以上）。这一档噪声意味着
**2% 以上的改动从这一轮起可以被单次配对测出来**，不必再靠三块重复"凑符号一致"。

### (4) 新基线（同一块内交错，扣 nop 基线；MS = zsc / 参考）

| 基准 | zsc | gcc -O2 | 比（min / 中位） | goc -O2 | 比 | 体积 zsc / gcc / goc |
|---|---:|---:|---|---:|---|---|
| b_loop | 2,416 | 977 | **2.47× 慢** / 2.46 | 7,317 | **0.33×** | 11.0 / 37.3 / 6.0 KB |
| **b_loopv** | 1,146 | 1,392 | **0.82×（我们快 1.22×）** / 0.81 | 3,195 | **0.36×** | 11.0 / 37.4 / 6.0 KB |
| b_sort | 1,099 | 1,059 | 1.04× / 1.05 | 2,507 | **0.43×** | 12.5 / 37.3 / 6.5 KB |
| b_fib | 1,176 | 333（折成循环）/ 1,136（同算法） | 3.54× / **1.04×（同算法）** | 1,660 | **0.71×** | 11.0 / 38.4 / 6.0 KB |

三点值得记：

1. **b_fib 的同算法差距只有 1.04×**（1136 vs 1176），8.28 记的 1.13× 是老口径下 zsc 侧样本偏短
   得到的偏悲观数。也就是说递归调用这段代码本身已经和 gcc 齐平，3.5× 全部来自"递归折成循环"。
2. **b_sort 稳定在 1.04–1.05×**，且逐轮波动只有 ±1%；8.30 记的 1.03× 与 8.31 记的 1.05× 是同一件事，
   以后统一写"≈1.04×（差 4%）"。
3. **b_loopv 的优势被新口径放大到 1.22×**（旧口径 1.15×）。这不是代码变快，而是短样本把 gcc 的
   时间压低、把比值推向 1 的系统性偏差被消掉了——这条正好说明为什么必须 ≥1 s。

### (5) 遗留

- `zb_backend_bench.ps1` / `zb_goc_bench.ps1` 还留着"5 次 zsc 然后 5 次 gcc"的旧口径，只作交叉验证；
  引用数字一律用 `zb_pair.ps1`。
- 下一步（mem2reg / 指针归纳变量）就用这张表做基线：b_sort 的内层 `[rbp-..]` 存取是唯一还有
  明确结构缺陷的地方，1.04× 的前 4% 全在那儿。

## 8.33 `--align` 的三个真 bug，以及"对齐不是收益、是彩票"的定量版

8.18 / 8.28 两次扫过 `--align=N`，结论都是"彩票、时好时坏"。这一轮把它查到底：**过去所有
`--align` 实验测的都不是它们声称的东西**，而且开关本身在旋转之后是坏的。

### (1) 三个 bug

1. **`--align=N` 把 N 当 log2 存，但 N 传进来是字节数。**
   `std.fmt.parseInt(u4, ...)`：u4 最大 15，所以 `--align=16/32/64` 全部 parse 失败、`catch 4`
   ——三个值实际都变成 16 B。8.18 与 8.28 的"32 B / 64 B 对齐"表格里，每一档都是同一个二进制。
   现在改成按字节解析再折成 log2：`16→.p2align 4`、`32→.p2align 5`、`64→.p2align 6`。
2. **padding 位置在旋转之后是错的。** 原来按 `lhdr[]`（IR 顺序里的回边目标）插 `.p2align`。
   旋转把"回边目标"从循环头挪到了循环体：`while (i<N)` 的 IR 头是 `cmp; brcond`，旋转后布局是
   `body … body` → `cmp; jl body`，回边目标是 body 前面的那块，而 `lhdr` 标的头块现在排在
   **循环尾部**。于是 `.p2align` 落在 `add r12d,1` 与 `cmp` 之间——每轮都执行那串 NOP。
   新函数 `padTargets()` 按**最终布局**找"从后面来的分支打到的块"，两种形状都对。
3. **`.p2align` 会挡住 peep 的 `jmp` 折叠。** 两个块之间多一行 padding，`layoutPass` 就不敢再
   判定"下一块就是 fall-through"，于是 `jmp .L_next` 留了下来。每个 pad 因此多 2–5 B。
   这也是为什么开对齐后 `.text` 涨得比 pad 本身多：b_sort 的 `main` 只有 7 处 pad（最多 105 B），
   但整个 exe 的 `.text` 从 8512 B 涨到 9840 B，反汇编里 NOP 连续段从 14 段 / 126 B 变成
   **122 段 / 1129 B**——多出来的约 108 处 pad 来自一并编进来的 runtime（`--align` 对它同样生效）。

### (2) 测量（修正后，五轮交替，新口径 ≥1 s）

| 变体 | b_loop | b_sort |
|---|---|---|
| `--align=16`（`.p2align 4`） | −0.3% ± 0.9% | **+37.7%**（1.15 s → 1.59 s） |
| `--align=32`（`.p2align 5`） | +0.6% ± 0.5% | +0.3% ± 0.8% |

**32 B 对齐是中性，16 B 对齐能把 b_sort 打掉 38%。** 为什么 16 B 这么惨，把反汇编摊开就清楚了：

```
default 内层循环（b_sort，j 循环）          0x...080..0x...0a1  长 33 B
align=16 后同一循环                         0x140001080..0x1400010a1  也 33 B
```

> **⚠ 8.34 已作废以下「32 B 取指窗口」归因**（64 点扫描证明这台机器是 64 B 粒度，且 b_sort 的
> 38% 与取指行无关，是 padding 落进了最内层循环热路径）。原文保留，只作对照。

33 B 的循环无论如何都装不进一个 32 B 取指窗口；`align=16` 恰好把它推到从 0x…080 开始，
于是它每轮都跨窗口边界取指，多一次前端气泡。2.2e9 次迭代 × 约 1 个周期 ≈ 0.44 s，
和实测 434 ms 对得上。`align=32` 把它放在 32 B 边界上，但 33 B 还是溢出 1 字节——只是这次
溢出的那一字节落在 `jl`（2 B）上，代价回到噪声里。

结论：**决定性能的是"整个循环体能否装进一个 32 B 取指窗口"，不是循环头对不对齐。**
- 对 18 B 的 b_loop 内层循环：本来就在窗口里，对齐不改变任何事（−0.3% / +0.6% 都是噪声）。
- 对 33 B 的 b_sort 内层循环：除非把循环压到 ≤32 B（要靠 mem2reg 去掉 `[rbp-..]` 存取），
  否则对齐只能把它从一个坏位置挪到另一个坏位置。
所以 `--align` 维持默认关（`no_align = true`），但现在是**真能用的实验旋钮**，不再是一个
永远测 16 B 的坏旋钮。等 mem2reg 把循环压进 32 B 之后，再用 `--align=32` 复测一次。

### (3) 顺手把剩下的三个开关在新口径下复测（都是中性/负）

| 变体 | 结果 | 判定 |
|---|---|---|
| `--gbase`（全局基址常驻 rdi） | b_sort +0.8% ± 1.4%，b_loopv +1.8% ± 1.8% | 中性，偏负 |
| `--vloc`（值驻留寄存器） | b_sort 0.0% ± 1.6% | 完全中性 |
| `--peep-dead-mov` | b_sort −1.4% ± 1.1%（不显著），**b_loop +96%** | 不可用 |

`--peep-dead-mov` 的 +96% 这次查清了：它删掉函数入口的 `mov r12d,0 / r13d,0 / r14d,0`（9 B），
整个函数前移 9 B，把 b_loop 的 18 B 内层循环正好推到 32 B 边界上——和 `--align=16` 的 b_sort
是同一个机制（换成 `--align=32` 单独测 b_loop 只有 +0.6%）。所以**这个 pass 本身没错，
错的是它对落点的扰动**；它带来的 −1.4% 在噪声内，维持默认关。（**8.34 修正**：前半句的
"前移 9 B" 是对的，"推到 32 B 边界" 是错的——真实原因是循环头从 `%64=6` 走到 `%64=49`，
跨进了 64 B 取指行的尾部，见 8.34。）

### (4) 这一轮之后的问题清单

- 五套机制的去留可以结了：`gbase` / `vloc` / `align` / `peep-dead-mov` 全部**默认关、保留开关**；
  它们不是"还没调好"，而是各自都有一个明确的、和被优化对象无关的干扰源（落点 / 溢出宽度）。
- 真正剩下的结构缺陷只有一个：**33 B 的 b_sort 内层循环压不到 32 B 以内**，而压它的唯一办法
  是让临时值不落栈——即 mem2reg。这条从 8.26 起一直被记录为"下一刀"；§8.34 之后它的理由要改写：
  不是"装进 32 B 取指窗口值 38%"（那条已被否证），而是"每轮少 5 条 `[rbp-..]` 存取"。 

---

## 8.34 `--pad-fn` 64 点扫描：64 B 取指行上的 1.95× 台阶（并作废 §8.33 的 32 B 归因）

§8.33 把 `--align=16` 的 b_sort +37.7% 归成"33 B 循环跨 32 B 取指窗口"，把 `--peep-dead-mov`
的 b_loop +96% 归成同一个机制。**两条都错。** 为了把"真优化"和"落点"分开，给 x64 加了一个
调试旋钮 `--pad-fn=N`：在每个函数序言（`sub rsp` 之后）塞 N 个 `nop`，指令流一字不改，
只把后面所有代码整体平移 N 字节。这样就能扫出"时间 vs 落点"的真实形状。

### (1) b_loop：一条干净的台阶，粒度 64 B

`--peep-dead-mov --pad-fn=N`，N=0..63 各编一版（每版取两次的 min），用 objdump 读内层循环
（`imul` 那条）的绝对地址，记 `head%64`：

| `head%64` | 实测 | 判定 |
|---|---|---|
| 0 … 45 | 2.52 – 2.58 s | 快 |
| **46 … 63** | **4.91 – 4.96 s** | **慢 1.95×** |

台阶位置正好是 `64 − 18 = 46`：18 B / 5 条指令的内层循环，只要循环头落进 64 B 行的
最后 18 字节、循环体装不进一行，就是 1.95×。跨 63→0 时瞬间恢复，没有过渡带，
台阶两侧离散度 ≤0.6%（首 32 点各测两次取 min，其余单次）。

**这条直接解释了 §8.33 的 `--peep-dead-mov` +96%**：默认版循环头在 `%64=6`（行内，快），
删掉入口 9 B（连带几次短跳转松弛）后落点变成 `%64=49`（行尾，慢）。同一串指令、只差布局。

同时它**否证了 32 B 窗口的说法**：如果粒度是 32 B，18 B 的循环只要 `%32 ≤ 14` 就该快，
实测在 `%32` 上完全没有周期结构（`%64` 才有）。

### (2) b_sort：对整体平移完全不敏感，它的 38% 是另一回事

b_sort 用 `--pad-fn=N`（N=0..31）平移：1149 – 1199 ms，**无锯齿、无周期性，落在 ±2% 带内**。
所以 b_sort 的 `--align=16` / `--align64` 回归跟"循环落在哪一行"无关。反汇编给出的答案是：

```
default   0x...0f8:  jg 0x...197        ← 不跳时直接落到（热路径）
          0x...0fe:  add r13d,1
align=16  0x...118:  jg 0x...1d6
          0x...11e:  nop                      ← pad 插在 jg 的正后方
          0x...11f:  nop
          0x...120:  nop …                    （一串）
```

`padTargets()` 只保证 pad 不落在"回边目标块"的中间，**没有保证不落进更内层循环的热路径**：
b_sort 有 4 层嵌套，外层循环的回边目标块恰好就在内层循环 `jg` 的 fall-through 上，
于是每轮不 swap 的迭代都要跑掉这串 nop。2.2e9 次 × 十来个 nop ÷ 4~6 条/周期 ≈ 0.5 s，
和实测 434 ms（align16）/ +1.2 s（align64，pad 更多）量级一致。

### (3) 顺手修掉的两个东西

| 改动 | 内容 | 判定 |
|---|---|---|
| `--align64` | 回边目标按 64 B 对齐（`x64.align64`），本意是让小循环装进一行 | **默认关**：b_loop/loopv/fib 中性（−0.1% / +1.1% / −0.3%），b_sort **+104%**（1.15 → 2.36 s） |
| asmz `padJmpToNop` | `jmp L` 与 `L` 之间只有 padding（全是 0x90）时，把 jmp 原地改成 5 个 nop：等价、不改长度、不再是一条"跳过去的"分支 | 保留（b_sort 命中 168 处）；本批基准上无可测收益，属代码质量/正确性修复 |

`--align64` 的反例正是这一节的核心：**对齐本身也是彩票**——把外层循环头推到 64 B，
就把内层循环推到了别的地方。`--align=16` → b_sort +48% 时间，`--align64` → b_sort +104% 时间，
`--peep-dead-mov` → b_loop +96%，三个"优化"都是布局翻转的代价，没有一个是"指令变少/变好"。

### (4) 结论（口径定为最终版）

1. **落点效应是真的、可复现的、而且很大（1.95×）**，不是噪声，也不是"短样本"——它是
   64 B 取指行 + 小循环装不进一行的前端代价，只打前端受限的循环。
2. **但它不能记成"优化收益"**：`--align=16` / `--align32` / `--align64` 三个方向都试过，
   没有一个能同时让四个基准都不变差；因为 pad 一处、动全局，总有一个循环被推进行尾。
3. 要真正拿到这 2×，需要的是**布局规划器**：知道每个循环体的字节长度、只对"体长 ≤ 64 且
   前端受限"的最内层循环插 pad、并保证 pad 不进入任何热路径（含嵌套的外层回边目标块）。
   11 KB 的前端不做这件事，`--align*` 全部默认关、留作实验旋钮。
4. mem2reg 的价值重估：不再是"把 33 B 压进 32 B 窗口值 38%"（已否证），而是每轮少 5 条
   `[rbp-..]` 存取——量级回到它本来该有的位置。

关卡：`cmp_flow` **ALL MATCH（111 例，0 skipped）**、`e2e` **91 passed / 0 failed**、
`e2e -Separate` **91 passed / 0 failed**（改 `asmz.zig` / `x64.zig` / `main.zig` 后重跑）。
## 8.35 b_fn 暴露的真误编译：链重放越过 store（附带 b_fn 基线定了）

这一节本来只是"给 mem2reg 找一个可测点"，结果新写的 `b_fn.c` 一编译就跑出两边不一致，
顺着查下去是一个**真的误编译**，与优化收益无关，必须先修。

### (1) 现象

`b_fn.c`（8 个具名局部变量的解释器、8 路 `switch`、每步一次 `mix()` 调用）：

| 版本 | zsc | gcc -O2 |
|---|---|---|
| 初始（`int`，`acc << 1`） | 1785033367 | 1736008299 |
| 全改 `unsigned`（消灭 `<<` 的有符号溢出 UB） | 1785033367 | 1736008299 |

改完 unsigned 后**两边输出一个字节都没变**——说明差异不是 UB 引起的，是确定性的算错。

### (2) 定位：第 1 步就分叉，表整体错一格

在循环体里插一条"每步打印 pc/acc/r0..r7"的探针（`fn_dbg.c`）：

```
zsc: 1|4 0 1 3 5 7 11 13 17 535933923
gcc: 1|3 0 1 3 5 7 11 13 30 19
```

第 1 步 `pc` 就不同（4 vs 3），且 zsc 走了 `default:` 分支。再缩小到"只填 LCG 表"的最小例
（`fn_min.c`）：`seed` 每轮打印值两边**完全一致**，但 `code[]` 的内容整体错位一格：

```
zsc: code[0..3] = 39 28 22 28
gcc: code[0..3] = 22 39 28 22      // zsc 的第 i 项 = gcc 的第 i+1 项
```

同样的循环换成 `code[i] = i * 3` 就完全正确——问题只出在"被写的那个变量又出现在右值里"。

### (3) 根因：`prepInlineSide` 的"链上不许有 store"扫描起点错了

`zsc -S` 出来的循环体是决定性的证据：

```
.L0_6:
  imul eax, r13d, 1103515245
  add eax, 12345
  mov r13d, eax           ; seed = seed*M + C  （r13d 就是 seed）
  imul eax, r13d, 1103515245   ; ← 整条链被重放到这里，读的是“新” seed
  add eax, 12345
  shr eax, 8
  and eax, 63
  mov dword ptr [rdx + rcx*4], eax
```

IR 是 `%m = mul(load seed, M)` / `%s2 = add(%m, C)` / `store seed, %s2` / `%r = lshr(%s2, 8)` /
`%k = and(%r, 63)`。`%s2` 的链（`add`→`mul`→`load`）被 inline 到 `%r` 的用处，而
`prepInlineSide` 里那段"链上不能有 store"的扫描是**从链顶（`%s2`）开始往后走**的：

```zig
var k = pi;                 // pi = defs[v] = %s2
while (k != ui) { if (store/call/...) return; k = next; }
```

`store seed` 在 `%s2` 之后、`%r` 之前，看起来会被挡住——但真正被 inline 的是**外层**链
（`%r` 的重放带着 `%s2` 整条子树），外层扫描从 `%r` 出发，中间干干净净，于是放行；
重放到用处时，叶子 `load seed` 命中的是已经被 `mov r13d, eax` 覆写的寄存器（promoted local
`locOf` 直接给出寄存器），于是 `seed` 每轮被推进两次。

### (4) 修法

扫描起点改成链上**最早**的那个节点：

```zig
var first = pi;
chainFirst(e, f, v, &first, 0);   // 递归取 min(defs[节点])
var k = first;
```

`chainFirst` 只下钻 `add/sub/mul/and/or/xor/shl/lshr/ashr/neg/bnot/not`，不碰 `load` 的
地址子树（`chainInBlock` 已保证整条链同块）。

回归用例：`tests/state_alias.c`（"写完立刻在下一句里用"的 LCG + 数组 + 调用实参三种形状）。
**反证过**：把 `var k = first` 改回 `var k = pi` 重编，该用例 FAIL
（`zsc='mid ... 23\narg 11\nend ... 33448 7 17'` vs `interp='mid ... 13\narg 17\nend ... 33616 22 29'`），
改回来后 PASS。

### (5) b_fn 基线（500M 步，锚点 1745740234）

工作量按 1 s 规矩放大（200M → 500M 步，gcc 445 ms → 1.01 s）：

| 项 | zsc | gcc -O2 | 比值 |
|---|---|---|---|
| MIN | 1,831 ms | 1,011 ms | **1.81×** |
| 体积 | 20.0 KB | 37.8 KB | 0.53× |

锚点 `1745740234`（两边逐字节一致），`zsc`/`gcc` 单次均 ≥ 1 s。

### (6) 四基准回归：修复中性

| 基准 | zsc | gcc | 比值 | 体积 |
|---|---|---|---|---|
| b_loop | 2,397 ms | 970 ms | 2.47× | 11.0 / 37.3 KB |
| b_loopv | 1,129 ms | 1,338 ms | 0.84× | 11.0 / 37.4 KB |
| b_sort | 1,078 ms | 1,029 ms | 1.05× | 12.5 / 37.3 KB |
| b_fib | 1,172 ms | 323 ms | 3.63×（同算法 1.04×） | 11.0 / 38.4 KB |

与 §8.32 完全同档——正确性修复不带来收益，也不掉速。

### (7) b_fn 的内层循环解剖（mem2reg 的靶子）

单步路径上（`.L1_5` 循环头 → 开关分派 → 某 case → `.L1_16` 回边）看到的浪费：

- **switch 被编成比较链**：`mov eax,[op]; cmp eax,k; je L` × 8，平均 ~4.5 次比较，
  而且**同一槽被重复 reload**（每段都重新 `mov eax, dword ptr [rbp - 664]`）；
- 循环头 `steps < 500000000`：常量入槽 → 读回 → 再入另一个槽 → 读回 → 比较，2 条纯废指令；
- 每个 case 的 `op & 3` / `(op>>2) & 3` 都落槽再读回：`mov [rbp-1808],eax` + `mov r10d,[rbp-1808]`；
- 8 个状态里能有 7 个进 callee-saved（r15d/ebx/esi/edi/r12d/r13d/r14d），剩下的在槽里。

结论：b_fn 的 1.81× 主要不是"取指"问题，而是**每步多出 10+ 条槽往返 + 分派比较链**。
两条候选路线，按收益/风险排序：

1. **块内值提升（mem2reg-lite）**：def 与全部 use 同块、i32、不在块内跨 call 的纯粹值
   分配 r8d/r9d/r11d 这类 scratch，`vstore` 跳过、`vload` 直接给寄存器；
2. **switch → 跳转表**（8 路稠密 int 域）：分派从 ~9 条比较降成 1 条间接跳转。

两条都动发射器，先做 1（通用、四个旧基准也吃得到），再用 2 收 b_fn。

关卡：`cmp_flow` **ALL MATCH（111 例，0 skipped）**、`e2e` **92 passed / 0 failed**（新增 `state_alias`）、
`e2e -Separate` **92 passed / 0 failed**。
## 8.36 块内值提升（bhome）落地：b_fn 1.81× → 1.72×，四个旧基准零回归

§8.35 定的第一阶段（块内 mem2reg-lite）实现完成：def 与全部 use 同块、i32、块内不跨 call
的值放进 `r11d`/`r8d`/`r9d`（`bhome_pool32`），`vstore` 不再写槽、`vload` 直接给寄存器。
默认开启，`--no-bhome` 关闭。

### 8.36.1 三个 bug（两个代码、一个量具），全部先错后修

| # | 现象 | 根因 | 修法 |
|---|------|------|------|
| 1 | `fact` 把参数 `n` 读成 `r8d` 垃圾值 | 被 `prepInline`/`markChain` 标 `skip` 的 load 仍有 `bhome`，而它的 def 根本不发射 | `prepBHome` 排除 `e.skip[v]`，并排除「`.load` 且 `locOf(a) != null」——这类值已由 `promotedLoadReg` 从局部寄存器取名 |
| 2 | `hello` 只打出 `h`；`floop`/`const1`/`macro1` 算错或死循环 | `emitBin` 的 `inl_a` 分支把内联链固定写进 `eax`，而 `rA` 已改指 home 寄存器 ⇒ 后续 `add $1,%r11d` 读的是从未写过的 `r11d` | 目标寄存器随 bhome 走：`tgt = dloc → loc_pool32 / bhome → bhome_pool32 / else "eax"` |
| 3 | 47 个进程僵死、几十例假 FAIL（`compile rc=1`、`exit 0`） | `tools\runwmi.ps1` 只等「退出码文件存在」，但 `cmd` 的 `>` 先建 0 字节文件再写内容，`Get-Content -Raw` 读到空串返回 `$null` | 改成轮询到文件里有非空白内容再读（50 ms，受 `-TimeoutMs` 约束） |

bug 3 说明：那一批 `compile rc=1` 是僵死进程锁住 `out-native\*.exe` 的次生现象，清理即消失；
真正需要修的是「读到空退出码」这一层，否则每次失败都会伪装成 `exit 0`。

### 8.36.2 首次实测撞上 b_sort −35.6%，根因是「home → eax」的多余复制

bhome 初版在消费端仍要求 eax：`x = a + b; arr[i] = x` 被编成

```
mov r11d, 300
sub  r11d, r12d
mov  eax, r11d          ; ← 槽路径根本没有这一条
mov  dword ptr [rdx+rcx*4], eax
```

b_sort 内层是 12 条左右的交换循环，每条多 1 条 mov 就是 35%。修法：`.store` 的 i32 分支
用新增的 `homeReg()` 直接 `mov dword ptr [mem], r11d`，不再绕 eax。修完 b_sort 回到中性。

### 8.36.3 配对测量（A = `--no-bhome`，B = 默认开；3 轮 × 3 次交错，ms，nop 已减）

| 基准 | A（关） | B（开） | delta(A−B) | 95% 半宽 | 结论 |
|------|--------:|--------:|-----------:|---------:|------|
| b_fn（500M 步） | 1,844.9 | 1,763.7 | **+81.2（+4.6%）** | ±5.97 | 真实收益 |
| b_sort | 1,082.3 | 1,082.8 | −0.6（−0.1%） | ±5.66 | 中性 |
| b_loop | 2,448.2 | 2,431.4 | +16.8（+0.7%） | ±21.22 | 中性 |
| b_loopv | 1,147.2 | 1,151.9 | −4.6（−0.4%） | ±9.10 | 中性 |
| b_fib | 1,187.1 | 1,181.1 | +6.0（+0.5%） | ±4.04 | 中性 |

### 8.36.4 b_fn 对外比值与体积

| 项 | 8.35（bhome 前） | 8.36（bhome 后） |
|----|------------------|------------------|
| zsc 中位 / gcc 中位 | 1,831 / 1,011 ms | **1,751.5 / 1,018.7 ms** |
| 比值 | 1.81× | **1.719×**（MIN 1.722×，95% 半宽 ±0.036） |
| 体积 | 20.0 / 37.8 KB | 20.5 / 37.8 KB |

四基准体积（开/关）：b_loop 11.0/11.0、b_loopv 11.0/11.0、b_sort 13.0/12.5、b_fib 11.0/11.0 —
块内提升最坏只多 0.5 KB，体积优势（约为 gcc 的 1/3）未受影响。

### 8.36.5 关卡

`cmp_flow` **ALL MATCH（111 例，0 skipped）**、`e2e` **92 passed / 0 failed**、
`e2e -Separate` **92 passed / 0 failed**（三关均在 bhome 默认开启下跑）。

### 8.36.6 结论与下一步

`bhome` 判定为**通用优化**：收益来自「每步 10+ 条槽往返」这一结构性浪费，四个旧基准
热循环栈访存普查为 0，因此对它们是中性而非回归；b_fn 拿到 4.6%。默认开启。

剩下的收益仍在线性扫描的分派上（b_fn 的 8 路比较链），按 §8.35 的第二阶段做
`switch → 跳转表`；另外 diff 里还能看到链式结果互相 `mov r8d, r11d` 的复制，
下一步让「链上相邻的值」复用同一 home 寄存器，可再省一批 mov。
## 8.37 链上寄存器复用：机制成立，但没有可测收益（不计入）

`prepBHome` 里加一条复用规则：`%dst = %a op X` 且 `%a` 在本指令死掉、`%a` 又不是内联链
（`e.inl[q] & 1 == 0`）时，`%dst` 直接继承 `%a` 的 home 寄存器，省掉一条 `mov r8d, r11d`。
`vload` 已有「源和目的是同一个寄存器就不发指令」的保护，所以就地运算不会被自己覆盖。
新增 `--no-bhome-reuse` 用于隔离这一项。

配对测量（A = `--no-bhome-reuse`，B = 默认开；3 轮 × 3 次交错）：

| 基准 | A | B | delta | 95% 半宽 |
|------|---:|---:|---:|---:|
| b_fn | 1,769.6 | 1,767.5 | +2.1 ms（+0.1%） | ±10.35 |
| b_sort | 1,087.1 | 1,078.4 | +8.6 ms（+0.8%） | ±8.33 |

两项都落在噪声内，b_fn 更是明确为 0。按 §8.34 的判据（落点/微效不记收益）：
**这条规则保留（它只会删指令、不会加指令，风险为零），但不计入任何收益**，
后续若某基准真的需要它再由数据说话。

`e2e` 在默认（复用开）下仍是 **92 passed / 0 failed**；默认代码路径与 §8.36 相同，
`--no-bhome-reuse` 只是隔离旋钮。下一步仍是第二阶段 `switch → 跳转表`——
b_fn 每步的分派还是 8 路比较链，这才是 1.72× 里最大的一块。

## 8.38 switch → 跳转表（第二阶段）：实现正确，真实随机分派上净亏 40%，默认关

### 8.38.1 形状

`lowerSwitch` 给每个 case 生成一整个块：`iconst` + `eq` + `brcond(target=case, target2=下一块)`，
所以 8 路 switch 在 IR 里就是 8 个块、每块三条指令，串成一条 `target2` 链。
`prepJumpTable` 在最终 IR 上把这条链还原成一张表：

```
  cmp eax, hi
  ja  .Ldefault
  cmp eax, lo        ; lo == 0 时省掉
  jb  .Ldefault
  sub eax, lo        ; lo == 0 时省掉
  lea rdx, [rip + .Ljt1_0]
  movsxd rcx, dword ptr [rdx + rax*4]
  add rcx, rdx
  jmp rcx
```

表项用新指令 `.tbl_rel <base> <target>` 写 `target - base`（相对表标签，而不是相对字段末尾），
所以表整个放在 `.text` 里、PE 重基址时不需要动它：4 字节可有符号。表在函数块循环之后输出，
被吃掉的链块（`jt_kind == 2`）连标签一起不再发射。默认关（`--jumptable` 开），另有
`--jt-trace` 打印每块的形状判定。

### 8.38.2 两个 bug（第二个很隐蔽）

**① head 形状判得太严，会静默算错。** 第一版要求"块内恰好 3 条指令"，但
`switch (op & 7)` 的 `%val`（也就是那条 `and`）**是在 head 块里算出来的**——b_fn 的 head 有
25 条指令（前面还有循环体的其它语句）。于是链只能从第二个块（`k = 1`）起算，表的
`lo = 1`、`hi = 6`，**case 0 被静默送进 default**：汇编照样出、程序照样跑，锚点才炸。
修法两条：head 放宽成"≥3 条、term 是 `brcond`、`eq` 在本块、除 term 外块内不得再有
`br`/`brcond`/`ret`"；新增 `jtStop()` 记下"被替换尾部的第一条指令"（`eq`，或喂它的
`iconst`），head 的前缀照常发射、后面接分派。顺带修掉一个连带误判：`%val` 的定义**允许**
在 head 里（只要是前缀，不是被替换的尾巴），旧代码一律算作"在要删的块里"而放弃整张表。

**② asmz 的分隔符写错了。** `.tbl_rel` 里写的是

```zig
var it = std.mem.tokenizeAny(u8, t[8..], " ,`t");
```

把制表符写成了"空格、逗号、反引号、t"这个字符集：反引号在 Zig 字符串里是**普通字符**，于是分隔符集合是"空格、逗号、反引号、字母 t"——
`'t'` 成了分隔符。`.Ljt1_0` 被切成 `.Lj` / `1_0`，报错是 `unresolved label [1_0]`，
而标签表里明明是 `.Ljt1_0`。改成真正的 `\t` 转义即可。这个 bug 编译器一个字都不会提醒，
只能靠"报错里的名字和定义的名字对不上"这一条线索去查。

### 8.38.3 正确性

| 检查 | 结果 |
|---|---|
| b_fn 锚点 | 1745740234（开/关一致） |
| b_sw 锚点 | 1438609444（zsc 关 / zsc 开 / gcc -O2 三方一致） |
| b_swp 锚点 | 2542927600（同上三方一致） |
| `cmp_flow.py` | ALL MATCH（111 例，0 skipped） |
| `e2e` | 92 passed / 0 failed |
| `e2e -Separate` | 92 passed / 0 failed |
| `e2e -ZscArgs --jumptable` | **92 passed / 0 failed** |
| `e2e -ZscArgs --jumptable -Separate` | **92 passed / 0 failed** |

后两行是关键：整套 92 例（含浮点、可变参数、位域、联合、switch 密集的用例）在跳转表
全开下与解释器逐例对齐，分离编译也一样。

### 8.38.4 测量：三组对照

新建 `bench\b_sw.c`（16 路 `switch (op & 15)`，每路只是一个常量不同的 `r_k op= a*K + b`，
500M 步，锚点 1438609444），把"路数太少"这个解释先排除掉。配对测量（3 轮 × 3 次交错）：

| 基准 | 分派 | 比较链 | 跳转表 | delta | 95% 半宽 |
|------|---:|---:|---:|---:|---:|
| b_fn | 7 路，随机 | 1,765.3 | 1,790.0 | −24.7 ms（**−1.4%**） | ±12.47 |
| b_sw | 16 路，随机 | 1,675.8 | 2,821.7 | −1,146.0 ms（**−40.6%**） | ±4.01 |

再做一个"只改可预测性、不改代码形状"的对照 `b_swp.c`（同一份源码，`switch (op & 15u)`
换成 `switch (steps & 15u)`，下标变成 0,1,2,…,15 循环）：

| 版本 | 墙钟（3 轮，含 ~360 ms 采集开销） | 扣开销后 |
|---|---:|---:|
| zsc 比较链 | 1,969 / 1,984 / 2,003 | ≈ 1,624 |
| zsc 跳转表 | 1,797 / 1,795 / 1,787 | ≈ 1,435（**快 11.6%**） |
| gcc -O2（也是表） | 1,407 / 1,409 / 1,352 | ≈ 1,047 |

体积：b_fn 20,480（表）/ 20,992（链）；b_sw 20,992 / 20,992。

### 8.38.5 结论：亏在间接跳转的误预测，不在形状

同一份表代码，把下标从"随机"换成"可预测"，就从 **−40.6%** 翻到 **+11.6%**——
说明分派序列本身没问题，问题在**目标地址由数据决定时，间接跳转每步都要付一次完整误预测**，
而且它的解算点在表装载之后，恢复得比条件跳转更晚。比较链看着"笨"（平均 8.5 个
`mov/cmp/je`），但每个 `je` 的 taken 概率只有 1/16、被预测成 not-taken，
整条链的期望误预测次数同样是 1 次，而每次解算更早、代价更小；多花的几条 ALU 指令
（≈6 个周期）比一次误预测（>15 个周期）便宜得多。

同一批数据里 gcc 对 16 路也用了表（`.rdata` + `movslq table(%r10,%rax,4); add %r10,%rax;
jmp *%rax`，与我们形状一致），随机下标下它落在我们两者之间（≈2,200 ms）：我们**链**赢它
1.30×，它**表**赢我们表 1.28×——同样的机制、同样的代价，说明这个负结果不是我们实现得差。

决策：`--jumptable` **保留为 opt-in、默认关**，不进任何默认路径（编译器无法在编译期
知道下标可不可预测，而可预测的那类才有收益）。7 路时只亏 1.4%，说明"路数多才值得"
这条教科书结论在本机不成立，收益上限被误预测吃掉了。

未决（收益为零，不追）：我们的表和 gcc 的表在 b_swp 上差 22%（1,435 vs 1,047），
两边分派序列一致，怀疑是 case 体布局差异；`--jumptable` 既然默认关，这条不影响交付。

## 8.39 比较链压缩：只留一条 `%val` 装载，默认开（b_fn +4.0%）

§8.38 的结论是"跳转表在这台机器上亏在间接跳转的误预测"，但那条链本身还有一处
纯浪费：`lowerSwitch` 生成的每个链块都以

```
  mov eax, dword ptr [rbp - 664]
  cmp eax, 1
  je  .L1_9
```

开头——`%val` 每链一次重读同一个槽。7 路链就是 7 条装载，占链 uop 的三分之一；
16 路链是 15 条。压缩的办法不换分派方式（分支还是条件跳转，预测行为不变），
只在链头装一次：

```
  mov eax, [val]          ; 一次
  cmp eax, 0
  je  .L1_8
  cmp eax, 1
  je  .L1_9
  ...
  jmp .L1_15              ; default
```

### 8.39.1 实现

复用 §8.38 已经做好的链识别（`jtShape`/`jtStop`/`prepJumpTable`），把模式拆成两条：
`jumptable` 为真时 `jt_kind = 1`（发表字节 + 间接跳转），否则 `jt_kind = 3`（只发
`cmp`/`je`，不发表字节）；`JtTable` 新增 `chain: bool`，链模式跳过 `.tbl_rel` 的输出。
最少路数也分开：表要 ≥4 路（少于 4 路表必然更亏），链压缩 ≥2 路就划算。
入口门控从 `if (jumptable)` 改成 `if (jumptable or chaincmp)`，新开关
`--chaincmp` 默认开、`--no-chaincmp` 关。

### 8.39.2 过程中抓到两个量具/发射 bug

**① `ab_flag.ps1` 会悄悄复用上一轮的二进制。** 它的 `$tag` 只取源文件名，
`-ArgsA ''` 与 `-ArgsA '--no-chaincmp'` 共用同一个 `abA_b_fn.exe`；而这次改代码时
我漏了给 `main.zig` 加 `--no-chaincmp`，A 侧编译其实是**失败**的（unknown option），
脚本只看 `Test-Path $exeA`、于是跑的是上一轮留下的旧 exe——测出来"A 慢 B 快"，
方向虽然碰巧对，但那是旧二进制在替我说话。修法：`$tag` 拼上参数、编译前先删目标
exe、编译没产物立刻 `COMPILE FAILED`。

**② `cmp_flow` 抓到了只在"喂给 GAS"那一关才暴露的 bug。** 链模式下 `JtTable` 里
照样存着目标列表，表字节的输出循环没有区分模式，于是 `.tbl_rel` 被写进了 `.s`。
我们自己的汇编器认识这条伪指令（`e2e` 92/92 全绿、锚点全对），但 GAS 不认识——
`cmp_flow` 把 `.s` 交给 `gcc -c` 时 2 例直接 FAIL。修法即 `JtTable.chain`。
这也说明三关不是冗余：**自产汇编器 + GAS 两条独立通道**，缺一条这个 bug 就漏过去了。

### 8.39.3 测量（A = `--no-chaincmp`，B = 默认；3 轮 × 3 次交错）

| 基准 | 分派 | A（旧链） | B（压缩链） | delta | 95% 半宽 |
|------|---:|---:|---:|---:|---:|
| b_fn | 7 路随机 | 1,793.2 | 1,723.5 | **+4.0%** | ±22.86 |
| b_sw | 16 路随机 | 1,678.1 | 1,547.5 | **+8.4%** | ±3.38 |
| b_swp | 16 路可预测 | 1,630.8 | 1,432.1 | **+13.9%** | ±5.85 |

路数越多、链越长，省掉的装载越多，收益随路数单调上升（7 → 4.0%，16 → 8.4%）。
三个基准的锚点（1745740234 / 1438609444 / 2542927600）在开关两态下都一致。

对 gcc -O2（配对，3 轮 × 3 次）：

| 基准 | zsc | gcc | 比值 | 95% 半宽 | 之前 |
|------|---:|---:|---:|---:|---:|
| b_fn | 1,692.7 | 1,017.6 | **1.663×** | ±0.022 | 1.719×（8.36） |
| b_sw | 1,541.5 | 2,154.4 | **0.716×**（我们快 1.40×） | ±0.008 | 0.74×（8.38 时的单次校验） |
| b_swp | 1,428.8 | 1,012.9 | 1.411× | ±0.014 | — |

体积也跟着降（链块被删、只补 `cmp`/`je`）：b_fn **20.0 KB**（旧链 20.5 KB）、
b_sw 20.5 KB，gcc 都是 37.8 KB。

四个旧基准（b_loop / b_loopv / b_fib / b_sort）不含 `switch`，`-S` 输出与
`--no-chaincmp` **逐字节相同**，因此不在它们身上做配对测量。

### 8.39.4 关卡

`cmp_flow` **ALL MATCH（111 例，0 skipped）**、`e2e` **92 passed / 0 failed**、
`e2e -Separate` **92 passed / 0 failed**、`e2e -ZscArgs --jumptable`
**92 passed / 0 failed**（表模式没有被链压缩的改动带坏）。

### 8.39.5 结论

链压缩是**通用优化**：它只删装载、不动分支、不动布局语义，收益随链长单调增加，
体积还小 0.5 KB；默认开。`--jumptable` 仍默认关（§8.38）。

顺带确认了 §8.38 的机理判断：同样是 16 路，**表**（间接跳转）在随机下标下比旧链
慢 40%，而**压缩链**比旧链快 8.4%——两者的差别只有"分支是条件还是间接"这一项。

下一步看 b_fn 剩下的差距：现在 1.663×，扣掉分派之后，最大的结构性浪费是
`mix()` 没有内联（8 个 case 里有 3 个走 `call`，调用前把实参搬进槽、调用后把活值
重新装载），另外循环卫语句每轮都在重写常量 `500000000`（`mov [472],imm` →
`mov eax,[472]` → `mov [480],eax` 三条）。

## 8.40 identity `ext` 消除：b_fn 1.663× → 1.396×（−15.9%），体积不变

§8.39.5 记的第二条浪费（卫语句每轮重写 `500000000`）看着像"常量没进立即数"，根因却在
**上一条 IR 指令**：`steps` 是 `unsigned`，字面量是 `int`，usual arithmetic conversion 要
把后者转成 `unsigned`，前端于是插了一条转换节点：

```
bb5:
  %57 load : i32 %54          ; steps
  %58 iconst : i32 500000000
  %59 ext : i32 %58, 32       ; int -> unsigned int
  %60 ult : i1 %57, %59
```

`lower.zig:1966` 的短路条件是 `fbits == to.bits and from.signed == to.signed and to.bits >= 32`，
**符号不同就漏下去**，走到 32 位分支后 `imm = 32`（源宽 32）。`emitExt` 对"32 位目标 + 32 位源"
只发 `mov eax,[a]` + `vstore`（x64.zig:2189）——也就是一次纯拷贝。因为每个 IR 值独占一个帧槽，
这次拷贝的实际代价是四条：`mov [472],imm`、`mov eax,[472]`、`mov [480],eax`、`mov ecx,[480]`，
而且它顺带让 peep 的立即数折叠**永远等不到**常量（常量从没直接到达消费者）。

### 8.40.1 实现

`fwd.zig` 新增 pass 2b：把"同宽 `ext`"（`ty=i32` 且 `imm==32`，或 `ty=i64/ptr` 且 `imm==64`）
的结果 alias 到源值，pass 3 的清扫从"只删 load"扩到"load 或 ext"。新开关 `--no-noopconv`
（默认开）。**64→32 截断不做**——只处理真正同宽的，宽度语义一点没动；`zext`（i1→i32）也不碰。

### 8.40.2 汇编前后

卫语句 6 → 3 条：

```
  mov dword ptr [rbp - 472], 500000000     ; 删
  mov eax, dword ptr [rbp - 472]           ; 删
  mov dword ptr [rbp - 480], eax           ; 删
  mov eax, dword ptr [rbp - 1824]
  mov ecx, dword ptr [rbp - 480]           ; 折成 cmp eax, 500000000
  cmp eax, ecx
  jb .L1_6
```

`steps++` 的汇合块 13 → 9 条（`mov [1280],1` / `mov eax,[1280]` / `mov [1288],eax` /
`mov ecx,[1288]` / `add r11d,ecx` 压成 `add r11d,1`）。整个循环体少 7 条指令。

### 8.40.3 测量（A = 默认，B = `--no-noopconv`；3 轮 × 3 次交错）

下表是**并入 `zig/strip-size` 之后**（`76b300f` pe 单数据段 / 512 B 头、`f805697` fmtfold）
重跑的，全文其它处同日的数字口径一致。

| 基准 | 形状 | A（默认） | B（关） | delta | 95% 半宽 |
|------|---:|---:|---:|---:|---:|
| b_fn | 500M 步，8 路分派 + `mix()` | 1,434.6 | 1,706.9 | **−15.9%** | ±4.12 |
| b_sw | 16 路随机 | 1,470.2 | 1,560.0 | **−5.8%** | ±17.33 |
| b_swp | 16 路可预测 | 1,330.8 | 1,444.5 | **−7.9%** | ±11.00 |
| b_sort | 冒泡 50000 趟 | 1,097.9 | 1,098.3 | 0.0% | ±1.80 |
| b_loop | 56 × 200M | 2,454.3 | 2,423.4 | +1.3% | ±52.57 |
| b_loopv | volatile 上界 | 1,140.9 | 1,149.1 | −0.7% | ±7.12 |
| b_fib | 递归 52 | 1,188.1 | 1,195.7 | −0.6% | ±6.40 |

**b_sort 的那 0.9% 是落点，不是改动。** 合并前的树里它曾量到 +0.9%（±10.10），换到合并后
的镜像布局就是 0.0%（±1.80）；为把这件事一次说清，`ab_flag` 新增 `-PadA/-PadB`
（`--pad-fn=N` 在 `-File` 命令行上会被 PowerShell 当成参数名，传不进去，得走不带 `=`
的入口），用同 `--pad-fn=8` 复测当时是 +0.4%（±10.77）。b_loop 的 +1.3%（±52.6）同理是噪声。

对 gcc -O2（配对，3 轮 × 3 次，同样在合并后）：

| 基准 | zsc | gcc | 比值 | 95% 半宽 | 8.39 时 |
|------|---:|---:|---:|---:|---:|
| b_fn | 1,418.9 | 1,016.7 | **1.396×** | ±0.027 | 1.663× |
| b_sw | 1,456.0 | 2,160.7 | **0.674×**（我们快 1.48×） | ±0.008 | 0.716× |
| b_swp | 1,309.9 | 1,015.3 | **1.290×** | ±0.022 | 1.411× |

体积：b_fn **19.0 KB**、b_sw / b_swp **19.5 KB**、b_loop / b_loopv / b_fib 10.0 KB、
b_sort 11.5 KB，gcc 37.3–38.4 KB。比 §8.39 的 20.0 / 20.5 少的那 1 KB 来自另一线程的
`pe` 改动（单数据段 + 512 B 头），**不是**这条 pass 的贡献——本条删的是指令，段按 512 B
对齐，省下的几十字节被 pad 吃掉。

### 8.40.4 关卡

`cmp_flow` **ALL MATCH（111 例，0 skipped）**、`e2e` **92 passed / 0 failed**、
`e2e -Separate` **92 passed / 0 failed**、`verify_bench` **21/21 全对**
（b_fn 1745740234、b_sw 1438609444、b_swp 2542927600 三个新锚点都在）。三关与锚点都是
在合并后的树上重跑的。

### 8.40.5 结论

这条是**通用优化**：删的是"每个字面量一次无意义拷贝"，与基准形状无关（b_fn / b_sw / b_swp
都受益，其余中性），体积不涨，默认开。

b_fn 还剩 1.396×，下一步两处都已定位：
① `mix()` 未内联——3 个 case 走 `call`，实参先搬进槽、返回后活值再重装；
② `add r14d, ecx` 前面那条 `mov ecx, r11d`——`emitBin` 固定把右操作数放 `ecx`，
而这里 `r11d` 本来就是寄存器，可以直接 `add r14d, r11d`。

## 8.41 右操作数直接点名寄存器（`--no-breg-b` 关）

### 8.41.1 起因

8.40.5 点名的第二处浪费：`add r14d, ecx` 前面永远有一条 `mov ecx, r11d`。
`r11d` 就是块内值提升给那个值分配的 home 寄存器，`emitBin` 却固定把右操作数
先搬进 `ecx`，再由 ALU 指令读 `ecx`——x86 明明支持 `add r14d, r11d`。

### 8.41.2 根因

`emitBin`（`x64.zig:2006`）的 32 位路径只有两个操作数入口：

```
if (inl_b) { 命名 bhome / promoted load 寄存器，否则 emitValInto(..., "r10d") }
...
if (!inl_b) vload(e, "ecx", ins.b);   // ← 无条件，vload 只能"装进指定寄存器"
```

`inl_b` 的那条捷径（8.36 的 `--no-promoted-b`）只覆盖"右操作数是**被内联的**
load/小算术链"这一种形状；一旦右操作数是块内提升值（bhome）或普通寄存器值，
就直接落到 `vload("ecx", b)`。而 `vload` 本身知道该值住在哪个寄存器
（`mov ecx, r11d`），它只是被要求先搬一次。

### 8.41.3 实现

`x64.zig` 新增两个小工具：

- `aluRegOf(e, f, v)`：这个值现在住在哪个 32 位寄存器——依次查
  `bhome`（块内 home 池 `r11d/r8d/r9d`）、`vloc`（寄存器分配器放的
  `r12d…edi`）、`promotedLoadReg`（被提升的标量局部）。
- `needsCl(op)`：`shl/lshr/ashr/sdiv/srem/udiv/urem` 这七种必须走 `cl/ecx`。

`if (!inl_b) vload("ecx", ins.b)` 改成：先试 `aluRegOf`，拿到寄存器且
**不等于目的寄存器 `rA`** 就直接当 `rB`，否则退回原来的 `ecx` 拷贝。
三道护栏：

1. `needsCl` —— 移位/除法不能换寄存器；
2. `constI32 != null` 时不接管 —— 让 peep 继续把常量折成立即数；
3. `rB != rA` —— 两侧同名寄存器会让 `y + x`（x、y 不同值）静默算成 `x + x`。

新开关 `--no-breg-b`（默认开，关掉即回到 8.40 的形状）。

**踩到的坑**：第一版多加了 `!inl_a` 护栏，汇编**一行没变**。原因是这些指令的
左操作数本来就是 promoted-local load，`prepInline` 给 `a` 打了 `inl_a`，
而 `emitValInto` 对 `promotedLoadReg` 只发一条空操作（值已在 `rA` 里）。
去掉该护栏后立刻命中，且安全：`emitValInto` 的 scratch 只有 `rax`/`r10d`/`rdx`，
从不碰 `r11d/r8d/r9d` 与 `loc_pool32`。

### 8.41.4 汇编变化

b_fn 的 `-S` 输出 **2334 → 2327 行**，7 处 `mov ecx, rXX` 消失，其中热循环里的一处：

```
-  mov r10d, dword ptr [rbp - 1816]
-  and r10d, 3
-  mov r11d, 1
-  add r11d, r10d
-  mov ecx, r11d            ← 删
-  add r14d, ecx            ← 改
+  mov r10d, dword ptr [rbp - 1816]
+  and r10d, 3
+  mov r11d, 1
+  add r11d, r10d
+  add r14d, r11d
```

### 8.41.5 测量（3 轮 × 3 次交错，A = 默认，B = `--no-breg-b`）

`ab_flag.ps1 -ArgsA '' -ArgsB '--no-breg-b'`：

| 基准 | 形状 | A（默认） | B（关） | A 相对 B | 95% 半宽 |
|------|------|---:|---:|---:|---:|
| b_sw | 16 路随机 | 1,435.1 | 1,486.6 | **−3.5%** | ±1.96 |
| b_swp | 16 路可预测 | 1,287.0 | 1,312.5 | **−1.9%** | ±0.78 |
| b_fn | 8 路随机 + 调用 | 1,435.2 | 1,428.8 | +0.4% | ±0.88 |
| b_sort | 冒泡 | 1,080.6 | 1,082.5 | −0.2% | ±1.18 |
| b_loop | 常量上界 | 2,433.1 | 2,442.7 | −0.4% | ±0.71 |
| b_loopv | volatile 上界 | 1,172.6 | 1,167.0 | +0.5% | ±1.08 |
| b_fib | 递归 52 | 1,216.5 | 1,215.4 | +0.1% | ±0.20 |

**b_fn 只有 0.4%（且方向不利），这是这条 pass 最反直觉的一处。** b_fn 每轮要走一次
8 路**不可预测**的 switch，每个分支只省 1 条指令，而每轮 ~20 cycles 花在分支误预测上
（`call mix` 也算），前端省一条指令完全被吃掉。b_sw / b_swp 的分支更长、更密集
（16 路、每路 6–10 条指令），才把这一条指令体现出来。

对 gcc -O2（配对，3 轮 × 3 次）：

| 基准 | zsc | gcc | 比值 | 95% 半宽 | 8.40 时 |
|------|---:|---:|---:|---:|---:|
| b_fn | 1,470.2 | 1,032.0 | **1.425×** | ±0.023 | 1.396× |
| b_sw | 1,474.8 | 2,203.1 | **0.669×**（我们快 1.50×） | ±0.009 | 0.674× |
| b_swp | 1,304.5 | 1,017.8 | **1.282×** | ±0.019 | 1.290× |

**b_fn 的 1.396 → 1.43 不是这条 pass 造成的**：同一二进制上的本条 A/B 是 +0.4%（±0.9），
`--pad-fn=8` 平移也只值 −0.8%（±2.8）。这一段树被另一线程推进了
（`06e8230` runtime 的 atexit 处理器改放堆上、再合入 `zig/strip-size`），
绝对时间整体上移约 2%（gcc 侧 1,016.7 → 1,020~1,034 同样变慢），体积则 19.0 → **15.0 KB**。

体积：b_fn **15.0 KB**、b_sw / b_swp **15.5 KB**，gcc 37.8 KB。本条不改体积（删的是指令，
段按 512 B 对齐，7 条指令被 pad 吃掉）。

### 8.41.6 关卡

`cmp_flow` **ALL MATCH（111 例，0 skipped）**、`e2e` **92 passed / 0 failed**、
`e2e -Separate` **92 passed / 0 failed**、`verify_bench` **21/21 全对 + 全部 ≥1 s**。

### 8.41.7 结论

通用优化，默认开：删的是"右操作数先搬进 `ecx`"这一步，与基准形状无关；
分支密集的基准（b_sw −3.5%、b_swp −1.9%）拿得到，分支误预测主导的 b_fn 拿不到。

b_fn 剩下的 1.43× 几乎全在 `mix()` 上：3 个 case 走 `call`，实参先搬槽
（`mov [1168], eax`）、返回后活值再重装（`mov eax, [1832]` 一类）。下一步要做
**调用内联**（IR 级克隆小函数体），这是唯一还能把 b_fn 拉回 1.1× 量级的手段；
本条把"循环里每条 ALU 少一次搬运"这条支线清完了。

---

## 8.42 调用内联（IR 级克隆小函数体）

### 8.42.1 起因

§8.41 的结论把 b_fn 剩下的 1.4× 指给了 `mix()`：热循环三个 case 走 `call`，实参先搬槽
（`mov dword ptr [rbp - 1168], eax`）、返回后活值再重装（`mov eax, dword ptr [rbp - ...]`）。
这条 pass 就是把这个调用点消掉：把被调函数体整段克隆进调用者。

### 8.42.2 形状与准入

`canInline`：`gi != fi`（不克隆自己）、`defined`、非 variadic、**被调函数不直接自递归**、
`nblocks ∈ [1, 32]`、`ninst ≤ 24`、`nvals ≤ 96`、体内至少一条 `ret`。
同名被调函数在一个调用者里最多克隆 8 次、单个函数最多 32 个克隆点（体积护栏）。

克隆流程（`inlineAt`）：

1. 调用点**前面**插一条结果槽 `alloca`（`imm = f.nmem`，`nmem += 1`）；
2. 把块在调用点处劈开，尾部整体挪进新块 `cont`（只改链，不动指令号）；
3. 为被调函数的每个块 `newBlock` 建映射，逐条克隆（`.arg` 不克隆，直接记
   `vmap[arg.dst] = call.args[k]`；`alloca` 的槽号按调用者的 `nmem` 重定基）；
4. 全部克隆完再统一重写 `a/b/args/target/target2`（防跨块前向引用）；
5. 每条 `ret` 变成 `[slot] = v; br cont`；调用点本身变成 `br bmap[0]`；
6. `cont` 头部插一条 `load slot`，`subst` 重写全函数里该调用的旧用处。

`--no-inl` 关掉，`--inl-max=N` 改体积上限，`--inl-report` 打克隆点。

### 8.42.3 三个坑

**（1）`newInst` 只在 `dst != NO_VAL` 时分配值号。** 合成指令若不显式给 `.dst = 0`
（"本指令产出一个值"的标记），`dst` 会留成 `NO_VAL`，后续 `fwd` 的
`is_alloca[ins.dst]` 直接 `index out of bounds: 4294967295`。凡是用 `newInst` 造指令
（结果槽 `alloca`、`cont` 头的 `load`、`ret` 前的 `store`）都必须显式标 `dst`。

**（2）`prepBHome` 的候选标记依赖"定义号小于使用号"，这是隐含前提。** 第一版改完后
`multi1` / `cb_multi` 输出 `4 0 0` / `0 11 12`（`call_clash2(4)`、`clash(2)`、
`twice(21)` 结果为 0），`--no-bhome` 才能恢复。链接模式汇编里能直接看到形态：
结果槽那张 `%69 = load %60` 只把值写进了块内 home（`r11d`），**槽 [rbp-560] 一次都没写过**，
而 `printf` 的实参按槽读（`mov r8d, dword ptr [rbp - 560]`），读到 0。

根因在 `prepBHome` 的候选扫描：它在**同一个按指令号遍历的循环**里既写 `cand[dst] = true`
又做使用侧否决（`ins.args[k]` 无条件否决）。正常 lowering 下定义的指令号一定小于使用，
所以"否决先写、定义后把它重新点亮"不会发生；内联劈块之后指令号不再跟随控制流，
`%69` 的使用（`printf`）号比定义小，否决被后面的 `cand[dst] = true` 覆盖，于是一个
**被 `printf` 按槽读的值拿到了块内 home**，槽就再也没人写。

改法是把候选扫描拆成两遍：先只登记定义，再统一施加使用侧否决。这条与内联无关——
任何会打乱"定义号 < 使用号"的改动（块旋转、布局、以及以后的 mem2reg）都会踩到它，
属于**潜伏的真误编译**，本条顺手修掉。

**（3）递归函数不能克隆。** `fib` 是 `int fib(int n)`，从 `main` 看 `gi != fi`，准入通过；
8 个调用点各克隆 20 条指令，`main` 里多出 1 KB，而克隆体内部仍然递归调用 `fib`，
`fib` 本身一条也删不掉——b_fib 实测 **0.0%**（±2.9），纯体积亏损（5,632 → 6,656 B）。
`canInline` 加了直接自递归否决，体积回到 5,632 B。

顺带补上**死函数清扫**（`pruneDead`）：`static` 函数如果调用点全被克隆掉、也没有
`faddr` 取址，就置 `defined = false`，不再进镜像（`--no-inl-prune` 可关）。b_fn 的
`__st0_mix` 内联 3 处后整个函数被删掉，所以 b_fn 的体积一分不涨。

### 8.42.4 生效范围与汇编

b_fn：`-S` **2,327 → 2,373 行**（3 处 `mix` 各 19 条指令），输出锚点 `1745740234` 正确。
e2e / 分离编译 / `cmp_flow` 全绿（见 8.42.6）。

### 8.42.5 A/B（内联开 vs `--no-inl`，3 轮 × 3 次）

| 基准 | 开 | 关 | 差 | 95% 半宽 | 说明 |
|------|---:|---:|---:|---:|---|
| b_fn | 1,432.1 | 1,438.6 | **−0.4%** | ±3.20 | 复测 1,430.1 / 1,433.3 = −0.2%（±5.03） |
| t_inl（诊断用叶子 helper） | 538.0 | 550.7 | **−2.3%** | ±10.79 | 每轮 4.4 cycles，乘法依赖链主导 |
| b_fib | 1,184.7 | 1,185.0 | 0.0% | ±2.88 | 加自递归否决后两边二进制相同 |

**b_fn 拿不到收益是 §8.41 已经量到的那件事的延续**：每轮一次 8 路不可预测 switch，
误预测就吃掉 ~20 cycles，`call`/`ret` 的 2~3 cycles 在乱序窗口里本来就被掩盖了。
反过来，形状最简单的叶子 helper（`t_inl`：`s = mix(s, i & 7)`）也只有 2.3%——因为
内联后实参仍要经过结果槽（`store` + `load`），这一步要等 mem2reg 才消失。

体积（7 个基准，内联开 vs `--no-inl`）：**逐个相同**（5,632 / 5,632 / 5,632 / 7,168 /
14,848 / 15,360 / 15,360），死函数清扫把 b_fib 和 b_fn 的克隆开销抵掉了。

对 gcc -O2（配对，3 轮 × 3 次）：

| 基准 | zsc | gcc | 比值 | 95% 半宽 | 体积 |
|------|---:|---:|---:|---:|---|
| b_fn | 1,421.7 | 1,015.8 | **1.400×** | ±0.013 | 14.5 KB / 37.8 KB |

### 8.42.6 关卡

`cmp_flow` **ALL MATCH（111 例，0 skipped）**、`e2e` **92 passed / 0 failed**、
`e2e -Separate` **92 passed / 0 failed**。

### 8.42.7 结论

**默认开，但它不是 b_fn 的那把钥匙。** 通用性上它是干净的（叶子 helper 一律 −2.3%，
体积零增长、死代码被顺手清掉），但对分支误预测主导的 b_fn 只值 0.2~0.4%（噪声量级）；
b_fib 这种递归基准完全拿不到，已由自递归否决挡掉。

真正的下一步是**完整 mem2reg**：内联之后实参/返回值仍然要走结果槽，跨块的 8 个解释器
局部变量仍然每轮落槽重装，这两笔都只能靠"把局部变量提升成 SSA 值 + 插 phi"消掉。
本条的产出是：内联这条支线通了（并顺手修掉一个潜伏误编译），下一轮可以直接在
内联后的 IR 上做 mem2reg。

## 8.43 移位常量直接用 `imm8`（`shl r32, imm8`）

### 8.43.1 起因：字面量移位要过自己的槽

b_fn 的 `-S` 里，`mix()` 的 `x << 2` / `x >> 3` 一律是三条指令：

```
  mov dword ptr [rbp - 136], 3      ; 字面量 3 落槽
  mov ecx, dword ptr [rbp - 136]    ; 再从槽里读回 cl
  shr r11d, cl
```

`cl` 只在**变量计数**时才是必需的；计数量是字面量时 x86 直接吃 `imm8`。
b_fn 每轮（500M 步）要过 3 处 `mix`，每处 2~3 次移位，白扔一存一装。

### 8.43.2 改法

`emitBin` 里新增

```zig
const shift_imm: ?i32 = if (!w64 and !no_shift_imm and
    (ins.op == .shl or ins.op == .lshr or ins.op == .ashr))
    constI32(e, f, ins.b) else null;
```

- 右操作数装载：`if (shift_imm == null) vload(e, "ecx", ins.b);`
- 三条 op 各出 `shl/shr/sar r32, imm8`，计数取 `@as(u32, @bitCast(c)) & 31`
  （与 x86 原生 `cl` 掩码语义一致，`>=32` 的行为没有改变）。
- 开关：`--no-shift-imm`（`x64.no_shift_imm`），供 A/B 与回退。

顺手让「常量右操作数」在非移位路径上也直接 `mov ecx, {imm}`，不再回读槽。

### 8.43.3 同批试过并**回退**的一条：死 `alloca` 的 `lea`

读 b_fn 汇编时看到每个块的 `.alloca` 都发

```
  lea rax, [rsp + 296]
  mov qword ptr [rbp - 272], rax
```

紧跟一条写 `rax` 的指令，看着是纯死代码，于是加了 `addrEscapes(f, v)`：
「某 alloca 的所有使用者都是 `load`/`store` 就认为地址不逃逸，两条都不发」。

**这是错的，e2e 从 92/92 掉到 27 passed / 65 failed**（`exit -1073741819`，
访问违例）。根因：局部变量访问走的就是这个指针槽——

```zig
// x64.zig: emitBaseReg
.val => e.emit("  mov {s}, qword ptr [rbp - {d}]\n", .{ reg, off(fd.base) }),
```

`AddrFold.kind = .val` 是**唯一**给未提升局部变量寻址的路径，`directMem` 只处理
`.gaddr`/`.gsym`。也就是说 `lea` + 槽存不是死代码，而是「指针在槽里、每次访问读一次」
的设计。判据必须细到「这条 `load`/`store` 是否走了 `locOf`/折叠路径」，不是按
「有没有用它当 call 实参」。已整体回退，**别再从 `addrEscapes` 这个方向试**。

### 8.43.4 A/B（默认 vs `--no-shift-imm`，3 轮 × 3 次）

| 基准 | 开（imm8） | 关（走 cl） | 差 | 95% 半宽 |
|------|---:|---:|---:|---:|
| b_fn | 1,366.2 | 1,427.8 | **−4.3%** | ±8.48 ms |
| b_swp | 1,274.3 | 1,288.7 | −1.1% | ±10.33 ms |
| b_sort | 1,080.1 | 1,077.6 | +0.2% | ±6.53 ms |
| b_loop | 2,411.0 | 2,412.1 | 0.0% | ±16.12 ms |
| b_sw | 1,453.4 | 1,437.5 | +1.1% | ±3.47 ms |

b_fn 的 −61.6 ms 是本轮唯一的大数（远在噪声外，`se = 4.33`）：每轮省掉的
一存一装正好落在 500M 步的依赖链上。b_sw 的 +1.1% 是**布局敏感**（该基准历来
对指令落点反应最大，§8.41/§8.38 也有同样现象），b_swp 同时 −1.1%，净值为零；
真正的判断依据是 b_fn。

### 8.43.5 对外（配对，3 轮 × 3 次）

| 基准 | 对比 | zsc | 对手 | 比值 | 95% 半宽 | 体积 |
|------|------|---:|---:|---:|---:|---|
| b_fn | gcc -O2 | 1,345.1 | 1,015.8 | **1.324×**（原 1.400×） | ±0.032 | 14.5 KB / 37.8 KB |
| b_fn | goc | 1,357.9 | 2,429.1 | **0.559×** | ±0.005 | 14.5 KB / 8.0 KB |

b_fn 对 gcc 从 1.400× 拉回到 **1.324×**，约等于把 §8.42 内联拿不到的 4% 从
「字面量移位」这笔账上补了回来。

### 8.43.6 体积

7 个基准（开 vs `--no-shift-imm`）**逐个相同**：
5,632 / 5,632 / 5,632 / 7,168 / 14,848 / 15,360 / 15,360。省下的
`mov [slot], imm` + `mov ecx, [slot]` 是 7~14 字节，落在 PE 节对齐的余量里。

### 8.43.7 关卡与结论

`cmp_flow` **ALL MATCH（111 例，0 skipped）**、`e2e` **92 passed / 0 failed**、
`e2e -Separate` **92 passed / 0 failed**、`verify_bench` **21/21 且全部 ≥ 1 s**。

**默认开。** 这是一条「读汇编读出来的、完全通用」的改动：凡是字面量移位都省两条
指令，代价为零。它也把一条死路（死 `alloca` lea）钉死在文档里，避免下一轮再踩。

## 8.44 C 局部变量直接 `[rbp - N]` 寻址（去掉 `.alloca` 的 `lea` 与指针槽）

### 8.44.1 起因：一个局部变量、两次寻址

b_fn 的 `-S`（`--no-peep`）里，每个 C 局部变量都是三步一套：

```
  lea rax, [rsp + 296]              ; .alloca：算地址
  mov qword ptr [rbp - 496], rax    ; 存进自己的值槽
  ...
  mov rcx, qword ptr [rbp - 496]    ; 每次访问：取一次地址
  mov dword ptr [rcx], eax          ; 再间接写
```

访问一次要三条，其中两条纯粹是为了「拿到地址」。§8.43 已经证明不能按 IR 用途
（`addrEscapes`）删这套，因为 `AddrFold.kind = .val` 的 `emitBaseReg` 就是
`mov {reg}, qword ptr [rbp - off(base)]`，删了就没路可走。但**发射阶段**知道
更多：如果这个 alloca 的全部使用者都是"直接读写它本身"的 `load`/`store`，那它
从来没有被取过地址，内存操作数里直接写 `[rbp - N]` 就够。

### 8.44.2 改法

`x64.zig` 新增三件东西：

- `Asm.frame: u32`：在 `frame_size` 算完处记下 `sub rsp, N` 的 N；
- `localOff(e, imm)`：局部变量本体的偏移 `frame - (32 + 160 + 8*imm)`，
  `frame <= from_rsp` 时返回 null（帧未知）；
- `directLocal(e, f, v)`：`v` 是 alloca、**没有**被 `locOf` 提升（提升过的本来
  就按值槽走）、所有使用者都满足 `p.a == v` 且 `p.op` 是 `load`/`store`、
  没有 `e.inl[i] & 8`（被内联折叠掉的 store 说明那个写已经跟着调用点走了）
  → 返回 `[rbp - N]`。

四处接入：`.alloca` 命中就整条不发；`.load` / `.store` 的 `mem` 直接用它（优先于
`foldFor`）；`emitLoadBody` 里也先试一遍，供「单用途 load 被内联到使用点」的情况。
开关 `--no-dead-alloca`。

第一版还加了「同基本块」限制，结果 b_fn 汇编**零变化**——局部变量的 load 多数在
别的块（`blk=11/4` 那种），限制一去掉才见效（b_fn 2344 → 2326 行，
`lea rax, [rsp +` 从 9 处降到 5 处，热循环里 `mov r11d, [rbp - 544]` 变成
`mov r11d, eax`）。代价是 e2e 掉到 88/92，`charptr` 死循环——见下一节。

### 8.44.3 真正被踩中的是两个 peep 事实 bug

`charptr` 是 `char s[6] = {...}; char *p = s; while (*p) { len++; p++; }`，
开新路径后编出来的循环体是：

```
.L0_2:
  add r12d, 1
  lea rax, [rbp - 752]        ; &s     ← 本该是 mov rax, qword ptr [rbp - 744]
  movsxd rcx, dword ptr [rbp - 296]
  lea rax, [rbp - 752]        ; &s
  add rax, rcx                ; &s + 1
  mov qword ptr [rbp - 744], rax
.L0_1:
  mov rax, qword ptr [rbp - 744]
```

每轮都把 `p` 重置成 `s + 1`，永远走不到结尾的 0。根因在 peep 的 `foldPass`：
它是一趟**线性扫描 + 线性事实表**，`label` 处 `reset()` 故意保留 `.faddr` 事实
（这是「局部变量的地址跨块复用」的设计），但表里没有「这个槽会不会被重写」的信息：

1. 入口 `p = s` 把槽 744 记成 `.faddr(&s)`；
2. 循环体把 `p` 重写成 `p + 1`——**这是一次写**，可 `reset()` 在 `.L0_1` 处
   仍然保留着入口那个事实；
3. 回到 `.L0_1` 的线性扫描看到 `mov rax, [rbp - 744]`，折成 `lea rax, [rbp - 752]`。

修法一（`FnSlots.multi` + `Cache.single_store`）：`scanFrames` 顺手统计每个槽
被写了几次，**只有整个函数只写一次的槽**才允许 `.faddr` 事实跨 label。
`p` 被写两次（入口 + 循环体），事实在 label 处直接丢掉。这正好等价于原来那条
隐含假设（`.alloca` 在入口块写一次，任何能到 label 的路径都已经过了它）。

修法二（`firstOperandIsReg`）：`regfa[]` 记录「某寄存器里是帧地址」，之前只在
`mov` 指令上维护；`add rax, rcx` 这种非 mov 指令 materialise 完 `lea` 之后
**没有清 `regfa[rax]`**，于是后面 `mov [rbp - 744], rax` 会把 `&s + 1` 记成
`.faddr(&s)`，把错误的事实再传播一层。现在非 mov 指令只要第一个操作数是这个
寄存器（即写它），`regfa` 立刻清掉；`movsx r11d, byte ptr [rax]` 这种「只在
内存操作数里当基址」的读不动事实。

这两条都是**潜伏已久**的通用 bug，只是旧代码里那条 `mov rax, [rbp - 744]` 前面
另有指令把 rax 的事实清掉了，所以从没被触发。本轮把中间那条 `mov` 拿掉之后，
事实链才接上、bug 才现形。

排障时另一个坑：e2e 报的 `FAIL charptr : compile rc=1` **不是编译失败**，而是
上一轮挂住的 `charptr.exe`（死循环那个）占住了输出文件，`zsc: cannot write ...
FileBusy`。先 `Stop-Process` 掉残留 exe 再看真实结果。

### 8.44.4 A/B（默认 vs `--no-dead-alloca`，4 轮 × 3 次）

| 基准 | 开（直寻址） | 关（走 lea + 槽） | 差 | 95% 半宽 |
|------|---:|---:|---:|---:|
| b_fn | 1,337.3 | 1,358.9 | **−1.6%** | ±1.92 ms |
| b_sw | 1,426.2 | 1,450.5 | **−1.7%** | ±5.59 ms |
| b_swp | 1,259.9 | 1,263.3 | −0.3% | ±7.36 ms |
| b_sort | 1,078.0 | 1,078.8 | −0.1% | ±7.81 ms |
| b_loop | 2,399.1 | 2,399.7 | 0.0% | ±8.17 ms |
| b_loopv | 1,135.6 | 1,130.1 | +0.5% | ±4.28 ms |
| b_fib | 1,179.1 | 1,178.6 | 0.0% | ±2.19 ms |

b_fn −21.5 ms（`se = 0.98`，10 倍于噪声）与 b_sw −24.3 ms 是本轮的实数；
b_loopv 的 +0.5%（5.4 ms）略超 95% 半宽，属于布局敏感那一档，绝对值太小，
不足以抵掉两个 −1.6%。

### 8.44.5 对外（配对，2 轮 × 3 次）

| 基准 | 对比 | zsc | 对手 | 比值 | 95% 半宽 | 体积 |
|------|------|---:|---:|---:|---:|---|
| b_fn | gcc -O2 | 1,336.9 | 1,014.8 | **1.317×**（原 1.324×） | ±0.019 | 14.5 KB / 37.8 KB |
| b_swp | gcc -O2 | 1,263.5 | 1,012.7 | **1.248×**（原约 1.29×） | ±0.025 | 14.5 KB / 37.8 KB |
| b_sort | gcc -O2 | 1,078.3 | 1,027.8 | **1.049×** | ±0.017 | 7.0 KB / 37.3 KB |
| b_sw | gcc -O2 | 1,439.0 | 2,155.8 | **0.667×** | ±0.015 | 14.5 KB / 37.8 KB |

### 8.44.6 体积

7 个基准：5,632 / 5,632 / 5,632 / 7,168 / 14,848 / 14,848 / 14,848。
b_sw 与 b_swp 从 15,360 掉到 **14,848（−512 B）**，b_fn 仍是 14,848，其余不变。
省掉的 `lea` + `mov [slot], rax` + `mov rcx, [slot]` 每个局部变量十来个字节，
到了一节对齐的余量就整块掉下来。

### 8.44.7 顺带复核：`--peep-dse-lea` 恢复中性

本轮开始前记过一笔：`dsePass` 删掉死存储时连带删那个孤立的 `lea`，b_fn 稳定
**+2.3%**（两轮一致），所以设成 opt-in。修完 `.faddr` 失效后复测
（4 轮 × 3 次）：1,333.8 vs 1,333.5，**0.0%**（±3.47 ms）。也就是说那 2.3%
不是「删 `lea` 有害」，而是 peep 事实错乱带来的落点抖动。仍保持 opt-in——
收益为零，没必要把它塞进默认路径。

### 8.44.8 关卡与结论

`cmp_flow` **ALL MATCH（111 例，0 skipped）**、`e2e` **92 passed / 0 failed**、
`e2e -Separate` **92 passed / 0 failed**、`verify_bench` **21/21 且全部 ≥ 1 s**。

**默认开。** 这是第一篇真正把「局部变量寻址」这条链缩短的改动：一个变量从
「`lea` + 槽存 + 每次访问读槽」变成「访问时直接 `[rbp - N]`」。收益 1.6~1.7%
看着不大，但它是**每条局部变量访问都省两条指令**的通用结构性改动，热循环里
`mov r11d, [rbp - 544]` → `mov r11d, eax` 这种就是它。
本轮更大的收获其实是顺手挖出的两个 peep 事实 bug（跨 label 的 `.faddr`、
非 mov 写寄存器后的 `regfa`），它们解释了此前几次「删指令反而变慢」的怪现象。

## 8.45 死零初始化 + 活性加权发牌 + 小循环头对齐（2026-12-27）

### 8.45.1 起因：计数器在槽里往返

8.44 之后先把 `--jumptable` 这条线收尾：b_swp 上只 **+0.4%**，说明"下标可预测的 switch"
本来就不是瓶颈，不值得再投入。于是换个问法：**热循环里最贵的那条指令是什么**。

写了一个 12 行的微基准 `out-cmp/cnt.c`：

```c
int main(void){ int i,s=0; for(i=0;i<400000000;i++) s += i & 1; printf("s=%d\n",s); return 0; }
```

zsc 203.5 ms、gcc 104.3 ms，**−48.7%**。反汇编对照：gcc 把 `i` 和 `s` 都放在寄存器里
（`add $2,%eax` / `and $1,%edx` / `add %edx,%ecx`），我们每轮还有
`mov r13d, [rbp - N]` / `mov [rbp - N], r13d` 这种**落槽往返**。也就是说：局部变量已经能
直寻址了（8.44），但**循环计数器/累加器仍然被当成内存值用**。

### 8.45.2 改法一：删掉死零初始化

`prepLocals` 里有一步无条件给每个被提升的局部发 `mov reg, 0`（C 的 `int x;` 初始化语义）。
但绝大多数 C 代码的写法是**先写后读**：

```c
for (int i = 0; i < n; i++) { ... }     // .alloca 后紧跟 store 0
```

而且如果 `.alloca` 写在循环体内（很多基准都这么写），这条零初始化**每轮重放一次**，
纯浪费。新增 `storedBeforeRead(f, ins)`：从 `.alloca` 往后扫同一段直线代码，遇到
"对这个槽的 store" 就返回 true（说明零值从不被观察），遇到 "load" 或块结束就返回 false。
只有返回 false 时才发 `mov reg, 0`。开关 `--zero-all-locals` 可恢复旧行为。

单独量化（排序两侧都开）：b_swp **−6.3%**（−78.9 ms）、b_sw **−3.8%**（−57 ms）。
这两个基准的局部声明都写在循环体里，收益全在"每轮重放"上。

### 8.45.3 改法二：按使用次数发牌，再加循环活性加权

原来的寄存器发牌（8.x 早先的 `prepLocals`）是**按 `.alloca` 出现顺序**轮流发 `r13/r14/r15/...`。
顺序发牌等于"谁先声明谁占好寄存器"，对 `for` 循环里的累加器极不友好。改成按
**使用次数**降序贪心发牌（`cand[]`/`cnt[]`，计数用 `+%=` 防溢出）。

第一版只做这一件事，结果**一半对一半**：

| 基准 | 排序 vs 顺序 |
|---|---:|
| b_swp | **−7.9%**（1166 vs 1267 ms） |
| b_sw | **+1.6% ~ +5.5%（变慢）** |

查 b_sw 的汇编：`a`/`b` 各被用 16 次，把 `r0..r7`/`acc`（各 4 次）全挤掉了——但那 8 个
循环变量**跨回边活着**，每次迭代都要存回/重载，使用次数少不等于不重要。
**"使用次数"不是活性，"跨回边活着"才是。**

于是补上真正的循环活性信息（全部在 `prepLocals` 内，不引新文件）：

1. 每块 `gen`/`kill` 位图（`u64`，candidate 索引位）；
2. 逆序不动点求 `live_in`；
3. 用 `order`/`pos` + Warshall 传递闭包（`u64` 行）判定**回边**：P→H 且 H 可达 P；
4. 加权：`live_in[H]` 里被提升的局部 **+weight**；循环头 `brcond` 直接测试的局部
   （经 `loadSrcOf` 追链）**再加一档**——这是最热的那个值，必须留在寄存器里；
5. 然后才贪心发牌。

加权后 b_sw 的退化消失，排序从 opt-in（`--rank-locals`）**改回默认开**
（`--no-rank-locals` 可关）。

### 8.45.4 坑：b_loop 被拉出 2× 的"落点悬崖"

改完第一版之后 b_loop 从 2397 ms 变成 **4778 ms**。逐字节对比 `loop_new.s` 与
`loop_old.s`：内层循环的指令**完全相同**，唯一差别是少了一条 `mov r13d,0`（5 字节），
循环头地址从 `0x86` 移到 `0x7f`——正好落进 64 B 取指行最后 18 字节里。
这就是 8.34 记录过的"小循环前端受限 1.95×"现象，**换了个触发器又出现一次**。

试过 `--align=16`（2860 ms）、`--align64`（2899 ms）、`--pad-fn=4`（2896 ms）都能救回来，
但这些都是"手动把落点挪到好位置"，本质还是在赌。结论：**这不是优化收益的损失，
而是落点运气；要用对齐把运气变成确定性。**

但**全局对齐是毒药**（8.33 已记过一次）。本轮把对齐收窄到"只有小循环"：

- `loopSpan()`：按最终布局位置累计 span 内的 IR 指令数；
- 新增 `pub const small_loop_insns = 20`，**只对齐 span ≤ 20 条 IR 指令的循环头**；
- `align_loops` 4 → **5（32 B）**；`no_align` 默认改 **false**（这个开关此前默认 true，
  所以历史上所有"对齐"扫描其实都没生效，8.28 记过一次同类问题）。

实测 span：b_loop 内层 15 / 外层 41；b_loopv 16 / 43；b_fib 15；b_sort 16、24、52、58；
b_fn 24 + 80；b_sw/b_swp 24 + 91/92。**只有 ≤20 的那几个被对齐**，b_sort 的热循环
（52/58）和所有 switch 循环（80–92）完全不动。对照：`--align64` 会把 b_sort
从 1080 ms 打成 **2368 ms**，确认阈值不能放开。

### 8.45.5 坑：`.p2align` 让 `cmp_flow` 误报 11 例

加上 `.p2align` 之后 `cmp_flow.py` 突然 11 例 MISMATCH：`jmp #185` vs `#184`，
gcc 一侧多 1–2 条指令。

根因不是代码生成错，是**汇编器语义差**：

```
jmp .L0_5
.p2align 5
.L0_5:
```

GNU as 保留这 2 字节 `jmp`；asmz 的 `padJmpToNop` 把"跳转与目标之间只有 padding"
的 `jmp` 原地改成 nop（字节数不变，语义相同），而 nop 在工具里被当 padding 丢掉。
于是 zsc 侧少一条 `jmp`，两条流的索引全部错位。

修法写在工具侧（`stream()`）：把"跳到紧邻下一条指令"的 `jmp` 从**两侧**都删掉，
再按旧→新索引重映射所有分支目标（`remap`）。这是因为
**zsc 的自产汇编器本来就会把它翻成 nop**，比较的应当是最终指令流而不是源文本。
修完 `ALL MATCH (0 skipped)`，111 例。

### 8.45.6 A/B（默认全开 vs `--no-local-prio` = 8.44 行为，3 次 × 4 轮配对）

| 基准 | 开（默认） | 关（8.44） | 差 | 95% 半宽 |
|------|---:|---:|---:|---:|
| b_loop | 2,396.8 | 4,776.2 | **−49.8%** | ±— |
| b_loopv | 1,133.4 | 2,237.3 | **−49.3%** | — |
| b_swp | 1,167.0 | 1,252.9 | **−6.9%** | ±2.11 ms |
| b_fn | 1,255.8 | 1,329.1 | **−5.5%** | ±8.72 ms |
| b_sw | 1,442.7 | 1,419.5 | +1.6% | ±5.92 ms |
| b_sort | — | — | −0.2% | — |
| b_fib | — | — | −0.1% | — |

分解测量（把两个机制分开量）：

| 基准 | 只删零初始化 | 只加排序（无活性） | 排序 + 活性 |
|---|---:|---:|---:|
| b_swp | −6.3%（−78.9 ms） | — | −6.9% |
| b_sw | −3.8%（−57.0 ms） | −1.2% | +1.6% |

**读法**：b_loop/b_loopv 的 −50% 是**消除悬崖**，不是新增收益——这两个基准在 8.44
本来就该是 2.4 s 档，是删掉 5 字节零初始化把它们推下了悬崖。真正的收益是
b_swp −6.9%、b_fn −5.5%，来源拆开就是"删零初始化"（−3.8 ~ −6.3%）+ "活性加权发牌"（−1.2%）。
b_sw 的 +1.6% 是本轮唯一退化，考虑到它绝对领先 gcc 0.67×，先接受。

### 8.45.7 对外（配对，2 轮 × 3 次）

| 基准 | 对比 | zsc | 对手 | 比值 | 95% 半宽 | 体积 |
|------|------|---:|---:|---:|---:|---|
| b_fn | gcc -O2 | 1,267.2 | 1,019.9 | **1.243×**（8.44 为 1.317×） | ±0.030 | 14.8 KB / 37.8 KB |
| b_swp | gcc -O2 | 1,176.9 | 1,020.0 | **1.154×**（8.44 为 1.248×） | ±0.024 | 14.8 KB / 37.8 KB |
| b_sort | gcc -O2 | 1,096.0 | 1,037.7 | **1.056×** | ±0.008 | 7.7 KB / 37.3 KB |
| b_sw | gcc -O2 | 1,452.6 | 2,164.0 | **0.671×** | ±0.015 | 14.8 KB / 37.8 KB |
| b_loopv | gcc -O2 | 1,132.9 | 1,308.1 | **0.866×**（我们快 1.15×） | ±0.033 | 5.6 KB / 37.3 KB |
| b_loop | gcc -O2 | 2,408.6 | 967.3 | 2.490×（gcc SIMD 化） | ±0.000 | 5.6 KB / 37.3 KB |
| b_fib | gcc -O2 | 1,184.7 | 328.2 | 3.610×（gcc 递归转迭代，同算法约 1.04×） | ±0.018 | 5.6 KB / 37.3 KB |

**b_fn 从 1.317× 降到 1.243×、b_swp 从 1.248× 降到 1.154×**，两者合计是
§8.18 以来单轮最大的一次相对提升（−5.5% / −6.9% 同时出现在对 gcc 的比值上）。

### 8.45.8 体积

7 个基准（b_loop / b_loopv / b_fib / b_sort / b_fn / b_sw / b_swp）：
**5,632 / 5,632 / 5,632 / 7,680 / 14,848 / 14,848 / 14,848**。

- 删零初始化 + 直寻址让 b_fn/b_sw/b_swp 的裸产物缩到 14,336（−512），
- 对齐 padding（≤31 B/循环头，runtime 里也有）又把它顶回 14,848，正好回到 8.44 的水平；
- b_sort 是唯一真正涨的：7,168 → **7,680（+512 B，一节对齐余量）**；
- b_loop/b_loopv/b_fib 完全不变（padding 落进既有余量）。

结论：**用 0.5 KB（一个基准）换 5–7% 的整机速度，划算。**

### 8.45.9 关卡与结论

`cmp_flow` **ALL MATCH（111 例，0 skipped）**、`e2e` **92 passed / 0 failed**、
`e2e -Separate` **92 passed / 0 failed**、`verify_bench` **21/21 且全部 ≥ 1 s**
（b_fn / b_sw / b_swp 三方输出锚点全对）。

**三个机制全部默认开**，各留一个反向开关：
`--no-local-prio`（一键回 8.44）、`--no-rank-locals`、`--zero-all-locals`、`--no-align`。

本轮真正学到的两条：

1. **"使用次数"不是活性。** 寄存器分配的第一性判据是"跨回边是否活着"，
   使用次数只能当次级 tie-breaker。没有活性信息就排序，会让 b_sw 掉 5.5%。
2. **小循环的落点必须被钉住。** 5 字节的差异能造成 2× 的性能差（b_loop/b_loopv），
   这不是第一次（8.34 同现象），所以要把"≤20 条 IR 指令的循环头 32 B 对齐"
   做成默认行为——既覆盖了会翻车的那些，又没有碰大循环（b_sort 的 52/58 条）。

下一步的靶子：b_loop 的 2.49× 是 gcc 的 SIMD（`s += i*3` 向量化）+ 2× 展开，
需要归纳变量强度削减；b_fib 的 3.61× 是递归转迭代，同算法已 1.04×，暂不追。

## 8.46 优化档位 -O0/-O1/-O2/-Os/-Oz

开关收敛进 `zig/src/opt.zig`（档位先应用、显式 `--no-*` 后覆盖，最后一个 `-O*` 生效）。
`-O2` 就是 §8.45 的默认值，7 个基准产物与 `out-cmp/sz_*.exe` **逐字节相同**，
所以本节只是给同一批代码加了"档位"这层入口，没有改任何默认行为。

体积（字节）与时间（ms，两次取小，全部 ≥1 s，35 个产物 stdout 锚点全对）：

| 基准 | O0 体/时 | O1 | O2 | Os | Oz |
|---|---|---|---|---|---|
| b_loop | 8,192 / 9,811 | 5,632 / 2,482 | 5,632 / 2,456 | 5,632 / 4,821 | 5,632 / 4,771 |
| b_loopv | 8,192 / 3,462 | 5,632 / 1,163 | 5,632 / 1,210 | 5,632 / 2,271 | 5,632 / 2,290 |
| b_fib | 8,192 / 1,859 | 5,632 / 1,226 | 5,632 / 1,234 | 5,632 / 1,253 | 5,632 / 1,220 |
| b_sort | 9,728 / 3,082 | 7,680 / 1,130 | 7,680 / 1,124 | 7,168 / 1,128 | 7,168 / 1,140 |
| b_fn | 17,920 / 3,237 | 14,848 / 1,314 | 14,848 / 1,299 | 14,336 / 1,327 | 14,336 / 1,327 |
| b_sw | 17,920 / 2,286 | 14,848 / 1,486 | 14,848 / 1,475 | 14,336 / 1,490 | 14,336 / 1,483 |
| b_swp | 17,920 / 2,193 | 14,848 / 1,221 | 14,848 / 1,202 | 14,336 / 1,201 | 14,336 / 1,221 |

三个结论：

1. **-O0 慢 3–4 倍、体积 +45%**，损失几乎全在关掉 `fwd`（每变量回栈）——b_loop 9.8 s vs 2.5 s。
2. **-O1 ≈ -O2**：这组基准的 callee 都超过内联阈值，两者只差 b_fn 一个内联点。
   对齐没有放进 O1 的"关闭清单"，因为见第 3 条。
3. **-Os/-Oz 关掉循环头对齐，b_loop/b_loopv 直接 2×**（§8.45 的落点悬崖），
   换来的只是每节 512 B。`-Os --align=32` 可以两者都要（显式开关压过档位）。

细节矩阵与用法：`zig/docs/opt-levels.md`。

## 8.47 删掉 dead-mov、给局部存值直达寄存器、与 gcc/goc 的三方对照（2026-12-28）

### 8.47.1 `deadMovPass` 结案：删掉，不是留成 opt-in

§8.33 当时把 `--peep-dead-mov` 的 b_loop **+96%** 记成"布局翻转"，那版实现其实是**会误编译**的。
这一轮把它当"能不能默认开"来做，三个错都修到位了：

1. **把"写"判成"读"**：原实现只看第一操作数是不是寄存器，于是 `xor eax,r10d`、`add eax,3`、
   `cmp eax,0` 这种**读 eax** 的指令被当成死写，紧跟其后的 `mov eax,[slot]` 被删。改成白名单
   `writesPure = {mov,movsx,movsxd,movzx,lea}`。
2. **`mov eax,[rax]` 自杀**：`mov reg,[reg]` 既读又写同一个寄存器，按"第一操作数是写"又会把
   前面的 pending load 删掉，而这条指令正拿 rax 当**地址**用。加 `!mentionsReg(op1, dest)`。
3. **部分寄存器写**：`mov al, X` 只写低 8 位，不能算覆盖。加 `bits >= 32`。
4. **`mov edx,edx` 不是空操作**：32 位自拷会把高 32 位清零，是 i32→i64 的扩宽惯用法；
   自拷贝规则只对 `bits == 64` 生效。

修完以后（两处 `-S` 对照 + 7 个基准锚点全对）：**体积 0 字节、时间 0 ms**（b_fn 1,347/1,331
vs 基线 1,304/1,306，在噪声内）。也就是说这个 pass 的全部"收益"就是 §8.33 那次的布局幻觉。
结论：**删除**。`zig/src/backend/x86/peep.zig` −158 行、`main.zig`/`opt.zig` 各去掉一行开关，
7 个基准 exe 与 `out-cmp/sz_*.exe` **逐字节相同**（提交 `a669dc4`）。

### 8.47.2 局部存值：别再借道临时槽

`t = 0`（局部已被提升到寄存器）原来发三条指令：

```
mov dword ptr [rbp - 64], 0     ; iconst 先落自己的临时槽
mov eax, dword ptr [rbp - 64]   ; 再从槽里读回来
mov r12d, eax                   ; 最后写局部寄存器
```

peep 的立即折叠没能吃掉这一对（中间隔着块标签/其它写）。改成在 `.store` 的目标是提升局部时
先看源：`constI32` 直接发 `mov r12d, 0`，`aluRegOf` 命中就 `mov r12d, r11d`，都没有才落回
`mov eax,[slot]` + `mov r12d, eax`。b_loop 的入口从 12 条降到 3 条：

```
- mov dword ptr [rbp - 32], 0      + mov r13d, 0
- mov eax, dword ptr [rbp - 32]    + mov r14d, 0
- mov r13d, eax                    + mov r12d, 0
```

b_sw/b_swp 的 `a`/`b` 声明写在循环体里，这条按"每轮"省 2 条。实测都在噪声内
（b_sort 1,160→1,119，b_fn 1,301→1,331，b_sw/b_swp ±3%），但指令数确实是净减少，
体积不变（每节 512 B 粒度），保留（提交 `7f30eef`）。四关全绿：cmp_flow ALL MATCH、
e2e 92/92、e2e -Separate 92/92、verify_bench 21/21。

### 8.47.3 三方对照：zsc -O2 / gcc -O2 / goc

单位 ms，zsc 与 gcc 取两次的较小值（机器同一时段），goc 单次（`verify_bench.ps1` 原样）。
全部产物 stdout 锚点一致。

| 基准 | zsc -O2 | gcc -O2 | goc | zsc/gcc | zsc/goc |
|---|---:|---:|---:|---:|---:|
| b_loop | 2,456 | 1,025 | 7,205 | 2.40× | 0.34× |
| b_loopv | 1,210 | 1,380 | 3,255 | **0.88×** | 0.37× |
| b_fib | 1,234 | 398 | 1,767 | 3.10× | 0.70× |
| b_sort | 1,124 | 1,090 | 2,602 | 1.03× | 0.43× |
| b_fn | 1,299 | 1,072 | 2,523 | 1.21× | 0.51× |
| b_sw | 1,475 | 2,211 | 2,374 | **0.67×** | 0.62× |
| b_swp | 1,202 | 1,061 | 2,382 | 1.13× | 0.50× |

读数：**对 goc 全面领先 1.3–3.0×**；对 gcc 是"3 个打平或更快 + 4 个落后"，而且落后的两个
大头都不是"少一条指令"能补的：

- **b_fib 3.10×**：gcc 把自递归 `fib` 整个改写成**迭代循环**（反汇编里 `main`/`fib` 都没有
  `call fib`，只有 `lea -0x1(%rcx),%eax` 这类展开），不是"递归内联+常量折叠"。要追平得写
  "自递归→循环"变换，不是 RA 的事。
- **b_loop 2.40×**：gcc 用 SSE `paddd` 向量化（单累加器 `add` 依赖链已到硬件上限，§8.45 用
  4 累加器手写过，无收益）。要追平得写向量化。
- **b_fn 1.21% / b_swp 1.13%**：这两个才是真正的 **RA/跨块活跃值** 问题。b_fn 有 11 个跨
  switch 块活着的值（pc、acc、r0..r7、steps），寄存器池只有 7 个（`r12..r15,rbx,rsi,rdi`），
  每轮 4 存 4 载；gcc 把 9 个塞进寄存器 + 跳表分派。b_swp 同理（16 路 switch、pc/acc/6 个
  寄存器变量抢 7 个池）。

所以下一步的排序变了：`--jumptable` 在这两个基准上仍是**更慢**（b_fn 1,557/1,650 vs 链式
1,331），说明瓶颈不在分派分支，而在"值住在内存里"。真要做就得动 **跨块寄存器分配**
（先用调用者保存的 r8/r9 给"活跃区间不跨 call"的值，再往后才是完整 mem2reg+phi）。


### 8.48 r8/r9 扩池、相邻行转发：两个"少一条指令"的实验都被数据否掉

§8.47 的排序把 b_fn/b_swp 的差距指向"值住在内存里"，于是先做两件不动 IR 的事。结论先说：
**两件都不赚，已全部回退**，工作树回到 `2fbee1e` 的代码状态。

#### 8.48.1 r8/r9 扩池（两个变体）

`loc_pool64/32` 从 7 项扩到 9 项（加 `r8/r9`、`r8d/r9d`），`const loc_callee_n: u8 = 7`，
新增 `calleeSlots(gbase_on)`：序言保存与 `ret` 恢复仍只按 callee-saved 封顶，不把 r8/r9 存栈；
`prepBHome` 在 r8/r9 已被局部占用时退到只剩 `r11d`。

- **变体 A（只发给"活跃区间不跨 call"的值）**：在 `prepLocals` 里按 CFG 算
  `touches_call`（含 `.call/.call_ind/.printf/.sprintf/.puts/.putchar/.libcall/.va_start/
  .va_arg/.memcpy` 的块，取 live_in|gen|kill），`free_call = ~touches_call`，额外槽只从
  `free_call` 候选里贪心发。
- **变体 B（去掉门控，call 前后 park/restore）**：`emitInst` 外面包一层，命中 call 类指令时先
  `mov [rbp - saveOff(k)], r8/r9`，`defer` 里再装回。这样 printf 也能跨。

7 个锚点全对，体积逐项不变（5,632/5,632/5,632/7,680/14,848/14,848/14,848）。计时（ms，各 2 次）：

| 基准 | 基线 | 变体 A | 变体 B |
|---|---|---|---|
| b_swp | 1,283 / 1,231 | 1,316 / 1,278 | 1,275 / 1,274 |
| b_fn | 1,351 / 1,323 | 1,344 / 1,329 | 1,355 / 1,349 |
| b_sw | 1,522 / 1,518 | 1,553 / 1,523 | 1,565 / 1,509 |
| b_sort | 1,164 / 1,152 | 1,162 / 1,138 | 1,150 / 1,134 |

反汇编确认改动**确实生效**：b_swp 的 `op` 从 `[rbp-2376]` 挪进 `r9d`（`.L0_6` 里
`mov r9d,r11d`，`.L0_24` 里 `mov r10d,r9d`），b_fn 的 `pc` 进了 `r8d`（`.L1_16` 里
`mov r10d,r8d`）。**每轮省一对存/载，1.2 s 的循环里测不出来。**

→ 这两个基准的瓶颈不是这 1–2 次访存；而 r8/r9 还带来"任何 call 前后必须 park"的隐式约束
（变体 B 在 `printf`/`sprintf` 参数里本来就用 r8d/r9d 收第 3/4 个参数，park 必须排在参数装配
之前）。收益 0 → 回退。

#### 8.48.2 相邻行转发 + 死写删除（peep 新增一条通道）

新 `fwdPass`，只处理**同一基本块内相邻**的两条 `mov`：

- 规则 A：`mov [S], src` + `mov d, [S]` → `mov d, src`（宽度必须一致）；
- 规则 B：上一条只写了寄存器 `d`，本条又整宽写 `d` → 删上一条；源操作数必须是立即数、
  寄存器或 rbp 相对内存（防止"崩溃变不崩溃"）。

因为 dse 删掉死 store 之后才会出现新的相邻对，`optimize()` 里这个 pass 跑两遍（fold 之后、
dse 之后）。

**踩到的 bug（值得记）**：规则 B 起初只比"同上寄存器"，漏了"本条是否读这个寄存器"——
`mov rax, [S]` + `mov rax, [rax + 8]` 是指针追（链表/数组基址在 rax 里），删掉第一条，
b_loop 直接 `0xC0000005`。补 `!mentionsReg(csrc, di.id)` 后 7 锚点全对。

生效量：b_fn 热循环 `.L1_29` 的重复载入被删（3 处），b_swp 8 处 store→load 变成寄存器拷贝。
但 min-of-5 精测：

| 基准 | 基线 min-of-5 | 转发版 min-of-5 |
|---|---:|---:|
| b_fn | 1,325 `[1350,1346,1350,1442,1325]` | 1,356 `[1364,1362,1366,1356,1377]` |
| b_sort | 1,155 `[1168,1192,1178,1168,1155]` | 1,136 `[1155,1136,1147,1155,1182]` |

b_fn 五次全慢 2.3%、b_sort 快 1.6% —— 又是**代码落点彩票**，不是真收益。回退。

#### 8.48.3 结论与下一步排序

三个"少 1–2 条指令"的方向（dead-mov 已删、r8/r9 扩池、相邻行转发）全部落在 ±1.5% 噪声内或更差。
共同原因：这些循环体已经把 8/10 个活跃值放进寄存器、内存只剩 1–2 个槽，IPC 约 5，
再削 1–2 uop 抵不过代码落点漂移。

结构性改动按收益排：

1. **mem2reg + phi**（IR 加 `Op.phi` / block param）。b_fn `.L1_29` 的 4 次存载是 **join 槽**，
   每条路径写同一个槽、汇合后读——寄存器接不住，只有 phi 能接住。这是唯一能真正削掉
   每轮 3–4 次访存的路。
2. **向量化**（b_loop 2.40×）与**自递归→循环**（b_fib 3.10×）。
3. **循环头对齐**：b_fn 5/5 次慢 2.3%、b_sort +1.6% 都说明对落点敏感；`--align64`（全局）曾把
   b_sort 打到 2,368 ms，需要"只对齐回边目标、只在函数内做"的版本再试。

#### 8.48.4 基线漂移（重要）

`out-cmp\sz_*.exe` 的 `.s` 与 HEAD 完全一致（哈希相同），但 PE 字节与 HEAD 重建产物差
~1.9 KB（头区/数据区），说明它们是**更早的 obj/pe 版本**产出的，不能再当"逐字节基线"用。
以后以 HEAD 产物为准（本轮生成 `out-cmp\h_*.exe`）。体积仍逐项相同。

四关（HEAD 状态）：cmp_flow ALL MATCH、e2e 92/92、e2e -Separate 92/92、verify_bench 21/21。


### 8.49 换路子：先建 LLVM 那套分析层（CFG / 支配树 / 支配深度）

§8.48 证明"少 1–2 条指令"这条线到顶了。继续走就得按 LLVM 的分层来：

| 层次 | LLVM | 我们现在 |
|---|---|---|
| 分析 | `DominatorTree` / `PostDominatorTree` / `LoopInfo` / `MemorySSA` | **无**（后端直接按 `.s` 文本猜活跃性） |
| 中端 | `PromoteMemoryToRegister`(mem2reg) → SSA → `InstCombine`/`GVN`/`LICM` | 只有 `fwd`/`reassoc`/`licm`（有，但默关注销）等零散 pass |
| 寄存器分配 | SSA 上做 live interval + greedy | `prepLocals` 在 asm 文本上按"槽"贪心发 7 个 callee-saved |
| 机器层 | `MachineSink` / `MachineBlockPlacement` / `AlignLoops` | 只有循环头对齐（`align_loops=5`，32 B，已有） |

`b_fn` 的 join 槽问题就在第一行：**没有支配关系，就分不清"这是 phi 还是单前驱直通"**，
只能一律落到内存。所以先把分析层补上。

#### 8.49.1 新增 `zig/src/ir/dom.zig`

- `Cfg.build(alloc, f)`：从终结符（`br` 的 `target`、`brcond` 的 `target`/`target2`）建
  `succs`/`preds`（含不可达块指向的边），显式栈 DFS 出逆后序 `rpo` + `rpo_num`，
  再用 Cooper–Harvey–Kennedy 迭代求 `idom`，最后一趟 RPO 算 `depth`。
- `Cfg.dominates(a, b)`、`Cfg.intersect`；`Cfg.deinit()` 释放全部切片。
- 新命令 `zsc cfg file.c`：逐函数打印块、rpo 号、idom、depth、preds、succs，汇合点标 `<- join`，
  并统计 `N blocks, M joins`。

#### 8.49.2 验证

- **不变量检查**（定义式：`idom[b]` 必须支配 `b` 的每个可达前驱；`depth[idom]+1 == depth[b]`；
  `rpo[idom] < rpo[b]`）：7 个基准共 **145 块 / 22 个汇合点 / 3 个不可达块，0 违例**。
- 代码生成完全没动：7 个 exe 与 HEAD 产物**逐字节相同**（`out-cmp\dm_*.exe` vs `h_*.exe`）。
- `cmp_flow` ALL MATCH。

#### 8.49.3 顺手量出来的两个事实（决定了 mem2reg 怎么写）

`zsc cfg ..\bench\b_fn.c`：

```
func main: 30 blocks, 4 joins
  bb5  idom bb4 depth 3 preds 4 16            <- join
  bb8  idom bb6 depth 5 preds 6 23            <- join
  bb16 idom bb6 depth 5 preds 8 10 11 13 14 24 26 28  <- join
  bb23 unreachable
```

1. **switch 汇合点 bb16 有 8 个前驱、idom 是 bb6（循环体头）** —— 这是货真价实的 phi，
   `.L1_29` 那 4 次存载就在这里。之前猜"可能单前驱"被否掉：必须上 phi 才能收掉。
2. **bb23 不可达**（lowering 留下的死块）。mem2reg 前必须先做 `removeUnreachableBlocks`
   （LLVM 的 `-simplifycfg` 同款前置），否则 phi 会多出一条来自死块的入边。

#### 8.49.4 下一步（按 LLVM 的层次顺序）

1. `removeUnreachableBlocks`（用 `rpo_num == NO_BLOCK` 判）。
2. **mem2reg**：`alloca` 只被 `load/store` 用（无 `gep`/`store` 取地址逃逸）→ 按 `idom` 重命名，
   汇合点按支配边界插 `phi`；IR 加 `Op.phi`，入边值按前驱顺序存（`Inst.args` + 前驱数组）。
3. **phi 感知的寄存器分配**：phi 的并行拷贝落点优先给 bhome 寄存器，实现"边上一个 mov"
   而不是"一个槽两次访存"。
4. 之后再谈 GVN / 向量化。


## 8.50 转向：体积优先于性能，度量口径改成 clang -Oz（2026-12-29）

#### 8.50.1 为什么掉头

七基准追平 gcc 之后回头看：微基准赢了，换一个基准就要重调一遍，收益不可迁移。
zsc 存在的意义是替掉 goc32 —— 而 goc32 的问题是**性能/体积都远不如 clang**，其中
**体积差距更致命**（板上 108 KiB boot loader 预算、rcc/rvm/csc 三件套要塞进 ram）。
所以口径定为：**产物体积对标 clang -Oz/-Os，total 与 .text 分开记**。

LLVM/QBE 后端的方案已否决：接 LLVM 只是再造一个 gocl；QBE 的寄存器分配也没比现状强多少，
却要重写整条 lowering。

#### 8.50.2 现状：rcc.c 一个文件，zsc 是 clang 的 3.3×

`src/rcc/rcc.c`（`-Oz`，同一份源码）：

| 编译器 | `.text` | 倍数 |
|---|---|---|
| zsc `-Oz` | 113,961 | **3.28×** |
| clang 23.1.4 `-Oz` | 34,771 | 1.00× |

指令级拆解（objdump）：

| | 指令数 | mov 占比 | 平均编码 |
|---|---|---|---|
| zsc | 21,593 | 63%（13,635） | 5.3 B |
| clang | 8,912 | 40%（3,573） | 3.9 B |

**3.3× = 2.4× 指令数 × 1.36× 编码长度**。指令数才是主项。

mov 的构成（13,586 条）：

| 形状 | 条数 | 来源 |
|---|---|---|
| `reg ← mem` | 5,635 | 每个 IR 值一个栈槽，每次使用重新 load |
| `reg ← reg` | 3,184 | 临时值搬运 |
| `mem ← imm` | 2,666 | `.alloca` 常量初始化 |
| `mem ← reg` | 1,751 | store |
| `reg ← imm` | 348 | |

即 **访存 7,386 次**，比 clang 全部 mov（3,573）还多一倍。根因不是编码，是
"值不驻留寄存器 + 没有真正的分配器"。

#### 8.50.3 编码层：几乎没油水（实测）

- `mov r64, imm32`（REX.W C7 /0，7 B）改 `mov r32, imm32`（B8+rd，5 B，零扩展）：
  `.text` 只从 113,961 降到 **113,957（−4 B）**，且 `cmp_flow` 抓出 **6 处 MISMATCH**
  （文本汇编器不知道符号性，负常量会被打成无符号）。已回退。
  结论：这类等价改写需要 IR 层带"已知非负"信息，不能放在文本汇编器里做。
- `mem ← imm` 的 2,666 条本来就是 `mov dword ptr [rbp-N], imm32`（7 B），没有 imm8 形式可换。

#### 8.50.4 `cmp r, 0` → `test r, r`（本轮唯一落地项）

encoder 层，1 字节/处。关键坑：**必须排在 branchPass 之后**。
branchPass 的 `cmp/setcc/movzx/test/jnz → cmp/jcc` 折叠以 `cmp` 打头，
而 `cmp r, 0` 正是这类序列的首行；先改会把 ~300 条可折叠序列打回 `setcc` 形态，
`.text` 反而涨 **+2,202 B**（实测 116,163）。挪到 branchPass/layoutPass 之后：

| | `.text` |
|---|---|
| `--peep-no-cmp0` | 113,961 |
| 默认（开） | **113,646（−315 B，−0.28%）** |

开关：`--peep-no-cmp0`。四关全绿（`cmp_flow ALL MATCH`、e2e `92 passed 0 failed`、
`verify_bench ALL OUTPUTS MATCH, ALL RUNS >= 1 s`、`zig build test`）。

#### 8.50.5 结论与下一步

编码层到顶了：单字节级别的改写最多挤出零点几个百分点。要动 63% 的 mov，只有两条路：
真正的值→寄存器分配器（把 `reg ← mem` 5,635 条压下去），或 mem2reg + phi。
两项都是后端重构量级，不是 peephole 能解决的。8.49.4 的层次顺序仍然成立，
优先级按体积重排为：`removeUnreachableBlocks` → mem2reg → phi 感知分配。

## 8.51 rv32 口径：三个 TinyOS 程序对 clang -Oz（2026-12-30）

#### 8.51.1 为什么换成 rv32

x86-64 只是宿主测试台。板上是 ESP32-C3（RV32IMC），所以体积要按**目标架构**衡量：
`--target=riscv32-unknown-elf -march=rv32imc -mabi=ilp32 -mcmodel=medany
-ffreestanding -fno-builtin -fno-pic -Oz`，源码用 TinyOS 自己的三个真实程序
（`user/rvm/rvm.c`、`user/rcc/rcc.c`、`user/csc/csc.c`），`size` 只取裸 ELF 的
`.text/.data/.bss`（LZ4TOS 信封另算，差距在 RAWELF 内存窗口，不在信封）。

zsc 侧：`zsc -c --target=rv32 --i64-narrow -I<include> -I<kernel> -I<user>`
（`rcc.c` 另加 `-DRCC_ARCH_RV32`）。`--i64-narrow` 是明确取舍：32 位目标没有
64 位寄存器对，把 32→64 加宽、`long long` 与装得下 32 位的 `LL` 字面量折叠成
32 位；只用于"编译宿主上写的程序"，不保证超范围值的运行语义。

#### 8.51.2 基线

| 程序 | clang `.text` | zsc `.text` | 倍数 |
|---|---:|---:|---:|
| rvm.c | 9,418 | 77,982 | **8.28×** |
| rcc.c | 37,544 | 209,702 | **5.59×** |
| csc.c | 44,049 | 274,214 | **6.23×** |

数据段（同一轮）：

| 程序 | clang data / bss | zsc data / bss |
|---|---|---|
| rvm | 4 / 17,508 | 740 / 17,605 |
| rcc | 12 / 79,128 | 803 / 79,304 |
| csc | 8 / 44,816 | 5,196 / 45,307 |

`data` 的差量主要是字符串字面量还留在 `.data`（`.rodata` 仍为空），不影响 RAM。

#### 8.51.3 本轮落地：两块（都不是代码生成）

1. **零填充全局块进 `.bss`**。原来把整个 `global_bytes[0..global_size]`
   一股脑写进 `.data`，`static RIR ir[IR_MAX]` 这类零初始化数组全变成文件镜像：
   rcc 的 `.data` 一度是 **720,107 B**（clang 12 B）。现在按"零/非零"切 run
   （run 尾补齐到 4 字节，段内偏移与前端布局同余 4），零 run → `.bss`
   （`SHT_NOBITS`），非零 run 留 `.data`，每 run 一个局部符号，指针初值仍走
   relocation。rcc `.data` 720,107 → 803，`.text` 不变。

2. **预定义目标宏**。pp 之前没有任何内置宏，TinyOS 里 `#if defined(__riscv)`
   全部走了宿主分支：rcc 的 label/PC 表按 `LABEL_MAX 131072 / PC_MAX 65536`
   算，bss 719,304（clang 79,128），**板上 RAM 要 9 倍**。driver 现在在用户
   `-D` 之前注入 `__riscv`、`__riscv_xlen 32`、`__riscv_float_abi_soft`、
   `__SIZEOF_{POINTER,INT,LONG,LONG_LONG,SIZE_T}__`。bss 回到 79,304。

#### 8.51.4 本轮落地：发射层 store→load 转发

槽位是单赋值的，所以 `sw r, slot` 之后该槽的内容仍是 `r`，直到 `r` 被重写。
`Fn` 记最近 4 组 (slot, reg)：后面的 `lw r, slot` 直接省掉（同寄存器）或出
`mv`（换寄存器）。失效点：写 `rd` 的指令（从已发射机器码的 rd 字段解出）、
块标签、分支、`jal/jalr`。

| | rvm | rcc | csc |
|---|---:|---:|---:|
| 转发前 | 83,688 | 224,828 | 297,672 |
| 转发后 | **77,982** | **209,702** | **274,214** |
| | −6.8% | −6.7% | −7.9% |

#### 8.51.5 差距在哪（objdump 实测）

rvm.c 22,307 条指令（clang 约 2,350 条）：

| 指令 | 条数 | 占比 |
|---|---:|---:|
| `sw` | 6,658 | 29.8% |
| `lw` | 6,635 | 29.7% |
| `mv` | 1,840 | 8.2% |
| `li` | 1,687 | 7.6% |
| `j` | 1,006 | 4.5% |

**接近 60% 是槽位访存**：每个 IR 值一个栈槽，每次使用重新 load。这和 x86 侧
§8.50.2 的诊断完全一致 —— 8.50 的 `mov` 里 5,635 条是 `reg ← mem`。转发只能吃掉
"存完立刻取"这一层，剩下的必须靠**值驻留寄存器 + 真正的分配器**（或 mem2reg +
phi）。指令数（9.5×）是主项，平均编码长度（≈3.5 B vs clang 4.0 B）不是。

#### 8.51.6 闸门

`rv32test.py` 34 passed / 0 failed / 58 skipped（SKIP 全是"程序写 stdout"，
还没有 rv32 libc，不是后端缺陷）；`cmp_flow ALL MATCH`、`e2e 92 passed`、
`verify_bench ALL OUTPUTS MATCH`。

#### 8.51.7 下一步（按收益排序）

1. **块内值→寄存器驻留**：把活跃临时值留在 `t*`/`s*`，只在基本块出口与调用点
   溢出（需要 per-value liveness，`ir/dom.zig` 已有的 CFG 可直接用）。目标是把
   60% 的 `sw/lw` 压到 15% 以下 —— 这是唯一能接近 clang 量级的动作。
2. **`--i64` 真支持**：目前只能靠 `--i64-narrow` 绕过，缺 64 位 load/store 与
   算术；TinyOS 的 `int64_t` 局部（csc 的词法累加）会踩到。
3. `.rodata`：字符串字面量与常量表从 `.data` 挪出去（不影响 RAM，但影响镜像）。

#### 8.51.8 形状层：常量和帧地址不进槽位

上面 8.51.5 说近 60% 是 `sw/lw`。这一轮先把"根本不需要槽"的两类值从槽模型里摘出来：

1. **`iconst` / `pzero` 不建槽、不发指令**。`load` 用 `li` 现场重建（`li` 不长于
   它替代的 `lw`，小常量还是 2 B 的 `c.li`），于是被消费者折成立即数形式的字面量
   彻底零成本，定义处的 `li`+`sw` 也不见了。
2. **穿过帧地址的访问直接写 `sp + k`**：`alloca`，以及在它上面带常量下标的
   `gep`（`frameOff` 沿 SSA 链解析）。省掉每次访问前的地址重载。
   地址本身仍在 `alloca` 处物化一次 —— 实测"当普通指针反复用"的变量，重载比重建便宜。

| 程序 | 之前 | 现在 | 倍数 |
|---|---:|---:|---:|
| rvm.c | 77,982 | **66,062** | 7.01× |
| rcc.c | 209,702 | **164,878** | 4.39× |
| csc.c | 274,214 | **226,720** | 5.15× |

rvm 的指令数 22,307 → 18,473，分布变成 `sw` 28.4% / `lw` 27.2% / `mv` 9.6% /
`j` 5.4% / `addi` 5.2% / `li` 5.1%（`li` 从 1,687 掉到 935，因为小常量都被立即数
形式吸收）。**槽位访存仍在 55%**，剩余的量必须靠值驻留寄存器消掉，这是 8.51.7 第 1 项。
#### 8.51.9 累加器驻留：值留在 `a0` 里，槽位写推迟到"必须写"的时候

8.51.8 之后剩下的 55% 访存里，最大的一类是**同一条值的 `sw` 紧跟 `lw`**：每个
运算都"结果进 `a0`、再存槽"，每个消费者都"先从槽读回"。这一轮把这个对子消掉：

1. **`store(v, ACC)` 不再发指令**，只记 `acc_val = v`；`load(r, v)` 如果命中
   `acc_val`，直接 `mv r, ACC`（`r == ACC` 则什么都不发）。
2. **写 `a0` 之前**（以及分支/跳转/块边界/调用之前）必须把 `acc_val` 落槽；
   `put` 统一拦截，`epilogue` 直接丢弃（帧已经要拆了，没人会再读）。
3. **写不写这个槽，看"此后还有没有读者"**：`emitFunc` 之前先跑一遍**度量 pass**
   （同一份发射器，输出到可丢弃的缓冲，`load` 里 `uses[v] += 1`），正式发射时
   `rem = uses`，每服务一次读就减一；`flush` 时 `rem == 0` 就说明这条值已经
   读完了，`sw` 整个省掉。度量 pass 必须**不参与**这套消减（否则它会自己把
   计数减掉），也必须**回滚**它产生的字节和重定位。

| 程序 | 8.51.8 | 现在 | 相对 clang | 倍数 |
|---|---:|---:|---:|---:|
| rvm.c | 66,062 | **55,454** | 9,418 | 5.89× |
| rcc.c | 164,878 | **138,108** | 37,544 | 3.68× |
| csc.c | 226,720 | **184,896** | 44,049 | 4.20× |

rvm 指令数 18,473 → 15,659，分布 `lw` 28.9% / `sw` 14.3% / `c.mv` 10.2% /
`jal` 7.7% / `addi` 6.2% / `c.li` 4.9%。`sw` 从 28.4% 掉到 14.3%，`lw` 基本不动
（它现在承担"ACC 里没有就得从槽读"的那部分），10.2% 的 `c.mv` 就是驻留命中的读。

**踩到的两个 bug（都不是算法错，是发射器的时序假设被打破了）**：

- **fixup 位置与 flush 的顺序**：`.br` / `.brcond` / `emitCallSym` 都是先
  `pos()` 记位置、再 `put(指令)`。`put` 现在可能先插入一条落槽 `sw`，记下的
  位置就落在 `sw` 上而不是分支上，`resolve` 于是把 `jal` 补丁写到了错的地方 ——
  表现是反汇编里出现半条指令、模拟器报 `bad opcode`。修法：这些位置一律
  **先 `flushAcc()` 再 `pos()`**（`blkLabel` 相反：标签先记位置、再落槽，才对）。
- **度量 pass 的重定位没回滚**：度量 pass 是完整发射，`emitCallSym` 会往
  `b.relocs` 里追加"按临时布局算的偏移"，这些条目留到最终产物里就成了乱补丁。
  修法：度量前后记一次 `relocs.items.len`，结束后 `shrinkRetainingCapacity`。

四道闸门全绿：`rv32test 34 passed`、`cmp_flow ALL MATCH`、`e2e 92 passed`、
`verify_bench ALL OUTPUTS MATCH`。

下一步的可见空间：`lw` 仍是 28.9%，其中一部分是"基址/操作数本来就在 `a0` 里"
（`lw a0, 0(a0)`、`add a0, a0, t0` 这类二地址形式现在还没利用）；再往后才是
真正的块内寄存器分配。
#### 8.51.10 二地址形式：让"已经在 `a0` 里"的操作数直接用

8.51.9 让值留在 `a0`，但每个消费者还在"把值搬进 `t0`/`t1` 再用"，或者
"先把 `a` 读进 `a0` 再读 `b`"——前者是一次多余的 `c.mv`，后者会把 `a0` 里的
`b` 先落槽再读回来。这一轮把这两种都改成二地址形式：

1. **操作数选择**：新增 `held(r, v)` —— 值已经在 `a0` 时返回 `a0`，否则返回
   `r`。算术、比较、内存访问的基址/值都走这个选择，`op a0, a0, t1` /
   `sw a0, 0(t0)` / `lw a0, 0(a0)` 直接成形。
2. **交换两侧**：`x = a op b` 里如果 `b` 已经在 `a0` 而 `a` 不在，就把 `a` 取到
   `t1`，发 `op a0, t1, a0`（减/除/移位这些非交换运算按原顺序摆操作数），
   省掉"落槽 + 读回"两条。

| 程序 | 8.51.9 | 现在 | 相对 clang | 倍数 |
|---|---:|---:|---:|---:|
| rvm.c | 55,454 | **50,542** | 9,418 | 5.37× |
| rcc.c | 138,108 | **130,124** | 37,544 | 3.47× |
| csc.c | 184,896 | **174,302** | 44,049 | 3.96× |

rvm 指令数 15,659 → 13,628。`c.mv` 从 10.2%（1,590 条）掉出前十二名，
`lw` 4,321 条（31.7%）几乎没动 —— 说明**命中 `a0` 的读已经基本免费用完了**，
剩下的 `lw` 都是"值不在 `a0`、也确实需要从槽里取"的真访存。再往下压只能靠
**块内寄存器分配**（把多读值留在 `t*`/`s*`，只在块出口和调用点溢出），
不是再叠形状层能解决的了。

四道闸门全绿：`rv32test 34 passed`、`cmp_flow ALL MATCH`、`e2e 92 passed`、
`verify_bench ALL OUTPUTS MATCH`。

## 8.51.11 帧访存走压缩形式 + 槽位按访问热度排序

上一版（8.51.10）之后先试了"块内驻留寄存器"：`flushAcc` 优先把值 `park` 到
`t4`/`t5` 而不是落槽，块出口再统一清空。正确性 34 用例全过，但体积**变差
16%~20%**（rvm 50,542 → 58,666，rcc 130,124 → 153,382，csc 174,302 →
209,766）；把 `park` 加门槛（只对"还要读 ≥2 次"的值 park）更差（61,986）。
原因是本发射器的冲刷点太密：每条算术都要写 `a0`、每个块边界都要落槽，
于是驻留值不停被 park / evict，`mv` + 回写反而多于原来的 `sw` + `lw`。
该实验已回退，结论记在这里免得再走一遍。

同一次统计里发现两个**编码器层面的漏洞**，收益反而更大：

1. **帧访存没走压缩编码**。`.load`/`.store` 的帧路径直接调 `enc.load` /
   `enc.store`（32 位裸形式），只有 `swTo`/`lwTo` 才会挑压缩形式。改成字访问
   一律走 `lwTo`/`swTo` 后，`lw(sp)` 里的 3,680 条中有一大批变成 `c.lwsp`。
2. **`c.lwsp`/`c.swsp` 的范围被写窄了**。`lwTo`/`swTo` 原来统一按 `c.lw`/`c.sw`
   的 0..124 判，但 `sp` 形式的偏移是 6 位（0..252）。放开到 252 又多压了一批。

还有一处是**帧布局**：`vals_off + 4*v` 里槽位编号按 IR 值序号排，热值可能落在
偏移 300 开外，压不了。现在用度量 pass 已经算好的访问次数做一次**降序重排**
（纯置换，语义不变），把最热的 60 多个值压到低偏移，`c.lwsp`/`c.swsp` 的命中
面随之上移。

| 程序 | 8.51.10 | 现在 | 相对 clang | 倍数 |
|---|---:|---:|---:|---:|
| rvm.c | 50,542 | **45,952** | 9,418 | 4.88× |
| rcc.c | 130,124 | **122,826** | 37,544 | 3.27× |
| csc.c | 174,302 | **164,478** | 44,049 | 3.73× |

rvm 里 `lw` 3,680 → 2,574、`c.lwsp` 352 → 1,458，指令总数 13,628 → 13,623
（指令数几乎没少，少的是每条指令的字节数）。剩下 1,796 条 `lw(sp)` 的偏移
仍在 252 之外 —— 那是帧本身太大（每个 IR 值一个 4 字节槽），只有**槽位复用**
（按活跃区间回收临时值）能继续往下压。

`rv32test 34 passed, 0 failed` 通过（`cmp_flow`/`e2e`/`verify_bench` 走 x86
后端，不受本轮改动影响）。

## 8.51.12 不给"从不落内存"的值留槽位

8.51.11 之后，帧还是按 IR 值的个数长（每个值 4 字节），大函数的帧能到 1.5~2 KB，
一大半访存的偏移都在 `c.lwsp`/`c.swsp` 的 252 之外。但这些槽位里有很多值是
**从来没被写过内存的**：它们的最后一次读被 `a0` 或 `recent` 命中，`flushAcc`
的 `rem == 0` 判断把 `sw` 省掉了，可槽位照样在帧里占着位置。

做法：度量 pass 里加一个 `touched` 标记——`flushAcc` 真的发出 `sw`、或者 `load`
真的发出 `lw` 时才置位；正式发射前只给 `touched` 的值分槽（仍然按访问次数降序
排），其余全部共用**末尾一个哑槽**。这样帧长 = 真正落内存的值个数 + 1。

"值会不会落内存"本身依赖槽位布局（偏移会影响 `recent` 命中），所以布局要**迭代
到 `touched` 不再增长**：第二遍用新布局再度量一次，只把新暴露出来的值并进去、
重新排槽，最多四轮。这和分支放松是同一套收敛手法，也顺带把"两个值抢哑槽"的
隐患堵掉了——任何真正落内存的值都会拿到自己的真槽。

| 程序 | 8.51.11 | 现在 | 相对 clang | 倍数 |
|---|---:|---:|---:|---:|
| rvm.c | 45,952 | **45,692** | 9,418 | 4.85× |
| rcc.c | 122,826 | **115,454** | 37,544 | 3.08× |
| csc.c | 164,478 | **161,114** | 44,049 | 3.66× |

rcc 降了 6.0%：它的函数多而碎，每函数几十个值里能省掉一大半槽位，帧整体缩到
252 以内，`lw`/`sw` 就都变成了 `c.lwsp`/`c.swsp`。rvm 里 `c.lwsp` 从 1,458 涨到
1,809、裸 `lw` 从 2,574 降到 2,223。

`rv32test 34 passed, 0 failed`。

## 8.51.13 按活跃区间复用槽位（新 pass：`backend/rv32/slots.zig`）

8.51.12 只省掉了"从不落内存"的值，帧仍然是一个值一个槽，大函数 1.5~2 KB，
一半以上的 `lw`/`sw` 偏移落在 252 之外压不动。这一轮做真正的事：**同一时刻不
同时活着的值共用一个槽**。

1. **局部性**：值按"读是否都在定义块内"分成块内值和跨块值。块内值的生命周期
   不跨控制转移，块与块之间天然不重叠，可以直接共用。
2. **CFG 上的活跃信息**：对跨块值跑一遍后向数据流——`live_in = use ∪ (live_out −
   def)`、`live_out = ∪ live_in(后继)`，和块内的后向扫描一起构成冲突图（块入口
   同时活的彼此冲突；一次定义与"该块后面还要读的一切"冲突）。
3. **贪心着色**（按度数降序），再把颜色按访问热度重排到低偏移，让热点槽落进
   `c.lwsp`/`c.swsp` 的 252 字节窗口。
4. 只对 `touched` 的值着色，其余共用哑槽；布局照旧迭代到 `touched` 不再增长。

| 程序 | 8.51.12 | 现在 | 相对 clang | 倍数 |
|---|---:|---:|---:|---:|
| rvm.c | 45,692 | **38,290** | 9,418 | 4.07× |
| rcc.c | 115,454 | **99,966** | 37,544 | 2.66× |
| csc.c | 161,114 | **133,338** | 44,049 | 3.03× |

rvm 最大帧 1,552 → **640** 字节，`c.lwsp` 1,809 → 3,204、`c.swsp` 489 → 1,793，
裸 `lw` 已经掉出前五名（前面是 `jal` 1,185）。指令总数 13,623 → 13,121。

**这次踩到一个很隐蔽的 bug，值得记下来**：着色时我把"压缩后的编号"当成了 IR 的
值号写进 `color[]`（`color[compact_id] = c`，而 `color` 是按值号索引的），于是
槽位映射整体错位，34 个用例里 11 个失败。加了 `orig: compact -> value` 反查表
才修好。用"只共享块内值"（`pack_across_blocks = false`）验证过：轴是 38,902 /
103,230 / 136,506，说明这个 bug 掩盖了真实的收益，不是分析本身错了。

另一个必须一起改的地方：`recent`（槽位 → 寄存器的转发缓存）原来按**偏移**匹配，
槽位共享之后同一个偏移会属于多个值，等于让一个值读到另一个值的寄存器。改成按
**值号**匹配（`Recent.v`）。

**验证的短板**：`rv32test 34 passed`、`cmp_flow`/`e2e`（x86 后端）全绿，但 58 个
用例因为要 `printf` 而被跳过，三个 TinyOS 程序在 rv32 上也跑不了——跨块活跃
信息写错的后果是静默的错码。下一步应该给 rv32 测试台补一个最小 libc（`write`
走 `ecall`），把那 58 个用例打开，作为这块分析的回归网。
## 8.51.14 rv32 测试台补最小 libc：58 个 SKIP 变成真跑，压出 3 类 codegen bug

上一节结尾留的作业就是这个。做下来收益比预期大：skip 一打开，立刻暴露了三类
"在 x64 下永远看不出来"的指针宽度 bug。

### 测试台：ecall 写 stdout + 自己编的 libc

- `tools/rv32run.py`：原来把 `ecall` 一律当 `ebreak` 抛错，等于没有系统调用。
  现在 `op 0x73` 按 `w>>20` 分流：`a7==64` 走 write（fd 1/2 追加到 `self.out`，
  返回写入长度）、`a7==93` 置退出码，其它 imm 才抛 `ecall N unsupported`。
- `tools/rv32libc.c`（新增，约 130 行，用 zsc 自己编）：`sys_write` 外部声明 +
  `outc/outnum/outstr` + `putchar/puts/printf/strlen`。rv32 没有 `va_start` 的
  真实取值，所以 `printf` 的签名写成 **固定 6 个整型尾参** `(char *fmt, int v0..v5)`
  ——调用约定把前 8 个参数放 a0..a7，命名参数正好接到实参，`%d %i %u %x %X %c %s %%`
  全部可用；宽度修饰和 `%ld` 不支持（`libmore` 因此仍 SKIP）。
- `crt.s` 加 `sys_write: li a7,64; ecall; ret`；`rv32test.py` 把 libc 链进每个
  用例，用例期望值来自 `zsc interp --target=rv32`（见下），stdout 不一致时打印
  **首个差异行号**和两侧该行内容。

`zsc interp` 现在要带 `--target=rv32` 当 oracle：默认 64 位宿主下
`sizeof(int*)` 是 8，会让 `sizeofexpr` 这种完全正确的代码报差异（实测 8 vs 4，
4 才是 rv32 的正确答案）。带上 target 后 interp 的 `bitsOf(.ptr)` 取
`tg.ptr_bits`，指针算术、`sizeof(ptr)`、含指针的结构体布局都与目标一致。

结果：**34 → 53 passed / 0 failed / 39 skipped**。剩下 39 个 skip 全是能力边界
（i64 真运算与 load/store、`va_start/va_arg`、`malloc/sprintf` 等未实现的符号）。

### 被压出来的三类 bug（都是 "8 字节指针" 假设）

1. **`ctySize`/`ctyAlign` 把指针写死 8**（`ir/lower.zig`）。这个函数是全局聚合
   初始化的步长来源：`int (*gops[3])(int)` 的元素步子按 8 走，而分配和
   `initGlobalPtr` 的写入已经是 `tg.ptrBytes()`（4），两者一旦不一致，表里就是
   `03000040 00000040 ...` 这种 8 字节槽里只填了低 4 字节，`gops[1]` 落在零上
   → 跳到地址 0（`emu bad opcode 0x7f at 0x0`，就是 `fnptr2`）。改成
   `if (t.ptr) return tg.ptrBytes();`。
2. **`pointeeCty`/`p.elem_size` 里"指向指针的元素宽度"写死 8**。乘法只出现在
   `ptr_depth > 1` 的分支，所以 `int *nums[3]` 的元素步长成 8 ——结构体偏移越界，
   直接覆盖相邻的 alloca（探针 `p5.c` 里循环变量 `i` 被字符串指针的低字节盖掉，
   `s += *bag.nums[i]` 累出 16,860,759 而不是 18）。
3. **全局对象按 8 字节分配/写入**：`globalAlloc(8,8)`、块作用域 `static` 指针
   `bytes=8; align_=8`、`putGlobN(off, 8, ...)` 两处（全局指针初始化）全改
   `tg.ptrBytes()`（`putGlobN` 的第二参是 `u8`，要 `@intCast`）。

### 顺带修掉的第四个：`splitGlobals` 把字符串/对象切坏

`.data`/`.bss` 切分原来是 `while (j < bytes.len and j % 4 != 0) j += 1`，无条件
把 zero-run 拉到 4 对齐，于是**紧邻 NUL 之后的字符串被吞掉前 1–3 字节**
（`quoted` → `ted`）；反过来把 NUL 塞进 `.bss` 又让字符串没有终止符，`printf`
一路打进下一个字面量（多打一行）。

最终改成**按对象边界切**：`ir.Program` 新增 `gobjs/ngobjs`（`GObj{off,size}` +
`addGObj`），`lower.zig` 在"文件作用域全局""块作用域 static""每条 intern 字符串
（len+1）"三处登记范围；`splitGlobals` 里若切点落在某对象内部
（`j > o.off and j < o.off + o.size`）就把整个对象并入当前 run，然后重算
`all_zero` 决定 `.data`/`.bss`。这样零洞只在对象**之间**产生，不会切开对象。
（中途只登记了文件作用域，`main()` 里的 `static int s/sarr` 没受保护，`inc1`/
`multi1` 回归；补上块作用域登记后恢复。）

调试开关：`--trace-strings`（`lower.trace_strings`）打印每条 intern 字符串的
偏移与内容；`splitGlobals` 在 trace 下打印 blob 十六进制、`obj off/size` 列表和
每个 run 的 `name/start/len/off/bss`。

### 这一轮的数字

`.text` 没变（这三个 bug 都在数据布局，不在指令选择）：

| | rvm | rcc | csc |
|---|---|---|---|
| zsc rv32 | 38,290 | 99,966 | 133,338 |
| clang -Oz | 9,418 | 37,544 | 44,049 |
| 比值 | 4.07× | 2.66× | 3.03× |

四道闸门：`cmp_flow` ALL MATCH、`e2e` 92 passed、`verify_bench` ALL MATCH、
`rv32test` **53 passed / 0 failed / 39 skipped**（此前 34/0/58）。

**方法论上的一条**：这批 bug 全部是 "x64 下 8 == 4 恰好都成立" 的假设，只有
把测试台真正跑起来（而不是靠 x64 后端间接验证）才会暴露。以后 rv32 的每个
改动都应该以 `rv32test` 全绿为前提，别再用 "x86 上过了" 当作通过依据。

## 8.51.15 字符串进 `.rodata`：`.data` 从 5,676 降到 432 字节

`.text` 上一轮已经在 4.07× / 2.66× / 3.03× 停滞，这一轮换了个维度：**加载时真正
要占 RAM 的那部分**。zsc 原来把所有全局字节都写进 `.data`，包括字符串字面量——
在 TinyOS 的容器里 `.data` 是要被拷进内存的，所以 csc 的 5,676 字节等于白吃 5.6 KB
RAM；clang 的同一份代码 `.data` 只有 8 字节，就是因为它把字符串放在 `.rodata`。

### 做法

`elf32.zig` 其实早就支持 `.rodata`（`SEC_RODATA`、`.rela.rodata` 都在），只是
rv32 后端从来没往里写过东西。所以改动集中在"哪些全局对象是只读的"和"run 怎么分
段"两处：

- `GObj` 加 `ro`（只读）与 `al`（对齐，`align` 是 Zig 关键字，只能叫 `al`）；
  `addGObjRO(off, size, al)` 供字符串使用。`internString` 里的字面量是天然只读，
  登记为 `ro = true, al = 1`。
- `splitGlobals` 现在产出三种 run：`.data` / `.rodata` / `.bss`。一个 run 只有在
  **它覆盖的所有对象都是只读**时才进 `.rodata`——因为 run 是把 blob 切片原样
  拷进某个段，段内偏移靠"符号 + 常量偏移"寻址，混进一个可写对象就不能再放只读段。
- 对象可写性不一致时不是把整段降级成 `.data`，而是**在第一个不一致对象的起点切开**
  （对象边界一定是安全切点，剩下的部分进下一轮循环）。这样一段只读字符串不会因为
  后面紧邻一个可写全局而整体退化。
- run 的起始偏移按 run 内对象要求的最大对齐补齐（字符串是 1，`int` 数组是 4）。
  一开始我给所有 run 补到 4，csc 的 `.rodata` 因此多出 734 字节填充；改成按对象
  对齐后 `.rodata` = 5,244，正好等于字符串字节数，一个填充字节都没有。

### 数字

| | .text | .rodata | .data | .bss |
|---|---|---|---|---|
| rvm | 38,290 | 729 | 48 | 17,520 |
| rcc | 99,966 | 808 | 64 | 79,215 |
| csc | 133,338 | 5,244 | 432 | 44,827 |
| （改前 .data） | — | — | 777 / 872 / 5,676 | — |

`.text` 一个字节没动（这轮不碰指令选择），但**加载时要拷贝的字节少了 5,244 字节**
（csc），`.data` 只剩真正可写的全局（432 字节：缓冲区、指针表等）。

四道闸门：`rv32test` 53 passed / 0 failed / 39 skipped、`cmp_flow` ALL MATCH、
`e2e` 92 passed、`verify_bench` ALL MATCH。

### 下一步仍然是指令条数

这轮不解决 4.7× 的指令条数差距。剖面已经很清楚：13,121 条里 5,054 条是**槽位
访存**（每个 IR 值一个栈槽、用完即存、用前必取），clang 全程序只有 674 条访存。
要动这个就必须让"值住在寄存器里"，而那件事的前提是**操作数能直接是寄存器**：
现在 `load(R0, v)` 之后才算，如果 v 住在 s1，`mv t1, s1` 是 4 字节、比 `c.lwsp`
的 2 字节还贵，等于白搬。所以顺序应该是先做"操作数寄存器化"（`enc.add` 直接吃
s 寄存器，省掉那次 mv），再谈按着色结果把热颜色钉到 s 寄存器——否则又会重演
之前"park 到 t4/t5 反而涨 16%"。

### 8.51.16 寄存器钉扎（pinning）两轮实测：净负，已回滚

上一节留的路径就是这轮做的事：把着色后 heat 最高的 K=4 个颜色钉到 `s1..s4`，
并且**先把操作数寄存器化**（`held()` 直接返回钉扎寄存器，`add a0, s1, t1` 不吃
中间 `mv`），再交给上面那套 ACC 延迟存储 + dse。

两版做法与实测（`.text`，基线 38,290 / 99,966 / 133,338）：

| 版本 | def 处理 | use 处理 | rvm | rcc | csc |
|---|---|---|---|---|---|
| v1 | 直接 `mv s1, a0`，绕过 ACC 与 dse | 未接（仍 `lw t1`） | 49,996 | 123,078 | 169,176 |
| v2 | 保留 ACC 延迟，`flushAcc` 里 `mv s1, a0`（过 dse） | `held()` 返回 `s1` | 39,118 | 100,640 | 135,370 |
| v2 + 阈值 8→32 | 同 v2，只钉真正的热颜色 | 同上 | 38,950 | 99,686 | 134,560 |

结论：**在这个模型里钉扎是净负**（+0.8%~+2.2%），提高阈值也只是把损失摊薄，
rcc 上偶然 −280 字节，不足以覆盖另外两个程序。算术原因很硬：

- `c.lwsp t1, off` 是 **2 字节**，而 `mv t1, s1` 是 **4 字节**（`c.mv` 只接受
  x8–x15）。所以"值住在 s 寄存器"对**被当作操作数读一次**的值根本不省，只对
  读多次的值省，而那种值已经被 ACC + `recent` 缓存吃掉了。
- 每次 def 要一条 `c.mv s1, a0`（2 字节），原先大部分被 dse 消掉或根本不落槽。
- prologue/epilogue 每个钉扎寄存器 8 字节（save+restore），K=4 就是 32 字节/函数。

也就是说 v1 的 +30% 不是实现粗糙，而是**钉扎把 ACC 与 recent 本来提供的局部性
抢走了**；v2 把操作数搬运免掉之后回退到 +2%，剩下的是纯粹的 save/restore 与
def 的 mv。这条路到此为止：继续调阈值/挑颜色只能在这 2% 里打转。

四道闸门（回滚后复跑）：`rv32test` 53 passed / 0 failed / 39 skipped、
`cmp_flow` ALL MATCH、.text 回到 38,290 / 99,966 / 133,338。

**换方向**：5,054 条槽位访存的根因不是"没有寄存器分配"，而是**每个 IR 值一个栈
槽、def 完立刻落槽**这套 `slots` 模型本身——它按活跃区间复用槽位，但从不问
"这个值能不能整段活在寄存器里"。下一步要动的是"块内/跨块的寄存器驻留 + 溢出到
槽位"，而不是给现有模型外挂 pin。另一个够便宜的方向是把 `c.lwsp`/`c.swsp` 之外的
`addi r, sp, N`（367 条，1,468 字节）折叠掉。
### 8.51.17 帧地址惰性物化：`addi a0, sp, N` 不再白给

上一轮否掉钉扎后，回头逐指令看 `main` 的开头，发现一类**纯死码**：

```
3c44: addi a0,sp,128      <- 没有人读 a0
3c48: addi a0,sp,136      <- 没有人读 a0
3c4c: addi a0,sp,144
3c50: c.swsp zero,144(sp) <- 消费方直接走了 sp 相对的通路
```

`.alloca` 原来一上手就 `addSp(ACC, off)` + `store(dst, ACC)`，而 `.load`/`.store`
遇到帧地址本来就只认 `frameOff(v)`、走 `off(sp)`，于是这次物化基本没人用；又因为
下一个 `.alloca` 要复用 ACC，前一个的 `addi` 还会顺手被 `flushAcc` 存进槽位——
一个变量地址白占一个槽 + 一条 4 字节指令。

改法：`Fn` 加 `acc_fr: ?i32` + `fr_val`，表示"ACC 此刻代表 `sp + off`，但要真要
寄存器才发指令"。`before`/`flushAcc` 见到它就只忘掉（可重算，没有东西要存），
`load` 第一次真正想要寄存器时才 `addSp`；`load` 另外在 `frameOff(v)` 命中且偏移
落在 ±2047 内时直接重建成 `addi`，不再去读一个它根本没有的槽（这条是修 bug——
第一版忘了它，25 个用例直接挂）。远偏移（大帧，`main` 的帧约 7 KB）保持原样：
`li`+`add` 重建一次 12 字节，比每次重算便宜。

| | 基线 .text | 现在 | 差 |
|---|---|---|---|
| rvm | 38,290 | **37,298** | −992（−2.6%） |
| rcc | 99,966 | **91,278** | −8,688（−8.7%） |
| csc | 133,338 | **127,658** | −5,680（−4.3%） |

rvm 涨得少是因为它的体积几乎全在 `main`（7,857 token / 全文件 13,121），
而 `main` 的帧大到所有 alloca 都是远偏移、全走回退路径。rcc/csc 的函数帧小，
收益就出来了：`.text` 里那 367 条 `addi r, sp, imm` 基本被这一轮吃掉了。

闸门：`rv32test` 53 passed / 0 failed / 39 skipped、`cmp_flow` ALL MATCH、`e2e` 92 passed。

**下一个显然目标**：`main` 的帧。它 7 KB 是因为"每个 IR 值一个槽"在巨型函数里
线性膨胀，而帧一大，所有 `sp` 相对偏移都退出 12 位立即数范围、压缩指令全失效
（`c.lwsp`/`c.swsp` 只认 0..252）。把 `main` 的槽位数压下来，收益是**双层**的：
少访存 + 偏移回到可压缩区间。
### 8.51.18 帧解剖：槽位打包已经很好了，撑大 `main` 的是 alloca

上一节猜"`main` 的帧大是因为每个值一个槽"，加了个临时探针把每个函数的帧摊开，
猜错了：

| 函数 | IR 值 | 值槽 | alloca 单位 | 值槽字节 | alloca 字节 | 帧 |
|---|---|---|---|---|---|---|
| main (rvm) | 3,524 | **28** | **929** | 112 | 7,432 | 7,552 |
| __st0_map_chunk | 846 | 15 | 37 | 60 | 296 | 368 |
| __st0_load_rir | 396 | 5 | 36 | 20 | 288 | 320 |

3,524 个 IR 值最后只占 **28 个槽**（112 字节）——`slots.zig` 的活跃区间打包把
值槽这块早就榨干了，它不是问题。真正占满 7.4 KB 的是 `nmem = 929`，而每个
alloca 单位是 **8 字节**（`lower.allocVar()` = `allocMem(8)`，不管这个局部变量
是 `int` 还是指针）。929 × 8 = 7,432。

这条线索有两面：

- **能改**：`allocVar` 一律要 8 字节，而 rv32 上 `int` / 指针都是 4。按类型
  取 `ctySize(ty)`、对齐到 4/8，`main` 的 alloca 区能砍掉一大截（若多数是 4 字节
  标量，约 3.7 KB），这对**运行时 RAM** 是实打实的收益（TinyOS 容器要把帧留在
  RAM 里），对 `.text` 只是顺带。
- **但救不回压缩**：即使砍一半也还有 ~3.9 KB，`c.lwsp`/`c.swsp` 只认 0..252、
  `addi` 立即数只认 ±2047，`main` 的局部访问依然全部退出压缩区间。也就是说
  `main`（占 rvm 六成体积）的访存不可能靠"缩帧"回到 2 字节，只能靠**降条数**。
  真要压缩距离只能用帧指针寄存器换址，那是拿寄存器换编码长度，得单独算账。

结论：缩帧按 RAM 收益立项（顺带少量 `.text`），不要指望它解决 `main` 的
访存编码；`main` 的下一步是数指令条数——那里一条 `sw` 现在普遍是
`addi a0,sp,远偏移` + `sw t2,0(a0)` 共 8 字节，而它执行的逻辑本身可能只要一条。
### 8.51.19 远偏移基址缓存：做了、量了、零收益，已回滚

按"减少 `main` 的指令条数"下手，第一个想法是给远帧偏移做个基址缓存（`TMP2`
记住上一个 `sp+off`，相邻槽位差额落在 ±2047 内就复用，access 只花 4 字节，
失效条件：写 `TMP2`、控制转移、块入口）。实现完整、闸门全绿，但**体积一个字节
没变**（37,298 / 91,278 / 127,658，与改动前完全相同）。

原因是我上一节的假设错了。远偏移的帧访问根本不走 `lwSp`/`swSp` 的 12 字节路径：
`.load`/`.store` 在 `fitsDisp` 失败后会退到通用路径——先把**帧地址本身**从值槽
`c.lwsp`（2 字节）读进 `R0`，再 `lw/sw 0(R0)`（4 字节），合计 6 字节。而那个
基址值在槽位打包里本来就在 0..112 的低偏移区，一直是压缩指令。缓存无从下手。

顺便修正两处口径错误（都在本节的实测里）：

- `main`（rvm）实际是 **7,839 条 / 15,678 字节**，占 rvm `.text` 的 42%；
- rvm 全程序 **12,863 条 vs clang 2,788 条 = 4.6 倍条数**，而字节比是 3.96 倍——
  我们每条更短（2.9 B/条 vs clang 3.38 B/条）。**差距是纯条数**，编码层面已经
  没有可榨的余地（这一轮就是证明）。

`main` 的字节构成（前几项）：`c.lwsp` 3,874 / `lw` 1,974 / `c.swsp` 1,952 /
`addi` 1,372 / `jal` 1,332 / `li` 920 / `add` 860。**槽位往返占一半**（7,800 字节），
其余是算术与分派跳转。`jal` 里的 `jal zero` 是 switch 分派，统计上没有一条
"跳到下一条"的废跳转，这块也是干净的。

结论：在现有"每个值一个槽"的模型里，编码、帧布局、槽位打包、跳转都已经到位，
剩下的 4.6 倍条数只能靠**生成更少的指令**——要么做跨块的寄存器驻留（把值留在
寄存器里，只在 CFG 汇合处溢出），要么做中端优化（CSE、冗余载入消除、强度削减）。
两条都是"改模型"，不是"加一条 peephole"。

### 8.51.20 块内 CSE（+ 冗余载入消除）：rvm −3.1%，两个 bug 都值得记

新增 `zig/src/ir/pass/cse.zig`，`-O` 档位表里挂 `cse`（`--no-cse`、`--no-cse-loads`
两个开关留作 A/B）。做法是**只看一个块、向前扫一遍**：纯运算（算术/比较/位/类型
转换/`gep`/`pzero`…）用 (op, ty, src_ty, a, b, imm) 做键，命中就把结果值别名到
先算过的那个；`store`/`call`/`call_ind`/`memcpy`/`printf`/`sprintf`/`libcall`/
`puts`/`putchar`/`va_*` 一律清空 load 表，所以 load 只在"中间没可能写内存"时复用。
别名是全局改写操作数 + 按 `uses==0` 摘链，套路沿用 `fwd.zig`。

体积（rv32，裸 ELF `.text`）：

| 程序 | 改动前 | CSE 后 | 变化 |
|---|---|---|---|
| rvm | 37,298 | **36,142** | −1,156（−3.1%） |
| rcc | 91,278 | **90,738** | −540（−0.6%） |
| csc | 127,658 | **126,334** | −1,324（−1.0%） |

闸门：e2e 92 passed / 0 failed、rv32test 53 passed / 0 failed / 39 skipped、
cmp_flow ALL MATCH（0 skipped）。编译开销测不出来（csc 全管线 337 ms，把其它
pass 全关 265 ms，开不开 CSE 都在噪声里）。

**bug 1（语义）：barrier 判断被 `dst == NO_VAL` 提前跳过。** 第一版把清空 load 表
的检查写在 `if (ins.dst == NO_VAL) continue;` 之后，而 `store` 没有结果值，于是
一次 `store` 之后仍然复用 store 之前的 load。4 个 e2e 用例（bitfield1/globaltypes/
switch/types1）立刻挂掉。检查必须排在任何 `dst` 判断之前——这一条现在写进了文件头。

**bug 2（后端，不是 pass）：`iconst` 合并把 x86 后端打歪了。** 修掉 bug 1 后剩
`switch` 一个（exit 92 vs 88），关掉 load CSE 仍然挂 → 二分到纯 CSE。逐 case 对比
发现每个 `classify(x)` 单独编都对，只有放进循环里 `classify(4)` 返回 9 而不是 5
（差的那 4 正好是循环变量）。IR 文本 A/B 后唯一的差别是 `main` 里两个 `iconst 0`
合并成一个、`classify` 里两个 `iconst 0` 合并成一个并多出一个读者。

根因在 x86 后端：`peep` 把 `%c = iconst` 折进**唯一**的那个消费者，这个值的槽从
来不写；寄存器分析里也明写 `.iconst => return null // peep folds constants into
the op itself`。于是常量一旦有两个读者，第二个读者读到的是那个槽被别的值复用后
的残留（这里正好是 `%13 iconst 4`）。**rv32 后端在每次使用处重新 `li`，没有这个
假设**。

处理：`iconst` 默认不进纯表，`cse.merge_consts` 由 driver 按 `ptr_bits == 32`
打开——rv32 允许合并常量，x86 不允许。代价只有 rv32 上 100 / 164 / 392 字节
（关掉是 36,242 / 90,902 / 126,726）。x86 那侧的假设没去动，因为 x64 只是测试台，
而真正该修的是"常量有两个读者"这件事本身——留作后续。

剩下的量：CSE 只能吃掉**块内**重复，而 `main` 的槽位往返（7,800 字节）大多跨块，
所以下一刀还得落在"把值留在寄存器里"或者"减少进入槽的值的数量"上。

### 8.51.21 跨块 store→load 转发（单赋值局部量）：rvm −8.6%，rcc −11.7%

CSE 只能吃块内重复，而 `main` 的槽位往返一半以上是"某个局部量在别的块里被读"。
新增 `zig/src/ir/pass/memfwd.zig`：把 `load` 直接换成它所读的那次 `store` 的值，
于是 load 消失、store 随之变成死代码、`alloca` 本身也一起去掉（帧槽一起省掉，
是 RAM 收益）。

判据（全部必须满足）：

- alloca 从不被取地址（escape），所以没有别的指令能写它，`call` 也够不着——
  这也就不需要 fwd 那条"中间不能有 call"的规则；
- 这个 alloca **全函数只有一个 store**（单赋值）；
- store 支配 load：跨块走支配树，同块按程序顺序；
- 值宽度完全一致，不隐藏任何隐式转换。

体积（rv32，裸 ELF `.text`）：

| 程序 | CSE 后 | + memfwd | 变化 | 对最初基线 |
|---|---|---|---|---|
| rvm | 36,142 | **33,020** | −3,122（−8.6%） | 37,298 → −11.5% |
| rcc | 90,738 | **80,106** | −10,632（−11.7%） | 91,278 → −12.2% |
| csc | 126,334 | **119,566** | −6,768（−5.4%） | 127,658 → −6.3% |

IR 层面的效果（rvm）：`alloca` 344 → **127**（`main` 95 → 38），`load` 1,767 →
**1,146**，非逃逸 alloca 上的 store 536 → 319。编译耗时没变（csc 314 ms vs
340 ms，噪声内）。闸门：e2e 92/0、rv32test 53/0/39、cmp_flow ALL MATCH。

**只有单赋值才允许转发，这是踩出来的**。第一版是"转发给支配 load 的最后一个
store"，判据只用了支配关系，结果 `switch` 的 IR 变成：`bb1: %6 = sle %3, %5`
（`%3` 是 `iconst 0`），`bb3: %13 = add %3, %12` 算完不存——循环变量永远停在 0。
原因很直白：**支配关系看不见回边**。`for (i = 0; i < n; i++)` 的头部 load 被
转发给循环外的 `i = 0`，可它实际读到的是上一轮 `bb3` 里那次 store 写的值。这个
IR 没有 phi，所以"多赋值 + 跨块"根本没法表达，只能要求单赋值。

顺带记一条排查经验：这套 e2e 把 `zsc interp` 当 oracle，而 interp **没有超时**。
pass 一旦造出死循环 IR，挂的是 interp 本身，表现为"整个 e2e 卡住、一条 PASS 都
不输出"，而不是某个用例 FAIL。看到 e2e 整体僵住，先怀疑 IR 里的循环。

剩下的：rvm 还有 109 个非逃逸 alloca、319 次 store、462 次 load 没被吃掉，其中
只有 8 个是单赋值——其余全是**循环里被反复赋值**的量（累加器、下标）。要吃掉它们
就必须有 phi（或者等价的"块内出口值"表示），那是下一步真正的结构改动。

### 8.51.22 落到下一条的 `j` 不发射 + 空块穿线：rvm −4.2%

先量了一遍当前产物的字节预算（rvm 33,020 B，改前）：

| 类别 | 字节 | 占比 | 条数 |
|---|---|---|---|
| load | 7,750 | 23.5% | 3,561 |
| alu | 6,878 | 20.8% | 1,984 |
| branch | 6,868 | 20.8% | 1,764 |
| imm/mv | 4,770 | 14.5% | 1,582 |
| store | 3,830 | 11.6% | 1,608 |
| muldiv | 1,240 | 3.8% | 310 |

其中 `j` 一项就 3,900 B（11.8%，975 条），而 clang 的 `j`+`jal` 合计才 825 条。
拆开看：**249 条 `j` 的目标就是它自己后面那条指令**——这些是 lowering 留下的
"空跳板"（`if`/`else` 汇合点、`&&`/`||` 落点、switch 派发尾巴）。

两处改动：

1. **`br` 落到下一块时不发射 `j`**（`backend/rv32/codegen.zig`）。块的发射顺序
   就是索引顺序，所以 `target == cur_blk + 1` 时天然是 fall-through。省掉的是
   249 条 `j`，正好 996 B。
2. **空块穿线**（新增 `ir/pass/thread.zig`，`--no-thread`）。整块只有一条 `br B`
   的块，把所有指向它的边改指到 `B`，块体清空；链式（`a -> t1 -> t2 -> B`）用
   `rep[]` 一次走到头，先改边再清块，所以同一轮里不会被指向已清空的块。入口块
   永不删，跳板成环（`a -> b -> a`）时保留一个成员。它自己贡献 −380 B，但更主要
   是把后续所有数据流 pass 的 CFG 变小。

体积（rv32，裸 ELF `.text`）：

| 程序 | 改前 | 改后 | 变化 |
|---|---|---|---|
| rvm | 33,020 | **31,644** | −1,376（−4.2%） |
| rcc | 80,106 | **76,206** | −3,900（−4.9%） |
| csc | 119,566 | **113,298** | −6,268（−5.2%） |

**一个真正隐蔽的 bug（记下来）**：第一版只做了第 1 项，`ptrwalk` 就从 exit 32
变成 12。反汇编逐函数对比后定位到 `sum` 的回边跳到了 `0x1e`，而循环头在 `0x20`：
`0x1e` 那条是 `sw a0,4(sp)`——**ACC 的 flush**。根因在 `blkLabel`：它先记
`labels[blk] = pos()` 再 `flushAcc()`，于是标签落在 flush 存之前。以前每个块末尾
的 `j` 都先 flush 过，进 `blkLabel` 时 ACC 已经空了，这个顺序问题永远暴露不出来；
一旦允许 fall-through，flush 就跑到下一块的标签位置上，回边跳过去把 `a0`（当时是
别的值）写进了循环头那个槽。修法是先 flush 再记位置。

顺带记一条工具经验：定位这类问题最快的路径是"归一化反汇编后逐函数 diff"——
去掉地址、只留助记符+操作数，`out-r/normdiff.py` 就是这个，比看整体 diff 快得多。

剩下的 `j` 还有 631 条（2,524 B，8.0%），它们都是**跨块**跳转，只能靠块布局
（把 `if` 体内联、把 else/异常路径挪到函数尾部）再吃掉一部分。但真正的大头仍是
load+store 的 36.6%：IR 里显式的 load/store 只有 1,397 条，反汇编里却有 5,169 条，
差额是**"每个值占一个槽、每次使用重新载入"**这个模型的隐式重载。clang 在 rvm 上
是 2,788 条指令、我们 10,906 条，差距不在 IR 的抽象层次（IR 本来就是 SSA 形状），
而在后端没有寄存器分配。下一步：phi + mem2reg 让值脱离内存，然后给 rv32 换成
"虚拟寄存器 + 线性扫描分配"的后端，槽位只留给真正溢出的值。

### 8.51.23 rv32 全局寄存器分配（线性扫描 + home 直用）：rvm −2.4%，rcc −0.9%，csc −0.3%

`backend/rv32/regalloc.zig`（新）+ `codegen.zig` 的 home 语义：值与一条区间绑定到一个
物理寄存器，`defReg` 让它直接写寄存器，`readReg` 让算子直接用寄存器做操作数，槽位只留给
没有 home 或区间不是"一条直线"的值（回绕/跨调用溢出的仍然走内存）。

**模型**：按块索引顺序线性编号成位置区间（这就是 `emitFunc` 的发射顺序），贪心线性扫描
（按 `def_pos` 排序、`act[]` 里存 `{reg,end}`）。三个决策点是从失败里长出来的：

1. **回绕区间不能当区间**。`sum_farr` 里 `farr`/`n` 定义在 preheader、读在循环头：线性
   顺序把读排到了尚不存在的"第一遍"之前，于是一个 caller-saved home 被循环体里的间接调用
   打掉（`jalr t3` 之后 `lw t3,4(sp)` 读到 0 → 跳到 0x0，`bad opcode 0x7f`）。修法不是
   猜位置，而是拿 CFG 说话：先算块可达闭包 `reach[b]`，再标记"读在环上、定义在环外"的值
   为 wrap（定义/使用在同一个 SCC 里是单次迭代，保留 home；头块读、体块定义那种由
   `min_blk < def_blk` 兜住）。
2. **跨调用判定必须走 CFG**。原来用"区间里有没有 call 的位置"近似，而位置不是执行序
   （`apply_bin` 的调用块排在 `main` 前面），`fnptr2` 因此把 `sum_farr` 的结果留在 `a1`
   里过了一个 `jalr`（20 vs 26）。改成：`def_blk` 能到某 call 块 `c`、且 use 集合与
   `reach[c]` 相交，才算 crossing → 只给 `s` 寄存器。
3. **`s` 寄存器要按字节算账**。`main` 曾经一口气用掉 6~9 个 `s` 寄存器去服务一堆只读两次
   的值：prologue+epilogue 每个 8 B，`sw s1,...`/`lw s1,...` 还把帧顶到了 ≥2048 的
   大偏移编码（每条约 4 条指令）。所以候选池只留**压缩友好**的寄存器：`s` 池 `x8..x9`
   （`c.mv`/`c.lw`/`c.sw` 只编码 `x8..x15`；`x8` 这个后端从不用，正好空着）、不跨调用的
   池 `x11..x15`，并且按寄存器算"收益 > 8 B 保存/恢复"才保留。

**顺带修掉的两个真 bug**

- `enc.andi` 压缩成 `c.andi` 时只要 `rd` 可压缩就压缩，而 `c.andi` 的语义是
  `andi rd, rd, imm`——把 `rs1` 丢掉了。以前 emitter 永远 `andi ACC, ACC, imm` 所以看不
  出来，一旦 home 让 `rd != rs1`（`lw a0..; andi a1,a0,1`）就变成读未定义的 `a1`。修法：
  要求 `rd == rs1`。
- 帧布局改成 `[出参区][ra][s 寄存器][值槽][alloca]`。以前 `ra` 在 `frame-4`、`s` 寄存器
  在 `frame-8-4j`，在 rvm 的 `main`（帧 130 KB）里 `s` 的存取全落到 `lui t0,0x2; addi;
  add; lw` 的 16 B 序列，而且 prologue 用 `enc.swTo` 直接截断 12 位立即数、epilogue 用
  `lwSp` 走大偏移——**同一份数据存和取用两个不同的地址**，只是没人跑过 `main`。现在的
  偏移永远是 `out_max + 4 + 4j`（≤48），一对 `c.swsp`/`c.lwsp` 共 4 B，跟帧多大无关。

**体积**（rv32 裸 ELF `.text`；"基线"是同一次改动后的 `--no-regalloc`，帧布局的好处两边
都吃到了，所以表里的差值纯粹是分配器本身）：

| 程序 | 上一轮 | 无 regalloc（新帧） | 本版 | vs 无 regalloc |
|---|---|---|---|---|
| rvm | 31,644 | 31,274 | **30,538** | −736（−2.4%） |
| rcc | 76,206 | 75,970 | **75,254** | −716（−0.9%） |
| csc | 113,298 | 112,998 | **112,702** | −296（−0.3%） |

对比 clang `-Oz`：rvm 3.24×、rcc 2.00×、csc 2.56×（上一轮 3.36/2.03/2.57）。

**为什么增益只有 1~2%**：`readReg` 从 home 直读只省掉那条 `c.lwsp`（2 B），而第一次凑不出
"直接当操作数"的时候就要 `c.mv`（也是 2 B）——压缩指令世界里"值放寄存器、用时再 mv"
本身不省字节。真正的收益只有两类：算子的操作数直接落在 home 上（省一条 2 B 的 `lw`），
以及定义直接写 home（省一条 `sw`）。所以下一步不是继续调分配器，而是把**更多算子改成
home 直用**（调用实参、`select`、`gep`、类型转换现在还在走 ACC），并把 `slots.zig` 的
活跃区间和 home 对齐，让帧真正变小（rvm `main` 的 130 KB 帧里每条槽访问都是 16 B 的
`lui/add/lw`）。

闸门：`rv32test` 53 passed / 0 failed / 39 skipped；`e2e.ps1` 92/0；`cmp_flow.py` ALL MATCH。

### 8.51.24 phi + mem2reg：SSA 通了，但全量提升净亏 3.3%，默认只开单块子集（−0.5%）

这一轮把 IR 真正 SSA 化了：`Op.phi`（`args` 按前驱升序，与 `dom.build` 填 `Cfg.preds`
的顺序一致）、`src/ir/pass/mem2reg.zig`（收集 → 支配边界位集 → 放 phi → 拆临界边 →
沿支配树 rename → 改写操作数 → 槽紧凑重编号）、rv32 codegen 的边尾拷贝 `edgeCopies`、
regalloc 的 phi 区间（输入读在前驱块尾：`def_pos` 取最早前驱尾、`end_pos` 取最晚前驱尾
或最晚使用）。只在 rv32 上挂载（`driver.zig`），x86 原型后端不受影响。

**踩过的四个坑**（都会静默生成错代码，不是崩溃就是死循环）：

1. `newInst` 只给"占位 dst 非 NO_VAL"的指令分配新值号；phi 建的时候没给 `dst`，结果
   `phi_at` 里存着指令下标、但指令本身的 dst 是 NO_VAL、而且从没挂进块 —— 反过来把
   rename 的 `cur` 写成 NO_VAL，store 全删、load 全留。修法：`.dst = 0` + 手工插到块首。
2. `phi_at` 的步长必须是**拆边前**的块数（表按老块数分配），用拆完的 `nblocks` 当步长
   直接越界。
3. 经典算法会在"变量在该 join 点已死"的地方也放 phi，这种 phi 的入口边可能压根没写过
   该变量（`int j;` 在循环外未初始化）——输入是 NO_VAL。修法：rename 后再跑一遍
   "无读者 phi"定点删除，interp 侧对 NO_VAL 输入兜底成 0。
4. 支配边界的 runner 循环会把 entry 也标进 DF（entry 无支配者），导致循环头凭空多出一个
   来自 entry 的 phi。修法：runner 走到 entry 立即停。

另有两条正确性闸门：**必然已赋值**（对每个 cell 做 must-assign 前向定点，块内按指令顺序
检查 load 前是否已 store；不满足就整块留在内存里）、**超宽 join**（某 join 前驱数 >
`MAX_ARGS` 36 时该函数整体不提升，因为 phi 的输入是内联数组）。

**量出来的结果**（rv32 裸 ELF `.text`）：

| 版本 | rvm | rcc | csc | 合计 |
| --- | --- | --- | --- | --- |
| 基线 `f15896f` | 30,538 | 75,254 | 112,702 | 218,494 |
| 全量 SSA（`--mem2reg-full`） | 30,830 | 75,496 | 119,450 | 225,776 |
| 仅单块 cell（默认） | 30,486 | 74,604 | 112,362 | 217,452 |

**为什么全量 SSA 反而变大**：`collatz` 这种小函数是赚的（124 → 116 B，循环变量全在
`a1/a2` 里）；但 csc 里 lw +835、sw +1,163、mv +424，指令总数 +3,114。原因是 phi 值一旦
没拿到寄存器就**独占一条新槽**：每条边多一次 `sw`、每次使用多一次 `lw`，而原先这些
访问本来就在同一个变量槽上，等量甚至还少。拆临界边另加约 700 条 `j`。

**所以默认只开"不需要 phi 的子集"**：一个 cell 的所有 load/store 都在同一个块里，或者
整个函数里只有一次 store（单赋值跨块只要支配即可，仍然不需要 phi、没有边拷贝），这两种
情况删掉的 load 一定是净赚（rvm −52、rcc −650、csc −340）。全量 SSA
保留在 `--mem2reg-full`，下一步要解决的是"phi 偏移到新槽"这件事——要么给同一个 cell 的
phi 复用原槽（需要活跃区间不重叠才安全），要么在分配器里做拷贝合并，把边拷贝变成 `mv`
甚至直接消失。

闸门：`rv32test` 53/0/39skip、`e2e.ps1` 92/0、`cmp_flow.py` ALL MATCH（默认路径与
`--mem2reg-full` 都跑过）。
