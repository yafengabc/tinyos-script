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

## Native backend

`rcc` RV32 now accepts RIR3.  It allocates from `g[hbase..gsize]` with a bump
pointer kept after `g[]` and implements `MEMCPY/MEMSET/PANIC`; **it does not
collect**.  `hello`, `arith`, `slice` and `append` match the interpreter on
TinyOS QEMU; `gc.go`/`gc2.go`/`gcappend.go` are rvm-only until the native
collector exists.  The Thumb backends still reject RIR3.

Generated RV32 native images (LZ4TOS, stored):

| case | text | .tos |
|---|---:|---:|
| `hello` | 2 704 | 3 013 |
| `arith` | 4 680 | 4 993 |
| `slice` | 6 324 | 6 647 |
| `append` | 4 508 | 4 816 |

Those four were run on TinyOS QEMU (`rv32`, kernel boot, shell `ghello` etc.)
and printed the same lines as `rvm`.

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

1. Native mark-sweep for RV32 (the bump allocator runs out on the GC stress
   cases).  The conservative root set is the native stack (RIR spills and saved
   registers are already there), `ARG`, and static globals.
2. RIR3 in the two Thumb backends, then measure the 64K window on RP2040/M33.
3. Structs, methods, `range`, `switch`; then function values (`CALLI`) and
   maps.
4. Port `gsc` to C only if the on-board edit/compile workflow is required;
   the RIR/VM split means TinyOS already runs the output.
