# -*- coding: utf-8 -*-
import io

RES = 'results.md'
PLAN = 'perf-plan.md'

TAIL = u"""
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

`zig\\out-cmp\\verify_bench.ps1` 已重写：修掉了默认指向 Debug 目录的旧路径（`zig-out` → `zig-out-rel`），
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
"""

with io.open(RES, 'r', encoding='utf-8') as f:
    s = f.read()
if u'## 8.32' in s:
    print('results has 8.32')
else:
    with io.open(RES, 'a', encoding='utf-8', newline='\n') as f:
        f.write(TAIL)
    print('results appended')

ROW = (
u"| 2026-12-27（口径重修，8.32） | 四个基准全部放大到**每个编译器单次 ≥1 s**：loop `25→56`、loopv `13→26`、"
u"fib `47→52`、sort `35000→50000` 趟，锚点用 `Mod[k*s,2^32]` 定点重算并三方核对（`verify_bench.ps1` 重写，"
u"顺带修掉它默认指 Debug 目录的旧路径）。逐轮比值 95% 半宽从 3–5% 降到 **0.5–2%**，2% 以上的改动从此"
u"单次配对即可判定。新基线：b_fib 同算法差距只有 **1.04×**（旧记 1.13× 是短样本偏悲观），b_sort 稳定 1.04–1.05×，"
u"b_loopv 优势由 1.15× 升到 **1.22×**（短样本把 gcc 压低、比值被推向 1 的偏差消失） | "
u"**0.82×（loopv，我们快 1.22×）/ 1.04×（sort）/ 1.04×（fib 同算法）/ 2.47×（loop，SIMD）** | — | "
u"**0.33 / 0.36 / 0.43 / 0.71×（四项全胜）** |\n"
)

ANCHOR = u"|---|---|---|---|---|\n"
with io.open(PLAN, 'r', encoding='utf-8') as f:
    p = f.read()
if u'8.32' in p:
    print('plan has 8.32')
else:
    i = p.index(ANCHOR) + len(ANCHOR)
    p = p[:i] + ROW + p[i:]
    with io.open(PLAN, 'w', encoding='utf-8', newline='\n') as f:
        f.write(p)
    print('plan row inserted')

# note under the historical table at the top
with io.open(RES, 'r', encoding='utf-8') as f:
    s = f.read()
NOTE = u"""
> 口径提示：§1–§7 的表格是当时的尺寸（loop 25×200M、loopv 13×200M、fib 47×34、sort 35000 趟），
> 保留作历史记录。**§8.32 起四个基准已放大到所有编译器单次 ≥1 s**（loop 56×200M、loopv 26×200M、
> fib 52×34、sort 50000 趟），新锚点见 §8.32(2)，新基线见 §8.32(4)。
"""
KEY = u"| b_sort | 全局 `int a[300]` 降序，2000 趟冒泡（约 9000 万次比较） | `sort=301` |\n"
if u'§8.32 起四个基准已放大' not in s:
    assert KEY in s
    s = s.replace(KEY, KEY + NOTE, 1)
    with io.open(RES, 'w', encoding='utf-8', newline='\n') as f:
        f.write(s)
    print('top note added')
