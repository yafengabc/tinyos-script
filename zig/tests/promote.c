int main() {
    unsigned char uc = 200;
    signed char sc = -100;
    int a = uc + sc;
    unsigned int u = 10;
    int neg = -5;
    int cmp1 = neg < u;
    int cmp2 = neg < 10;
    long long big = uc;
    unsigned long long ub = (unsigned int)-1;
    int hi = (int)(ub >> 32);
    return a + cmp1 + cmp2 + (int)(big % 7) + hi;
}
