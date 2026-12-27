int sum(int *p, int n) {
    int s = 0;
    int *end = p + n;
    while (p < end) {
        s += *p;
        p++;
    }
    return s;
}
int main() {
    int a[6] = {1, 2, 3, 4, 5, 6};
    int *q = a;
    q += 2;
    int first = *q;      /* 3 */
    q--;
    int second = q[1];   /* 3 */
    int *r = &a[4];      /* 5 */
    return sum(a, 6) + first + second + *r; /* 21 + 3 + 3 + 5 = 32 */
}
