int main() {
    int a[4] = {10, 20, 30, 40};
    int *p = a;
    int *q = &a[2];
    int eq = p == a;
    int ne = p != q;
    int v = 0;
    while (p != q) {
        v += *p;
        ++p;
    }
    return v + eq * 5 + ne * 7; /* 30 + 5 + 7 = 42 */
}
