# -*- coding: utf-8 -*-
import io
p='results.md'; s=io.open(p,encoding='utf-8').read()
old = u"""   这也是为什么开对齐后 `.text` 涨得比 pad 本身多（b_sort：7 个 pad 最多 105 B，实测 `.text`
   涨 1328 B，其中约 1000 B 是 NOP 连续段——见下条）。"""
new = u"""   这也是为什么开对齐后 `.text` 涨得比 pad 本身多：b_sort 的 `main` 只有 7 处 pad（最多 105 B），
   但整个 exe 的 `.text` 从 8512 B 涨到 9840 B，反汇编里 NOP 连续段从 14 段 / 126 B 变成
   **122 段 / 1129 B**——多出来的约 108 处 pad 来自一并编进来的 runtime（`--align` 对它同样生效）。"""
assert old in s
s = s.replace(old, new, 1)
io.open(p,'w',encoding='utf-8',newline='\n').write(s)
print('fixed')
