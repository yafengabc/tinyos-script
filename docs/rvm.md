# rvm — RIR8 interpreter

`rvm` executes a RIR8 image produced by `csc`:

```text
rvm [options] image [args...]
```

Direct execution (`rvm image [args...]`) prints only the program's own output.
Options before the image are:

```text
-s                    append the summary line after program output
-r reps               run reps times, print the summary
-q                    quiet program output
--                    end option parsing
```

Everything after the image path belongs to the IR program (`argv[0]` is the
image path; `rvm -- image -x` passes `-x` through).

## Summary line

With `-s` or `-r` the interpreter appends:

```text
result=17 ir=10 reps=1 exec_ms=0
```

- `result` — `main`'s return value;
- `ir` — instructions in the image;
- `reps` — repetitions requested;
- `exec_ms` — host milliseconds for the run;
- in summary mode, `page_miss` / `chunk_miss` counters follow when nonzero.

Native images from `rcc` print only the program's own output.

## Limits

| Resource | Limit |
|---|---:|
| Instructions (whole program) | paged from the image; header cap 65,536 |
| Global words | 1024 |
| String pool | 2048 B |
| Mutable arena | 1024 B |
| Functions | 512 |
| Spill slots per frame | 32 |
| Call frames | 44 |

The instruction array is **not** held in RAM: the interpreter keeps two
128-instruction decoded windows (about 5 KiB BSS) and a packed page cache in the
existing 8 KiB stack frame (2 x 256 x 8 B on the board, 8 slots on the host).
Each decoded window carries one extra slot with a refill sentinel, so sequential
execution does not test a bounds check on every instruction; relative branches
advance the instruction pointer directly when the target stays in the window.
The hot loop keeps only `ip`; `map_chunk()` precomputes in-chunk branch target
byte offsets, fuses hot sequences into single decoded records, and same-chunk
returns resume from packed chunk-offset return addresses.  `pc` is
reconstructed only for cross-chunk branches/returns or refill sentinels.
RIR fields are 32-bit so the dispatcher does not sign-extend 16-bit operands per
step.  TinyOS builds `rvm` at `-O2` (`user/rvm/opt`) for on-board speed.
An image that exceeds a limit stops with the named diagnostic and points at
the native `csc -> rcc` path.

## Execution model

- `main(int argc, char **argv)` and zero-argument `main` with `argc()` /
  `argv(i)` are supported; argument strings are copied into the arena tail on
  demand.
- `print`/`printf` write to stdout; `puts` adds a newline.
- Strings are arena offsets; a bounds violation prints `bounds` and exits 1.
- Native ids (GPIO/ADC/PWM/sleep/uptime) return 0 on the host; they exist so
  the same image links and runs — real peripheral behaviour is in `rcc` /
  TinyOS.
- Divide by zero in `/` and `%` yields 0; division follows C truncation.
  `INT_MIN / -1` yields `INT_MIN` and `INT_MIN % -1` yields 0, matching the
  RV32/Thumb-2 divide instructions.  `csc` applies the same rules when folding
  constants.
- Exit status is 0 on success, 1 for a load error or bounds failure, 2 for a
  usage error.

## Role in testing

`rvm` is the golden model for `csc` and the native backends: for every
interpreter-compatible program the RV32/Thumb image must print the same lines
(minus the summary).  `tools/test.py` checks `rvm` first and then builds and
validates the native images.  `tests/benchfib.c` remains the manual recursion
call-speed benchmark; `tests/benchfibmemo.c` is a separate memoized
algorithmic comparison and is not part of the golden runner.
