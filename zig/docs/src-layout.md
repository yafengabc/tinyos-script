# zsc 源码分层与多后端结构

> 目标：`src/` 不再是一个平铺的 23 文件目录；每个目录只依赖它下面的层，
> 后端可替换，对象格式可插拔。本文描述**现在**的结构和**加后端时该动哪几处**。

## 1. 分层

```
        main.zig        CLI：参数 → 选项；调用 driver；-E/-S/-c/链接
           │
   ┌───────┴─────────────────────────────┐
   │                                     │
 driver.zig                           backend/mod.zig（注册表）
   │                                     │
   ├── c/            C 源码 → AST        ├── iface.zig      后端接口
   ├── ir/           AST → IR → passes   ├── x86.zig        x86-64 适配器
   ├── ir/pass/      IR 优化             └── x86/           codegen · peep · asm · probe
   ├── obj/          COFF 读写 · PE 链接
   └── util/pool.zig 内存池（所有层共用）
```

依赖方向（**单向**，下面的层不许反向 import 上面的层）：

| 层 | 允许 import | 禁止 |
|---|---|---|
| `c/` | `util/` | `ir/`, `backend/`, `obj/` |
| `ir/` | `c/ast.zig`, `util/` | `backend/`, `obj/` |
| `ir/pass/` | `ir/ir.zig`, `util/` | `c/`, `backend/`, `obj/` |
| `backend/x86/` | `ir/ir.zig`, `obj/module.zig`, `util/` | `c/`, `obj/coff.zig`, `obj/pe.zig`, `main.zig` |
| `obj/` | `obj/module.zig`, `util/` | 任何 `backend/`（2026-12-27 前的 `coff.zig → asmz.zig` 已切断） |
| `driver.zig` | 全部（`c/`→`ir/`→`pass`→`backend`→`obj`） | — |
| `main.zig` | `driver.zig`、`backend/iface.zig`（`--target=` 解析）、各 pass 的 `pub var` 开关 | 不直接碰 `c/`/`ir/`/`obj/` 内部 |

`obj/module.zig` 是**唯一的交换格式**：`Sec`/`Sym`/`Rel`/`Object` 由后端编码器填充，
由 `coff.zig`（写 .o）和 `pe.zig`（链接 .exe）消费。两边都不认识对方。

## 2. 目录

```
src/
  main.zig              CLI：参数 → 全局开关 + `--target=`，其余全部委给 driver
  driver.zig            驱动流水线（pp → parse → lower → passes → backend → obj → link）
  opt.zig               优化档位 -O0/-O1/-O2/-Os/-Oz → 一次性写好全部 pass/codegen 开关
  tests.zig             单测入口（zig build test）
  c/
    pp.zig              预处理器（#include/#define/条件编译）
    lexer.zig           词法
    parser.zig          语法 → AST
    ast.zig             AST 定义
    stdhdr.zig          内置声明（printf/malloc/... 的隐式原型）
  ir/
    ir.zig              IR 定义（Program/Func/Block/Value）
    lower.zig           AST → IR（含 switch/浮点/聚合体的降级）
    interp.zig          IR 解释器（`zsc interp`，端到端测试的另一条通路）
    pass/
      fwd.zig           块内存储转发 + 同宽 ext 消除
      licm.zig          循环不变量外提
      inl.zig           小函数克隆内联 + 死函数清扫
      reassoc.zig       结合律重结合
      fmtfold.zig       printf 格式串折叠
  backend/
    iface.zig           后端接口：Target / EmitResult / Backend
    mod.zig             Target → Backend 注册表
    x86.zig             x86-64 适配器（把 codegen/peep/asm 绑成 iface.Backend）
    x86/
      codegen.zig       IR → 汇编文本（原 x64.zig，3,268 行）
      peep.zig          文本级窥孔（af 独立，只吃/出字符串）
      asm.zig           汇编文本 → 字节 + 重定位（原 asmz.zig）
      probe.zig         汇编器试验入口
  obj/
    module.zig          目标无关对象模型（Sec/Sym/Rel/Object）
    coff.zig            COFF 写 / 读
    pe.zig              PE 链接（段合并、重定位、GC、float 依赖）
  util/
    pool.zig            可增长 arena 数组
  runtime/
    runtime.c           自带运行时（printf/malloc/文件 IO，编译进每个 exe）
```

