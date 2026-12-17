# RIR8: 8-byte instruction records

Status: `main` branch.  `csc` emits 8-byte records by default, `rvm` is an
RIR8-only interpreter, and `rcc` reads the same RIR8 images for native code;
there is no compile-time compatibility switch.  The previous 20-byte RIR2
toolchain is preserved on branch `rir2`.

```text
source.c --csc--> RIR8 image --rvm--> run
rvm image [args...]               # direct execution: program output only
rvm -r reps image                 # benchmark: summary line
python tools/test.py              # 49 golden cases through RIR8 + rvm/rcc
```

## Roadmap implemented

1. **Normal fast layout + wide escape**: every record first tries four signed
   12-bit fields (`w0 = op | a<<8 | b<<20`, `w1 = c | d<<12`).  Bit 7 of the
   opcode byte is a wide-escape flag used only when an operand overflows the
   normal range; `NATIVE/NATIVER/NATIVEC` now stay in the normal layout
   (including their `-1` register sentinel).  Branch targets are PC-relative
   to the next instruction in `[-2048, 2047]` (one function is `<= IR_MAX`),
   so all branches also take the normal layout.
2. **32-bit decode only**: normal records use branch-free shift/sign-extension;
   the rare wide forms (32-bit immediates, 16-bit array lengths, `BOUNDS`) use
   two-word bit extraction (`rir8_get_bits`) rather than 64-bit shifts, so
   RV32 does not pay long-long helpers in the decoder.
3. **Decoded chunk cache + stack page cache**: two 128-instruction decoded
   `RIR` slots (`2 x 129 x 20 B = 5,160 B`, including one `R_REFILL`
   sentinel per slot) are filled on demand; 128 covers a whole generated
   function, so call/return sweeps reuse chunks instead of re-decoding every
   32 instructions.  The packed 8-byte page cache stays `2 x 256 x 8 B =
   4 KiB` on the board, but lives in `main`'s existing 8 KiB stack frame
   (`rvm.su` reports a 4,240-byte main frame) instead of window BSS.  Decoded
   `RIR` records keep five 32-bit fields (20 B) so operands need no per-step
   sign extension, and the initial arena copy is re-read from the image on
   `reps > 1` instead of kept in RAM.  `map_chunk()` fills a slot and drops
   the refill sentinel after the last instruction.  The hot loop keeps only
   `ip`; `map_chunk()` precomputes each in-chunk branch target's byte offset
   in a branch field, and branches that leave the chunk share a slow path
   that reconstructs `pc`.  A decode-time fusion pass also folds common
   sequences (`JGE` + `ADD+INC+JMP` loop tail, `INC+JMP`, `ADD+INC+JMP`,
   `ARG/CALL` and small `DEC`/`SUBI` prefixes into `CALL`, `ADD+RET`, and
   `JGE_I+RET` base cases) while leaving the original records in place so
   branches targeting an interior instruction still work.  The fused
   `JGE` loop tail keeps the compare registers raw and packs the ADD/INC
   operands and target offset into the other record fields so the hot handler
   needs no extra tail-record loads and minimal unpacking.
   Same-chunk returns pack the caller chunk base, byte offset and destination
   register into `frame_ret` and resume without a division; cross-chunk
   returns fall back to `retarget`.  CALL/RET no longer maintain a spill
   pointer per call; regs and spills live in separate frame subarrays so
   `CALL/RET` index registers with one shift and `LOADL/STOREL` index spills
   with another.  The C3 ELF span is 32,572 bytes (about 196 B headroom under
   the 32 KiB window), rounded by the 4 KiB grain to a **32 KiB** task window;
   the earlier 16-byte decoded `RIR` build fit in 28 KiB, while the 20-byte
   fields trade that extra window for cheaper decode/dispatch work.
4. **32-byte aligned header**: header is padded to 32 bytes so the 8-byte
   record stream and page reads (`32 + base*8`) are 8/32-byte aligned for
   flash/DMA-friendly I/O.
5. **Compact function table**: function entry PCs are 16-bit (`2 B`/function,
   validated against `nir`), halving the image table and rvm's `func_pc[]`;
   `page_tag[]` is `int16_t`.
6. **Relaxed capacity limits**: the interpreter now keeps 1024 global words,
   2048 string-pool bytes, 1024 arena bytes, 512 functions, 32 spill slots
   and 44 call frames (up from 512 / 1024 / 512 / 256 / 16 / 32).  `csc`
   raises its shared global/string/arena ceilings to match and its board
   `VREG_MAX` to 96 so a 30-local function can still be compiled on the C3.
   The 65,536-instruction program cap is unchanged: RIR8 stores function
   entry PCs as u16, and code is paged from the image anyway.
