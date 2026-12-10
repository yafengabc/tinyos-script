# gsc — Go-subset frontend (experimental)

`gsc` compiles a deliberately small Go subset to RIR3.  It is a host-side
prototype on the `gsc` branch; `rvm` executes the image on the host and on
TinyOS.  `rcc` still accepts RIR2 only.

```text
source.go --gsc--> RIR3 --rvm--> run
```

## Supported subset

- `package main`, `func main()`, ordinary functions, recursion.
- `int` (32-bit), `bool`, `byte`, `string` (NUL-terminated bytes).
- `var`, `const`, `:=`, single and multiple assignment, compound assignment,
  `++`/`--`.
- `if`/`else`, all `for` forms, `break`/`continue`.
- `+ - * / %`, comparisons, `&&`/`||`, `!`, unary `-`.
- `[]int` with `make`, `append`, indexing, `len`, `cap`, slice literals,
  `[]int{...}`.
- One-word function parameters/results; `println`/`print` with one argument.
- String literals, `len(string)`, `==`/`!=` on strings.

## Not supported yet

Methods, structs, maps, interfaces, function values/closures, goroutines,
channels, `defer`, `panic`/`recover`, `range`, `switch`, imports, multi-value
returns, pointers, floats, `int64`, bitwise operators and variable shifts.
The frontend rejects them with a source position instead of miscompiling.

`append` always allocates a new block when it grows; it does not reuse spare
capacity across a caller-held slice.  `gsc` clears temporaries and registers
between statements so the conservative collector does not pin dead slices.

## Build and test

```sh
cd tools/gsc
go build -o ../../build/gsc .
cd ../..
python tools/test_gsc.py
```

`tools/test_gsc.py` builds `gsc` and `rvm`, compiles every `tests/gsc/*.go`,
runs `rvm`, strips the `result=...` summary and compares with the `.out`
file.  The same branch passes the existing RIR2 suite:

```sh
python tools/test.py
python tools/check_target_build.py --tos ../TinyOS
```

## Measured on the host (2026-12)

| case | allocations | GC runs | rvm exec |
|---|---:|---:|---:|
| `gc.go` — 20 000 × `make([]int, 32)` | 640 000 words | 689 | 6 ms |
| `gcappend.go` — 20 000 × two appends | ~160 000 words | 136 | 16 ms |
| `append.go` — grow one slice to 200 | 9 growths | 0 | <1 ms |

`rvm` on RV32 (`rv32imc`, `-Oz`, linked against TinyOS userland):

| | RIR2 rvm | RIR3 rvm |
|---|---:|---:|
| `.text` | 5 152 | 7 278 |
| `.rodata` | 664 | 824 |
| `.bss` | 19 812 | 34 176 |

The extra BSS is `g[]` 2048 words (8 KiB), 32 frames × (16+48) words
(8 KiB), the 1024-entry mark stack (4 KiB) and a few counters.  With the 8 KiB
stack and code, the RIR3 interpreter needs roughly a **64 KiB window** instead
of 32 KiB.  C3/RP2350 have room; the RP2040's 136 KiB user area also fits.

## Next steps

1. `rcc`: RIR3 header + `ALLOC/MEMCPY/MEMSET/PANIC` in the RV32 and both
   Thumb backends.  The collector itself is the expensive part; the first
   native pass can use a non-collecting bump allocator and the same arena.
2. Structs, methods, `range`, `switch`; then function values (`CALLI`) and
   maps.
3. Port `gsc` to C only if the on-board edit/compile workflow is required;
   the RIR/VM split means TinyOS already runs the output.
