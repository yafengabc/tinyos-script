# RIR8: 8-byte instruction records (pure RIR8 branch)

Status: experiment branch `rir8`.  This branch's `csc` emits 8-byte records by
default and its `rvm` is an RIR8-only interpreter; there is no compile-time
compatibility switch.  The 20-byte RIR2 toolchain (and `rcc` native backend)
lives on `main`, so switch branches to build/run that format.

```text
source.c --csc--> RIR8 image --rvm--> run
python tools/test.py             # 46 golden cases through RIR8 + rvm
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
3. **Decoded chunk cache**: the page cache still stores packed 8-byte
   records (`2 x 256 x 8B = 4 KiB` on the board); two 128-instruction decoded
   `RIR` slots (`2 x 128 x 20B = 5 KiB`) are filled on demand.  128 covers a
   whole generated function, so call/return sweeps reuse chunks instead of
   re-decoding every 32 instructions.  The dispatch loop keeps the active
   chunk pointer/range and checks `[dcur_lo, dcur_hi)` like RIR2's page
   check; a chunk miss is resolved through the two-slot lookup in
   `map_chunk()`.  This cut board `bigir`/`hugeir` chunk misses from ~73/~121
   per pass to ~26/~35, and the loop bench (`bloop3`/`fib24`) from ~20-30%
   behind RIR2 to parity.
4. **32-byte aligned header**: header is padded to 32 bytes so the 8-byte
   record stream and page reads (`32 + base*8`) are 8/32-byte aligned for
   flash/DMA-friendly I/O.
5. **Compact function table**: function entry PCs are 16-bit (`2 B`/function,
   validated against `nir`), halving the image table and rvm's `func_pc[]`;
   `page_tag[]` is `int16_t`.
6. **Relaxed capacity limits**: the interpreter now keeps 1024 global words,
   2048 string-pool bytes, 1024 arena bytes (plus the initial copy), 512
   functions, 32 spill slots and 48 call frames (up from 512 / 1024 / 512 /
   256 / 16 / 32).  `csc` raises its shared global/string/arena ceilings to
   match and its board `VREG_MAX` to 96 so a 30-local function can still be
   compiled on the C3.  The 65,536-instruction program cap is unchanged: RIR8
   stores function entry PCs as u16, and code is paged from the image anyway.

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

Host object size of the pure RIR8 `rvm`: `.text 8,744`, `.data 16`,
`.bss 40,864` (the BSS includes the 5 KiB decoded windows, the 8×256×8B host
page cache and the raised global/frame tables).

Board target size (`size` on TinyOS `build/user/rvm/rvm.o` for
`esp32c3-rir.conf`, `-Oz`; RIR2 row from the earlier board estimate):

| | main RIR2 `rvm` | RIR8 `rvm` |
|---|---:|---:|
| `.text` | — | 6,468 B |
| `.data` | — | 4 B |
| board `.bss` | ~19.8 KB | **28,160 B (~27.5 KiB)** |
| stack | 8 KiB | 8 KiB |
| BSS + stack / instance | ~28 KB | **~35.5 KiB** |

`python tools/test.py` passes all 46 deterministic cases with matching output
(including `bigarray` with 600 globals, `spillover` with 30 locals, and
`deep40` with 41 call frames).  `rcc` is not ported to RIR8 on this branch.

## Board measurements (ESP32-C3, `esp32c3-rir.conf`)

Measured on the board at COM12 with host-compiled images sent by `tosput`.
Each row is `rvm <image> <reps>` (160 MHz, 1 ms `uptime()` resolution);
times are the board's `exec_ms`, with per-rep in parentheses.

After the active-chunk range dispatch and `DCHUNK=128` changes:

| case | main RIR2 `rvm` | RIR8 `rvm` | speed ratio |
|---|---:|---:|---:|
| `bloop3` x1 / x5 | 1442 ms / 7203 ms (1441/rep) | 1469 ms / 7334 ms (1467/rep) | 0.98x |
| `fib24` x1 / x5 | 368 ms / 1836 ms (367/rep) | 362 ms / 1808 ms (362/rep) | 1.01-1.02x |
| `bigir` x1 / x20 | 43 ms / 825 ms (41.3/rep) | 9 ms / 182 ms (9.1/rep) | **4.5-4.8x** |
| `hugeir` x1 / x20 | 68 ms / 1327 ms (66.4/rep) | 14 ms / 334 ms (16.7/rep) | **4.0-4.9x** |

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
The 128-instruction window brings the loop cases to parity and, despite the
remaining 2-slot page misses, makes the large multi-page cases 4-5x faster
than mainline RIR2. A board build also caught a target-only issue: the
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
| Call frames (main + nested calls) | 32 | **48** |

The board C3 `rvm.o` grew from `18,304` to `28,160` bytes of `.bss` for these
tables; the loop and `hugeir` board timings measured after the change are
unchanged (`bloop3` x5 7334 ms, `fib24` x5 1831 ms, `hugeir` x20 335 ms).
On-board `csc` compiled and `rvm` ran the new `bigarray`/`spillover` cases.
Exceeding a ceiling still reports the named limit (`rvm: global words 1100
exceeds rvm limit 1024`) instead of truncating.

## Diagnostics on the summary line

`rvm` appends packed-page and decoded-chunk miss counters to its summary:

```text
result=66 ir=2948 reps=1 exec_ms=0 page_miss=13 chunk_miss=35
```

- `page_miss` counts packed 8-byte page loads from the image file;
- `chunk_miss` counts 128-instruction decoded-window fills.

Small single-chunk programs show `page_miss=1 chunk_miss=1` (`bloop3` 10 IR,
`fib24` 18 IR); `bigir` (1436 IR, 6 pages) reports `page_miss=6
chunk_miss=27`, and `hugeir` (2948 IR, 12 pages, plus call/return traffic)
reports `page_miss=13 chunk_miss=35` on the host 8-slot page cache.  These
counters are the board-side diagnostic for deciding whether CPU-bound time is
dominated by page loads or chunk re-decodes (and whether `DCHUNK`/slot count
needs tuning).
