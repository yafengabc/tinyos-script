# RIR8: 8-byte instruction records (pure RIR8 branch)

Status: experiment branch `rir8`.  This branch's `csc` emits 8-byte records by
default and its `rvm` is an RIR8-only interpreter; there is no compile-time
compatibility switch.  The 20-byte RIR2 toolchain (and `rcc` native backend)
lives on `main`, so switch branches to build/run that format.

```text
source.c --csc--> RIR8 image --rvm--> run
python tools/test.py             # 43 golden cases through RIR8 + rvm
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
3. **Small decoded chunk cache**: the page cache still stores packed 8-byte
   records (`2 x 256 x 8B = 4 KiB` on the board); a two-slot, 32-instruction
   decoded `RIR` window (`1.28 KiB`) is filled on demand.  Hot loops and
   straight-line code execute decoded instructions with no per-instruction
   bit extraction, and loops across one chunk boundary fit both slots.
4. **32-byte aligned header**: header is padded to 32 bytes so the 8-byte
   record stream and page reads (`32 + base*8`) are 8/32-byte aligned for
   flash/DMA-friendly I/O.
5. **Compact function table**: function entry PCs are 16-bit (`2 B`/function,
   validated against `nir`), halving the image table and rvm's `func_pc[]`;
   `page_tag[]` is `int16_t`.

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

Host object size of the pure RIR8 `rvm`: `.text 8,520`, `.data 16`,
`.bss 27,136` (the BSS includes the 1.28KB decoded window; the packed page
cache is 8 × 256 × 8B on the host).

Board target estimate (`2 × 256 × 8B` page cache, 32 frames, one chunk cache):

| | main RIR2 `rvm` | RIR8 `rvm` |
|---|---:|---:|
| board `.bss` | ~19.8 KB | **~14.5 KB** |
| stack | 8 KB | 8 KB |
| RAM window / instance | ~28 KB | **~22.5 KB** |

`python tools/test.py` passes the 43 deterministic cases with matching output.
`rcc` is not ported to RIR8 on this branch.

## Board measurements (ESP32-C3, `esp32c3-rir.conf`)

Measured on the board at COM12 with host-compiled images sent by `tosput`.
Each row is `rvm <image> <reps>` (160 MHz, 1 ms `uptime()` resolution);
times are the board's `exec_ms`, with per-rep in parentheses.

| case | main RIR2 `rvm` | RIR8 `rvm` | speed ratio |
|---|---:|---:|---:|
| `bloop3` x1 / x5 | 1442 ms / 7203 ms (1441/rep) | 1887 ms / 9430 ms (1886/rep) | 0.76x |
| `fib24` x1 / x5 | 368 ms / 1836 ms (367/rep) | 446 ms / 2228 ms (446/rep) | 0.82x |
| `bigir` x1 / x20 | 43 ms / 825 ms (41/rep) | 15 ms / 289 ms (14.5/rep) | 2.85x |
| `hugeir` x1 / x20 | 68 ms / 1327 ms (66/rep) | 32 ms / 632 ms (31.6/rep) | 2.10x |

RIR8 miss counters on the same runs (`page_miss` / `chunk_miss`):

| case | x1 | x5 or x20 | per extra rep |
|---|---:|---:|---:|
| `bloop3` | 1 / 1 | 1 / 1 (x5) | 0 / 0 |
| `fib24` | 1 / 1 | 1 / 1 (x5) | 0 / 0 |
| `bigir` | 22 / 73 | 421 / 1441 (x20) | ~21 / ~72 |
| `hugeir` | 41 / 121 | 801 / 2420 (x20) | ~40 / ~121 |

On the board's 2-slot page cache, `bigir`/`hugeir` refill pages on every
call/return sweep (the host's 8 slots hold all 6/12 pages, which is why host
`page_miss` was only 6/17). The 2-slot decoded chunk cache also re-decodes
~72/~121 chunks per repeated pass. Small single-chunk programs (`bloop3`,
`fib24`) stay at 1/1 and are dispatch-bound; that is where RIR8 is ~20-30%
slower than mainline RIR2, while the large multi-page programs are ~2-3x
faster. A board build also caught a target-only issue: the encoder's wide
width check used 64-bit shifts, which pulled in `__ashldi3`/`__lshrdi3` on
RV32; `rir8_fits` is now pure 32-bit arithmetic so TinyOS links it with no
libgcc helpers.

## Diagnostics on the summary line

`rvm` appends packed-page and decoded-chunk miss counters to its summary:

```text
result=66 ir=2948 reps=1 exec_ms=0 page_miss=17 chunk_miss=121
```

- `page_miss` counts packed 8-byte page loads from the image file;
- `chunk_miss` counts 32-instruction decoded-window fills.

Small single-chunk programs show `page_miss=1 chunk_miss=1` (`bloop3` 10 IR,
`fib24` 18 IR); `bigir` (1436 IR, 6 pages) reports `page_miss=6
chunk_miss=73`, and `hugeir` (2948 IR, 12 pages, plus call/return traffic)
reports `page_miss=17 chunk_miss=121` on the host 8-slot page cache.  These
counters are the board-side diagnostic for deciding whether CPU-bound time is
dominated by page loads or chunk re-decodes (and whether `DCHUNK`/slot count
needs tuning).
