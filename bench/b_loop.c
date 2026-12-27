/* loop: 56 x 200M integer iterations (1.12e10 total). The count is set so the
 * FASTEST compiler on this machine (gcc -O2, vectorised, 475 ms at 25 reps) still
 * spends >=1 s per run: below that, launch wobble and timer granularity are the
 * same order as a 1-2% codegen effect, and the ratio we care about gets noisy.
 * The outer repeat exists purely so one run stays above ~1 s: below that, launch
 * wobble and timer granularity are the same order as a 1-2% codegen effect.
 * The sum is accumulated into a global and printed, so no iteration can be
 * dropped as dead code. */
int acc;
int main() {
    int i;
    int s;
    int r;
    r = 0;
    while (r < 56) {
        s = 0;
        i = 0;
        while (i < 200000000) {
            s = s + i * 3;
            i = i + 1;
        }
        acc = acc + s;
        r = r + 1;
    }
    printf("loop=%d\n", acc);
    return 0;
}
