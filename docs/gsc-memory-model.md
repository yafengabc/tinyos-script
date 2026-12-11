# gsc memory model: tagged strings and compacting GC

Status: phase 1 (tagged handles) and phases 3/4 (non-moving compaction) are
implemented in `rvm`, the x64 backend and the RV32 backend, gated behind
`gsc -tags`.  The Thumb backends reject tagged images with an explicit error.
Untagged images and the default test matrix are unchanged.

This document is the plan for replacing the current conservative arena sweep
with a precise, compacting collector.  It is deliberately separate from
`gsc.md` because it changes the RIR3 ABI and both runtimes.

## Why

The current arena is a first-fit block allocator with a conservative
mark-sweep.  `rcc: advance arena mark clearing by block size` fixed a real
bug, but two limits remain:

- **Fragmentation**: a mixed workload (150 `fmt.Errorf` calls followed by a
  300-byte string built with `+`) has only ~600 bytes live but often no
  contiguous ~600-byte hole.  Extending the arena did not fix it.
- **Imprecise roots**: strings are raw offsets, so any integer that happens
  to equal a payload offset can pin a dead block.  Error boxes and stale
  stack words make this visible in mixed programs.

The runtime already uses a precise mark for heap objects by payload index.
Strings need the same quality of identity.

## Goals

- Reclaim dead arena blocks without fragmentation.
- Keep string handles to one word; keep RIR2 images working.
- One implementation shared by `rvm` and `rcc` RV32.
- No goroutines (single-threaded), so no atomics or write barriers.
- A failed collection must panic with code 8, never hang or corrupt.

## Non-goals

- General-purpose moving GC for heap objects.
- Goroutines, channels or concurrent collection.
- Automatic reference counting (rejected: ownership analysis across
  containers, interfaces, closures and panic unwinding is larger and riskier).

## Representation

Dynamic string handles are tagged arena offsets:

```
bit 29 set  -> dynamic string, low 29 bits are the payload offset
bit 29 clear -> static literal offset or empty string (0)
```

- Static literals stay in the image below the dynamic region and remain
  untagged.
- Empty string stays `0`.
- `ARENA_TAG = 0x20000000`, `ARENA_MASK = 0x1fffffff`.
- Every string operation masks the tag before indexing:
  `STRLEN`, `STRCMP`, `STRJOIN`, `STRSLICE`, `STRCPY`, `STRCAT`, `ATOI`,
  `LOADB`, `STOREB`, `PRINTSTR`, panic strings and error boxes.
- A negative offset (null string, `-1`) is never masked.

Dynamic allocation returns tagged handles.  RIR2 programs keep using
untagged offsets; masking only happens when the tag bit is set.

### Error boxes

`errors.New` and `fmt.Errorf` store the message handle directly in box word 1.
The old `+1` encoding is removed: the box tag already distinguishes a plain
message from a custom method.  Removing `+1` is required so the collector can
match a tagged message to its block.

## Arena layout

```
literals | block0 | block1 | ... | free space
```

Each block has a four-byte header:

```
bits 0..29  total size in bytes (multiple of four)
bit 30      allocated
bit 31      marked
```

Payload starts at `header + 4`.  The dynamic region starts at the first
four-byte-aligned byte after the literals.  Allocation is first-fit; splitting
and coalescing are as today.

## Roots

Tagged handles make roots self-identifying, so no per-slot type map is
required for strings.  The collector scans:

- static globals `g[0..hbase)`
- native stack / `rvm` frame registers and spill slots
- the ARG buffer
- every payload word of every allocated heap block
- the panic value

Only words with bit 29 set are candidates.  A candidate is live if, after
masking, it equals the payload offset of an allocated block.

This removes the integer false-positive problem.  A tag collision with an
ordinary integer is possible but requires the integer to be in the tagged
range and to exactly match a live payload; tests treat that as a correctness
bug rather than a design assumption.

## Compaction

Collection runs only when a first-fit allocation fails.

1. **Mark**: clear all mark bits, scan roots, set the mark bit on each live
   block.
2. **Plan**: walk the block chain from the arena start.  For every marked
   block, assign `new_offset` at the current packing point and advance by its
   size.  Record the mapping in the old header.  Unmarked blocks are skipped.
3. **Move**: copy each live payload down to `new_offset + 4`, then rewrite the
   header at `new_offset`.
4. **Fix roots**: scan the same roots again.  For every tagged word, mask it,
   find the old block, and replace the word with `tag | new_offset`.
5. **Trim**: set the arena top to the end of the last live block.

Because the mapping is stored in old headers and blocks are packed downward,
the move is a forward `memmove` (destination <= source).  No side table is
needed, which keeps the native implementation small.

Root fixing must include helper frames: `L_join`, `L_slice`, `L_scat` and
`L_salloc` keep string operands in their own stack frames while they call the
collector.  Scanning the whole native stack for tagged words covers them.

## Frame metadata (phase 2)

Tagged strings alone make the collector correct.  Frame metadata is still
useful to keep dead stack words from delaying reclamation and to prepare for
precise heap roots:

- Add a `ROOTS lo,hi` RIR3 instruction at each function entry with a bitmap
  of spill slots that can hold a string or a heap pointer.
