# rcc — RIR8 to native ELF

`rcc` turns a RIR8 image into a TinyOS-loadable native program:

```text
rcc input.rir output.tos
```

The output is an ELF32 `ET_DYN` wrapped in a stored-LZ4TOS envelope.  One
source tree emits either target: `rcc.c` is the shared driver and includes
exactly one backend,

```text
src/rcc/rcc.c      RIR8 reader/decoder, analysis, two-pass driver, ELF/LZ4TOS, layout
src/rcc/rv32.inc   RV32IM backend
src/rcc/thumb2.inc Thumb-2 backend (ARMv7-M / ARMv8-M Mainline)
```

Selection is by architecture at build time (`__riscv` / `RCC_ARCH_RV32`,
`__arm__` / `RCC_ARCH_THUMB2`).  A board therefore carries only its own backend.

## Output image

```text
file 0x000  LZ4TOS header (28 bytes)
file 0x01c  stored-LZ4 token(s) + ELF
file 0x100  ELF .text      (vaddr 0, RX)
            padding to 16/32
            ELF data       (vaddr = align(text, arch), RW)
```

- ELF: `ET_DYN`, `e_entry = 0`, two `PT_LOAD` segments, no section table.
- `e_machine`: 243 (`EM_RISCV`) or 40 (`EM_ARM`); `e_flags`: 0 or
  `0x05000000` (EABI v5).
- The kernel relocates by load bias; `rcc` emits **no relocation table** and no
  `PT_DYNAMIC` (see *Address materialisation* below).
- The data segment holds, in order: the mutable arena (`dsize` bytes),
  globals (`gsize` words, at least one), the 64-byte argument buffer, the
  12-byte PWM request block, then `.bss` (zero-filled by the loader).
- `TEXT_OFF = 0x100`: the text segment's file offset; its virtual address is 0.

### LZ4TOS header (28 bytes)

| Offset | Field |
|---:|---|
| 0 | `"LZ4TOS"` |
| 6 | `u16` version (1) |
| 8 | `u32` raw ELF size |
| 12 | `u32` LZ4 block size |
| 16 | `u32` span hint (rounded to 4 KiB) |
| 20 | `u32` reserved (0) |
| 24 | `u32` reserved (0) |

`exec()` reserves the window from the span before decompressing straight into
it; a file without the hint is refused.  The exact kernel-side layout is in
`kernel/process.c` (`lz4_wrap_info_prefix`).

## Register mapping and ABI

### RV32

| RIR | Machine | Notes |
|---|---|---|
| 0..1 | `s0..s1` | callee saved |
| 2..11 | `s2..s11` | callee saved |
| 12 | `gp` | callee saved |
| 13..15 | `t0..t2` | callee saved in this ABI |
| scratch | `t3..t6`, `a0..a7` | |
| args | `a0..a7` | first 8 call arguments; overflow/legacy uses `data_argbuf[]` |
| globals | `tp` | fixed `data_g` base, initialised once at entry |
| return | `a0` | |
| syscall | `a7` = number, `a0..a2` = args | `ecall` |

### Thumb-2

| RIR | Machine | Notes |
|---|---|---|
| 0..6 | `r4..r10` | callee saved |
| 7..15 | frame slots | `[sp, 4*(n-7)]` |
| scratch | `r0..r3`, `r12` | |
| args | `r0..r3` | first 4 call arguments; overflow/legacy uses `data_argbuf[]` |
| return | `r0` | |
| syscall | `r0` = number, `r1..r3` = args | `svc #0` |

Helpers (print, strings, float, bounds) save `r4-r11` and use only the scratch
registers, so a call cannot clobber a live RIR value.  The frame also holds the
register allocator's spill slots, starting after the nine RIR slots.  Calls with up to 8 arguments (RV32) or 4
(Thumb) pass them in those argument registers; larger calls and `NATIVEC`
native argument staging use `data_argbuf[]`.  `csc` emits each call's `R_ARG`
records as one contiguous block immediately before the call, so no argument
register has to survive another call; non-canonical images fall back to
`data_argbuf[]` everywhere.

## Code generation

