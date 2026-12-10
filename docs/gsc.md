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
- `var`, `const` (package and local, including `iota`), local `type`
  declarations, `:=`, single and multiple assignment, compound assignment,
  `_`, `x, err :=` redeclaring an existing name, and `++`/`--`.
- `if`/`else`, all `for` forms, `range` over slices, arrays, maps and
  `string`, integer ranges (`for i := range n`, Go 1.22), `switch` (including
  `fallthrough`), `break`/`continue`.
- `+ - * / %`, comparisons, `&&`/`||`, `!`, unary `-`, and the bitwise
  operators `& | ^ &^ << >>` (including `^x`, variable shift counts and the
  compound forms `&= |= ^= &^= <<= >>=`).
- `[]T` for any supported element type (`int`, `string`, `byte`, structs,
  nested slices), with `make`, `append` (several elements or `t...`),
  `copy`, indexing, `len`, `cap`, literals and `range`.
- Pointers: `&x`, `*p`, `new(T)`, `nil` comparison, pointers to locals,
  struct fields and slice elements, and pointer receivers (value receivers
  auto-dereference when called through a pointer).
- Fixed arrays `[N]T`, including array fields in structs, `[...]T` literals
  and keyed elements.  Arrays are values: assignment, parameters and results
  copy them.  Indexing and slicing go through an address, so a local array
  lives in a heap cell.
- Slice expressions `s[lo:hi]`, `s[lo:]`, `s[:hi]` and `s[lo:hi:max]` on
  slices and arrays, with runtime bounds checks.  `len`/`cap` and `range`
  cover arrays, slices and maps; `cap(a[:])` is the array length.
- `map[K]T` for any supported value type: `make`, literals, indexing,
  two-result lookup (`v, ok := m[k]`), assignment (including compound
  assignment), `delete`, `len`, and `range` over keys and values.  `K` may be
  a string, integer, bool, pointer, or a struct/array built only from those
  (no string fields).  String keys compare by contents, all other keys
  word-by-word.  The table has a fixed eight-slot capacity per map; inserting
  into a full map panics with code 7.
- Package-level `var`s, `init()` functions, multiple return values, named
  results (bare `return`, zero initialization, and `defer` can update them
  before they are copied out), struct parameters/returns, value-receiver
  methods, struct field writes through slice elements.
- Struct embedding: promoted fields and methods, multi-level value embedding,
  and methods promoted through an embedded pointer.  Promoting a *field*
  through a pointer-embedded value is rejected; write the explicit selector
  (`w.Base.A`) instead.
- `defer` with user function and method calls.  Arguments (and a value
  receiver) are evaluated at the `defer` statement, and deferred calls run
  LIFO at every return and at fall-through.  Only one instance per call site
  is tracked, so `defer` inside a `for`/`range` loop is rejected.
- `panic(v)` for integer or string values and `recover()`.  A panic runs the
  deferred calls while unwinding; `recover()` in a deferred function returns
  a non-nil token (usable in `== nil` checks) and stops the unwind.  The panic
  value itself is not exposed.  An unrecovered panic prints `panic: <value>`
  and terminates the program.
- `error` as a boxed built-in value: `errors.New(s)`, `nil`, `err.Error()`,
  and passing, returning or storing error values.  A pointer type `*T` with a
  direct `Error() string` method (pointer receiver) can also be assigned to
  `error`; gsc boxes it and `Error()` dispatches through the method.  Value
  receivers, promoted `Error` methods, general interfaces and type assertions
  are rejected.
- `import "fmt"` with `fmt.Print/Println/Printf`.  `Printf` supports
  `%d %x %X %c %s %v %t %%`, a `-`/`0` flag and a decimal width (for example
  `%08x`, `%-4d`, `%6s`).  `%x` prints the 32-bit two's complement, so a
  negative value has no sign prefix; `%c` writes a single byte.  Width is not
  accepted for `%v` or `%t`.
- String indexing (`s[i]`), `len(string)`, `==`/`!=`, concatenation with `+`
  (including `+=`), substring slicing `s[lo:hi]`, `s[lo:]` and `s[:hi]` with
  bounds checks, and numeric `int`-family conversions.
- Function results of any supported word size, including multiple return
  values; `println`/`print` with any number of arguments and the same spacing