7. **`rcc` on RIR8**: the native compiler now reads the 32-byte RIR8 header
   and 8-byte records (`rir8_unpack`), converts PC-relative branch targets to
   the absolute PCs the backends use, and reads the compact u16 function
   table.  Its input-side ceilings are intentionally larger than `rvm`'s
   (4096 B strings, 2048 B arena, 1024 functions, uncapped globals and
   dynamically sized spill frames; host 65,536 IR / 1 MiB text, board 8,192 IR
   / 128 KiB text / 128 KiB compiler window).  `tools/test.py` runs all 49
   cases through `rcc` and validates the native `.tos` envelopes again.
8. **Command-line arguments**: `rvm` options must precede the image; all
   arguments after the image belong to the IR program (`argv[0]` is the image
   path).  IR programs can use either standard `int main(int argc, char **argv)`
   (`char *argv[]` also accepted) or the `argc()` / `argv(i)` natives from a
   zero-argument `main`.  `argv` values are ordinary string values, so
   `strcmp`, `printf`, `strlen`, `strlcpy`/`strlcat`, `atoi` and path natives
   such as `open`/`isdir`/`run` accept them.  `rvm` copies an argument into
   the arena tail on demand; `rcc` reserves a 320-byte arena tail when the
   image uses the argv natives and copies arguments at startup on all three
   backends (RV32, Thumb-2 and Thumb-1).  `rvm` and the host/RV32 paths are
   covered by `tests/args.c` and `tests/args2.c`.

## Encoding

Header (32 bytes, same fields as RIR2 plus 4-byte alignment padding):

| offset | field | meaning |
|---:|---|---|
| 0 | magic | `"RIR8"` |
| 4 | nir | total instruction records |
| 8 | gsize | global data words |
| 12 | entry | entry instruction (main) |
| 16 | nfuncs | function table entries |
| 20 | strsize | string pool bytes |
| 24 | dsize | mutable string-arena bytes |
| 28 | pad | zero |

Layout: 32-byte header, `nir * 8` records, `nfuncs * 2` little-endian u16
entry PCs, `strsize` string bytes, `dsize` arena bytes.

Wide forms (`bit7 = 1`) exist only for:

| op | layout |
|---|---|
| `CONST` | `a`=32-bit value (signed), `d`=5-bit dst |
| `ADDI/SUBI/MULI` | `a`=5-bit src, `b`=32-bit imm, `d`=5-bit dst |
| `JLT_I..JNE_I` | `a`=5-bit src, `b`=32-bit imm, `c`=signed 12-bit rel target |
| `LOADA` | `a`=12-bit offset, `b`=5-bit index, `c`=16-bit len, `d`=5-bit dst |
| `STOREA` | `a`=12-bit offset, `b`=5-bit index, `c`=5-bit value, `d`=16-bit len |
| `STOREA_I` | `a`=12-bit offset, `b`=5-bit index, `c`=signed 16-bit imm, `d`=16-bit len |
| `BOUNDS` | `a`=5-bit index, `b`=16-bit len |

Any opcode whose operands all fit signed 12 bits uses the normal layout even
if it has a wide form, so common small constants, loop increments and small
arrays stay on the fast path.  `STOREA_I` values outside signed 16 bits are
lowered by `csc` to `CONST + STOREA`.

## Measurements (host, `gcc -O2 -fwrapv`)

Image sizes after the 32-byte header/u16 function table:

| case | RIR2 (main) | RIR8 | ratio |
|---|---:|---:|---:|
| `arith` | 532 | 218 | 41.0% |
| `fib24` | 396 | 148 | 37.4% |
| `bloop3` | 232 | 106 | 45.7% |
| `bigir` | 28,864 | 11,114 | 38.5% |
| `hugeir` | 59,112 | 23,182 | 39.2% |

Runtime speed is now at or slightly better than main RIR2 on these tests
because the decoded chunk cache removes per-instruction unpacking, while page
faults read 8B records instead of 20B:

| case | main RIR2 `rvm` | RIR8 `rvm` |
|---|---:|---:|
| `fib24` x50 | 120 ms | 110 ms |
| `bloop3` x20 | 155 ms | 145 ms |
| `hugeir` x5 | ~0 ms | ~0 ms |