- **Two passes, plus RV32 branch layout.**  Pass 1 emits sizes and labels;
  pass 2 emits bytes.  On RV32 a layout pass runs between them for branch
  relaxation: a conditional branch whose first-pass target distance fits
  `-4096..4094` is marked in the spare high bit of its 16-bit `pc_label[]`
  entry and emitted as one direct `Bcc` (4 bytes) instead of an inverted
  branch over `JAL` (8 bytes).  Relaxing only shrinks instructions, so the
  final distance cannot leave range; larger targets keep the inverted
  `Bcc`/`JAL` pair for the full ±1 MiB range.  Helper and Thumb-2 code has
  fixed sizes (`e_la` always emits `movw` *and* `movt`).
- **Labels.**  One label per IR instruction is allocated in order, so branch
  targets are link-time offsets.  `LABEL_MAX` therefore bounds the program as
  much as `PC_MAX` does.
- **Branches.**  Thumb-2 uses `B.W` (±16 MiB), `Bcc.W` (±1 MiB) and `BL`
  (±16 MiB); RV32 uses `JAL` for unconditional jumps and a direct `Bcc`
  when the target fits ±4 KiB, falling back to an inverted near branch over
  `JAL` otherwise.
- **Prologue trimming.**  RV32 skips the `ra` save/load for functions whose IR
  cannot call a helper or function, and omits the stack frame entirely when
  there are also no callee-saved registers or spill slots to save.  `main`
  skips the `data_rir_argc` load when its first IR instruction overwrites RIR0
  without reading it.  Functions with exactly two `R_RET` instructions inline
  the epilogue at the early return instead of branching to the shared one.
  Frames without spill slots are sized and packed from the actually saved
  registers instead of reserving the full callee-save/spill area, and an entry
  guard `if (arg0 <cmp> imm) return arg0;` in a register-argument function is
  emitted before the prologue as a direct `ret` from `a0`, so base cases pay
  no stack saves or frame setup.  This removes two memory operations from leaf
  functions, three instructions from most entry points, and a taken jump from
  common early returns.
- **RV32 fused call/return sequences.**  A single-argument call whose argument
  producer is a simple register op writes directly into the argument register
  when the temporary is dead after the `CALL`, so the `ARG` copy disappears.  A
  final return producer writes `a0` and skips the final `RET` move; if that
  temporary is untouched elsewhere, its callee-saved register is not saved.
  When a `CALL` result feeds that final producer and is unused elsewhere, it
  stays in `a0` and its temporary is elided too.  Branch-targeted or
  unsupported patterns stay on the normal path.
- **Address materialisation.**  RV32 uses `auipc`+`addi` (and `tp`-relative
  short offsets).  Thumb-2 reserves `r11` as the fixed `data_g` base, so
  globals, arrays and most data buffers use direct `r11`-relative or scaled
  index addressing; PC-relative labels use `e_la` (`bl .+4`, `bic`, `movw`/
  `movt` delta in LR) and keep the image relocation-free.
- **Data alignment.**  `rcc_arch_data_align()` is 16 on RV32 and 32 on ARM; the
  ARM MPU's smallest region is 32 bytes, and a 16-aligned arena made the first
  words of the data segment land in the read-only code region.
- **Division.**  RV32 uses `div/divu/rem/remu` for variable divisors;
  Thumb-2 uses `sdiv`+`mls`, or an unsigned `umull` reciprocal for a
  non-negative loop induction operand with a non-power-of-two constant
  divisor.  Thumb-2 also skips the `sdiv` zero guard when a compile-time
  constant divisor is known.  Inside loops, compile-time non-zero constant
  divisors are strength-reduced: `/` and `%` by `?1`, power-of-two shifts,
  and a 32-bit reciprocal multiply-high for other constants.  A canonical
  non-negative `for` induction operand uses the ceil reciprocal directly,
  skipping the abs/sign wrapper and quotient correction branch.  Straight-line
  constant divisions stay one hardware instruction so `bigir`/`hugeir` code
  size does not grow.  When a canonical loop with a constant bound of at least
  four contains such a divisor and a callee-saved RIR register is free, the
  two-instruction 32-bit magic is loaded once in the loop preheader and reused
  across iterations.