rules as `fmt.Print`/`fmt.Println`.
- Variadic functions and methods (`func f(xs ...T)`), called either with
  separate arguments or with `s...`; the callee sees a normal slice.  A
  deferred variadic call captures the packed slice when the `defer` runs.
- Function values for top-level functions (no closures): assignment, `nil`
  comparison, parameters/results, struct fields, slices and maps, variadic
  function values, deferred calls through a value, and immediate calls such
  as `pick(0)(1, 2)`.  Calling a nil function panics with code 9.  Method
  values (`x.M`) and builtins as values are rejected.

## Not supported yet

Map keys containing strings, promoted fields through pointer embedding,
general interfaces and type assertions, value-receiver error types,
closures and method values, goroutines, channels, type switches, floats,
`int64` and imports other than `fmt`/`errors` are not supported.  Pointer
arithmetic is not
available; pointers only address variables, fields, slice elements and `new`
cells.  The frontend rejects unsupported constructs with a source position
instead of miscompiling.  A function may use at most 48 spill words (RIR3);
very large bodies must be split into helper functions.

`append` grows in place while capacity allows and allocates a new block when
it does not.  `gsc` clears temporaries and registers between statements so the
conservative collector does not pin dead slices.

Strings live in a 1 KiB arena.  Offset 0 is the empty string, literals follow,
and `+`/substring results grow forward from there into 512 bytes of reserved
space; the last four bytes hold the bump top.  Dynamic strings are never
reclaimed, so a long loop that concatenates will eventually panic with code 8;
the arena resets when the program restarts.  The same limit bounds total
literal bytes.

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
| `multi` | 8 772 | 9 109 |
| `genslice` | 13 724 | 14 076 |
| `global` | 4 552 | 4 876 |
| `stridx` | 5 124 | 5 447 |
| `globalgc` | 6 868 | 7 193 |
| `alloc` | 5 712 | 6 021 |
| `lang` | 5 556 | 5 888 |
| `ptr` | 12 204 | 12 542 |
| `map` | 12 164 | 12 538 |
| `maplit` | 5 272 | 5 591 |
| `mapk` | 5 652 | 5 977 |
| `mapval` | 10 192 | 10 534 |
| `maprange` | 10 476 | 10 820 |
| `mapok` | 8 360 | 8 699 |
| `array` | 28 548 | 28 958 |
| `bitops` | 7 032 | 7 354 |
| `defer` | 15 384 | 15 739 |
| `decls` | 5 712 | 6 037 |
| `appends` | 27 484 | 27 882 |
| `fallthrough` | 5 280 | 5 587 |
| `strings` | 12 724 | 13 655 |
| `mapint` | 15 532 | 16 409 |
| `named` | 12 836 | 13 707 |
| `embed` | 14 796 | 15 667 |
| `fmtwidth` | 12 864 | 13 867 |
| `variadic` | 17 060 | 17 968 |
| `mapkey` | 18 364 | 19 249 |
| `rangeint` | 6 968 | 7 812 |
| `fnval` | 15 148 | 16 044 |
| `panic` | 7 688 | 8 595 |
| `errors` | 7 348 | 8 213 |
| `errors2` | 16 896 | 17 783 |

All forty-two were run on TinyOS QEMU (`rv32`, kernel boot, shell `ghello`
etc.) and matched `rvm`.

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
| `.text` | 5 152 | 8 188 |
| `.rodata` | 664 | 824 |
| `.bss` | 19 812 | 35 212 |

The extra BSS is `g[]` 2048 words (8 KiB), 32 frames × (16+48) words
(8 KiB), the 1024-entry mark stack (4 KiB), the 1 KiB string arena and a few
counters.  With the 8 KiB stack and code, the RIR3 interpreter needs roughly
a **64 KiB window** instead of 32 KiB.  C3/RP2350 have room; the RP2040's
136 KiB user area also fits.

## Next steps

1. RIR3 in the two Thumb backends, then measure the 64K window on RP2040/M33.
2. Closures, general interfaces with type assertions, and `fmt.Errorf` / `%w`.
3. Port `gsc` to C only if the on-board edit/compile workflow is required;
   the RIR/VM split means TinyOS already runs the output.
