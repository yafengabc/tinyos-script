# zsc 体积优化计划（rv32 优先，交给实现线程）

> 本文件是 `docs/ir-opt-roadmap.md` 的**体积版**补充：那份按性能目标排的 P0–P4 继续有效，
> 但凡与本文件的门槛冲突，**以本文件的字节门槛为准**。本文件只关心 `.text` 字节数。

## 0. 一句话目标

`tests\size` 的 12 个 rv32 用例，`.text` 合计从 **3734 B（`-O2`）/ 3446 B（`-Oz`，`--no-fold`）**
降到 **≤ 940 B**（clang `-Oz` 是 888 B，同语料的 rv32c 是 948 B），且 x64 `-O2` 产物不变。

> **基线校正（2026-12-28）**：本文件初版的 3510 B 是用**旧编译器**测的（早于 rv32
> phi + mem2reg 那次提交），`docs\size-baseline-rv32.json` 已按当前源码重写为 3734 B。
> 下面的绝对门槛仍按旧基线写成，判定时请按同样相对意图折算（S1 那条已注明折算值）。

## 1. 量尺与基线（已入库，直接用）

```powershell
zig build -Doptimize=ReleaseFast
pwsh tools\size_rv32.ps1                                   # zsc vs clang -Oz
pwsh tools\size_rv32.ps1 -Rv32c C:\Users\SONG\Documents\Projects\rv32c   # 加 rv32c 一列
pwsh tools\size_rv32.ps1 -Baseline docs\size-baseline-rv32.json -FailOnRegress
```

基线（2026-12-28 重测，`docs\size-baseline-rv32.json` 存的就是 `zsc-O2` 这一列）：

| case | zsc `-O2` | zsc `-Oz` | clang `-Oz` | rv32c |
|---|---:|---:|---:|---:|
| arith | 144 | 144 | 6 | 8 |
| calls | 374 | 272 | 62 | 64 |
| crc32 | 244 | 244 | 98 | 112 |
| fib | 80 | 80 | 66 | 72 |
| globals | 368 | 312 | 94 | 116 |
| ifexpr | 562 | 466 | 32 | 28 |
| loops | 166 | 166 | 32 | 8 |
| matmul | 452 | 452 | 164 | 188 |
| sieve | 328 | 328 | 122 | 112 |
| sort | 390 | 390 | 144 | 164 |
| spill | 468 | 468 | 24 | 28 |
| unsigned | 158 | 158 | 44 | 48 |
| **合计** | **3734** | **3446** | **888** | **948** |

口径：只数对象文件里 `.text*` 段的字节和（不含 `_start`）；对手方固定
`clang --target=riscv32-unknown-elf -march=rv32imc -mabi=ilp32 -Oz`；RV32C 压缩由同一个
`riscv32-unknown-elf-as` 施加，比的是我们喂给汇编器的指令序列。语料 `tests\size\*.c`
抄自 rv32c `tests/cases`（该语料就是按"体积优先"设计的）。

## 2. 红线（违反即回退）

- **R1 正确性**：`zig build test` / `python tools\test.py`（91 PASS，0 FAIL）/
  `python tools\rv32test.py`（rv32 功能闸门，SKIP 集合**不得扩大**）/ `pwsh tools\e2e.ps1` 全绿。
- **R2 x64 不能变大**：任何基准的 exe 单例涨幅 >2% 必须在同一提交里给出原因或换实现，
  不许用平均值掩盖（见 `experience/benchmark-min-runtime-and-pairing.md` 的教训）。
- **R3 `-O2` 字节一致性承诺**：`opt.zig` 头注释与 `bench/results.md` §8.45 要求 `-O2` 与
  既有基准镜像逐字节一致。**新 pass 一律先只挂 `-Os/-Oz`**；要上 `-O2`，必须在同一提交里
  重测 §8.45 全表、更新 `docs/opt-levels.md`，并显式说明"参考档换基线了"。
