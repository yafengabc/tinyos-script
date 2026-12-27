long long gbig = 5000000000LL;
unsigned long long gmask = 0xffffffffffffffffULL;
long long gfold = 1LL << 40;
long long garr[3] = {3000000000, -4000000000LL, 0};
int gi = 0xffffffff;

int main() {
    long long a = 4000000000;
    long long b = 5;
    b = 5000000000LL;
    unsigned int u = 0xffffffff;
    unsigned int v = 4294967295u;
    unsigned long long big = 18446744073709551615ULL;
    long long c = 0x100000000;
    long long d = 1LL << 40;
    unsigned long long h = 0x8000000000000000ULL;
    printf("%lld %lld %u\n", a, b, u);
    printf("%u %llu\n", v, big);
    printf("%lld %lld %llu\n", c, d, h);
    printf("%llx %llu %u\n", h, 010ULL, 0xffffffffU);
    long long m = -9223372036854775807LL - 1;
    printf("%lld %d\n", m, (int)(m == -9223372036854775807LL - 1));
    printf("%lld %llu %lld\n", gbig, gmask, gfold);
    printf("%lld %lld %d\n", garr[0], garr[1], gi);
    return (int)((a / 1000000000) + (c >> 32) + (d >> 38) + (big % 10));
}
