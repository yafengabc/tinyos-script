# csc — C frontend

`csc` compiles the TinyOS scripting subset of C into an RIR8 image:

```text
csc input.c output.rir8
```

The output is a register IR, not machine code.  `rvm` interprets it and `rcc`
turns it into a native ELF.  The format and opcode list are documented in
[`rir8.md`](rir8.md); this page is about the compiler itself.

## Compilation model

The source is **streamed**, not loaded into one buffer:

1. **Pass 1** scans the file: string pool, global layout, struct layout and
   function signatures.  Function bodies are skipped with `skip_balanced()`, so
   a file of any size works.
2. The file is rewound (`lseek(fd, 0, 0)`).
3. **Pass 2** re-reads it and compiles **one function at a time**: parse the
   body into the AST, run the optimizer, allocate registers, append the IR, and
   reset the AST/IR scratch for the next function.

Only the function table has to survive the whole program.  That table is a
compact `Sig` (name offset, entry pc, parameter types, return type) plus a name
pool, so 256 functions cost roughly what 32 used to.

## Optimizer

After a function body is parsed:

1. constant folding (integers and Q16.16) happens in the parser;
2. straight-line copy propagation (`copy_prop`);
3. unreachable straight-line code after `JMP`/`RET`/`HALT` is cleared until
   the next possible branch target (`trim_unreachable`); this removes the
   parser's appended default `return` when the body already returns;
4. peephole rewrites (`peephole`), including fallthrough branches whose target
   is the next instruction;
5. dead pure definitions (`dce`);
6. affine induction expressions in straight-line canonical loops
   (`strength_reduce_loops`) rewrite `(i * c) + inv` into a running accumulator
   incremented by `c` at the loop tail, removing the per-iteration multiply
   and add while proving the expression temporary dead with a CFG liveness
   check;
7. loop-invariant constants and immediate operands are hoisted to the loop
   preheader (`hoist_loop_consts`) and converted to register forms where that
   removes per-iteration immediate materialisation;
8. canonical loops with no exits and a positive even constant bound are
   unrolled 2x, or 4x for small bodies (<= 12 instructions) whose bound is
   divisible by four (`unroll_loops`), duplicating the body around the
   induction increment (internal body branches are allowed and retargeted
   within each copy) while sharing the hoisted preheader constants;
9. NOP compaction with branch remap (`compact`);
10. register allocation (`regalloc_one`) with spill slots through
    `LOADL`/`STOREL`.

At code generation, a `while` or `for` comparison whose RHS is an integer
literal keeps that literal in a temporary register emitted before the loop;
the loop header then uses `R_Jxx` register compare instead of rematerializing
the immediate (including wide constants) every iteration.  The IR pass after
DCE extends the same idea to repeated constants and immediate operands inside
loop bodies, including wide arithmetic/compare immediates and `R_MOD`/`R_DIV`
divisors.  The accumulator initialiser is inserted before the preheader
constant run and its update before the tail `R_INC`, preserving the canonical
constant/loop-tail shapes used by `rcc`.

Call arguments are evaluated into temporaries first, then emitted as one
contiguous `R_ARG` block before `R_CALL`.  This keeps nested calls in arguments
from overwriting earlier argument slots and lets `rcc` forward short argument
lists in registers without changing RIR8 semantics.

## Limits

| Limit | Host build | Board build (`__riscv` / `__arm__`) |
|---|---:|---:|
| AST nodes per function | 4096 | 512 |
| IR instructions per function | 1024 | 256 |
| Functions per program | 1024 | 256 |
| Symbols | 128 | 128 |
| Struct types / fields | 16 / 8 | 8 / 8 |
| String pool | 2048 B | 2048 B |
| Byte arena | 1024 B | 1024 B |
| Declaration/field text | per function, 3072 B | same |

Hitting one prints a diagnostic and exits non-zero; nothing is truncated
silently.  The board limits are still below the host's (IR 256, 96 vregs,
256 functions), so programs past those ceilings are compiled on the host and
only `rcc` runs on the target; the 40-byte node layout lets the current tests
including `bigbody` and `hugeir` fit the board AST cap.

