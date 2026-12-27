#include "structval1.h"

struct Pt make_pt(int x, int y) {
    struct Pt p;
    p.x = x;
    p.y = y;
    return p;
}

struct Pt add_pt(struct Pt a, struct Pt b) {
    struct Pt r;
    r.x = a.x + b.x;
    r.y = a.y + b.y;
    return r;
}

struct Big make_big(int k) {
    struct Big b;
    b.a[0] = k;
    b.a[1] = k + 1;
    b.a[2] = k + 2;
    b.d = k * 0.5;
    b.tag = k + 10;
    return b;
}

int sum_big(struct Big b) {
    return b.a[0] + b.a[1] + b.a[2] + b.tag + (int)b.d;
}

struct Pt apply(struct Pt (*fn)(struct Pt, struct Pt), struct Pt a, struct Pt b) {
    return fn(a, b);
}

int fib_pt(int n, struct Pt p) {
    if (n <= 0) return p.x;
    struct Pt q;
    q.x = p.x + p.y;
    q.y = p.x;
    return fib_pt(n - 1, q);
}

int main() {
    struct Pt p = make_pt(3, 4);
    struct Pt q = {10, 20};
    struct Pt r = add_pt(p, q);
    printf("%d %d\n", r.x, r.y);
    printf("%d %d\n", make_pt(7, 8).x, add_pt(p, q).y);

    r = p;
    r.x += 5;
    printf("%d %d\n", p.x, p.y);
    printf("%d %d\n", r.x, r.y);

    struct Big b = make_big(4);
    printf("%d %d %d\n", (int)sizeof(struct Big), sum_big(b), b.tag);
    b.a[1] = 100;
    printf("%d %.1f\n", sum_big(b), b.d);

    struct Pt s = apply(add_pt, p, q);
    printf("%d %d\n", s.x, s.y);
    printf("%d\n", fib_pt(6, make_pt(1, 1)));
    struct Pt a2 = from_aux(q);
    printf("%d %d %d\n", a2.x, a2.y, aux_sum(b));
    return 0;
}
