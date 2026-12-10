# gsc — Go-subset frontend (experimental)

`gsc` compiles a deliberately small Go subset to RIR3.  It is a host-side
prototype on the `gsc` branch; `rvm` and `rcc` execute the image on TinyOS.
`rcc` RIR3 is RV32-only for now.

```text
source.go --gsc--> RIR3 --rvm--> run
```

## Supported subset

- `package main`, `func main()`, ordinary functions, recursion.
- `int` (32-bit), `bool`, `byte`, `string` (NUL-terminated bytes).
- `var`, `const`, `:=`, single and multiple assignment, compound assignment,
  `++`/`--`.
- `if`/`else`, all `for` forms, `range` over `[]int` and `string`, `switch`,
  `break`/`continue`.
- `+ - * / %`, comparisons, `&&`/`||`, `!`, unary `-`.
- `[]int` with `make`, `append`, indexing, `len`, `cap`, slice literals,
  `[]int{...}`.
- Structs (keyed/unkeyed literals, nested fields, value copies), value-receiver
  methods, struct parameters.
- `import "fmt"` with `fmt.Print/Println/Printf` (`%d %s %v %t %%`).
- One-word function results; `println`/`print` with one argument.
- String literals, `len(string)`, `==`/`!=` on strings.

## Not supported yet

Maps, interfaces, function values/closures, goroutines, channels, `defer`,
`panic`/`recover`, type switches, fixed arrays, pointers, floats, `int64`,
multiple return values, bitwise operators, variable shifts and imports other
than `fmt`.  The frontend rejects them with a source position instead of
miscompiling.

`append` grows in place while capacity allows and allocates a new block when
it does not.  `gsc` clears temporaries and registers between statements so the
conservative collector does not pin dead slices.

## Native backend

`rcc` RV32 accepts RIR3.  The heap is the same `g[hbase..gsize]` array with
one-word block headers, and the native collector is a conservative mark-sweep:

- roots: the native stack from the current SP to the initial SP (RIR spills
  and saved registers are already there), the 16-word `ARG` buffer, and static
  globals below `hbase`;
- a 1024-word mark stack and `gc_sp/gc_failed/stack_top` live in `.bss` after
  `g[]`;
- `ALLOC` scans the free list, calls the collector when it runs out, then
  retries.  `MEMCPY/MEMSET/PANIC` are native instructions.

All `tests/gsc` cases, including the three GC stress programs, now run through
both `rvm` and `rcc` and print the same lines.  The Thumb backends still reject
RIR3.

Generated RV32 native images (LZ4TOS, stored):

| case | text | .tos |
|---|---:|---:|
| `hello` | 3 916 | 4 234 |
| `arith` | 5 892 | 6 214 |
| `slice` | 8 772 | 9 105 |
| `append` | 6 492 | 6 808 |
| `gc` | 5 804 | 6 117 |
| `gc2` | 9 376 | 9 699 |
| `gcappend` | 7 092 | 7 418 |
| `struct` | 6 348 | 6 663 |
| `range` | 6 252 | 6 571 |
| `switch` | 7 008 | 7 330 |
| `fmt` | 4 388 | 4 716 |

All eleven were run on TinyOS QEMU (`rv32`, kernel boot, shell `ghello` etc.)
and matched `rvm`.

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

1. RIR3 in the two Thumb backends, then measure the 64K window on RP2040/M33.
2. Multiple return values, pointers/pointer receivers, maps and interfaces;
   then function values (`CALLI`).
3. Port `gsc` to C only if the on-board edit/compile workflow is required;
   the RIR/VM split means TinyOS already runs the output.