Host object size of the pure RIR8 `rvm` (`gcc -O2 -fwrapv`): `.text 10,256`,
`.data 16`, `.bss 22,528` (the BSS includes the 5,160-byte decoded windows
and the raised global/frame tables; the host page cache is on the stack).

Board target size (`size` on TinyOS `build/user/rvm/rvm.o` for
`esp32c3-rir.conf`, `-O2` via `user/rvm/opt`; RIR2 row from the earlier board
estimate):

| | main RIR2 `rvm` | RIR8 `rvm` |
|---|---:|---:|
| `.text` | — | 8,616 B |
| `.data` | — | 4 B |
| board `.bss` | ~19.8 KB | **22,124 B (~21.6 KiB)** |
| stack | 8 KiB | 8 KiB |
| BSS + stack / instance | ~28 KB | **~29.6 KiB** |
| task data window | ~28 KiB | **32 KiB** |

The C3 ELF image span is 32,572 bytes, rounded by the 4 KiB grain to a
**32 KiB** task window; the stack is a separate 8 KiB region.  `rvm.su` puts
the `main` frame at 4,240 bytes (the stack page cache is the bulk of it), well
inside the declared 8 KiB stack.

`python tools/test.py` passes all 49 deterministic cases with matching output
(including `bigarray` with 600 globals, `spillover` with 30 locals, and
`deep40` with 41 call frames), and runs the same cases through `rcc` to native
ELF/LZ4TOS with `check_tos` validation.  On the C3, board `csc -> rcc` native
round-trips were verified for `/tests/cover.c`, `bigarray`, `spillover` and
`deep40`, plus the host-built 2886-IR `hugeir` image (15,656 B native text,
2979 labels, output `1536`).  The command-line tests `args`/`args2` were run
end-to-end through RV32 QEMU (`csc -> rvm` and `csc -> rcc -> native` with
`-l foo`), matching `argc=3`, each argument and the `-l` result; the Thumb-1
and Thumb-2 native outputs for both argv forms were checked against `rvm` for
the same argument vector.

## Board measurements (RP2350, 150 MHz)

Current `main` calibrated means from `bench/bench.c` (7 runs, all four
checksums verified; device timebases calibrated against the host wall clock
to within 0.06%):

| kernel | M33 `rvm` | M33 Thumb-2 `rcc` | Hazard3 `rvm` | Hazard3 RV32 `rcc` |
|---|---:|---:|---:|---:|
| `fib(24)` | 167.3 | 15.0 | 166.9 | 14.6 |
| `loop` (300,000) | 187.6 | 13.0 | 188.3 | 10.7 |
| `array` (256x1000x2) | 378.7 | 16.6 | 387.0 | 16.1 |
| `div` (200,000 `% 7`) | 133.3 | 10.0 | 151.0 | 9.9 |

For context on the same board, `clang -O2` measured 13.0 / 9.0 / 9.7 / 33.0 ms
on M33 and 14.6 / 15.3 / 15.3 / 20.3 ms on RV32; TinyGo 0.42 default
`-opt=z` measured 12.0 / 14.0 / 24.0 / 18.0 ms on M33 (`-opt=2`:
11.0 / 8.0 / 7.0 / 26.0 ms); MicroPython 1.29.0 measured
1096.9 / 1219.9 / 2014.7 / 695.0 ms bytecode and 634.8 / 530.1 / 1148.5 /
367.3 ms with `@micropython.native` on M33.  The full bilingual comparison
and calibration notes are in the repository README.

## Historical ESP32-C3 measurements (`esp32c3-rir.conf`)

These earlier C3 measurements are retained as historical context; they were
not re-run for the current RP2350 comparison.  They were taken on the board
with host-compiled images sent by `tosput`; `rvm` is built at `-O2`
(`user/rvm/opt`).  Each row uses `rvm -r <reps> <image>`
(160 MHz, 1 ms `uptime()` resolution); times are the board's `exec_ms`, with
per-rep in parentheses.

| case | `335cb8e` dispatch cleanup | later C3 build |
|---|---:|---:|
| recursive `fib(24)` | 306 ms | 205 ms (~33% faster) |
| 10,000,000-iteration `benchloop` | 9529 ms | 4256 ms (~55% faster) |

