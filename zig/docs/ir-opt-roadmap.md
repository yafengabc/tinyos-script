# zsc IR 优化路线图（交给实现线程）

> 版本：2026-12-26 v1 · 状态：待执行 · 适用范围：`zig/src/`（zsc 自研 x64 后端）
> 读者：实现该任务的工作线程。**按 §5 的阶段顺序执行，每个阶段独立提交、独立验收。**
> 基线：Zig 0.17.1 / gcc 16.2.0 / clang 23.1.4，Windows x64，Win64 ABI，PE/COFF 自出。

---

## 0. 一句话目标

把 zsc 从「-O0 + 窥孔」推到「接近 gcc -O2 的 1.2-1.5×」，手段是补上缺失的分析层（mem2reg → 值级寄存器分配 → 循环优化），**不改语言语义、不改 ABI、不动解释器**。

---

## 1. 现状基线（代码事实）

### 1.1 IR 形态（`src/ir/ir.zig`）

| 项 | 事实 |
|---|---|
| 类型 | 9 种标量：`void/i1/i8/i16/i32/i64/ptr/f32/f64`（`Type`，`ir.zig:20`） |
| 指令 | ~60 个 opcode，三地址 + 内建 libc（`Op`，`ir.zig:54`） |
| CFG | `Block{first, last}` + `Inst.next` 单链表（`ir.zig:269`） |
| 值 | `dst: u32` 值编号，单赋值；`NO_VAL = 0xffffffff` |
| **缺** | **`Block` 没有 params（无 phi）**；局部变量全是 `alloca` + `load`/`store` |
| 聚合 | 无 struct/array 类型，走 `gep` + 字节偏移 |

### 1.2 后端形态（`src/backend/x86/codegen.zig`）

| 项 | 事实 |
|---|---|
| 槽模型 | **每个值一个帧槽**：`off(v) = 8 * (v + 1)`（`x64.zig:92`） |
| 帧大小 | `roundUp16(8 * f.nvals + 8 * f.nmem + pad)`（`x64.zig:758`） |
| 已有提升 | **P3-lite `prepLocals`**（`x64.zig:588`）：`.alloca` 且地址不逃逸、**仅 i32**、直接 load/store 的标量，静态分配到 7 个 callee-saved 寄存器 `r12,r13,r14,r15,rbx,rsi,rdi`（`loc_pool64`），**无溢出、无活跃区间、按指令顺序发放** |
| 收尾 | `peep.zig` 在**生成的汇编文本**上做块内三规则（drop/move/fold）+ DSE |

### 1.3 已有开关（新增 pass 必须沿用同一惯例）

`--no-peep`、`--peep-no-drop/-move/-fold/-dse/-branch`、`--no-gep-fold`、`--no-load-inline`、`--no-locals`
（解析位置：`main.zig:300-340` 附近；各模块用 `pub var xxx_disabled: bool`）

### 1.4 测试与基准（现成，直接用）

| 项 | 命令 / 数据 |
|---|---|
| 三方对拍 | `cd zig; python tools/test.py` → **91 PASS / 0 FAIL**（interp 退出码+stdout == asm→gcc == gcc -O2） |
| zsc vs goc | `cd bench; pwsh -File .\zb_goc_bench.ps1 -Runs 5` |
| zsc vs gcc/clang | `cd bench; pwsh -File .\zb_three_way_bench.ps1` |
| 口径 | 每次跑先测 `nop` 基线，报告 **净值**（减基线）与比值；启动开销 ~24-27 ms |

**2026-12-26 实测（扣基线，净耗时）**

| 基准 | zsc | goc -O2 | gcc -O2 | clang -O2 | zsc/gcc |
|---|---:|---:|---:|---:|---:|
| b_loop（200M 整型循环） | 52.1 ms | 138.6 | 40.6 | 0.2（整段折叠） | 1.3× |
| b_loopv（同循环，上界 volatile） | 93.4 | 136.8 | 49.5 | 49.9 | **1.9×** |
| b_fib（朴素递归 fib） | 33.0 | 44.4 | 3.3（递归→迭代） | 13.2 | 9.9×（对 clang 2.5×） |
| b_sort（10000 冒泡） | 83.9 | 109.2 | 40.1 | 37.1 | **2.3×** |

