# tinyos-script

Standalone RIR8 compiler/VM toolchain for TinyOS scripting:

What is RIR8? It is a register-based intermediate representation (IR). 
It was originally named RIR, then renamed RIR2. 
Later, the naming convention switched to instruction length: 
for example, RIR8 refers to 8-byte fixed-length instructions (the old RIR2/RIR3 were 20 bytes).

```text
source.c --csc--> RIR8 image --rvm--> run (small, portable VM)
                              \--rcc--> native ELF/LZ4TOS (RV32 / Thumb-2 / Thumb-1)
```

The project is deliberately independent of the TinyOS build matrix so the
language, IR, register allocator and native backends can iterate quickly on the
host.  The TinyOS tree carries only a pinned copy/port and the board configs.

TinyOS can now run RIR8 programs directly (the kernel automatically invokes `/bin/rvm` 
for interpretation). RIR8 programs can also be compiled into ELF executables via the `rcc` 
command — these binaries are larger, but run faster.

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
  propagation, unreachable-tail and fallthrough-branch cleanup, dead pure
  definitions, NOP compaction with branch remap, while/for-loop integer-bound
  hoisting, affine loop-induction strength reduction, loop-invariant
  constant/immediate hoisting, and 2x/4x unrolling of canonical loops with
  even constant bounds and no exits (internal body branches are retargeted).
- `tests/benchfib.c` / `tests/benchloop.c` are manual on-board speed
  benchmarks (uptime-based), not part of the golden runner.
- `src/rcc/rcc.c` compiles RIR8 to a TinyOS-loadable native ELF and a stored-
  LZ4TOS envelope for RV32, Thumb-2 and Thumb-1.  It runs on the board
  (`user/rcc.c`) and on the host; every golden test is also assembled natively
  by `tools/test.py`.  Calls use register arguments when `csc` emits one
  contiguous `ARG` group before the call (up to 8 in RV32 `a0..a7`, 4 in Thumb
  `r0..r3`); larger lists and non-canonical images use `data_argbuf`.  RV32
  also folds single-argument setup and final return producers directly into
  `a0..a7`/`a0`, keeps tail call results in `a0` when the temp is dead, holds
  `data_g` in `tp` with one-instruction tp-relative data addresses, folds
  constant-multiply/divide/zero-branch peepholes, elides array bounds checks
  and keeps `tp + i*4` in scratch `t4` for canonical indexed loops with an
  end-pointer condition, hoists loop-constant reciprocal magic out of loops,
  packs minimal stack frames, returns simple argument guards before the
  prologue, and inlines the epilogue at the early return of two-return
  functions.  The Thumb-2 backend uses `r4..r10`/`r12` directly with `r11` as
  a fixed data base, elides canonical array bounds checks, rotates/aligns hot
  loops, fuses call-argument/return/call-result/load-consumer sequences and
  uses reciprocal `umull` magic for loop constant division, hoisting the magic
  and divisor into `r0`/`r1` when the loop body is scratch-safe, and folds a
  modulo feeding an `ADD` into `add + mls`.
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
| recursive `fib(24)` | 205 ms | 18 ms |
| 10,000,000-iteration loop | 4256 ms | 327 ms |

`tests/benchfib.c` and `tests/benchloop.c` are the manual benchmark sources.
Native `rcc` is about 11x faster than `rvm` on recursion and 13x faster on
the tight loop.  The tight-loop case hoists its integer loop bound outside the
loop and uses a single taken RV32 branch per iteration (targets within ±4 KiB
relax from an inverted branch over `JAL` to one direct `Bcc`).  The recursive
case passes its argument in `a0` instead of through `data_argbuf`, folds
argument/return producers directly into `a0`, keeps the second recursive call's
result in `a0`, omits the dead `main` argc load and leaf `ra` saves, and drops
the unreachable default return after an explicit return.  A same-board A/B
measured `benchloop` 458 -> 327 ms and `fib(24)` 49 -> 18 ms (host-built
images).  On TinyOS `bench/bench.c` on the same C3 the four kernels measured
`fib` 18, `loop` 15-16, `array` 32 and `div` 17 ms before the loop-unroll
pass.  The
`rvm` figures include lazy-PC/chunk-local dispatch, decode-time branch-target
precompute, single-pass fusion of hot loop/call/return sequences (including
the field-packed full `JGE + ADD+INC+JMP` loop tail and `JGE_I+RET` base
cases), split reg/spill frame arrays and packed chunk-offset return addresses
with TinyOS building `rvm` at `-O2` via `user/rvm/opt`; the previous lazy-PC
commit measured 309 ms and 8576 ms, the remote `335cb8e` cleanup measured
306 ms and 9529 ms, and before that the same board measured 390 ms and
15,647 ms.

### RP2350 dual-architecture baseline (Raspberry Pi Pico 2, 150 MHz)

Same `bench/bench.c` compiled on-board with the current `csc/rcc`; values are
ms for the single-threaded kernels.  The board can be reflashed between the
Cortex-M33 and Hazard3 images (`configs/rpi-pico2-rir.conf` and
`configs/rpi-pico2-rv32-rir.conf`).

| kernel | M33 Thumb-2 `rvm` | M33 Thumb-2 `rcc` | Hazard3 `rvm` | Hazard3 RV32 `rcc` |
|---|---:|---:|---:|---:|
| `fib(24)` | 168 | **15-16** | 167 | **14-15** |
| `loop` (300k) | 232 | **13** | 230 | **10-11** |
| `array` (256x1000x2) | 380 | **16-17** | 395 | **15-16** |
| `div` (200k `% 7`) | 148 | **10-11** | 169 | **10** |

## Roadmap

1. `rcc`: RIR8 -> native ELF/LZ4TOS.  The board-side C implementation is
   `src/rcc/rcc.c`; the backend covers RV32, Thumb-2 and Thumb-1.  `rvm` stays
   the differential-test oracle.
2. Optional XIP/paging if native code must exceed the task window.