- **R4 kill switch**：每个 pass 一个 `--no-xxx`；关掉后产物必须与改前**逐字节相同**
  （`pwsh tools\cmp_text_obj.ps1 -A before.o -B after.o` 比 `.text` 段字节）。开关不生效 = 没做完。
- **R5 一次一阶段**：一阶段一个提交，提交信息必须带 `rv32 total: 3510 -> NNNN (-O2) / NNNN (-Oz)`。
- **R6 并行隔离**：`src/backend/rv32/regalloc.zig`、`src/ir/pass/mem2reg.zig` 正被另一线程改，
  本计划动它们之前必须走 worktree + 独立分支（见 `experience/parallel-thread-isolate-with-git-worktree.md`），
  `git status` 里不是自己的改动不要提交。

## 3. 诊断（动手前必须先读，全部是实测事实）

**D1 没有常量折叠这一档。** `a = 3; return a + 4;` 现在出 `li a0,3; addi a0,a0,4`（14 B），
rv32c 出 `li a0,7`（8 B）。`src/ir/` 下 grep 不到任何 fold 实现；`reassoc.zig` 只处理
`y < C - x` 这一种模式（99 行）。因此 `arith`（全常量）144 B、`ifexpr`（全是常量条件）526 B、
`spill`（可仿射化成 `566*(n+12)+439`）458 B、`loops`（纯常量循环）164 B 全部原样传给后端。

**D2 值仍住在槽里，且是结构性的。** 去掉上面 4 例，剩 8 例 zsc 2218 B vs rv32c 880 B（2.52×）。
`calls` 123 条指令里 50 条是 `lw/sw`（rv32c 27/3）。根因不是 mem2reg 缺失——它有 Cytron phi，
实测已生效（`for` 循环 54 B→44 B）——而是 `backend/rv32/regalloc.zig` 的模型限制，注释原话：

> live ranges are intervals over the linear emission order … A range that would have to *wrap*
> (a value defined in a loop body and read in the header, i.e. loop-carried) cannot be expressed
> as an interval and keeps its slot. Those are the values a phi/SSA pass would handle.

即：**循环携带值（= mem2reg 产出的 phi 结果）永远拿不到 home 寄存器**，每轮 `sw` + `lw`。

**D3 体积档对 rv32 几乎无效。** `-Oz` 与 `-O2` 只在 3 个用例上不同（`calls` 336→248、
`globals` 350→310、`ifexpr` 526→466），差异全部来自 `inl.max_insts`（12 / 0），不是新 pass。
所以"调体积档没反应"不是收益到顶，是体积档本来就没内容。

**D4 x64 侧不要指望 pass。** RV32 是固定 4 B/指令（压缩 2 B），删一条指令确定省字节；
x64 的字节由 REX/disp/imm8 编码决定，删一条 `mov` 可能一分不省。x64 的近期收益都在布局/编码
（`50c4ab3` 的 `[rbp-N]` 直接寻址、`75784c0` 的局部排序与循环对齐），**本计划不碰 x64 后端**。

## 4. 阶段计划

顺序不是随意的：S1/S1b 先把"编译期能算出的值"从 IR 里消掉，S2 才有寄存器空间可分配；
S2 必须先于 S4，因为 S4 会把 `loops` 整段折成常量、掩盖 RA 的问题。

### S0 量尺（已完成，本提交）

`tools\size_rv32.ps1`、`tools\size_rv32.md`、`tests\size\*.c`、`docs\size-baseline-rv32.json`。

### S1 常量折叠 + 恒等式化简 + DCE

**新增** `src/ir/pass/fold.zig`；**挂载**在 `runPasses` 的**队尾**：

```zig
inl → thread → fwd → memfwd → cse → reassoc → licm → mem2reg → fold → fmtfold
```

> 位置修正：初版计划把 fold 排在 `thread` 之后，**实测证明那样一个字节都省不下来**。mem2reg
> 之前局部变量是"`load` 自己的 slot"，`load` 不是常量，折叠匹配不到任何东西（12 例原样）。
> 挪到 mem2reg 之后立刻生效：`arith` 整段折成 `li a0,259`，144 B → 14 B。fold 自带多轮
> 迭代（每轮扫表 → 重写 → 重链，上限 8 轮），不需要再接 `{thread,cse}` 的不动点循环。

