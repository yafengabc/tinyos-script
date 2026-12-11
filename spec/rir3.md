# RIR3 (experimental, gsc only)

RIR3 extends the RIR2 image with a small heap.  It keeps the 20-byte
instruction record, the function table and the string/arena sections, so
`rvm` can share almost all of its dispatch loop.

`rcc` has three levels in this branch:

- **RV32** accepts RIR3 and implements `ALLOC/MEMCPY/MEMSET/PANIC` plus the
  RIR3 integer operators (`AND/OR/XOR/ANDNOT/SHL/SHR`) with the
  same conservative mark-sweep heap.  Its roots are the native stack from the
  current SP to the initial SP, `ARG`, and static globals; the stack already
  contains RIR spill slots and saved registers.  All `tests/gsc` cases,
  including the GC stress programs, match `rvm` on TinyOS QEMU.
- **x64** (host only, `RCC_ARCH_X64`) accepts RIR2 and RIR3, emits C and
  compiles a Windows PE with the runtime in `src/x64rt.h`.  It exists for
  source-level debugging and differential testing against `rvm`; it is not a
  TinyOS image.
- **Thumb-1/Thumb-2** still accept RIR2 only; an RIR3 image is rejected with
  `RIR3 is RV32-only in this branch`.

## Header (32 bytes)

| offset | field | meaning |
|---:|---|---|
| 0 | magic | `"RIR3"` |
| 4 | nir | instruction records |
| 8 | gsize | total words in `g[]`, including the heap |
| 12 | entry | entry instruction (main) |
| 16 | nfuncs | function table entries |
| 20 | strsize | read-only string-pool bytes |
| 24 | dsize | initial mutable-arena bytes |
| 28 | hbase | first heap word; `g[0..hbase)` are static globals |

Bit 30 of `hbase` is the tagged-string marker written by `gsc -tags`; decoders
mask it off before using the heap split.  Tagged images store dynamic string
handles as `0x20000000 | payload_offset` (bit 29), while static literals and
the empty string stay untagged.  `rvm`, RV32 `rcc` and the x64 backend mask
the tag in every string operation, use it to identify arena roots precisely,
and compact live blocks when allocation fails.  The Thumb backends reject a
tagged RIR3 image instead of misreading every handle.

Layout is unchanged after the header: `nir * 20` instruction records,
`nfuncs * 4` entry PCs, `strsize` bytes, `dsize` bytes.

RIR2 images are still detected by their own magic and keep their old limits
(512 global words, 16 spill slots).  RIR3 permits up to 2048 global words and
48 spill slots.

## Heap

`g[hbase..gsize)` is one contiguous heap managed by a **conservative
mark-sweep** collector.  Each block has a one-word header:

```text
bits  0..29  size in words, including the header
bit      30  allocated
bit      31  mark
```

`ALLOC` returns the payload word index (`header+1`), or `0` on failure.  The
whole payload is zeroed.  The initial image contains one free block covering
the heap; there is no free-list pointer stored in the payload, so free blocks
cannot look like roots.

Opcodes added after RIR2's `R_NATIVEC`:

```text
ALLOC   size_reg -> dst_off
MEMCPY  dst, src, len        ; word copies inside g[]
MEMSET  dst, val, len
PANIC   code_reg
AND     a, b -> d            ; RIR3 integer operators used by gsc
OR      a, b -> d
XOR     a, b -> d
ANDNOT  a, b -> d            ; a &^ b
SHL     a, b -> d            ; defined for counts >= 32 (result 0)
SHR     a, b -> d            ; arithmetic, counts >= 32 give the sign
STRJOIN a, b -> d            ; concatenate two arena strings
STRSLICE s, lo, hi -> d      ; substring, bounds already checked by gsc
PUTCHAR a                    ; write the low byte of a register
CALLR   fn_reg, dst, argc    ; indirect call; fn_reg holds function index+1
PANICSET val, tag            ; set the panic (tag 1 = int, 2 = string)
PANICJ  target               ; branch when a panic is active
RECOVER dst                  ; dst = 1 and clear the panic when active
PANICEND                     ; print "panic: <value>" and exit
STRALLOC n -> d              ; allocate n arena bytes as a managed block
```

`gsc` compiles panic/recover cooperatively: a `PANICSET` is followed by a
jump to the function's defer epilogue, and every user call is followed by
`PANICJ` to the same epilogue.  Deferred calls run there; `RECOVER` in one
of them clears the flag and the function returns normally, otherwise the
caller's `PANICJ` continues the unwind.  `main` ends with `PANICEND` when the
flag survives.

`gsc` images use the mutable arena for strings.  Offset 0 is the empty
string and literals follow.  Dynamic strings are allocated as blocks with a
four-byte header (size plus allocated/mark bits) after the literals;
`STRJOIN`/`STRSLICE`/`STRALLOC` use a first-fit allocator.  When allocation
fails, a conservative mark-sweep over globals, heap payloads, frames, the ARG
buffer and the panic value frees unreachable blocks and coalesces neighbours.
Exhaustion still panics with code 8, and the image is reloaded from its initial
bytes for each `rvm` rep.  `fmt.Errorf` builds its message from ordinary
blocks, so messages become collectable once the error value dies.

## Roots and collection

Roots are:

- `rvm`: static globals `g[0..hbase)`, every frame's registers and spill
  slots, and the 16-word `ARG` buffer;
- `rcc` RV32: static globals, the native stack from the current SP to the
  initial SP (RIR spills and saved registers included), and `ARG`.

A root word that points at a payload word is marked; marked object payloads
are scanned the same way.  This is why the collector is conservative: an
integer that happens to equal a heap offset can retain an object, but it can
never free a live one.  No object moves, so slices keep their word offsets.

`gsc` clears the scratch slots and all 16 physical registers at every
statement boundary.  Without that, a stale pointer in a temporary would pin
the previous slice and the heap would fill with unreachable blocks.

Collection is triggered only when `ALLOC` cannot find a free block.  The
sweep coalesces adjacent free blocks; there is no compaction.  A mark-stack
overflow aborts the collection instead of freeing anything.

## Limits

| Resource | RIR2 | RIR3 |
|---|---:|---:|
| global words | 512 | 2048 |
| spill slots | 16 | 48 |
| heap | none | `gsize-hbase` words |
| arena bytes | 512 | 2048 |
| frames | 32 | 32 |
| instruction cap | 65 536 | 65 536 |

`gsc -heap N` chooses the heap size (default 1024 words = 4 KiB).