## 3. 后端接口

`backend/iface.zig` 只有三块：

```zig
pub const Target = enum { x86_64_windows, ... };          // + name() / parseTarget()
pub const EmitResult = struct { text: []const u8, ok: bool };
pub const Backend = struct {
    target: Target,
    emitText: *const fn (prog: *const ir.Program, buf: []u8) EmitResult,
    assemble: *const fn (alloc, name, text, out: *obj.Object) bool,
    // 链接前的最后一道"按整个程序决定代码生成"的钩子；不需要就留 null
    prepareLink: ?*const fn (prog: *const ir.Program, foreign_objects: bool) void = null,
};
```

`prepareLink` 存在的原因是 x86 后端有一个**链接期**才成立的决定：整程序的 printf
格式串都无转换符时改用精简版 printf 核（`codegen.fmt_simple`）。这个决定既不是
单 TU 的 codegen 选项，也只能在 driver 攒好全部对象、判断有没有外部 `.o` 之后做，
所以挂在后端接口上，由 `driver.link` 在 `emitText` 之前调用。加后端时不需要实现它。

驱动侧只做 `backend.get(target).emitText(...)` 与 `.assemble(...)`，
`--target=<name>` 由 `iface.parseTarget` 解析，未知目标直接报错退出（码 2）。
`-S` 输出的就是 `emitText` 的文本；对象路径是 `emitText → assemble`（`peep` 在
`assemble` 内、`asmz` 之前跑）。**多后端不需要改驱动。**

## 4. 加一个后端要动哪几处

1. `backend/<isa>/codegen.zig` — IR → 你的汇编文本（或直接出字节）；
2. `backend/<isa>/asm.zig` — 文本 → 字节 + 重定位，填 `obj/module.zig` 的 `Object`；
3. `backend/<isa>.zig` — 一个 `pub const backend: iface.Backend = .{...}`；
4. `iface.zig` — `Target` 加一档 + `name()` + `parseTarget` 一行；
5. `mod.zig` — `get()` 加一行；
6. 若对象格式不是 COFF/PE：`obj/` 加一个 writer（`module.Object` 入参），
   `pe.zig` 换成对应的链接器；
7. `runtime/` — 该 ABI 的运行时（`runtime.c` 是 Win64 调用约定的，换 ABI 要改）。

已知的、将来会挡路的三处（按优先级）：

- **选项是散落的 `pub var`**：`x86/codegen.zig`、`peep.zig`、`asm.zig`、`pe.zig`
  各有十几个开关，CLI 直接写全局。多后端时应改成 `CodegenOptions` 结构体由驱动下发，
  避免"新后端继承一堆 x86 开关"。（当前先用 `-O0/-O1/-O2/-Os/-Oz` 在 `opt.zig` 把
  零散开关收敛成档位，见 `docs/opt-levels.md`；结构体化是下一步。）
- **`obj/module.zig` 是单 `.text` + 单 `.data`**：够 COFF/PE 用；接 ELF 或需要
  `.rodata/.bss/.pdata` 多段的目标时要扩成段表（`Sec` 变成索引）。
- **`runtime/runtime.c` 是 Win64 调用约定**：`printf`/`malloc`/入口都写死 x64 ABI，
  第二个后端要自带运行时。

## 5. 验收

改结构（哪怕是纯搬文件）后必须四关全绿，命令见 `zig/tools/`：

```
zsc build -Doptimize=ReleaseFast        # Release
zsc build                               # Debug（e2e 用）
python tools/cmp_flow.py                # 111 例指令流比对（对 GNU as）
powershell tools/e2e.ps1 [-Separate]    # 92 例端到端
powershell tools/verify_bench.ps1       # 7 基准 × 3 编译器，输出锚点
```

2026-12-27 的目录重排（commit `ac681c3`）是纯搬移：39 行 import 改动，四关全绿；
随后 `obj/module.zig` 抽取与 `backend/iface.zig` 接口落地也是零行为改动。
