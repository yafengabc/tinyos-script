# csc — C 前端 · the C frontend

[中文](#中文) | [English](#english)

## 中文

`csc` 把 TinyOS 的类 C 脚本子集编译成 RIR8 镜像：

```text
csc input.c output.rir8
```

产物是寄存器 IR，不是机器码。`rvm` 解释它，`rcc` 把它变成原生代码——一个前端同时喂两条执行路径。
格式与指令表见 [`rir8.md`](rir8.md)，本篇讲编译器本身。

两条性质决定了下面所有内容：

- **它流式读取。** 源码从不整块驻留，因此文件大小由文件决定，而不是由编译器内部的输入数组决定。
- **它一次只编一个函数。** 只有函数签名与全局布局需要贯穿整个程序——这也是同一份代码既能在宿主机跑，
  又能塞进 32 KiB 任务窗口的原因。

### 编译模型

源码是**流式**处理，不是整块加载：

1. **第一遍**扫描文件：字符串池、全局布局、结构体布局与函数签名。函数体用 `skip_balanced()` 跳过，
   因此任意大小的文件都能处理。
2. 回绕文件（`lseek(fd, 0, 0)`）。
3. **第二遍**重新读取并**一次编译一个函数**：把函数体解析成 AST、跑优化器、分配寄存器、追加 IR，
   然后为下一个函数重置 AST/IR 暂存区。

只有函数表必须活到程序结束。那张表是紧凑的 `Sig`（名字偏移、入口 pc、参数类型、返回类型）加一个
名字池，所以 256 个函数的代价大约是过去 32 个的水平。

流式带来一个后续受益的决定：调用通过那张表里的 function id 解析，所以调用文件后面才定义的函数时，
**不需要在读取过程中回填调用点**。

### 优化器

函数体解析完成后，按此顺序：

1. 常量折叠（整数与 Q16.16）在解析阶段完成；
2. 直线代码复制传播（`copy_prop`）；
3. `JMP`/`RET`/`HALT` 之后直到下一个可能分支目标之间的不可达代码被清除（`trim_unreachable`）；
   这同时去掉解析器在函数体已返回时追加的默认 `return`；
4. 窥孔重写（`peephole`），包括目标正好是下一条指令的 fallthrough 分支；
5. 无用纯定义删除（`dce`）；
6. 直线规范循环里的仿射归纳表达式（`strength_reduce_loops`）把 `(i * c) + inv` 改写成在循环尾
   自增 `c` 的运行累加器，去掉每轮的乘法与加法，并用 CFG 活跃性分析证明该临时值已死；
7. 循环不变量常量与立即数操作数被提升到循环 preheader（`hoist_loop_consts`），在能减少每轮立即数
   物化时转成寄存器形式；
8. 无出口、边界为正偶常量的规范循环做 2x 展开；函数体小（<= 12 条指令）且边界能被 4 整除时做 4x
   展开（`unroll_loops`），围绕归纳自增复制循环体（允许内部循环体分支，并在每份副本内重定向），
   同时共享已提升的 preheader 常量；
9. NOP 压缩与分支重映射（`compact`）；
10. 寄存器分配（`regalloc_one`），spill slot 通过 `LOADL`/`STOREL` 落地。

代码生成阶段，`while`/`for` 的比较若右值是整数字面量，该字面量会保存在循环前发出的临时寄存器里；
循环头随后使用 `R_Jxx` 寄存器比较，而不是每轮重新物化立即数（包括宽常量）。DCE 之后的 IR 通道把
同一思路扩展到循环体内的重复常量与立即数操作数，包括宽算术/比较立即数以及 `R_MOD`/`R_DIV` 的除数。
累加器初始化插在 preheader 常量序列之前、其更新插在尾部 `R_INC` 之前，从而保持 `rcc` 所识别的
规范常量/循环尾形状。

最后一句才是设计上有意思的部分：前端不只是发出**合法**的 IR，它发出**有形状**的 IR。规范循环、
已提升的边界、preheader 常量序列，正是原生后端能够识别模式并消除工作的前提——这才是
[`rcc.md`](rcc.md) 里那些数字的来源。

#### 调用参数块

调用参数先求值到临时值，然后在 `R_CALL` 之前作为一整块连续 `R_ARG` 发出。这既避免参数里的嵌套调用
覆盖前面的参数槽，也让 `rcc` 能在不改变 RIR8 语义的前提下把短参数列表放进寄存器（RV32 的
`a0..a7`，Thumb 的 `r0..r3`）。契约刻意收窄：**一整块连续**才走寄存器，其余情况回退到
`data_argbuf`，且仍然正确。

### 上限

| 上限项 | 宿主构建 | 板上构建（`__riscv` / `__arm__`） |
|---|---:|---:|
| 每函数 AST 节点 | 4096 | 512 |
| 每函数 IR 指令 | 1024 | 256 |
| 每程序函数数 | 1024 | 256 |
| 符号数 | 128 | 128 |
| 结构体类型 / 字段 | 16 / 8 | 8 / 8 |
| 字符串池 | 2048 B | 2048 B |
| 字节 arena | 1024 B | 1024 B |
| 声明/字段文本 | 每函数 3072 B | 相同 |

触顶会打印诊断并以非零码退出，不会悄悄截断。板上限制仍低于宿主（每函数 IR 256 条、96 个 vreg、
256 个函数），因此超过这些上限的程序在宿主编译、板上只跑 `rcc`；40 字节节点布局让当前用例
（包括 `bigbody` 与 `hugeir`）仍能装进板上 AST 上限。

### AST 表示

32 位目标上，一个 AST 节点 40 字节：

```c
uint64_t hash;        /* 标识符的 64 位 FNV-1a；N_DECL：文本偏移 */
union { Node *lhs; Node *els; Node *args; };   /* 按节点类型互斥 */
Node *rhs;
Node *cond;
union { Node *body; Node *then; };             /* N_IF 用 then，不用 body */
Node *next;
union { int val; uint32_t field_off; };        /* 按节点类型互斥 */
uint16_t alen, line;
uint16_t kind : 6, stype : 5, ftype : 1, ctype : 2;
```

被复用的指针与载荷从不在同一节点类型上同时存活：`IF` 用 `cond/then/els`，`FOR` 用
`lhs/cond/rhs/body`，调用用 `args`，块与循环用 `body`；`val` 只在字面量/格式/分支节点上，
`field_off` 只在结构体成员节点上。相比旧的 56 字节布局，板上 AST 池从 256 个节点翻倍到 512 个，
BSS 只多约 6 KiB。

其它板上表格也一起压缩了（32 位尺寸）：`Sig` 20 → 16 B（`name_off`/`entry_pc` 为 u16，函数入口
范围在窄化之前先校验）、`Sym` 96 → 48 B（u16 字段加打包标志）、`StructType` 360 → 306 B
（字段偏移/大小本来就被 64 字上限约束）、`RIR` 20 → 16 B（op 是 u8，c/d 是 i16）、
`LoopCtx` 268 → 140 B、`SwitchCtx` 132 → 68 B、`BreakRef` 8 → 4 B，加上更窄的寄存器分配器数组。
合计省下约 10 KiB BSS 与约 1.3 KiB 优化器栈空间，因此 512 节点 AST 池加紧凑表格比旧的 256 节点
布局还少用约 3.8 KiB BSS。用 48 字节的 `Sym`，128 个符号占用的 6 KiB 与过去 64 个符号（96 字节）
相当；更大的表同时容纳所有全局名以及当前函数的参数与局部变量。

标识符是哈希；符号、函数、结构体与常量表保留真实名字，因此哈希冲突（同哈希、不同拼写）在插入时
就被发现并报错，而不是悄悄合并。只有声明与点分字段路径这类节点文本被保留，放在每函数重置的暂存池里。

### 原生函数

除字符串内建（`strlen`、`strcmp`、`strlcpy`、`strlcat`、`atoi`、`print`/`printf`/`puts`）外，
还有一张小型原生表：

| 名字 | 参数 | 返回 |
|---|---|---|
| `gpio_count/mode/write/read` | 0-2 | some |
| `adc_count/read`, `pwm_count/set/off` | 0-3 | some |
| `sleep`, `uptime` | 0-1 | some |
| `run(path)` | 1 string | 子进程退出码 |
| `open(path)`, `create(path)` | 1 string | fd 或 -1 |
| `read(fd, buf, len)`, `write(fd, buf, len)` | int, string, int | 字节数或 -1 |
| `close(fd)`, `unlink(path)` | 1 | 0 或 -1 |
| `capture(path, buf, cap)` | string, string, int | 捕获字节数 |
| `readdir(index, buf, len)` | int, string, int | 名字长度或 0 |
| `isdir(path)` | string | 1 目录，0 文件，-1 错误 |

`run()` 启动程序并等待，不替换调用者。文件路径与缓冲区都是 arena 偏移；`read`/`write` 通过
512 字节可变 arena 搬运字节。参数会做字符串校验（`csc` 拒绝 `run(42)`）。宿主 `rvm` 因为没有
子进程而返回 -1；QEMU/板上会真正执行。

### 输出与诊断

输出以 `RIR8` magic 开头；不要求文件名后缀。解析与代码生成错误会指出源码行，例如
`csc: AST full at line 30`。

### 测试

`python tools/test.py` 构建 `csc`，编译 `tests/` 下每个程序，先检查 `rvm` 输出，再构建原生镜像。
`rvm` 分页读入指令数组，因此连约 3k 条指令的用例也是解释执行的；只有需要 TinyOS 文件系统或子进程的
程序才必须上板。

## English

`csc` compiles the TinyOS scripting subset of C into an RIR8 image:

```text
csc input.c output.rir8
```

The output is a register IR, not machine code. `rvm` interprets it and `rcc` turns it into native
code, so one frontend feeds both execution paths. The format and opcode list live in
[`rir8.md`](rir8.md); this page is about the compiler itself.

Two properties shape everything below:

- **It streams.** The source is never held in one buffer, so file size is bounded by the file, not
  by an input array inside the compiler.
- **It compiles one function at a time.** Only function signatures and global layout survive the
  whole program — which is what lets the same code run on a host and inside a 32 KiB task window.

### Compilation model

The source is **streamed**, not loaded:

1. **Pass 1** scans the file: string pool, global layout, struct layout and function signatures.
   Function bodies are skipped with `skip_balanced()`, so a file of any size works.
2. The file is rewound (`lseek(fd, 0, 0)`).
3. **Pass 2** re-reads it and compiles **one function at a time**: parse the body into the AST, run
   the optimizer, allocate registers, append the IR, and reset the AST/IR scratch for the next
   function.

Only the function table has to survive the whole program. That table is a compact `Sig`
(name offset, entry pc, parameter types, return type) plus a name pool, so 256 functions cost
roughly what 32 used to.

Streaming forces one decision that pays off later: calls are resolved through function ids in that
table, so a call to a function defined further down the file needs no call-site backpatching while
the file is still being read.

### Optimizer

After a function body is parsed, in this order:

1. constant folding (integers and Q16.16) happens in the parser;
2. straight-line copy propagation (`copy_prop`);
3. unreachable straight-line code after `JMP`/`RET`/`HALT` is cleared until the next possible
   branch target (`trim_unreachable`); this removes the parser's appended default `return` when
   the body already returns;
4. peephole rewrites (`peephole`), including fallthrough branches whose target is the next
   instruction;
5. dead pure definitions (`dce`);
6. affine induction expressions in straight-line canonical loops (`strength_reduce_loops`) rewrite
   `(i * c) + inv` into a running accumulator incremented by `c` at the loop tail, removing the
   per-iteration multiply and add while proving the expression temporary dead with a CFG liveness
   check;
7. loop-invariant constants and immediate operands are hoisted to the loop preheader
   (`hoist_loop_consts`) and converted to register forms where that removes per-iteration immediate
   materialisation;
8. canonical loops with no exits and a positive even constant bound are unrolled 2x, or 4x for
   small bodies (<= 12 instructions) whose bound is divisible by four (`unroll_loops`), duplicating
   the body around the induction increment (internal body branches are allowed and retargeted
   within each copy) while sharing the hoisted preheader constants;
9. NOP compaction with branch remap (`compact`);
10. register allocation (`regalloc_one`) with spill slots through `LOADL`/`STOREL`.

At code generation, a `while` or `for` comparison whose RHS is an integer literal keeps that
literal in a temporary register emitted before the loop; the loop header then uses `R_Jxx` register
compare instead of rematerializing the immediate (including wide constants) every iteration. The
IR pass after DCE extends the same idea to repeated constants and immediate operands inside loop
bodies, including wide arithmetic/compare immediates and `R_MOD`/`R_DIV` divisors. The accumulator
initialiser is inserted before the preheader constant run and its update before the tail `R_INC`,
preserving the canonical constant/loop-tail shapes used by `rcc`.

That last clause is the interesting part of the design: the frontend does not just emit *valid* IR,
it emits **shaped** IR. Canonical loops, hoisted bounds and preheader constant runs are what let
the native backends recognise a pattern and delete work — the contract that buys the numbers in
[`rcc.md`](rcc.md).

#### Call argument blocks

Call arguments are evaluated into temporaries first, then emitted as one contiguous `R_ARG` block
before `R_CALL`. This keeps nested calls in arguments from overwriting earlier argument slots, and
lets `rcc` forward short argument lists in registers (`a0..a7` on RV32, `r0..r3` on Thumb) without
changing RIR8 semantics. The contract is deliberately narrow: one contiguous group means registers;
anything else falls back to `data_argbuf` and stays correct.

### Limits

| Limit | Host build | Board build (`__riscv` / `__arm__`) |
|---|---:|---:|
| AST nodes per function | 4096 | 512 |
| IR instructions per function | 1024 | 256 |
| Functions per program | 1024 | 256 |
| Symbols | 128 | 128 |
| Struct types / fields | 16 / 8 | 8 / 8 |
| String pool | 2048 B | 2048 B |
| Byte arena | 1024 B | 1024 B |
| Declaration/field text | per function, 3072 B | same |

Hitting one prints a diagnostic and exits non-zero; nothing is truncated silently. The board limits
are still below the host's (IR 256 instructions per function, 96 vregs, 256 functions), so programs
past those ceilings are compiled on the host and only `rcc` runs on the target; the 40-byte node
layout lets the current tests including `bigbody` and `hugeir` fit the board AST cap.

### AST representation

An AST node is 40 bytes on the 32-bit targets:

```c
uint64_t hash;        /* 64-bit FNV-1a of an identifier; N_DECL: text offset */
union { Node *lhs; Node *els; Node *args; };   /* disjoint by node kind */
Node *rhs;
Node *cond;
union { Node *body; Node *then; };             /* N_IF uses then, not body */
Node *next;
union { int val; uint32_t field_off; };        /* disjoint by node kind */
uint16_t alen, line;
uint16_t kind : 6, stype : 5, ftype : 1, ctype : 2;
```

The overlaid pointers and payloads are never live on the same node kind: `IF` uses
`cond/then/els`, `FOR` uses `lhs/cond/rhs/body`, calls use `args`, and blocks/loops use `body`;
`val` is only on literal/format/case nodes while `field_off` is only on struct-member nodes.
Compared with the previous 56-byte layout, the board AST pool doubles from 256 to 512 nodes with
about 6 KiB more BSS.

The other board tables were compacted too (32-bit sizes): `Sig` 20 → 16 B (`name_off`/`entry_pc`
are u16, and the function-entry range is checked before narrowing), `Sym` 96 → 48 B (u16 fields
plus packed flags), `StructType` 360 → 306 B (field offsets/sizes are already bounded by 64
words), `RIR` 20 → 16 B (op is u8, c/d are i16), `LoopCtx` 268 → 140 B, `SwitchCtx` 132 → 68 B,
`BreakRef` 8 → 4 B, plus narrower register-allocator arrays. Together those save about 10 KiB of
BSS and ~1.3 KiB of optimizer stack, so the 512-node AST pool plus compact tables use about
3.8 KiB less BSS than the old 256-node layout did. With the 48-byte `Sym`, 128 symbols use the
same 6 KiB that 64 symbols used at 96 bytes; the larger table shares all global names plus the
current function's parameters and locals.

Identifiers are hashes; the symbol, function, struct and constant tables keep the real names, so a
collision (equal hash, different spelling) is detected at insertion and reported instead of
silently merging. Declarations and dotted field paths are the only node text kept, in a scratch
pool reset per function.

### Native functions

Besides string builtins (`strlen`, `strcmp`, `strlcpy`, `strlcat`, `atoi`, `print`/`printf`/`puts`),
a small native table is available:

| Name | Args | Returns |
|---|---|---|
| `gpio_count/mode/write/read` | 0-2 | some |
| `adc_count/read`, `pwm_count/set/off` | 0-3 | some |
| `sleep`, `uptime` | 0-1 | some |
| `run(path)` | 1 string | child exit code |
| `open(path)`, `create(path)` | 1 string | fd or -1 |
| `read(fd, buf, len)`, `write(fd, buf, len)` | int, string, int | bytes or -1 |
| `close(fd)`, `unlink(path)` | 1 | 0 or -1 |
| `capture(path, buf, cap)` | string, string, int | bytes captured |
| `readdir(index, buf, len)` | int, string, int | name length or 0 |
| `isdir(path)` | string | 1 dir, 0 file, -1 error |

`run()` spawns the program and waits; it does not replace the caller. File paths and buffers are
arena offsets; `read`/`write` move bytes through the 512-byte mutable arena. The argument is
checked to be a string (`csc` rejects `run(42)`). The host `rvm` returns -1 because it has no child
processes; QEMU/boards exercise it.

### Output and diagnostics

The output starts with the `RIR8` magic; no filename suffix is required. Parse and codegen errors
name the source line, e.g. `csc: AST full at line 30`.

### Testing

`python tools/test.py` builds `csc`, compiles every program in `tests/`, and checks the `rvm`
output before building the native image. `rvm` pages the instruction array in, so even the
~3k-instruction cases are interpreted; only the programs that need a TinyOS filesystem or child
processes are target-only.