The later build's `fib(24)` and `benchloop` runs both report
`page_miss=1 chunk_miss=1`.  A same-board re-measure of `335cb8e` gave
311 ms and 9690 ms per rep; that build removes the per-instruction
`pc++` and opcode-range branch, precomputes in-chunk branch offsets, folds
hot loop/call/return sequences into single decoded records, and resumes
same-chunk returns from packed chunk-offset return addresses.  The recursive
base-case `JGE_I+RET` pair is also fused, the hot `JGE + ADD+INC+JMP` loop
tail runs as one decoded instruction with field-packed operands and raw
compare registers, CALL/RET no longer maintain a spill pointer unless
`LOADL/STOREL` actually appears, and the frame arrays split regs/spills so
frame indexing is a single shift.  The board also matched host output on
`fib24` (205 ms), `bloop3` (427 ms), `bigir` (9 ms, `page_miss=12
chunk_miss=27`) and `hugeir` (14 ms, `page_miss=17 chunk_miss=35`), covering
cross-chunk branches, calls and refills.  The
decoded-chunk cache still kept large multi-page cases about 4x faster than
mainline RIR2, and the 20-byte decoded `RIR` layout is why the window is now
32 KiB instead of the earlier 28 KiB; only about 196 bytes remain before the
next 4 KiB window step.  A board build also caught a target-only issue: the
encoder's wide width check used 64-bit shifts, which pulled in
`__ashldi3`/`__lshrdi3` on RV32; `rir8_fits` is now pure 32-bit arithmetic so
TinyOS links it with no libgcc helpers.

## Limits

| Resource | Old | Current |
|---|---:|---:|
| Instructions (whole program) | 65,536 | 65,536 (paged) |
| Global words | 512 | **1024** |
| String pool | 1024 B | **2048 B** |
| Mutable arena | 512 B | **1024 B** |
| Functions | 256 | **512** |
| Spill slots per frame | 16 | **32** |
| Call frames (main + nested calls) | 32 | **44** |

After the decode/fusion dispatch cleanup the board C3 `rvm.o` has
`22,124` bytes of `.bss` and a 32,572-byte ELF span (rounding to the 32 KiB
window), versus `21,104` bytes of `.bss` and a 28,608-byte span (28 KiB
window) in the earlier 16-byte decoded-`RIR` build.  `deep40` still passes
with 41 nested call frames, and on-board `csc` compiled and `rvm` ran the new
`bigarray`/`spillover` cases.  Exceeding a ceiling still reports the named
limit (`rvm: global words 1100 exceeds rvm limit 1024`) instead of truncating.

## CLI and direct execution

```text
rvm image [args...]       # direct run: program output only, args go to argv[]
rvm -s image [args...]    # program output + summary line
rvm -r reps image [args...] # repetitions: summary line, output quiet for reps > 1
rvm -q image [args...]    # quiet program output
rvm -- image [args...]    # `--` ends option parsing
```

Only arguments after the image path (and after any `--`) are handed to the IR
program; filename suffixes are still never checked.  For example
`rvm ls.r8 -l` runs the IR program with `argc == 2`, `argv[0] == "ls.r8"` and
`argv[1] == "-l"`.  A kernel/exec handler can redirect RIR8 images to
`/bin/rvm <image> <original args...>` without changing the user's argv.
`tools/test.py` checks that direct runs contain no summary markers and that
`-s` appends the summary after identical output.

In IR source, either standard signature works:

```c
int main(int argc, char **argv) {
    if (argc > 1 && strcmp(argv[1], "-l") == 0) {
        /* long listing */
    }
}
```

or from a zero-argument `main`: `argc()` and `argv(i)`.  `char *argv[]` is
accepted as an alias for `char **argv`.

## Diagnostics on the summary line

In `-s`/benchmark mode, `rvm` appends packed-page and decoded-chunk miss
counters to its summary:

```text
result=66 ir=2886 reps=1 exec_ms=0 page_miss=13 chunk_miss=34
```

- `page_miss` counts packed 8-byte page loads into the stack page cache;
- `chunk_miss` counts 128-instruction decoded-window fills.

Small single-chunk programs show `page_miss=1 chunk_miss=1` (`bloop3` 9 IR,
`fib24` 14 IR); `bigir` (1378 IR, 6 pages) reports `page_miss=6
chunk_miss=20`, and `hugeir` (2886 IR, 12 pages, plus call/return traffic)
reports `page_miss=13 chunk_miss=34` on the host 8-slot page cache.  These
counters are the board-side diagnostic for deciding whether CPU-bound time is
dominated by page loads or chunk re-decodes (and whether `DCHUNK`/slot count
needs tuning).
