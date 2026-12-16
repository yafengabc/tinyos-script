# tinyos-script

Standalone RIR8 compiler/VM toolchain for TinyOS scripting:

```text
source.c --csc--> RIR8 image --rvm--> run (small, portable VM)
                              \--rcc--> native ELF/LZ4TOS (RV32 / Thumb-2 / Thumb-1)
```

The project is deliberately independent of the TinyOS build matrix so the
language, IR, register allocator and native backends can iterate quickly on the
host.  The TinyOS tree carries only a pinned copy/port and the board configs.

## Layout

```text
src/csc.c            AST -> RIR8 compiler (streaming, per function)
src/rvm.c            portable RIR8 interpreter
src/rcc/             RIR8 -> native backends: rcc.c, rv32.inc, thumb2.inc, thumb1.inc
src/rir8.h           shared RIR8 record pack/unpack helpers
include/lib.h        host shim for the TinyOS user API (desktop only)
docs/                csc.md, rvm.md, rcc.md, rir8.md (toolchain and format notes)
tests/               C programs and golden results
tools/               test.py, check_docs.py, check_target_build.py, check_tos.py
port/tinyos/          TinyOS integration notes and pinned configuration
```

## Build and test

On Windows or any host with Python 3 and a C compiler:

```sh
python tools/test.py
```

or with make:

```sh
make
make test
```

The C tests write extensionless images and let `rvm` detect them by the
`RIR8` magic; no `.rir`/`.bin` suffix is required or checked.

## Status

- Source is read through a refill buffer, so source size is not capped by a
  fixed input array.
- AST and IR are per function; function signatures and global layout are kept
  for the whole program.
- Calls use function ids from an explicit function table, so forward calls do
  not need call-site backpatching while streaming.
- Language subset: int/float (Q16.16), structs (nested fields, parameters and
  returns), struct arrays, arrays, UFCS, functions/recursion, if/while/for,
  printf/puts, GPIO/ADC/PWM/sleep/uptime.
- Operators: `+ - * / %`, `< > == != <= >=`, short-circuit `&&`/`||`,
  unary `!` and `-`; integer constant folding covers the arithmetic,
  comparison and logical forms.
- Optimizer: integer and Q16.16 constant folding, straight-line copy
  propagation, dead pure definitions, NOP compaction with branch remap, and
  while-loop integer-bound hoisting.
- `tests/benchfib.c` / `tests/benchloop.c` are manual on-board speed
  benchmarks (uptime-based), not part of the golden runner.
- `src/rcc/rcc.c` compiles RIR8 to a TinyOS-loadable native ELF and a stored-
  LZ4TOS envelope for RV32, Thumb-2 and Thumb-1.  It runs on the board
  (`user/rcc.c`) and on the host; every golden test is also assembled natively
  by `tools/test.py`.
- Strings: `char[]` byte arrays and `string` variables in a 1 KiB mutable
  arena, with `strlen`, `strcmp`, `strlcpy`, `strlcat`, `atoi`, `print` and
  `printf("%s")`.  String parameters and string returns are supported.
- `rvm` is intentionally small: 1024 global words, 2 KiB strings, 1 KiB arena,
  32 spill slots, 512 functions and 44 frames; instructions are paged in from
  the image (header cap 65,536).  Programs that need native code go through
  `rcc`.
- Final TinyOS toolchain is `csc` + `rvm` + `rcc`.

## On-board speed (ESP32-C3)

Same source, timed with `uptime()` around the workload:

| workload | csc + rvm | native rcc |
|---|---:|---:|
| recursive `fib(24)` | 211 ms | 48 ms |
| 10,000,000-iteration loop | 5761 ms | 451 ms |

`tests/benchfib.c` and `tests/benchloop.c` are the manual benchmark sources.
Native `rcc` is about 4.4x faster than `rvm` on recursion and 12.8x faster on
the tight loop; the recursive case is dominated by call/prologue traffic, while
the tight-loop case now hoists its integer loop bound outside the loop.  The
`rvm` figures include lazy-PC/chunk-local dispatch, decode-time branch-target
precompute, fused loop/call/return sequences (including `JGE_I+RET` base
cases) and packed chunk-offset return addresses with TinyOS building `rvm` at
`-O2` via `user/rvm/opt`; the previous lazy-PC commit measured 309 ms and
8576 ms, the remote `335cb8e` cleanup measured 306 ms and 9529 ms, and before
that the same board measured 390 ms and 15,647 ms.  `tests/benchfibmemo.c` is
an algorithmic comparison that caches recursive results in a global array:
`rvm -r 100` takes 26 ms total on the board, about 0.26 ms per run, while the
plain `benchfib` image remains the interpreter recursion benchmark.

## Roadmap

1. `rcc`: RIR8 -> native ELF/LZ4TOS.  The board-side C implementation is
   `src/rcc/rcc.c`; the backend covers RV32, Thumb-2 and Thumb-1.  `rvm` stays
   the differential-test oracle.
2. Optional XIP/paging if native code must exceed the task window.
