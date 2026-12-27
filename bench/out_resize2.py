# -*- coding: utf-8 -*-
import io
def sub(path, pairs):
    s = io.open(path, encoding='utf-8').read()
    for a, b in pairs:
        assert a in s, (path, a[:40])
        s = s.replace(a, b, 1)
    io.open(path, 'w', encoding='utf-8', newline='\n').write(s)

sub('b_sort.c', [
 ('sort: 300 global ints, 35000 bubble passes (~1.4G compares, ~480M swaps)',
  'sort: 300 global ints, 50000 bubble passes (~2.2G compares)'),
 (' * 35000 so one run costs ~1.07 s back-to-back: at 70 ms the 5 ms launch poll and per-run jitter',
  ' * The pass count is what buys the >=1 s sample: at 70 ms the 5 ms launch poll and per-run jitter'),
 ('while (reps < 35000)', 'while (reps < 50000)'),
])
sub('b_fib.c', [
 ('47 x fib(34) ~ 537M calls, ~1.07 s back-to-back on the current\n * backend.  Repeating instead of raising n keeps the recursion depth and the\n * call pattern identical to the old 34-only version. */',
  '52 x fib(34) ~ 594M calls, sized so the NAIVE form is >=1 s on every\n * compiler.  gcc keeps fib naive only with -fno-optimize-sibling-calls / -fno-inline\n * (~1.08 s); its default -O2 folds the recursion into a loop and is ~3x faster, so\n * that number is taken with -Runs 3 to still span >=1 s.  Repeating instead of\n * raising n keeps the recursion depth and the call pattern intact. */'),
 ('volatile int REPS = 47;', 'volatile int REPS = 52;'),
])
print('ok')