- **RV32 instruction selection.**  Small `R_ADDI`/`R_SUBI` immediates become
  one `addi` instead of `li t3 + add/sub`; `R_ADDI`/`R_SUBI` 0 become moves,
  `R_MULI` by 0/1/-1/power-of-two becomes one instruction, and immediate
  branches against 0 compare with `x0` directly.  `R_DIV`/`R_MOD` skip their
  divide-by-zero guard when the divisor is a preceding non-zero `R_CONST` or a
  non-zero constant hoisted into an enclosing loop preheader and never rewritten
  in the loop, and loop-body constant divisors use the reciprocal machinery
  above (reading a live hoisted divisor register instead of rematerialising
  it); internal calls use a single `jal` (the
  image fits the ±1 MiB range) instead of `auipc+jalr`; and a final `R_RET`
  falls through into the epilogue.  All backends also save only the callee-saved
  registers a function actually uses: RV32 drops unused `sw`/`lw` prologue
  entries, while Thumb pushes/pops a subset (using the 16-bit form when only
  `r4..r7` are live).  This cuts `bigir`/`hugeir` native text by about 26–40%.
- **Thumb-2 backend.**  RIR 0..7 live in callee-saved `r4..r10` and `r12`
  (`r11` holds `data_g`; helpers preserve `r12`).  Operands and destinations
  use those registers directly, immediates fold into add/sub/compare forms,
  and global/array accesses use `r11` or scaled-index `ldr`/`str` instead of
  repeated PC-relative address materialisation.  It shares the canonical-loop
  bounds-check elision, rotates simple `for` loops to bottom-tested form with
  inner loops preferred, aligns function entries and loop headers to 4 bytes,
  sizes 8-byte-aligned frames only for touched stack slots/spills, returns
  simple argument guards from `r0` before the prologue, and fuses simple
  single-argument producers, final return producers, call-result consumers and
  `LOADA`+consumer pairs.  A hoisted-magic constant `%` feeding an immediate
  `ADD` uses `add + mls` to fold the quotient multiply/subtract into the
  accumulation.  For scratch-safe arithmetic loops, constant
  reciprocal magic and the divisor are hoisted to `r0`/`r1`, while `csc`'s
  2x/4x loop unroll cuts the per-iteration compare/branch overhead on both
  backends.
- **Global addressing and bounds checks.**  RV32 reserves `tp` as the fixed
  `data_g` base instead of materialising it at every access, and reaches the
  arena, argument buffer, stat buffer and argc slot via fixed `tp`-relative
  offsets when they fit one `addi`; small global/field byte offsets fold
  directly into `lw`/`sw` immediates.  For canonical
  `for (i = 0; i < len; i = i + 1)` loops after bound hoisting (no external
  entry, no rewrite of `i`/bound), matching `LOADA`/`STOREA` accesses omit the
  per-access unsigned bounds check.  Simple loops with matching array accesses
  also keep `tp + i*4` in scratch `t4`, turning each access into a direct
  `lw`/`sw offset(t4)` instead of recomputing the index address.  If such a
  loop is branch-free, its bound is a positive constant matching every array
  length, and the index is dead after the loop, the header compares `t4`
  against an end pointer held in the now-unused index register and the index
  increment is dropped (five instructions per iteration become four for the
  loop body/back-edge).
- **Float.**  Q16.16 only: `smull` for multiply, a 16-step shift/subtract loop
  for divide.  `print(float)` prints up to four decimals with trailing zeros
  removed; `printf("%.Nf")` keeps exactly N digits.

With `csc`'s unreachable-tail cleanup, RV32 near-branch relaxation, register
argument passing, prologue trimming and fused call/return producers,
`benchloop` native text is 368 B (was 388 B) and `benchfib` is 404 B (was
516 B); the hoisted loop condition executes one `bge` per iteration instead of
`blt` + `j`, `fib` passes its argument in `a0` instead of `data_argbuf`, its
base guard returns before the prologue, and its recursive tail produces the
result directly in `a0`.  A same-board ESP32-C3 A/B measured `benchloop`
458 -> 327 ms; recursive `fib(24)` is now 18 ms (host-built images, same board
session).  On TinyOS `bench/bench.c` on the same C3 the four kernels measured
`fib` 18, `loop` 15-16, `array` 32 and `div` 17 ms at that point; the
`bench.c` native image is 1,844 B (the C3 figures above predate the
loop-unroll pass).  On RP2350 (Raspberry Pi Pico 2, 150 MHz), the current
calibrated means from `bench/bench.c` (7 runs, all four checksums verified;
device timebases calibrated against the host wall clock to within 0.06%) are:

| kernel | M33 Thumb-2 `rcc` | M33 `clang -O2` | Hazard3 RV32 `rcc` | Hazard3 `clang -O2` |
|---|---:|---:|---:|---:|
| `fib(24)` | 15.0 | 13.0 | 14.6 | 14.6 |
| `loop` (300,000) | 13.0 | 9.0 | 10.7 | 15.3 |
| `array` (256x1000x2) | 16.6 | 9.7 | 16.1 | 15.3 |
| `div` (200,000 `% 7`) | 10.0 | 33.0 | 9.9 | 20.3 |

TinyGo 0.42 (`-target=pico2`, default `-opt=z`) measured
12.0 / 14.0 / 24.0 / 18.0 ms on M33 and 11.0 / 8.0 / 7.0 / 26.0 ms with
`-opt=2`.  MicroPython 1.29.0 measured 1096.9 / 1219.9 / 2014.7 / 695.0 ms
bytecode and 634.8 / 530.1 / 1148.5 / 367.3 ms with `@micropython.native`
on M33.  The full bilingual comparison and time-base calibration method are
in the repository README.  The Thumb-2 backend started at
37 / 43-44 / 111 / 43-44 ms before this optimization sequence.

## Limits

| Limit | Host | Board (`__riscv` / `__arm__`) |
|---|---:|---:|
| RIR8 image (`RIR_MAX`) | 1 MiB | 1 MiB |
| IR instructions (`PC_MAX`) | 65,536 | 8,192 |
| Labels (`LABEL_MAX`) | 131,072 | 16,384 |
| Text (`TEXT_MAX`) | 1 MiB | 128 KiB |
| Functions (`FUNC_MAX`) | 1,024 | 1,024 |
| String pool (`RCC_STR_MAX`) | 4,096 B | 4,096 B |
| Arena (`RCC_ARENA_MAX`) | 2,048 B | 2,048 B |
| Window (ESP32-C3 / rv32) | — | 128 KiB |

`rcc` compiles native code, so its output is not capped by `rvm`'s fixed
global/string/arena/frame windows: input-side string/arena/function buffers
are deliberately larger than `rvm`'s (4 KiB strings, 2 KiB arena, 1024
functions), globals are not capped, and frame size follows the spill slots the
program uses.  The board compiler's own instruction/label tables still have to
fit its C3 window, which is why the board `PC_MAX`/`LABEL_MAX` are smaller than
the host's.

The RIR8 input is **not** held in memory: 8-byte records are read through a
4 KiB sliding block with a one-record decode cache, and the u16 function table,
string pool and arena are each copied once.  RIR8 branch targets are converted
from PC-relative to absolute during decode.  If the image uses the `argc`/
`argv` natives, `rcc` reserves `16 * 4 + 256 = 320` extra bytes at the end of
the arena for an argv offset table and argument strings.  Every backend (RV32,
Thumb-2 and Thumb-1) fills that table at startup from the TinyOS initial stack,
so the IR program sees ordinary arena string offsets.  The board label/PC
tables are kept narrow: pass-2 `label_seen`/`label_used` are bitsets (2 KiB
each instead of 16 KiB bytes), `pc_label` and label references are signed
16-bit indices, and function PC/order/argc tables are 16-bit; `label_off` stays
32-bit because board text can reach 128 KiB.  On the board `rcc.o` is now about
`.text 26.6 KiB`, `.data 12`, `.bss 110,872 B` (up from 67,800 B for the
8192-IR/16384-label tables, still well below the old 102,612 B at 4096/8192;
the roughly 127 KiB span rounds to a 128 KiB window) with `PC_MAX=8192`/
`LABEL_MAX=16384`.

Capacity note: labels cost about 1.45 per IR instruction because `%` and
`/` need sign fixups.  A program over a limit stops with a named diagnostic
(`pc out of range`, `too many labels`, `text overflow`, `cannot read input`).

## Supported IR