产物体积 11.5 KB（gcc 37.3 KB，含 msvcrt 依赖差异，仅参考）。

### 1.5 结论：差距在哪

- `b_loop` 只差 1.3× → **单块热点循环已被 `peep` + 地址折叠基本补上**；
- `b_loopv` 1.9×、`b_sort` 2.3× → **跨块 / 内存路径还漏着**，这是本路线图要吃的；
- `b_fib` 的 9.9× 是 gcc 把递归改迭代导致的，不是代码质量差距，**不作为优化目标**（TCO 只求 2.5-3×）。

---

## 2. 目标与非目标

### 目标（按优先级）

| # | 目标 | 度量 |
|---|---|---|
| G1 | 消除标量局部变量的槽往返 | `b_loopv` 1.9× → **≤1.3×** |
| G2 | 把寄存器承载从“每函数 7 个局部”扩到“每个值” | `b_sort` 2.3× → **≤1.6×** |
| G3 | 循环不变量与索引强度削减 | `b_sort` → **≤1.4×**（G2 之后） |
| G4 | 编译时间不明显退化 | 汇编输出阶段 ≤ 40 ms（现在 ~21 ms） |

### 非目标（本路线图不做）

- 不改 `interp.zig`（见 §3 红线 R2）
- 不做 SSA 化的全量重写、不做向量化、不做 LTO、不做 PGO
- 不做浮点优化（f32/f64 只保证正确性）
- 不追求打赢 gcc 的“把循环整段算掉”那类变换

---

## 3. 硬约束（红线，违反即回退）

| # | 约束 | 原因 |
|---|---|---|
| **R1** | `python tools/test.py` 必须保持 **91 PASS / 0 FAIL** | 三方对拍是唯一正确性网 |
| **R2** | **不许改 `interp.zig`**；mem2reg 只作用于 **codegen（asm/obj）路径**，解释器继续吃 `lower` 的原始 IR | 对拍靠 interp 当 oracle；interp 若也走 mem2reg，两边一起错就测不出来 |
| **R3** | 不改 ABI：Win64 调用约定、参数寄存器 `ecx/edx/r8d/r9d`、影子空间、`sret` 行为一律不动 | 会和 gcc 链接、`printf` 变参互操作 |
| **R4** | 每个新 pass 必须有独立 kill switch（`--no-xxx`），默认开启 | 出问题能二分，沿用 `peep.disabled` 惯例 |
| **R5** | 不许动 `pe.zig` / `coff.zig` / `asmz.zig` / `lower.zig` 的语义 | 与优化无关，改动只会引入噪声 |
| **R6** | 每个阶段一个 commit；任一基准退化 >5% 或任一用例失败 → **整体 revert**，不许“带病前进” | 单趟管线，错误会互相掩盖 |

---

## 4. 关键诊断（动手前必须理解这三条）

### 4.1 陷阱：mem2reg 单独上会变慢

x64 的后端模型是「**每个值一个帧槽**」，而 mem2reg 会把 N 个局部变量变成 M 个 SSA 值（M ≫ N）。若不同时做值级寄存器分配：

```
改造前：mov [局部i], eax  /  mov eax, [局部i]     ← N 个槽，peep 块内可缓存
只上mem2reg：mov [v17], eax / mov eax, [v17]     ← M 个槽，跨块仍全漏
```

→ **P1（mem2reg）与 P2（值级 RA）必须同一分支交付，禁止只合 P1。** 这是本路线图最重要的一条排期规则。

### 4.2 冲突：mem2reg 会架空现有 `prepLocals`

`prepLocals`（P3-lite）靠“找 `.alloca` 且地址不逃逸”来选提升候选。mem2reg 把这些 alloca 全部删掉后，`prepLocals` 将找不到候选 → **所有值退回槽**，性能回落。

→ P2 不是“新增一个 pass”，而是 **把 `prepLocals` 从“局部变量级”重写为“SSA 值级”**。P1 合并时必须同步改 `x64.zig:588` 这一块，或者干脆让 P1 阶段临时保留 `prepLocals` 作用于未提升的 alloca（数组/结构体/取址变量），两条路径共存但互不重叠。

