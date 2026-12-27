# -*- coding: utf-8 -*-
import io
def sub(path, pairs):
    s = io.open(path, encoding='utf-8').read()
    for a, b in pairs:
        assert a in s, (path, a)
        s = s.replace(a, b, 1)
    io.open(path, 'w', encoding='utf-8', newline='\n').write(s)

sub('b_loop.c', [
 ('/* loop: 25 x 200M integer iterations (5e9 total), ~1.08 s, measured back-to-back on the current backend.',
  '/* loop: 56 x 200M integer iterations (1.12e10 total). The count is set so the\n * FASTEST compiler on this machine (gcc -O2, vectorised, 475 ms at 25 reps) still\n * spends >=1 s per run: below that, launch wobble and timer granularity are the\n * same order as a 1-2% codegen effect, and the ratio we care about gets noisy.'),
 ('while (r < 25)', 'while (r < 56)'),
])
sub('b_loopv.c', [
 ('/* loop with an unknown trip count: the bound lives in a volatile global, so no\n   compiler can fold the loop away at compile time (clang does that to b_loop.c).\n   13 x 200M = 2.6e9 iterations, ~1.12 s back-to-back on the current backend. */',
  '/* loop with an unknown trip count: the bound lives in a volatile global, so no\n   compiler can fold the loop away at compile time (clang does that to b_loop.c).\n   26 x 200M = 5.2e9 iterations: >=1 s for every compiler measured here (fastest\n   side is gcc at ~1.35 s), so per-run noise stays well under the effects we chase. */'),
 ('volatile int REPS = 13;', 'volatile int REPS = 26;'),
])
sub('b_sort.c', [
 ('/* sort: 300 global ints, 35000 bubble passes (~1.4G compares, ~480M swaps)\n * 35000 so one run costs ~1.07 s back-to-back: at 70 ms the 5 ms launch poll and per-run jitter\n * were eating the whole signal (\\u00b110% between rounds).  Output is unchanged\n * (sort=301) because the array is already ordered after the first pass. */',
  '/* sort: 300 global ints, 50000 bubble passes (~2.2G compares). The pass count is\n * what buys the >=1 s sample: at 70 ms the 5 ms launch poll and per-run jitter\n * were eating the whole signal (\\u00b110% between rounds).  Output is unchanged\n * (sort=301) because the array is already ordered after the first pass. */'),
 ('while (reps < 35000)', 'while (reps < 50000)'),
])
sub('b_fib.c', [
 ('/* fib: naive recursion, 47 x fib(34) ~ 537M calls, ~1.07 s back-to-back on the current\n * backend.  Repeating instead of raising n keeps the recursion depth and the\n * call pattern identical to the old 34-only version. */',
  '/* fib: naive recursion, 52 x fib(34) ~ 594M calls. Sized so the naive form is\n * >=1 s on every compiler (gcc keeps fib naive only with -fno-optimize-sibling-calls\n * / -fno-inline, which lands at ~1.08 s; its default -O2 turns the recursion into a\n * loop and is ~3x faster, so that number gets -Runs 3 to still span >=1 s).\n * Repeating instead of raising n keeps the recursion depth and call pattern intact. */'),
 ('volatile int REPS = 47;', 'volatile int REPS = 52;'),
])
print('bench sources resized')
