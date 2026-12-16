# RIR8: 8-byte instruction records (experiment)

Status: experiment branch `rir8`.  This branch's `csc` emits 8-byte records by
default and its `rvm` is an RIR8-only interpreter; there is no compile-time
compatibility switch.  The 20-byte RIR2 toolchain (and `rcc` native backend)
lives on `main`, so switch branches to build/run that format.

```text
source.c --csc--> RIR8 image --rvm--> run
python tools/test.py             # 43 golden cases through RIR8 + rvm
```

The header is the RIR2 28-byte header with magic `"RIR8"` and the same section
order (`nir`, `gsize`, `entry`, `nfuncs`, `strsize`, `dsize`; records,
function table, string pool, arena).  Only the record stride and encoding
change.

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
`CONST + STOREA`.  Branch targets are 17-bit (up to 131,071 instructions);
`csc` reports an operand-range error rather than truncating a value that does
not fit.

## RIR8-only interpreter

`rvm` on this branch loads only RIR8 images (`rvm: RIR8 image required` for
other magic).  Page slots hold packed 8-byte records directly
(`IR8 page[NSLOT][PAGE_IR]`), and the dispatch loop decodes the current record
with an opcode-specialised `decode8fast()`; there is no 20-byte `RIR` page
cache, no `recbuf`, and no legacy RIR2 loader.

Removing the 20-byte compatibility path cuts the board VM window
substantially:

| build (`__riscv` target profile) | `.bss` | stack | RAM window / instance |
|---|---:|---:|---:|
| main RIR2 `rvm` (20B records) | ~19.8 KB | 8 KB | ~28 KB |
| this branch RIR8 `rvm` | **~13.7 KB** | 8 KB | **~21.7 KB** |

Host object size also drops from ~51 KB BSS (dual 20B+8B prototype) to
**26,336 B** BSS / 8,328 B text for the pure RIR8 interpreter.  The 8-byte
page slot means a board 2 × 256 page cache is 4 KiB instead of 10 KiB, and
each page fault reads 2 KiB instead of 5 KiB from flash.

## Measurements (host)

Image sizes:

| case | RIR2 | RIR8 | ratio |
|---|---:|---:|---:|
| `arith` | 532 | 232 | 43.6% |
| `fib24` | 396 | 180 | 45.5% |
| `bloop3` | 232 | 112 | 48.3% |
| `bigir` | 28,864 | 11,632 | 40.3% |
| `hugeir` | 59,112 | 23,736 | 40.2% |

`python tools/test.py` passes the same 43 deterministic cases with matching
output.  Host `rvm` timings show the per-instruction decode cost: for example
`bloop3` 5 reps is 43 ms vs 38 ms on main RIR2 (+13%) and `fib24` 15 ms vs
11 ms (+36%); `hugeir` is unchanged.  On RV32 the decode penalty is expected
to be larger (the 12-byte experiment measured +38..43% for per-instruction
decode); the trade is explicitly RAM/flash window for CPU time.  `rcc` is
not ported to RIR8 on this branch.
