# Toolchain notes

The pipeline is:

```text
source.c --csc--> RIR8 image --rvm--> run
                              \--rcc--> native ELF/LZ4TOS
```

- [`csc.md`](csc.md) — the C frontend: streaming two-pass model, optimizer,
  AST layout, limits, diagnostics.
- [`rvm.md`](rvm.md) — the interpreter: usage, summary line, limits, exit
  codes, role as the golden model.
- [`rcc.md`](rcc.md) — the native backend: backend selection, ELF/LZ4TOS
  layout, RV32 and Thumb-2/Thumb-1 ABIs, code generation, limits and testing.
- [`../README.md`](../README.md) — project overview and calibrated RP2350
  benchmark comparisons (Cortex-M33 and Hazard3; clang, TinyGo, MicroPython).
- [`rir8.md`](rir8.md) — RIR8 encoding, wide records, chunk/page cache,
  limits, measurements and command-line arguments.

The TinyOS integration (pinned copies, `[features] rir`, board configs) is in
[`../port/tinyos/README.md`](../port/tinyos/README.md).
