typedef int BinOp(int, int);
typedef int (*F)(int);

int add2(int a, int b) { return a + b; }
int sub2(int a, int b) { return a - b; }
int mul2(int a, int b) { return a * b; }

int sq(int x) { return x * x; }
int twice(int x) { return 2 * x; }
int inc1(int x) { return x + 1; }

int (*gops[3])(int) = {sq, twice, inc1};
BinOp *gbin[3] = {add2, sub2, mul2};

F choose(int k) {
    if (k == 0) return sq;
    if (k == 1) return twice;
    return inc1;
}

int apply_bin(BinOp *op, int a, int b) { return op(a, b); }
int apply_bin2(BinOp op, int a, int b) { return op(a, b); }

int sum_farr(int (*farr[])(int), int n, int x) {
    int s = 0;
    int i;
    for (i = 0; i < n; i += 1) s += farr[i](x);
    return s;
}

struct Table { int (*ops[3])(int); BinOp *single; };

int main(void) {
    int (*loc[3])(int) = {sq, twice, inc1};
    int (**pp)(int);
    F f = sq;
    struct Table t = {{sq, twice, inc1}, mul2};
    typedef int (*TArr[3])(int);
    TArr ta = {inc1, twice, sq};

    pp = &f;
    printf("%d %d\n", (*pp)(5), (*(*pp))(6));
    *pp = twice;
    printf("%d %d\n", (*pp)(5), (*gops[0])(7));

    printf("%d %d %d\n", gbin[0](9, 4), gbin[1](9, 4), gbin[2](9, 4));
    printf("%d %d %d\n", apply_bin(&add2, 7, 3), apply_bin(&mul2, 7, 3), apply_bin2(add2, 7, 3));

    printf("%d %d %d\n", sum_farr(loc, 3, 4), sum_farr(gops, 3, 5), choose(2)(10));
    printf("%d %d %d\n", t.ops[0](6), t.ops[1](6), t.single(3, 4));
    printf("%d %d %d\n", ta[0](4), ta[1](4), ta[2](4));
    return (sum_farr(gops, 3, 2) + apply_bin2(mul2, 3, 5)) % 256;
}
