/* loop with an unknown trip count: the bound lives in a volatile global, so no
   compiler can fold the loop away at compile time (clang does that to b_loop.c).
   26 x 200M = 5.2e9 iterations: >=1 s for every compiler measured here (fastest
   side is gcc at ~1.35 s), so per-run noise stays well under the effects we chase. */
volatile int N = 200000000;
volatile int REPS = 26;
int acc;
int main() {
    int i;
    int s;
    int r;
    r = 0;
    while (r < REPS) {
        s = 0;
        i = 0;
        while (i < N) {
            s = s + i * 3;
            i = i + 1;
        }
        acc = acc + s;
        r = r + 1;
    }
    printf("loopv=%d\n", acc);
    return 0;
}
