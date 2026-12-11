# RIR4: 12-byte instruction records (experiment)

Status: experiment on the `rir12` branch, not for `main`.  `csc -b i12`
writes it; `rvm` and `rcc` also read it.

RIR2 stores every instruction as five `int32` fields (20 bytes).  Most of
those bytes are zero: registers fit in five bits, slots in six, and the
whole program is capped at 64K instructions.  This branch packs the same
five fields into six `uint16`s (12 bytes) and measures whether the smaller
records are worth it.

```text
csc -b i12 input.c output.rir     # magic "RIR4", 28-byte header
```

The header and the section order are unchanged (`nir`, `gsize`, `entry`,
`nfuncs`, `strsize`, `dsize`; records, function table, string pool, arena).
Only the record stride changes, so `rvm` and `rcc` pick the decoder from the
magic.

## Encoding

| field | meaning |
|---|---|
| `op` | opcode, 0..255 |
| `a`, `b`, `c`, `d` | signed 16-bit: register, slot, global offset, function id, or branch target |

A branch target is decoded as **unsigned** 16-bit (0..65535), which covers
the whole 64K instruction space.  Numeric immediates are 32-bit and do not
fit, so the three forms that carry one put the high half in a spare field:

| op | layout |
|---|---|
| `CONST` | `a`=lo, `b`=hi, `d`=dest |
| `ADDI`/`SUBI`/`MULI` | `a`=src, `b`=lo, `c`=hi, `d`=dest |
| `JLT_I`..`JNE_I` | `a`=src, `b`=lo, `c`=target, `d`=hi |
| `STOREA_I` | value must fit `int16`; csc lowers a larger value to `CONST` + `STOREA` |

Everything else already fits: strings and arena are 2 KiB, globals 512 words
(RIR2 limits), and `-1` sentinels survive as sign-extended `int16`.

## Decoding cost

Two ways to run a 12-byte image:

- **per instruction**: read ten bytes and expand on every dispatch;
- **per page**: read 12-byte records and expand them into the usual 20-byte
  `RIR[]` when a page is mapped (`REC_CHUNK` = 32 records at a time).

Per-instruction decoding is the tempting one and the wrong one: it adds a
switch and several `lhu`/shift operations inside the hot loop.

## Measurements

Host (`tools/test.py`, 43 deterministic cases): every program produces the
same output in both formats, and `rcc` emits **byte-identical** `.tos`
images.  Total RIR shrinks to **60.7%**:

| case | RIR2 | RIR4 |
|---|---:|---:|
| `arith` | 532 | 332 |
| `bigcode` | 10,856 | 6,576 |
| `bigir` | 28,864 | 17,376 |
| `hugeir` | 59,112 | 35,528 |
| all 43 cases | 172,218 | 104,578 |

ESP32-C3 (`configs/esp32c3-rir.conf`, LZ4TOS image uploaded with `tosput`),
`exec_ms` reported by the guest:

| build | image | `loop` ×3 | `hugeir` ×1 |
|---|---|---:|---:|
| base rvm (20-byte only) | RIR2 | 22,832 | — |
| per-instruction decode | RIR2 | 28,936 | 64 |
| per-instruction decode | RIR4 | 41,414 | 38 |
| per-page decode | RIR2 | 24,532 | 64 |
| per-page decode | RIR4 | 24,532 | 43 |

- Per-instruction decoding costs **+38..43%** on CPU-bound code: six `lhu`
  and a switch per instruction beat five aligned `lw`.
- Per-page decoding is **exactly neutral**: 24,532 ms for both formats on
  `loop`, and the same for `fib` and `array` in the earlier run.
- The one win is a program that spends its time loading pages: `hugeir`
  drops from 64 ms to 43 ms (-33%) because each page is 3 KiB instead of
  5 KiB.
- Carrying the decoder at all costs about **7%** on RIR2 images in this
  build (22,832 → 24,532), from the extra code and its layout; a 3 KiB
  scratch buffer was worth another 4% until it was reduced to
  `REC_CHUNK` records.

## Conclusion

12-byte records are a **size** optimisation, not a speed one.  They buy
~40% smaller `.rir` files and faster page loads, cost ~7% on the existing
20-byte path unless the decoder is compiled out, and change no generated
code.  For TinyOS images the flash win is real but small (the `.tos` native
image is unchanged and much larger than the `.rir`), so `main` keeps RIR2.
If flash ever becomes the constraint, compare this with compressing the
page store instead: LZ4 already reaches 30–45% on real programs with no
change to the dispatch loop.

Reproduce:

```sh
python tools/test.py --i12      # same matrix, 12-byte records
```
