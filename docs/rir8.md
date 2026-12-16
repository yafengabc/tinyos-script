# RIR8: 8-byte instruction records

Status: `main` branch.  `csc` emits 8-byte records by default, `rvm` is an
RIR8-only interpreter, and `rcc` reads the same RIR8 images for native code;
there is no compile-time compatibility switch.  The previous 20-byte RIR2
toolchain is preserved on branch `rir2`.

```text
source.c --csc--> RIR8 image --rvm--> run
rvm image [args...]               # direct execution: program output only
rvm -r reps image                 # benchmark: summary line
python tools/test.py              # 48 golden cases through RIR8 + rvm/rcc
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
   `RIR` slots (`2 x 128 x 16B = 4 KiB`) are filled on demand; 128 covers a
   whole generated function, so call/return sweeps reuse chunks instead of
   re-decoding every 32 instructions.  The packed 8-byte page cache stays
   `2 x 256 x 8B = 4 KiB` on the board, but lives in `main`'s existing 8 KiB
   stack frame (`rvm.su` reports a 4,224-byte main frame) instead of window
   BSS.  `RIR` packs c/d as 16-bit fields (with explicit uint16_t casts for
   LOADA/STOREA lengths), cutting the decoded cache by 1 KiB; the initial
   arena copy is re-read from the image on `reps > 1` instead of kept in RAM.
   The dispatch loop keeps the active chunk pointer/range and checks
   `[dcur_lo, dcur_hi)` like RIR2's page check; a chunk miss is resolved
   through the two-slot lookup in `map_chunk()`.  Together this moved the C3
   window from 36 KiB back down to **28 KiB** while keeping the decoded-chunk
   hit rate (`bigir`/`hugeir` ~27/~35 chunk misses per pass, vs ~73/~121 with
   32-instruction chunks).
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
   / 128 KiB text / 128 KiB compiler window).  `tools/test.py` runs all 48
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
| `arith` | 532 | 234 | 44.0% |
| `fib24` | 396 | 180 | 45.5% |
| `bloop3` | 232 | 114 | 49.1% |
| `bigir` | 28,864 | 11,578 | 40.1% |
| `hugeir` | 59,112 | 23,678 | 40.1% |

Runtime speed is now at or slightly better than main RIR2 on these tests
because the decoded chunk cache removes per-instruction unpacking, while page
faults read 8B records instead of 20B:

| case | main RIR2 `rvm` | RIR8 `rvm` |
|---|---:|---:|
| `fib24` x50 | 120 ms | 110 ms |
| `bloop3` x20 | 155 ms | 145 ms |
| `hugeir` x5 | ~0 ms | ~0 ms |

Host object size of the pure RIR8 `rvm`: `.text 9,160`, `.data 16`,
`.bss 21,536` (the BSS includes the 4 KiB decoded windows and the raised
global/frame tables; the host page cache is on the stack).

Board target size (`size` on TinyOS `build/user/rvm/rvm.o` for
`esp32c3-rir.conf`, `-Oz`; RIR2 row from the earlier board estimate):

| | main RIR2 `rvm` | RIR8 `rvm` |
|---|---:|---:|
| `.text` | — | 7,035 B |
| `.data` | — | 4 B |
| board `.bss` | ~19.8 KB | **21,104 B (~20.6 KiB)** |
| stack | 8 KiB | 8 KiB |
| BSS + stack / instance | ~28 KB | **~28.6 KiB** |
| task data window | ~28 KiB | **28 KiB** |

The C3 ELF image span is 28,608 bytes, rounded by the 4 KiB grain to a
**28 KiB** task window; the stack is a separate 8 KiB region.  `rvm.su` puts
the `main` frame at 4,224 bytes (the stack page cache is the bulk of it), well
inside the declared 8 KiB stack.

`python tools/test.py` passes all 48 deterministic cases with matching output
(including `bigarray` with 600 globals, `spillover` with 30 locals, and
`deep40` with 41 call frames), and runs the same cases through `rcc` to native
ELF/LZ4TOS with `check_tos` validation.  On the C3, board `csc -> rcc` native
round-trips were verified for `/tests/cover.c`, `bigarray`, `spillover` and
`deep40`, plus the host-built 2948-IR `hugeir` image (18,868 B native text,
3041 labels, output `1536`).  The command-line tests `args`/`args2` were run
end-to-end through RV32 QEMU (`csc -> rvm` and `csc -> rcc -> native` with
`-l foo`), matching `argc=3`, each argument and the `-l` result; the Thumb-1
and Thumb-2 native outputs for both argv forms were checked against `rvm` for
the same argument vector.

## Board measurements (ESP32-C3, `esp32c3-rir.conf`)

Measured on the board at COM12 with host-compiled images sent by `tosput`.
Each row uses `rvm -r <reps> <image>` (160 MHz, 1 ms `uptime()` resolution);
times are the board's `exec_ms`, with per-rep in parentheses.

After the memory-diet build (16-byte `RIR`, stack page cache, 28 KiB window):

| case | main RIR2 `rvm` | RIR8 `rvm` | speed ratio |
|---|---:|---:|---:|
| `bloop3` x1 / x5 | 1442 ms / 7203 ms (1441/rep) | 1546 ms / 7727 ms (1545/rep) | 0.93x |
| `fib24` x1 / x5 | 368 ms / 1836 ms (367/rep) | 392 ms / 1956 ms (391/rep) | 0.94x |
| `bigir` x1 / x20 | 43 ms / 825 ms (41.3/rep) | 10 ms / 186 ms (9.3/rep) | **4.3-4.4x** |
| `hugeir` x1 / x20 | 68 ms / 1327 ms (66.4/rep) | 15 ms / 339 ms (17.0/rep) | **4.0-4.5x** |

RIR8 miss counters on the same runs (`page_miss` / `chunk_miss`):

| case | x1 | x5 or x20 |
|---|---:|---:|
| `bloop3` | 1 / 1 | 1 / 1 (x5) |
| `fib24` | 1 / 1 | 1 / 1 (x5) |
| `bigir` | 12 / 27 | 261 / 511 (x20) |
| `hugeir` | 17 / 35 | 421 / 690 (x20) |

On the board's 2-slot page cache, `bigir`/`hugeir` refill pages on every
call/return sweep; the earlier 32-instruction chunk build re-decoded ~72/~121
chunks per repeated pass and was 20-30% slower than RIR2 on the loop cases.
The 128-instruction window keeps the large multi-page cases about 4x faster
than mainline RIR2.  The 16-byte `RIR` layout costs roughly 5-7% on the tight
loop cases compared with the old 20-byte `RIR` build, but saves 1 KiB of
decoded cache and lets the window drop from 36 KiB to 28 KiB; big-program
timings are back within ~1-2% of the pre-diet build.  A board build also
caught a target-only issue: the encoder's wide width check used 64-bit
shifts, which pulled in `__ashldi3`/`__lshrdi3` on RV32; `rir8_fits` is now
pure 32-bit arithmetic so TinyOS links it with no libgcc helpers.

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

After the memory diet the board C3 `rvm.o` has `21,104` bytes of `.bss` and
a 28,608-byte span (rounding to the 28 KiB window), versus `28,160` bytes /
36 KiB window before the diet.  `deep40` still passes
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
result=66 ir=2948 reps=1 exec_ms=0 page_miss=13 chunk_miss=35
```

- `page_miss` counts packed 8-byte page loads into the stack page cache;
- `chunk_miss` counts 128-instruction decoded-window fills.

Small single-chunk programs show `page_miss=1 chunk_miss=1` (`bloop3` 10 IR,
`fib24` 18 IR); `bigir` (1436 IR, 6 pages) reports `page_miss=6
chunk_miss=27`, and `hugeir` (2948 IR, 12 pages, plus call/return traffic)
reports `page_miss=13 chunk_miss=35` on the host 8-slot page cache.  These
counters are the board-side diagnostic for deciding whether CPU-bound time is
dominated by page loads or chunk re-decodes (and whether `DCHUNK`/slot count
needs tuning).