### 4.3 便利：phi 可以用“边拷贝”实现，后端几乎不用改

因为值本身就是帧槽，phi 不需要并行拷贝消除，也不会产生临界边问题：

```asm
; B 有两个前驱 P1/P2；B 的参数 v20 在 P1 上是 v5，在 P2 上是 v9
P1: ...             ; mov [v20], <v5>    ← 边拷贝，插在 P1 的 br 之前
P2: ...             ; mov [v20], <v9>
B:  ...             ; 直接用 v20
```

每条边独立写自己的目标槽，顺序无关，**不需要拆临界边**。唯一例外见 §5.2.6。

---

## 5. 阶段计划

```
P0 ──→ P1+P2（必须同批）──→ P3 ──→ P4
便宜验证      结构性重构        循环       调用
```

| 阶段 | 内容 | 预估代码量 | 后端改动 | 预期收益 |
|---|---|---:|---|---|
| **P0** | 可用值前向数据流 + 冗余 load 消除 | ~150 行 | 无（IR 层） | `b_loopv` -15~25% |
| **P1** | mem2reg（支配树 + 支配边界 + 重命名）+ 边拷贝 phi | ~450 行 | 小（phi 落槽） | 消除全部标量槽往返 |
| **P2** | 值级寄存器分配（重写 `prepLocals`） | ~250 行 | 中（`x64.zig`） | 放大器，`b_sort` 主要受益 |
| **P3** | LICM + 索引强度削减（IVS） | ~300 行 | 无 | `b_sort` 再 -10~15% |
| **P4** | 尾调用优化（TCO） | ~150 行 | 中（epilogue） | `b_fib` 2.5-3× |

### 5.1 P0 — 可用值前向数据流（便宜版 load forwarding）

**目的**：用最低成本验证“跨块漏重载”这个诊断是否成立。若 P0 拿不到收益，说明问题不在访存而在别处，**先停下来重新定位**，不要硬上 P1。

**原理**：对每个块计算入口处的「可用值映射」`avail: slot → value`（表示“该槽的值此刻已知等于某值”），块内向下传播，遇 `store` 失效；跨块按前驱**求交**；有环则迭代到不动点。

**规格**

| 项 | 内容 |
|---|---|
| 输出 | 命中时把 `%d = load [slot]` 改写为 `%d = 该值`（或直接把 `%d` 的所有使用替换为已存值，避免生成 `mov`） |
| 失效 | `store [slot]`、`call`/`call_ind`/`libcall`（保守：一律全清）、`memcpy` 目标区、任何 `gep` 后再访存 |
| 循环 | 迭代上限 = 块数 × 2，超限即停（保守收敛） |
| 新开关 | `pub var no_avail: bool` → CLI `--no-avail` |
| 插入位置 | `lower` 之后、`emitAsm` 之前；**只走 codegen 路径**（R2） |
| 验收 | `b_loopv` 净耗时 93.4 → **≤78 ms**（1.9× → ≤1.6×）；91 用例全过；`--no-avail` 时输出与改造前**逐字节相同** |

**注意**：`Inst` 是链表结构，改写 `uses` 要遍历所有指令替换操作数（`a`/`b`/`args[]`），不要只改 def。

---

### 5.2 P1 — mem2reg + 边拷贝 phi

#### 5.2.1 数据结构改动

`ir.zig`：

```zig
pub const Block = struct {
    first: u32 = NO_INST,
    last:  u32 = NO_INST,
    params: [8]u32 = @splat(NO_VAL),  // block 参数（phi 目标值）
    nparams: u8 = 0,
};
```

**不新增 phi opcode**。phi 的语义由约定承担：*每条入边末尾把 incoming 值写入 `params[k]` 对应的槽*，因此 phi 参数是**普通的 SSA 值**（有自己的 `dst`），x64 照常给它分配槽。

行内注释（沿用现有风格）：

```zig
//! Block params carry phi values: each predecessor edge stores its incoming
//! value into the param's slot before the branch. No phi opcode, no parallel
//! copy: every param owns a distinct slot, so edge stores never conflict.
```