Every RIR8 opcode and both normal (4 × signed 12-bit) and wide records are
implemented on all backends (constants, arithmetic, comparisons, branches,
calls/recursion, globals, arrays with bounds, `LOADD/STORED`, byte strings,
Q16.16 float, print family, native syscalls, and the `argc`/`argv` natives on
all backends).  Unsupported future opcodes stop with
`rcc: thumb2: NN not implemented yet` rather than emitting wrong code.

## Runtime helpers

`rcc` emits only the helper groups an image actually uses.  The scan walks
the RIR opcodes and selects:

| group | selected by |
|---|---|
| bounds/panic | `BOUNDS`, `LOADA`, `STOREA`, `STOREA_I`, `LOADB`, `STOREB` |
| integer printing | `PRINT`, `PRINTV`, and float printing |
| string printing | `PRINTSTR` |
| string length/compare/copy/cat | `STRLEN`, `STRCMP`, `STRCPY`, `STRCAT` |
| `atoi` | `ATOI` |
| float mul/div/print | `FMUL`, `FDIV`, `PRINTFIX`, `PRINTFIXV`, `PRINTFIXN` |
| capture | the `capture` native |

Dependencies are folded in (a string compare pulls in the length helper,
float printing pulls in the integer printer).  A helper that is called but
never bound is a compile error, so a missing dependency fails the build
instead of jumping to a stale pass-1 offset.

Effect on the `.tos` envelope, all three native backends, the same 44 test
programs:

| backend | before | after |
|---|---:|---:|
| RV32 | 236,029 | 144,425 (61.2%) |
| Thumb-2 | 284,425 | 180,435 (63.4%) |
| Thumb-1 | 225,635 | 142,623 (63.2%) |

Small programs gain the most because the fixed runtime was most of their image:

| case | before | after |
|---|---:|---:|
| `hello` (RV32) | 3,595 | 527 |
| `hello` (Thumb-2) | 3,113 | 447 |
| `hello` (Thumb-1) | 2,599 | 415 |
| `arith` (RV32) | 3,017 | 817 |
| `str` (Thumb-2) | 5,619 | 4,366 |

The largest images are dominated by their own code (87.7% for `bigir`).

## Testing

Host build (output can be inspected without a target):

```sh
gcc -std=gnu11 -O2 -I include -DRCC_ARCH_RV32 src/rcc/rcc.c -o build/rcc
gcc -std=gnu11 -O2 -I include -DRCC_ARCH_THUMB2 src/rcc/rcc.c -o build/rcc-arm
# ARMv6-M (RP2040):
gcc -std=gnu11 -O2 -I include -DRCC_ARCH_THUMB1 src/rcc/rcc.c -o build/rcc-m0
```

`tools/test.py` builds the host `rcc` backends and runs every golden case
twice: once through `rvm` and once as native RV32 code
(`PASS name (+native, ELF OK)`).  It matches the expected output substrings
from both sides, then validates the `.tos` envelope with
`tools/check_tos.py`: the LZ4TOS header, the stored-LZ4 literal length, and an
ELF32 `ET_DYN` with the expected `e_machine`, `e_entry = 0` and at least one
`PT_LOAD`.  It also compiles every case (including `args`/`args2`) through the
Thumb-2 and Thumb-1 backends and validates their ARM ELF headers; those stop at
build + ELF validation because the host test does not execute ARM code.
Deeper inspection (program headers, and the `exec()` window derived from the PT_NOTE
stack hint) uses TinyOS `scripts/elfwin.py`.  Board-side verification stages
the `.tos` under `files.local/bin/` in TinyOS, builds with
`configs/rv32-rir.conf` or `configs/arm-rir.conf`, and runs `tostest smoke`.
The native output must equal `rvm`'s output for the same image, minus the
summary line.  See TinyOS `docs/TESTING.md` §4.4/4.5 for the full procedure.

## Port

TinyOS keeps a pinned copy:

```text
user/rcc/rcc.c       src/rcc/rcc.c
user/rcc/rv32.inc    src/rcc/rv32.inc
user/rcc/thumb2.inc  src/rcc/thumb2.inc
```

`Copy-Item` preserves the source timestamp, and the TinyOS build only
recompiles a newer source: touch the destination after copying or the image
keeps the previous backend.  See `port/tinyos/README.md`.
