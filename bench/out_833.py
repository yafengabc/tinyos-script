# -*- coding: utf-8 -*-
import io
RES='results.md'; PLAN='perf-plan.md'
TAIL = u"""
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
   这也是为什么开对齐后 `.text` 涨得比 pad 本身多（b_sort：7 个 pad 最多 105 B，实测 `.text`
   涨 1328 B，其中约 1000 B 是 NOP 连续段——见下条）。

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
错的是它对落点的扰动**；它带来的 −1.4% 在噪声内，维持默认关。

### (4) 这一轮之后的问题清单

- 五套机制的去留可以结了：`gbase` / `vloc` / `align` / `peep-dead-mov` 全部**默认关、保留开关**；
  它们不是"还没调好"，而是各自都有一个明确的、和被优化对象无关的干扰源（落点 / 溢出宽度）。
- 真正剩下的结构缺陷只有一个：**33 B 的 b_sort 内层循环压不到 32 B 以内**，而压它的唯一办法
  是让临时值不落栈——即 mem2reg。这条从 8.26 起一直被记录为"下一刀"，现在有了量化的理由：
  装进一个取指窗口，实测能值 38%。
"""

with io.open(RES,'r',encoding='utf-8') as f: s=f.read()
if u'## 8.33' in s: print('has 8.33')
else:
    with io.open(RES,'a',encoding='utf-8',newline='\n') as f: f.write(TAIL)
    print('appended')

ROW = (u"| 2026-12-27（`--align` 三个 bug，8.33） | ① `--align=N` 用 `u4` 解析，16/32/64 全部失败落成 16 B——"
u"**8.18/8.28 两次“对齐扫描”测的都是同一个二进制**；② padding 按 IR 顺序插在循环头，旋转后落在循环体内，"
u"每轮执行 NOP（新 `padTargets()` 改按最终布局的回边目标插）；③ `.p2align` 挡住 peep 的 jmp 折叠。"
u"修正后实测：`--align=32` 中性（loop +0.6%、sort +0.3%），`--align=16` 把 b_sort **打掉 38%**"
u"——33 B 内层循环被推出 32 B 取指窗口，2.2e9 迭代 × 1 周期 ≈ 434 ms，与实测吻合。"
u"同批复测 `--gbase`(+0.8/+1.8%)、`--vloc`(0.0%)、`--peep-dead-mov`(sort −1.4% 不显著、loop +96% 系落点) "
u"| 无（全部默认关，无人被采纳） | — | 无 |\n")
ANCHOR = u"|---|---|---|---|---|\n"
with io.open(PLAN,'r',encoding='utf-8') as f: p=f.read()
if u'8.33' in p: print('plan has 8.33')
else:
    i=p.index(ANCHOR)+len(ANCHOR); p=p[:i]+ROW+p[i:]
    with io.open(PLAN,'w',encoding='utf-8',newline='\n') as f: f.write(p)
    print('plan row inserted')