## AST representation

An AST node is 40 bytes on the 32-bit targets:

```c
uint64_t hash;        /* 64-bit FNV-1a of an identifier; N_DECL: text offset */
union { Node *lhs; Node *els; Node *args; };   /* disjoint by node kind */
Node *rhs;
Node *cond;
union { Node *body; Node *then; };             /* N_IF uses then, not body */
Node *next;
union { int val; uint32_t field_off; };        /* disjoint by node kind */
uint16_t alen, line;
uint16_t kind : 6, stype : 5, ftype : 1, ctype : 2;
```

The overlaid pointers and payloads are never live on the same node kind:
`IF` uses `cond/then/els`, `FOR` uses `lhs/cond/rhs/body`, calls use `args`,
and blocks/loops use `body`; `val` is only on literal/format/case nodes while
`field_off` is only on struct-member nodes.  Compared with the previous 56-byte
layout, the board AST pool doubles from 256 to 512 nodes with about 6 KiB more
BSS.

The other board tables were compacted too (32-bit sizes): `Sig` 20 → 16 B
(`name_off`/`entry_pc` are u16, and the function-entry range is checked before
narrowing), `Sym` 96 → 48 B (u16 fields plus packed flags), `StructType`
360 → 306 B (field offsets/sizes are already bounded by 64 words),
`RIR` 20 → 16 B (op is u8, c/d are i16), `LoopCtx` 268 → 140 B,
`SwitchCtx` 132 → 68 B, `BreakRef` 8 → 4 B, plus narrower register-allocator
arrays.  Together those save about 10 KiB of BSS and ~1.3 KiB of optimizer
stack, so the 512-node AST pool plus compact tables use about 3.8 KiB less
BSS than the old 256-node layout did.  With the 48-byte `Sym`, 128 symbols
use the same 6 KiB that 64 symbols used at 96 bytes; the larger table shares
all global names plus the current function's parameters and locals.

Identifiers are hashes; the symbol, function, struct and constant tables keep
the real names, so a collision (equal hash, different spelling) is detected at
insertion and reported instead of silently merging.  Declarations and dotted
field paths are the only node text kept, in a scratch pool reset per function.

## Native functions

Besides string builtins (`strlen`, `strcmp`, `strlcpy`, `strlcat`, `atoi`,
`print`/`printf`/`puts`), a small native table is available:

| Name | Args | Returns |
|---|---|---|
| `gpio_count/mode/write/read` | 0-2 | some |
| `adc_count/read`, `pwm_count/set/off` | 0-3 | some |
| `sleep`, `uptime` | 0-1 | some |
| `run(path)` | 1 string | child exit code |
| `open(path)`, `create(path)` | 1 string | fd or -1 |
| `read(fd, buf, len)`, `write(fd, buf, len)` | int, string, int | bytes or -1 |
| `close(fd)`, `unlink(path)` | 1 | 0 or -1 |
| `capture(path, buf, cap)` | string, string, int | bytes captured |
| `readdir(index, buf, len)` | int, string, int | name length or 0 |
| `isdir(path)` | string | 1 dir, 0 file, -1 error |

`run()` spawns the program and waits; it does not replace the caller.  File paths and buffers are arena offsets; `read`/`write` move bytes through the 512-byte mutable arena.  The
argument is checked to be a string (`csc` rejects `run(42)`).  The host `rvm`
returns -1 because it has no child processes; QEMU/boards exercise it.

## Output and diagnostics

The output starts with the `RIR8` magic; no filename suffix is required.
Parse and codegen errors name the source line, e.g. `csc: AST full at line 30`.

## Testing

`python tools/test.py` builds `csc`, compiles every program in `tests/`, and
checks the `rvm` output before building the native image.  `rvm` pages the
instruction array in, so even the ~3k-instruction cases are interpreted; only
the programs that need a TinyOS filesystem or child processes are target-only.