#### 5.2.2 候选筛选（promotable alloca）

一个 `alloca` 可提升，当且仅当：

1. 它的**所有使用**只有 `load`/`store` 的 `a` 操作数（即作为被访地址），且 `ty` 是 `i1/i8/i16/i32/i64/ptr/f32/f64` 的**标量**；
2. 它从不进入 `gep`、`gaddr`、`call`/`call_ind`/`libcall`/`printf` 的 `args`、`memcpy`/`memmove`；
3. 它没有被 `store` 存成值（不取地址）。

数组、结构体、取过地址的变量**一律跳过**（这些继续走 `nmem` 槽，并被 `prepLocals` 或 P2 处理）。

#### 5.2.3 支配树（Cooper-Harvey-Kennedy）

函数规模小，`O(N²)` 足够，**不要上 Lengauer-Tarjan**。

```
rpo = 逆后序(cfg)
idom[entry] = entry
repeat until 不变:
  for b in rpo[1:]:
    new = 第一个已处理的 pred
    for p in 其余 pred: new = intersect(p, new)
    if new != idom[b]: idom[b] = new; changed = true

intersect(a, b):
  while a != b:
    while rpoIdx[a] > rpoIdx[b]: a = idom[a]
    while rpoIdx[b] > rpoIdx[a]: b = idom[b]
  return a
```

#### 5.2.4 支配边界（DF）

```
for b with |preds(b)| >= 2:
  for p in preds(b):
    r = p
    while r != idom[b]: DF[r] += b; r = idom[r]
```

#### 5.2.5 插 phi + 重命名

```
for v in promotable:
  W = { 每个 def 点所在块 }
  while W 非空:
    b = pop(W)
    for d in DF[b]:
      if 未插 phi(v, d):
        插 phi(v, d); params[d] += 新值
        if d 不在 defblocks(v): W += d

rename(b):                       // 支配树 DFS
  for each 被删除的 load: 其使用替换为 var_stack[v].top
  for each alloca 的 store: var_stack[alloca].push(store 的 b 操作数)
  for each 后继 s 的 phi 参数 k 对应 v:
     记录 (s, k, pred=b, value=var_stack[v].top)   // 供边拷贝使用
  for c in dom_children(b): rename(c)
  按本块 push 的记录数弹栈
```

#### 5.2.6 边拷贝落地

对每条 `(pred, succ, k, value)` 记录，在 `pred` 的终结指令（`br`/`brcond`）**之前**插入 `store [params[succ][k]], value`。

> 注意 `brcond`：它有两个目标，必须按“目标”分别插——`target` 前放一套，`target2` 前放另一套。若两个目标相同（同一块），**不要**用边拷贝，改为拆一个空的中转块（这是唯一需要拆临界边的情形，实现里加一个 fallback 分支即可）。

#### 5.2.7 删除死指令

`Inst` 只有 `next`，删除要带 `prev` 走链表（不要新建数组，索引会失效）：

```
prev = NO_INST; cur = blk.first
while cur != NO_INST:
  nxt = insts[cur].next
  if 该指令被标记删除:
     if prev == NO_INST: blk.first = nxt else insts[prev].next = nxt
     if blk.last == cur: blk.last = prev
  else: prev = cur
  cur = nxt
```

**允许值编号留洞**（`nvals` 不减）。帧会浪费一点（`8*nvals`），但第一版优先正确性；值压缩作为 P2 的可选项（见 5.3.4）。

#### 5.2.8 正确性校验（建议加一个 debug-only `verify`）

只在 Debug 构建 + `--verify-ir` 下跑：

1. 每个 `dst` 全局只定义一次；
2. 每个块的 `nparams` == 其前驱个数 × phi 数一致性（每个 pred 都能找到对应边拷贝）；
3. 除 `entry` 外每个块 `nparams > 0` 时，`preds(b).len > 0`；
4. 所有被使用的值 `< nvals`。

#### 5.2.9 开关与阶段门禁

- 开关：`pub var no_mem2reg: bool` → `--no-mem2reg`
- **门禁**：P1 分支必须同时包含 P2；若 P2 未完成，P1 不得合并。

---

