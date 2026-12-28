# zsc 体积量尺（rv32，`.text`）

给 `zig/docs/size-plan-rv32.md` 用的可复现量尺。只测**代码段字节**，不测 exe 总量、
不跑程序。

```powershell
# 1) 先建好编译器（zig-out\bin\zsc.exe 必须支持 --target=rv32）
zig build -Doptimize=ReleaseFast

# 2) 出表（默认语料 tests\size，30 个 rv32 用例）
pwsh tools\size_rv32.ps1

# 3) 落基线（每个阶段验收前做一次）
pwsh tools\size_rv32.ps1 -WriteBaseline docs\size-baseline-rv32.json

# 4) 改完再测，与基线比对；单例回退超过 2% 会标 REG
pwsh tools\size_rv32.ps1 -Baseline docs\size-baseline-rv32.json -FailOnRegress

# 5) 顺带比 rv32c（可选，本机有 rv32c 工程时）
pwsh tools\size_rv32.ps1 -Rv32c C:\Users\SONG\Documents\Projects\rv32c
```

口径（与 `bench/results.md` 一致）：

* `.text` 取 `riscv32-unknown-elf-objdump -h` 里所有 `.text*` 段的字节和，
  不含 `_start` 启动桩（对象文件里本来就没有）。
* 对手方固定 `clang --target=riscv32-unknown-elf -march=rv32imc -mabi=ilp32 -Oz`。
* 汇编统一由 `riscv32-unknown-elf-as` 做（zsc 自己出机器码，rv32c 出 .s），
  所以 RV32C 压缩在两边由同一个汇编器施加，比的是**我们喂给汇编器的指令序列**。
* 断言锚点：zsc 的 `-O2` 与 `-Oz` 必须给出相同字节数（`opt.zig` 的 Os/Oz 只动 x86），
  脚本对每个用例校验这一点，不一致就报 `DIFF`。
