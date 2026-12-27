const int CI = 10;
const double CD = 1.5;
const int ARR[2] = {3, 4};
struct P { int x; int y; };
const struct P GP = {5, 6};
const char *MSG;

int use(const int x, int const y, const int *p, const struct P *sp) {
    int local = x + y;
    const int k = *p;
    int const k2 = sp->y;
    const char *t = "ok";
    return local + k + k2 + *t;
}

int main() {
    int v = 7;
    int * const cp = &v;
    const int *pc = &v;
    const struct P *pp = &GP;
    MSG = "hello";
    int r = use(1, 2, &v, pp);
    printf("%d %d %.1f\n", r, CI, CD);
    printf("%d %d %d\n", *pc, ARR[1], cp == &v);
    printf("%d %d %s\n", pp->x, GP.y, MSG);
    return r % 256;
}
