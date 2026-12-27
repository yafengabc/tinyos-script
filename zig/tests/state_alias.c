// Regression: a value derived from a local that is *also* written back in the
// same statement must not be re-materialised after the write.
//
// `seed = seed * M + C;` then `(seed >> 8)` in the next statement used to fold
// the whole chain of `seed * M + C` into the use site; the chain's leaf re-read
// `seed` from the register peep had already overwritten with the *new* seed, so
// the update ran twice (and the shifted table was off by one element).
int printf(const char *fmt, ...);

static int tbl[64];

int main(void) {
    unsigned seed = 12345u;
    unsigned sum = 0;
    int i;
    for (i = 0; i < 64; i++) {
        seed = seed * 1103515245u + 12345u;
        tbl[i] = (int)((seed >> 8) & 31u);
        sum += (seed >> 3) & 1023u;
        if (i == 7) printf("mid %u %d\n", seed, tbl[i]);
    }
    // Same shape as a call argument, which goes through the remat path.
    seed = seed * 1103515245u + 12345u;
    printf("arg %u\n", (unsigned)((seed >> 8) & 31u));
    printf("end %u %u %d %d\n", seed, sum, tbl[0], tbl[63]);
    return 0;
}
