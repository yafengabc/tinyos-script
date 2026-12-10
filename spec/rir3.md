# RIR3 (experimental, gsc only)

RIR3 extends the RIR2 image with a small heap.  It keeps the 20-byte
instruction record, the function table and the string/arena sections, so
`rvm` can share almost all of its dispatch loop.

`rcc` has two levels in this branch:

- **RV32** accepts RIR3 and implements `ALLOC/MEMCPY/MEMSET/PANIC` with a
  bump allocator over the same `g[hbase..gsize]` words.  It does **not**
  collect: programs that rely on the heap being reused still need `rvm`.
  `gsc`'s `hello/arith/slice/append` match on TinyOS QEMU; the GC stress
  tests are rvm-only.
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
```

## Roots and collection

Roots are:

- static globals `g[0..hbase)`;
- every register and spill slot of every frame (active and stale);
- the 16-word `ARG` staging buffer.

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
| frames | 32 | 32 |
| instruction cap | 65 536 | 65 536 |

`gsc -heap N` chooses the heap size (default 1024 words = 4 KiB).