- `rcc` reads it when emitting the prologue and stores it in the frame; it is
  not executed at run time.
- Store the previous SP in the frame so the collector can walk generated
  frames and scan only their spill slots, plus a conservative helper region.
- `rvm` can use the same bitmap to narrow its frame scan.

This is an optimisation for precision, not a prerequisite for compaction.

## RIR3 ABI changes

- Tag bit on dynamic string handles.
- `errors.New` / `Errorf` message words lose the `+1` bias.
- Optional `ROOTS lo,hi` function-entry instruction (ignored by old `rvm`
  images if absent; new `rcc` falls back to "all slots").
- No image section changes: the bitmap travels in the instruction stream.

## Current state (2026-12-11)

- **Phase 1**: done in `rvm` and the x64 runtime.  `gsc -tags` sets the header
  marker, stores error messages without the `+1` bias, and every string verb
  masks the handle.  `tests/gsc/tagged/errorlive.go` fails untagged (the live
  message is reclaimed and the box points at the churn string) and passes
  tagged.
- **Phase 3**: done in x64 and `rvm` (mark, plan, fix roots, forward move,
  tail-free block).  The mixed 150-error + 300-concatenation workload now
  prints `item 149: ok` / `600` on both, with identical `gc=71`.
- **Phase 4**: done in RV32.  The same mark/plan/fix/move algorithm is emitted
  by `rv32.inc`; all 56 tagged cases (55 `tests/gsc` programs plus
  `tests/gsc/tagged/errorlive.go`) pass on TinyOS QEMU rv32.  `tgcmix`
  (150 errors + 300 concatenations) and the tagged
  `arenagc`/`errorgc`/`errorlive` cases cover the stress paths.  The move
  table is two 512-entry `uint16_t` arrays (2 KiB); a tagged image only
  reserves it when the program contains `STRJOIN`, `STRSLICE` or `STRALLOC`,
  so literal-only images keep the untagged window.  While porting, the arena
  collector's heap-payload scan was found to start from `g[hbase]` (the block
  header) instead of word `hbase`, so no heap word was ever scanned; tagged
  error messages in boxes exposed it.  Thumb still rejects tagged images.

## Phases

### Phase 1: tags and masks, no moving

- Add the tag constant and `smask` to `rvm` and `rcc`.
- Mask every string operation and tag every dynamic allocation result.
- Remove the error-message `+1`.
- Keep the current mark-sweep, now tag-aware.
- Tests: all existing cases; 500 errors; 800 small concatenations; mixed
  150 errors + 300 concatenations; QEMU on `rvm` and `rcc`.

Exit criterion: all three stress programs pass on both backends, and a
deliberately fragmented case does not panic.

### Phase 2: precise frame roots

- Emit `ROOTS` and add the frame linkage in `rcc`.
- Scan generated spill slots by bitmap; scan helper frames conservatively.
- Keep the conservative fallback for images without `ROOTS`.

### Phase 3: compaction in `rvm`

- Implement mark, plan, move and root fixing.
- Add an internal `-arena-compact` debug toggle for bisecting.
- Stress with long loops and assertions that every tagged root still points
  at an allocated payload after collection.

### Phase 4: compaction in `rcc` RV32

- Port the same phases to the assembly emitter.
- Reuse the block format and the helper-frame scan.
- Verify with QEMU and the T3/T4 matrix in `AGENTS.md`.

### Phase 5: cleanup

- Remove dead conservative paths where the fallback is no longer needed.
- Update `spec/rir3.md`, `docs/rvm.md`, `docs/rcc.md` and `docs/gsc.md`.
- Report text/BSS/RAM changes and regenerate the gsc size table.

## Testing

- Host: `python tools/test_gsc.py`, `python tools/test.py`, `go vet`.
- Native: QEMU `rv32` for every phase, including the three stress programs.
- New regression cases:
  - `tests/gsc/arenagc.go` (concatenation loop)
  - `tests/gsc/errorgc.go` (error loop)
  - a mixed error + concatenation case once phase 1 is stable
- Never weaken a test to get green.  A phase that does not pass is reverted,
  not marked skipped.

## Risks and mitigations

- **Missing mask**: one unmasked offset reads or writes outside the arena.
  Mitigation: central `smask` on both backends; test every string verb.
- **Helper roots missed during move**: operands live only in helper frames.
  Mitigation: scan the whole native stack for tagged words before and after
  moving.
- **Frame metadata drift**: prologue/epilogue and `ROOTS` encoding must stay
  in sync between `gsc` and `rcc`.  Mitigation: one source of truth in
  `rv32.inc`, asserts during emission, and QEMU tests.
- **Layout-dependent native bug**: the earlier tag prototype failed only at
  specific allocation histories.  Mitigation: stage 1 is non-moving and must
  pass stress tests before stage 3 starts.
- **RIR2 compatibility**: mask only tagged words; leave untagged paths
  untouched.

## Rollback

Each phase is a separate commit.  Phase 1 can be reverted without touching
the collector; phases 3/4 can be reverted to the non-moving tag-aware sweep.
The stable baseline is `4ccc213 rcc: advance arena mark clearing by block
size`.
