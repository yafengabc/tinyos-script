/* rv32 speed harness for tools\bench_rv32_qemu.ps1.
 *
 * Compiled once by clang (rv32imc_zicsr) and linked with every candidate
 * object, so the harness itself is identical across compilers.
 *
 * Prints three hex fields: REPS, nop-loop cycles, main-loop cycles.
 * The nop loop has the same shape (call + add + loop) as the main loop, so
 * (main - nop) / REPS is the per-call cost with loop overhead removed.
 *
 * Counters come from mcycle under `qemu -icount shift=0`: deterministic and
 * ~1 count per retired instruction (measured 199,493 for a 200,002-instruction
 * loop, i.e. ~0.3% quantization).
 */

#ifndef REPS
#define REPS 1
#endif

extern int main(void);

static volatile unsigned long SINK;

static unsigned long rdcycle_(void) {
    unsigned long t;
    __asm__ volatile ("csrr %0, mcycle" : "=r"(t));
    return t;
}

static void putc_(char c) {
    *(volatile unsigned char *)0x10000000u = (unsigned char)c;   /* 16550 THR */
}

static void puthex_(unsigned long v) {
    char buf[9];
    int i;
    for (i = 7; i >= 0; i--) {
        unsigned d = (unsigned)(v & 15u);
        buf[i] = (char)(d < 10u ? '0' + d : 'a' + d - 10u);
        v >>= 4;
    }
    buf[8] = '\n';
    for (i = 0; i < 9; i++)
        putc_(buf[i]);
}

static int __attribute__((noinline)) nopfn(void) {
    return 0;
}

void bench_entry(void) {
    unsigned long tn0, tn1, t0, t1;
    unsigned acc = 0;
    int i;

    tn0 = rdcycle_();
    for (i = 0; i < REPS; i++)
        acc += (unsigned)nopfn();
    tn1 = rdcycle_();
    SINK = acc;

    t0 = rdcycle_();
    for (i = 0; i < REPS; i++)
        acc += (unsigned)main();
    t1 = rdcycle_();
    SINK = acc;

    puthex_((unsigned long)REPS);
    puthex_(tn1 - tn0);
    puthex_(t1 - t0);
}