折叠范围（第一版只做整型，浮点留到后面）：

- `iconst` 参与的所有二元运算：`add/sub/mul/sdiv/srem/udiv/urem/b_and/b_or/b_xor/shl/ashr/lshr`
  及全部比较（除零/模零**不折**）；`neg/not/bnot`；`ext` 同宽即恒等。
- 恒等式：`add x,0`、`sub x,0`、`mul x,1`、`mul x,0`、`and x,-1`、`or x,0`、`xor x,0`、
  `shl x,0`、`ashr x,0`、`sub x,x → 0`、`xor x,x → 0`。
- 控制流：`brcond iconst` → `br`；`phi` 全部输入相同 → 单值。
- **必须自带 DCE**：折叠后 dst 零使用的纯指令要 unlink。`codegen` 对每条 inst 都出码，
  没删掉的 `li` 照样 4 B。

验收（合计都是 `-Oz` 实测值，`-O2` 因 R3 关闭本 pass 而不变）：

| 判据 | 门槛 | 实测 |
|---|---|---|
| `arith` | ≤ 16 B（目标 8） | **14 B** ✅ |
| **合计** | ≤ 3250 B（旧基线口径）；按校正后基线折算 ≤ 3474 B | **3304 B**（3446 → 3304，−142 B）✅ |
| kill switch | `--no-fold` 与改动前逐字节相同 | **12/12 相同** ✅ |

明细：`arith` 144→14、`unsigned` 158→146、`ifexpr` 466→432，其余 9 例不变。`calls / crc32 /
sort / matmul / sieve / spill` 是"循环体访问数组或全局"的形状，几乎没有操作数全已知的表达式，
折叠天然无从下手 —— 这几例的字节要靠 S2（phi home）和 S3（强度削减/仿射），与计划一致。
x64 侧：`-O2` 与改动前**逐字节相同**（6 例 bench 全等，因为该档位本就关着 fold）；`-Oz` 打开后
6 例 `.text` 字节也没变（x64 后端本来就把常量并进唯一消费者），但四闸全绿。

### S1b 常量传播 + 死分支清理（`ifexpr` 专项）

**新增** `src/ir/pass/constprop.zig`，或扩 `fwd.zig`：

- 基本块内 `iconst` 前向替换（进入 IR 的 use 替换）+ 跨块 must-constant 数据流
  （所有前驱给同一值）：覆盖 `globals`/`ifexpr` 里 `g` 的常量性，`call` 清空全部全局知识。
- 死分支清理：`brcond iconst` 已由 S1 处理，但还要**删掉不可达块里的整段代码**，
  否则 `if (0 && bump(1))` 里的 `bump()` 调用照样发射。
- 与 S1 一起迭代到不动点。

验收：`ifexpr` **≤ 60 B**（rv32c 28 / clang 32），`globals` ≤ 300 B，合计 ≤ 2780 B；
kill `--no-constprop`。

### S2 phi home：把环形活区间放进寄存器（最大的一块）

**改** `backend/rv32/regalloc.zig`（区间模型）+ `backend/rv32/codegen.zig`（边拷贝发射）。

1. mem2reg 已把循环携带值变成 `phi`，并且已经拆开关键边（每个 phi 输入写在前驱末尾）。
2. 给 `phi` 的 dst 分配 home：活区间取 `[首个前驱块的发射起点, 最后一次使用]`，
   跨回边视为连续，不再"绕回就放弃"。
3. 每个前驱的 terminator 之前发射**并行拷贝** `pred_value → home`。并行拷贝调度器
   （`t0` 破环、立即数/spill 延后写）在参数搬运里已有，直接复用。
