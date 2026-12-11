# gsc — Go-subset frontend (experimental)

`gsc` compiles a deliberately small Go subset to RIR3.  It is a host-side
prototype on the `gsc` branch; `rvm` and `rcc` execute the image on TinyOS.
`rcc` RIR3 runs on RV32 and, for debugging, through the x64 C/PE target.

```text
source.go --gsc--> RIR3 --rvm--> run
                        \--rcc--> RV32 ELF / x64 PE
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
  all exposed by the source.  Type assertions to concrete types, to `any`,
  and to interfaces whose methods are all exposed by the source support the
  comma-ok form; a failed single-value assertion panics with code 10.  Type
  switches (`switch v := x.(type)`) support `nil`, concrete types, `any`,
  such interface cases, and several types in one case; each case gets its own
  typed variable.  Interface method values (`i.M`) capture the interface
  value and dispatch through a generated adapter; `error` method values are
  rejected.  Interface values can be compared to `nil`.
- `import "fmt"` with `fmt.Print/Println/Printf`.  `Printf` supports
  `%d %x %X %c %s %v %t %%`, a `-`/`0` flag and a decimal width (for example
  `%08x`, `%-4d`, `%6s`).  `%x` prints the 32-bit two's complement, so a
  negative value has no sign prefix; `%c` writes a single byte.  Width is not
  accepted for `%v` or `%t`.
- `fmt.Errorf` with the same verbs/flags/width.  It builds the message in the
  arena, supports `%w`, and `errors.Unwrap` returns the wrapped error (`nil`
  when there is none).  `%w` with a nil error formats as `%!w(<nil>)`.
  `errors.Is` and `errors.As` walk the unwrap chain; custom `Is`/`As` methods
  are rejected.  Error messages are ordinary arena blocks and are reclaimed
  when unreachable; conservative marking can still retain some under heavy
  mixed workloads, and true exhaustion panics with code 8.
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
interface values, error method values, non-nil interface equality,
`error` in type switches, printing interface values, method expressions,
goroutines, channels, floats, `int64` and imports other than `fmt`/`errors`
are not supported.  Pointer arithmetic is not
available; pointers only address variables, fields, slice elements and `new`
cells.  The frontend rejects unsupported constructs with a source position
instead of miscompiling.  A function may use at most 48 spill words (RIR3);
very large bodies must be split into helper functions.

`append` grows in place while capacity allows and allocates a new block when
it does not.  `gsc` clears temporaries and registers between statements so the
conservative collector does not pin dead slices.

Strings live in a 2 KiB arena.  Offset 0 is the empty string and literals
follow.  Dynamic strings are blocks with a four-byte header after the
literals; `+`, substrings and `fmt.Errorf` use a first-fit allocator.  When
allocation fails, a conservative mark-sweep over globals, heap payloads,
frames, the ARG buffer and the panic value frees unreachable blocks and
coalesces neighbours.  Untagged images mark raw offsets, so some dead strings
can be retained under heavy mixed workloads; `gsc -tags` removes that false
positive and compacts instead (see below).  True exhaustion still panics with
code 8, and the arena resets when the program restarts.  The same limit bounds
total literal bytes.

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

`rcc --target x64` is the source-level debug path: it writes the image out as
C (one RIR function per C function, one label per instruction) and compiles it
with `src/x64rt.h` into a Windows PE.  `python tools/test_gsc.py --x64` runs
the same golden comparison through that executable.  See `docs/rcc.md`.

`gsc -tags` switches the image to tagged dynamic-string handles (`hbase` bit
30 in the header).  `rvm`, the x64 runtime and the RV32 backend then mask the
tag in every string operation, mark only tagged words as arena roots, and
compact live blocks when a first-fit allocation fails.  The mixed error +
concatenation workload that runs out of contiguous space in untagged mode now
passes on all three; the tagged-only `tests/gsc/tagged/errorlive.go` covers the
older `message+1` bug where a live error message could be reclaimed.  Thumb
still rejects tagged images.

Generated RV32 native images (LZ4TOS, stored):

| case | text | .tos |
|---|---:|---:|
| `alloc` | 8 008 | 10 390 |
| `append` | 8 792 | 11 177 |
| `appends` | 29 708 | 32 171 |
| `arenagc` | 7 580 | 9 956 |
| `arith` | 8 304 | 10 679 |
| `array` | 31 812 | 34 291 |
| `bitops` | 9 688 | 12 077 |
| `closure` | 18 196 | 20 622 |
| `decls` | 7 936 | 10 310 |
| `defer` | 19 852 | 22 276 |
| `embed` | 17 040 | 19 449 |
| `errorf` | 60 200 | 62 787 |
| `errorgc` | 9 516 | 11 900 |
| `errors` | 11 676 | 14 068 |
| `errors2` | 18 768 | 21 184 |
| `errorsis` | 22 696 | 25 136 |
| `fallthrough` | 7 504 | 9 876 |
| `fmt` | 6 732 | 9 105 |
| `fmtwidth` | 14 552 | 16 960 |
| `fnval` | 19 988 | 22 421 |
| `gc` | 8 056 | 10 438 |
| `gc2` | 11 628 | 14 020 |
| `gcappend` | 9 392 | 11 771 |
| `genslice` | 16 188 | 18 598 |
| `global` | 7 052 | 9 426 |
| `globalgc` | 9 148 | 11 530 |
| `hello` | 6 144 | 8 511 |
| `iface` | 38 564 | 41 070 |
| `ifaceassert` | 18 696 | 21 120 |
| `ifacemv` | 20 356 | 22 790 |
| `lang` | 8 016 | 10 390 |
| `loopcapture` | 29 324 | 31 785 |
| `map` | 14 628 | 17 040 |
| `mapint` | 17 264 | 19 674 |
| `mapk` | 7 900 | 10 277 |
| `mapkey` | 20 052 | 22 485 |
| `maplit` | 7 544 | 9 924 |
| `mapok` | 10 824 | 13 217 |
| `maprange` | 12 868 | 15 273 |
| `mapval` | 12 464 | 14 855 |
| `methodval` | 27 912 | 30 372 |
| `multi` | 12 012 | 14 406 |
| `named` | 15 980 | 18 389 |
| `nested` | 21 572 | 24 011 |
| `panic` | 9 456 | 11 836 |
| `ptr` | 14 916 | 17 329 |
| `range` | 8 544 | 10 920 |
| `rangeint` | 8 656 | 11 032 |
| `slice` | 11 208 | 13 602 |
| `stridx` | 7 432 | 9 812 |
| `strings` | 14 552 | 16 960 |
| `struct` | 9 044 | 11 434 |
| `switch` | 9 500 | 11 884 |
| `typeswitch` | 42 524 | 45 037 |
| `variadic` | 19 536 | 21 955 |

All fifty-five were run on TinyOS QEMU (`rv32`, kernel boot, shell `ghello`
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
(8 KiB), the 1024-entry mark stack (4 KiB), the 2 KiB string arena plus its
initial image copy, and a few counters.  With the 8 KiB stack and code, the
RIR3 interpreter needs roughly
a **64 KiB window** instead of 32 KiB.  C3/RP2350 have room; the RP2040's
136 KiB user area also fits.

After tagged strings and compaction (2026-12), the same sources built for
`riscv32` with `-Oz` measure:

| rvm | bytes |
|---|---:|
| `.text` | 9,668 |
| `.rodata` | 960 |
| `.data` | 68 |
| `.bss` | 39,332 |

The collector's move table is two 512-entry `uint16_t` arrays (2 KiB) in the
interpreter's BSS.  A generated image reserves its own pair only when it can
allocate strings; a literal-only program (`hello`) keeps the untagged 20 KiB
span.  With a 4 KiB window stack rvm is 54,124 bytes; with 8 KiB it is
58,220 bytes, so the 64 KiB window still holds.

Script image spans (LZ4TOS process window):

| image | untagged | tagged |
|---|---:|---:|
| `hello` | 20 KiB | 20 KiB |
| `gcmix` | 24 KiB | 28 KiB |
| `iface` | — | 48 KiB |

## Next steps

1. RIR3 in the two Thumb backends, then measure the 64K window on RP2040/M33.
2. Port tagged strings and the compacting collector to the Thumb backends (the
   reference is implemented in `rvm`, `rv32.inc` and `src/x64rt.h`), and add
   error method values.
3. Port `gsc` to C only if the on-board edit/compile workflow is required;
   the RIR/VM split means TinyOS already runs the output.
