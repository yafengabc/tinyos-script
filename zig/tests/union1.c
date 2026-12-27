union U {
    int i;
    char c[4];
    double d;
};

struct Wrap {
    int tag;
    union U u;
};

union U make_u(int v) {
    union U r;
    r.i = v;
    return r;
}

int sum_u(union U u) {
    return u.i + u.c[0];
}

int main() {
    union U u;
    u.i = 0x41424344;
    printf("%d %d %d\n", u.c[0], u.c[1], u.c[2]);
    printf("%d\n", u.c[3]);
    printf("%d %d\n", (int)sizeof(union U), (int)sizeof(struct Wrap));

    union U g = {0x12345678};
    union U *pu = &g;
    printf("%d %d\n", g.i, pu->i);

    struct Wrap w;
    w.tag = 7;
    w.u.i = 100;
    printf("%d %d\n", w.tag, w.u.i);

    union U v = make_u(1000);
    v.c[0] = 5;
    printf("%d %d\n", sum_u(v), v.i);

    union U arr[2];
    arr[0].i = 11;
    arr[1].i = 22;
    printf("%d %d\n", arr[0].i, arr[1].i);

    u = g;
    printf("%d\n", u.i);
    return 0;
}