4. 池规则沿用现有约束：跨 call 的值只能进 `saved_pool = {s0,s1,s18,s19}`（x8/x9/x18/x19，
   前两个还是可压缩寄存器），不跨 call 的走 `free_pool = {x11..x15}`；`phi` 值通常跨 call，
   优先 `s` 池，`s` 池不够就落槽（保持现在的正确行为）。

验收：合计 **≤ 1500 B**，且逐例 lw/sw 占比 ≤ 20%（用 `objdump -d` 统计，或加一个
`--regalloc-trace` 的汇总行）；`calls ≤ 100`、`matmul ≤ 220`、`globals ≤ 200`、`sieve ≤ 180`、
`sort ≤ 240`、`unsigned ≤ 90`；kill `--no-phi-home`。

风险：这一步动的是另一线程正在改的文件——**必须 worktree + 独立分支**，合并前 rebase。

### S3 强度削减 + 仿射规范化（`spill`/`matmul`/`crc32`）

**扩** `src/ir/pass/reassoc.zig` 或新增 `strength.zig`：

- `mul x, 2^k → shl`；`sdiv x, 2^k`（有符号加偏置）→ `ashr`；`udiv x, 2^k → lshr`；
  `srem/urem 2^k → and`。
- 仿射线性规范化（移植 rv32c `linear.go` 的规则）：`c0 + Σ(ci·xi) mod 2^32`，
  只展开单使用子表达式；常加数超出 12 位立即数时尝试重结合（`566*n+7231 → 566*(n+12)+439`）。
- 比较结果再与 0 比较（`slt x,y` 后 `!= 0`）→ 直接把比较结果送进 `brcond`/`zext` 折叠。

验收：`spill` **≤ 60 B**（rv32c 28），`matmul/sort/crc32` 各 −8~10%，合计 **≤ 1050 B**；
kill `--no-strength`。

### S4 纯常量循环求值（`loops`，也是 x64 侧的长线收益）

**新增** `src/ir/pass/loopeval.zig`，照 rv32c `loops.go` 的条件移植：

- 自然循环、只有一个外部前驱；循环体只含 `phi`/算术/比较/`br`/`brcond`；
  无 `load/store/call/ret`；所有 `phi` 初值为常量。
- 用 32 位回绕语义具体执行，支持多个回边（`break`/`continue` 路径），步数上限 100 万。
- 正常退出后把 preheader 直接改接到出口，外部使用的循环值替换为最终常量，再交给 S1 的 DCE。
- 在内联之后、S1 之前各跑一次（内联后变纯的循环也能折）。

验收：`loops` **≤ 16 B**，合计 **≤ 890 B**（打平 clang 888）；kill `--no-loopeval`。

> 这一步对 x64 也值钱：`b_loop` 2.3 KB、`b_fib` 的差距正是 clang 在编译期把整段常量循环算掉，
> 我们把同一机制搬到 IR 上，`-Oz` 档位才有内容可给。

### S5 RVC 偏好与 `c.*` 手选（可选，最后做）

`regalloc` 的 home 池已按 x8–x15 优先；进一步给短寿命临时强制 `x8..x15`、手工选择
`c.mv/c.li/c.addi/c.j` 而不是全交给汇编器。预估 −3~5%，验收 ≤ 960 B；kill `--no-rvc-pref`。

### 最终门槛

```
rv32 total (-O2) ≤ 940 B      # clang 888, rv32c 948
rv32 total (-Oz) ≤ 940 B
x64 -O2 与 §8.45 基线逐字节一致（或已在同一提交重测并记录）
```

## 5. 测试协议（每阶段固定顺序，缺一项不算完成）

```powershell
zig build test
python tools\test.py                      # 91 PASS / 0 FAIL
python tools\rv32test.py                  # SKIP 列表不得扩大
pwsh tools\e2e.ps1                        # x64 镜像与格式
pwsh tools\size_rv32.ps1 -Baseline docs\size-baseline-rv32.json -FailOnRegress
pwsh tools\size_rv32.ps1 -Rv32c C:\Users\SONG\Documents\Projects\rv32c
# kill switch 等价性（必须逐字节相同）：
pwsh tools\cmp_text_obj.ps1 -A <改前.o> -B <--no-xxx 产物.o>   # exit 0 = 相同
```

