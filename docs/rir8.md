# RIR8: 8-byte instruction records (experiment)

Status: experiment on the `rir8` branch, not for `main`.  `csc -b i8` writes
it and `rvm` reads it; the default `csc`/`rvm` path is still RIR2 (20-byte
records) and `rcc` still accepts RIR2 images only.

```text
csc -b i8 input.c output.rir     # magic "RIR8", 28-byte header
python tools/test.py --i8        # same golden matrix through RIR8 + rvm
```

The header and section order are unchanged (`nir`, `gsize`, `entry`,
`nfuncs`, `strsize`, `dsize`; records, function table, string pool, arena).
Only the record stride changes; `rvm` detects RIR8 by its magic.

## Encoding

Each instruction is one little-endian `uint64`: 8-bit opcode followed by
four operands packed at opcode-specific widths.  `src/rir8.h` is shared by
`csc` and `rvm` so encoder and decoder cannot drift.

Most opcodes use four unsigned 12-bit fields (56 bits used); the wider
forms are:

| op | layout |
|---|---|
| `CONST` | `a`=32-bit value (signed), `d`=5-bit dst |
| `ADDI/SUBI/MULI` | `a`=5-bit src, `b`=32-bit imm, `d`=5-bit dst |
| `JLT_I..JNE_I` | `a`=5-bit src, `b`=32-bit imm, `c`=17-bit target |
| `JMP` | `a`=17-bit target |
| `JZ` | `a`=5-bit value, `b`=17-bit target |
| `JLT..JNE` (fused) | `a`=5-bit lhs, `b`=5-bit rhs, `c`=17-bit target |
| `LOADA` | `a`=12-bit offset, `b`=5-bit index, `c`=16-bit len, `d`=5-bit dst |
| `STOREA` | `a`=12-bit offset, `b`=5-bit index, `c`=5-bit value, `d`=16-bit len |
| `STOREA_I` | `a`=12-bit offset, `b`=5-bit index, `c`=signed 16-bit imm, `d`=16-bit len |
| `BOUNDS` | `a`=5-bit index, `b`=16-bit len |
| `NATIVE/NATIVER/NATIVEC` | 6-bit native id + signed 5-bit register/-1 fields |

`STOREA_I` values outside signed 16 bits are lowered by `csc` to
`CONST + STOREA`, as in the 12-byte experiment.  Branch targets are 17-bit
(up to 131,071 instructions); `csc` reports an operand-range error rather
than truncating a value that does not fit.

## Decoding

Two profiles are provided:

- **Dual `rvm` (default)**: keeps the usual 20-byte `RIR page[NSLOT][PAGE_IR]`
  dispatch cache and expands RIR8 records into it when a page is mapped, 32
  records (`REC_CHUNK`) at a time via a 256-byte `recbuf`.  The hot dispatch
  loop and `RIR` layout are untouched, so CPU-bound speed is neutral; only
  page-map work changes.  RIR8 also compiles/loads the legacy 20-byte path.
- **RIR8-only `rvm8` (`-DRIR8_ONLY`, also built by `make` and exercised by
  `tools/test.py --i8`)**: drops 20-byte compatibility and stores packed
  8-byte records directly in the page slots (`2 x 256 x 8B = 4 KiB` on the
  board instead of 20B slots = 10 KiB).  Each instruction is decoded on fetch
  by an opcode-specialised `decode8fast()`; there is no `recbuf` and no
  legacy loader.  This is the memory-oriented profile: host BSS drops from
  51,168 B (dual RIR8) to 26,336 B; the target board BSS is about **13.7 KB**
  plus the 8 KB stack, ~21.7 KB RAM per VM instance (versus ~20 KB BSS /
  ~28 KB RAM for the 20B dual build).  The cost is per-instruction decode:
  host `bloop3` is ~10% slower and `fib24` ~36% slower than the page-expanded
  dual build; `hugeir` is unchanged.  For RV32 the per-instruction penalty is
  expected to be larger (the 12-byte experiment measured +38..43%), while
  the page-expanded dual build stays speed-neutral.  Use `rvm8` when the
  RAM/instance window matters more than CPU-bound code, `rvm` when speed is
  the priority.

## Measurements (host)

Image sizes:

| case | RIR2 | RIR8 | ratio |
|---|---:|---:|---:|
| `arith` | 532 | 232 | 43.6% |
| `fib24` | 396 | 180 | 45.5% |
| `bloop3` | 232 | 112 | 48.3% |
| `bigir` | 28,864 | 11,632 | 40.3% |
| `hugeir` | 59,112 | 23,736 | 40.2% |

The fixed 28-byte header, function table, string pool and arena are not
compressed, so small images land around 45% while large code-heavy images
approach the 8/20 = 40% record ratio.

`python tools/test.py --i8` passes the same 43 deterministic cases with
matching output through both `rvm` and `rvm8`.  Host `rvm` page-expanded
timings are neutral within noise (for example `bloop3` 5 reps: RIR2 39 ms vs
RIR8 dual 39 ms; `hugeir` 5 reps: both around 0-1 ms), while `rvm8` pays
per-instruction decode (see above).  The expected board win of the dual path
is smaller page reads (2 KiB instead of 5 KiB per page) for page-fault-heavy
scripts; this has not yet been measured on QEMU/board.