### 5.3 P2 — 值级寄存器分配（重写 `prepLocals`）

#### 5.3.1 目标

把「`alloca` 局部 → 7 个 callee-saved 寄存器」的静态策略，换成「**任意 SSA 值 → 寄存器**」，按活跃区间分配，寄存器池不变（`r12,r13,r14,r15,rbx,rsi,rdi`），满了就落槽（spill = 现有槽模型，天然支持）。

#### 5.3.2 活跃区间

- 单块内：按链表顺序算 `firstDef/lastUse`，区间不跨块的优先给寄存器（性价比最高）；
- 跨块：用块级 live-in/live-out 数据流（现有 `liveness.go` 的思路可借鉴，但 zsc 要自己写，~80 行），保守处理即可，不要求精确。

#### 5.3.3 分配

线性扫描：按起点排序，维护空闲寄存器栈；区间结束即回收。**不做图着色**，收益不值那个复杂度。

#### 5.3.4 可选：值编号压缩

分配完后，把未被分配寄存器的值重新编号（`nvals` 收紧），帧从 `8*nvals` 降下来。**放最后做，纯体积优化，不涉及正确性**。

#### 5.3.5 验收

| 项 | 目标 |
|---|---|
| `b_sort` | ≤1.6×（对 gcc） |
| `b_loopv` | ≤1.3× |
| `b_loop` | ≤1.1× |
| 产物体积 | 不涨过 13 KB |
| 帧大小 | 任一用例不增大（打印 `sub rsp` 立即数对比） |

---

### 5.4 P3 — LICM + IVS

- **LICM**：只外提“纯值”（`iconst`/`fconst`/`gaddr`/`gsym` 及由纯值构成的运算），不动内存访问（无别名分析，别碰 load）。
- **IVS**：`i * 3` → `lea`（若还没有）；循环内的 `基址 + i*size` 改成地址累加，消除每轮 `gep`。
- 依赖：P1 的 CFG 循环识别（用 `idom` + 回边判 `dom(header, tail)`）。
- 验收：`b_sort` ≤1.4×；`b_loopv` 不退化。

### 5.5 P4 — 尾调用优化

只做最保守形态：`call f(...)` 后紧跟 `ret`，且参数能原地重排 → `jmp f`。
- 跳过：`-Os`、参数个数变化超过影子空间、有 `sret` 指针。
- 验收：`b_fib` 9.9× → ≤5×（对 clang 2.5× → ≤1.8×）。

---

## 6. 依赖与顺序

| 阶段 | 依赖 | 可并行 |
|---|---|---|
| P0 | 无 | 独立 |
| P1 | P0 的块/前驱表基础设施（`preds` 数组，P0 顺手建） | 否 |
| P2 | P1（要 SSA 值） | 否，**与 P1 同批** |
| P3 | P1（要支配树/回边） | 可与 P4 并行 |
| P4 | 无（只看 epilogue 形状） | 可与 P3 并行 |

**P0 是决策点**：若 `b_loopv` 降幅 <10%，暂停 P1，先检查 `peep` 是否已在别处把重载吃掉了（跑 `--no-peep` 对比），避免重复优化。

---

## 7. 测试协议（每阶段必做）

```powershell
# 1. 正确性（红线）
cd C:\Users\SONG\Documents\Projects\C-Script\zig
python tools/test.py
# 期望：91 PASS / 0 FAIL

# 2. 新开关等价性（kill switch 必须真的关掉）
.\zig-out\bin\zsc.exe bench\b_loop.c -o out_a.exe --no-mem2reg
# 输出汇编应与改造前的产物一致（用 tools/cmp_text.py 比）

# 3. 基准
cd ..\bench
pwsh -File .\zb_goc_bench.ps1 -Runs 5
pwsh -File .\zb_three_way_bench.ps1
```

**新增回归用例**（放 `zig/tests/`，纳入 test.py）：至少覆盖
1. 循环里 `break`/`continue` 产生的多前驱块（验 phi 正确性）；
2. `if/else` 两分支写同一变量后汇合读（经典 phi）；
3. 嵌套循环 + 取址变量共存（验“不可提升”路径）；
4. `switch` 多分支 + 循环（验边拷贝在多前驱下不串）；
5. 递归 + 尾调用（P4 时加）。

