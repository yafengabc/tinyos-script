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
  receivers and promoted `Error` methods are rejected, as is converting an
  error to another interface.
- User interfaces and `any`.  A concrete value assigned to a non-empty
  interface is boxed as two words `{descriptor, data}`; the descriptor holds a
  type id and one adapter per interface method.  Method calls dispatch through
  those adapters for both value and pointer receivers (including the implicit
  dereference when a pointer's method set contains a value method).
  Interface-to-interface assignment works when the destination's methods are
  all exposed by the source.  Type assertions to concrete types and to `any`
  support the comma-ok form; a failed single-value assertion panics with code
  10.  Type switches (`switch v := x.(type)`) support `nil`, concrete types,
  `any`, and several types in one case; each case gets its own typed variable.
  Interface values can be compared to `nil`.
- `import "fmt"` with `fmt.Print/Println/Printf`.  `Printf` supports
  `%d %x %X %c %s %v %t %%`, a `-`/`0` flag and a decimal width (for example
  `%08x`, `%-4d`, `%6s`).  `%x` prints the 32-bit two's complement, so a
  negative value has no sign prefix; `%c` writes a single byte.  Width is not
  accepted for `%v` or `%t`.
- `fmt.Errorf` with the same verbs/flags/width.  It builds the message in the
  arena, supports `%w`, and `errors.Unwrap` returns the wrapped error (`nil`
  when there is none).  `%w` with a nil error formats as `%!w(<nil>)`.
  `errors.Is` and `errors.As` walk the unwrap chain; custom `Is`/`As` methods
  are rejected.  Error messages are never
  reclaimed, so creating errors in a long loop eventually panics with code 8.
- String indexing (`s[i]`), `len(string)`, `==`/`!=`, concatenation with `+`
  (including `+=`), substring slicing `s[lo:hi]`, `s[lo:]` and `s[:hi]` with
  bounds checks, and numeric `int`-family conversions.
- Function results of any supported word size, including multiple return
  values; `println`/`print` with any number of arguments and the same spacing
rules as `fmt.Print`/`fmt.Println`.
- Variadic functions and methods (`func f(xs ...T)`), called either with
  separate arguments or with `s...`; the callee sees a normal slice.  A
  deferred variadic call captures the packed slice when the `defer` runs.
- Function values and closures: assignment, `nil` comparison,
  parameters/results, struct fields, slices and maps, variadic function
  values, deferred calls through a value, and immediate calls such as
  `pick(0)(1, 2)`.  Function values are two words `{code, env}`; every call
  carries a hidden environment word (0 for top-level functions).  Closures
  capture variables by reference from the enclosing function; captured
  `for`/`range` loop variables get Go 1.22 per-iteration semantics.  Nested
  function literals are supported.  Method values (`x.M`) bind the receiver
  into the environment and call through a generated adapter; method
  expressions (`T.M`) and builtins as values are rejected.  Calling a nil
  function panics with code 9.

## Not supported yet

Map keys containing strings, promoted fields through pointer embedding,
value-receiver error types, custom `Is`/`As` methods, promoted methods in
interface values, interface method values, non-nil interface equality,
assertions to non-empty interfaces, non-empty interface cases and `error` in
type switches, printing interface values, method expressions, goroutines,
channels, floats, `int64` and imports other than `fmt`/`errors` are not supported.  Pointer arithmetic is not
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
| `alloc` | 6 456 | 7 298 |
| `append` | 7 240 | 8 085 |
| `appends` | 28 156 | 29 079 |
| `arith` | 6 752 | 7 587 |
| `array` | 30 260 | 31 199 |
| `bitops` | 8 136 | 8 984 |
| `closure` | 16 644 | 17 530 |
| `decls` | 6 384 | 7 230 |
| `defer` | 18 292 | 19 184 |
| `embed` | 15 488 | 16 357 |
| `errorf` | 62 460 | 63 718 |
| `errors` | 10 124 | 10 992 |
| `errors2` | 17 216 | 18 104 |
| `errorsis` | 22 144 | 23 100 |
| `fallthrough` | 5 952 | 6 784 |
| `fmt` | 5 180 | 6 021 |
| `fmtwidth` | 13 000 | 14 012 |
| `fnval` | 18 436 | 19 353 |
| `gc` | 6 504 | 7 346 |
| `gc2` | 10 076 | 10 928 |
| `gcappend` | 7 840 | 8 679 |
| `genslice` | 14 636 | 15 510 |
| `global` | 5 492 | 6 342 |
| `globalgc` | 7 588 | 8 438 |
| `hello` | 4 592 | 5 427 |
| `iface` | 37 012 | 38 086 |
| `lang` | 6 464 | 7 310 |
| `loopcapture` | 27 772 | 28 693 |
| `map` | 13 076 | 13 976 |
| `mapint` | 15 712 | 16 586 |
| `mapk` | 6 348 | 7 185 |
| `mapkey` | 18 500 | 19 393 |
| `maplit` | 5 992 | 6 836 |
| `mapok` | 9 272 | 10 137 |
| `maprange` | 11 316 | 12 189 |
| `mapval` | 10 912 | 11 775 |
| `methodval` | 26 360 | 27 292 |
| `multi` | 10 460 | 11 314 |
| `named` | 14 428 | 15 297 |
| `nested` | 20 020 | 20 919 |
| `panic` | 7 904 | 8 804 |
| `ptr` | 13 356 | 14 221 |
| `range` | 6 992 | 7 832 |
| `rangeint` | 7 104 | 7 940 |
| `slice` | 9 656 | 10 510 |
| `stridx` | 5 868 | 6 708 |
| `strings` | 12 996 | 13 928 |
| `struct` | 7 492 | 8 342 |
| `switch` | 7 948 | 8 796 |
| `typeswitch` | 40 972 | 42 074 |
| `variadic` | 17 984 | 18 883 |

All fifty-one were run on TinyOS QEMU (`rv32`, kernel boot, shell `ghello`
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
2. Reclamation of dead arena strings and non-empty interface cases.
3. Port `gsc` to C only if the on-board edit/compile workflow is required;
   the RIR/VM split means TinyOS already runs the output.