提交信息模板：

```
pass: fold — rv32 total: 3510 -> 3250 (-O2) / 3322 -> 3150 (-Oz)
x64: -O2 unchanged (byte-identical), -Oz 12345 -> 12000 on bench/b_loop
kill: --no-fold  (byte-identical to parent)
tests: build/test 91 PASS, rv32test SKIP unchanged
```

## 6. 交付物清单（每阶段）

- [ ] 代码 + `opt.zig` 条款（说明在哪个档位开）+ kill switch
- [ ] `docs\size-baseline-rv32.json` 更新（只在**有意**改基线时；否则保持不变作为门槛）
- [ ] 提交信息里的 before/after 两行（`-O2` / `-Oz`）
- [ ] 动了 pass 顺序/新增 pass 文件：同步 `docs\src-layout.md` §2 的目录表
      （它已落后：缺 `pass/{cse,mem2reg,memfwd,thread}.zig`、`backend/rv32/*`、`obj/elf32.zig`，顺手补齐）
- [ ] 若开了 `-O2`：重测 `bench/results.md` §8.45 并更新 `docs/opt-levels.md`

## 7. 台账（实现线程填）

| 阶段 | 状态 | rv32 total (-O2 / -Oz) | 相对 clang | x64 影响 | 提交 | 备注 |
|---|---|---|---:|---|---|---|
| S0 量尺 | ✅ | 3510 / 3322（旧编译器，已校正为 3734 / 3446） | 3.95× | — | — | 基线入库 |
| S1 fold | ✅ | 3734 / 3304 | 3.72× | `-O2` 逐字节不变；`-Oz` 字节不变 | `zig/fold` | `arith` 144→14，`-Oz` −142 B；fold 必须排在 mem2reg 之后 |
| S1b constprop | ⬜ | | | | | |
| S2 phi home | ⬜ | | | | | |
| S3 strength | ⬜ | | | | | |
| S4 loopeval | ⬜ | | | | | |
| S5 rvc | ⬜ | | | | | |

## 8. 回滚策略

- 一阶段一提交，回退就是 `git revert <该阶段提交>`，不许混在一起。
- 任一条红线违反 → 直接回退，不"顺手修一下"。
- kill switch 关掉后产物与改前不同 → 实现有问题，回退。
- 单例回退 >2% → 回退或换实现；平均值不许掩盖单例。

## 9. 常见坑（先读再写）

- **IR 的二元 op 只有 `a`/`b` 两个 value，没有立即数字段**（`ir.Inst` 的 `imm` 只给
  `iconst/arg/gep/ext/...` 用）。折叠要产出新的 `iconst` 指令，不要试图给 op 加 imm 语义。
- **折叠必须带 DCE**，否则 `li` 仍然出码。
- **`phi` 的 `args` 按前驱块编号升序**（`dom.build` 填 `preds` 的顺序）；边拷贝发射必须用同一顺序，
  否则并行拷贝写错寄存器。
- **`slots` 会密集重编号帧槽**（mem2reg 之后），home 索引要用重编号后的号，不要缓存旧号。
- **不要在 rv32 上做"跨块延长活区间换寄存器"**：`c.lwsp/c.swsp` 只有 2 B、寄存器搬运 4 B，
  体积上净负（已实测过，见 `experience/prefer-ir-passes-over-register-residency-for-size.md`）。
- **不要给 rv32 开 `--jumptable`**：跳转表只在 x86 侧实现（`codegen.jumptable` 默认 false），
  rv32 的密集 switch 现在是链式比较，这是 `matmul/sort` 的另一半差距，等 S3/S4 完成后再评估。
- **`-Oz` 与 `-O2` 对 rv32 不必一致**：差异来自 `inl.max_insts`（12 / 0），
  只要 `-Oz ≤ -O2` 就算正常，量尺对 `-Oz > -O2` 会报 `OZGT`。