---

## 8. 交付物清单

| # | 交付物 | 验收 |
|---|---|---|
| 1 | `src/ir/ir.zig` 加 `Block.params/nparams` + 注释 + dump 支持（`zsc ir` 能打出参数） | `zsc ir` 输出含 `bb1(v20, v21):` |
| 2 | `src/mem2reg.zig`（新文件）：`preds`、`idom`、`DF`、`rename`、边拷贝 | 单测 + 91 用例 |
| 3 | `src/avail.zig`（P0，可并入 mem2reg.zig） | 同上 |
| 4 | `x64.zig` 的 `prepLocals` → 值级 RA | 基准达标 |
| 5 | `main.zig` 新开关 `--no-avail / --no-mem2reg / --no-valra` | 开关生效 |
| 6 | `zig/tests/` 新增 4-5 个用例 | 纳入 91 → N PASS |
| 7 | 本文件更新：每阶段完成后在 §9 台账追加一行 | — |

---

## 9. 进度台账（实现线程填写）

| 阶段 | 提交 | 内容 | `b_loop` | `b_loopv` | `b_sort` | 用例 | 状态 |
|---|---|---|---|---:|---:|---:|---|---|
| 基线 | — | 2026-12-26 复测 | 52.1 | 93.4 | 83.9 | 91/91 | ✅ |
| P0 | | | | | | | ⬜ |
| P1+P2 | | | | | | | ⬜ |
| P3 | | | | | | | ⬜ |
| P4 | | | | | | | ⬜ |

---

## 10. 回滚策略

1. 每阶段一个 commit，commit message 前缀 `ir-opt(P0|P1P2|P3|P4):`；
2. 任一用例失败或基准退化 >5% → `git revert` 该 commit，**不要在失败提交上继续叠加**；
3. `git stash` 不许作为“暂时屏蔽”的手段——用 kill switch，不用 stash。

---

## 附录 A：IR 速查

| 项 | 值 |
|---|---|
| 哨兵 | `NO_VAL / NO_BLOCK / NO_INST = 0xffffffff` |
| 槽地址 | `off(v) = 8 * (v + 1)` |
| 帧大小 | `roundUp16(8*nvals + 8*nmem + pad)` |
| 参数上限 | `MAX_ARGS = 36`（前 4 个走寄存器） |
| 值类型 | `void i1 i8 i16 i32 i64 ptr f32 f64` |
| 终止指令 | `br`（单目标）/ `brcond`（双目标）/ `ret` / `unreach` |
| 调用相关 | `call`（内部，imm=函数索引）、`call_ind`（函数指针）、`libcall`（内建 libc，imm=LibFn） |
| 地址相关 | `alloca`（局部槽）、`gaddr`（全局偏移）、`gsym`（外部符号）、`gep`（a + b*imm）、`faddr`（函数地址） |
| 寄存器池 | `r12 r13 r14 r15 rbx rsi rdi`（`r10/r11` 是后端 scratch，`rcx/rdx/r8/r9` 是参数） |

## 附录 B：常见坑（先读再写）

1. **指令是链表**，不是数组顺序；任何“按 `insts[i]` 顺序遍历”都只对单块内有效。
2. **`nvals` 不能减**，减了会让所有 `off(v)` 偏移错位；要压缩只能重编号（P2 可选）。
3. **`peep` 在汇编文本上工作**，它看不到 IR 结构；P1 改完 IR 后 `peep` 的收益会自然变小，**不要因为它“看起来没用”就删掉**，跨块仍需它兜底。
4. **`prepLocals` 只看 `.alloca`**，mem2reg 删掉 alloca 后它会静默失效——这是最容易踩的坑（§4.2）。
5. **`brcond` 双目标**：边拷贝要按目标分两套，不能只按指令插一次。
6. **`NO_VAL` 参与比较**：所有涉及 `a`/`b`/`args` 的判断都要先判 `!= NO_VAL`。
7. **Debug 与 Release 构建产物不同**（`zig-out` vs `zig-out-rel`），基准/体积都以 `zig-out-rel` 为准。
