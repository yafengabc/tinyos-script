typedef void *VoidPtr;

struct Box { void *data; int tag; };

void *pick(void *a, void *b, int which) {
    if (which) return a;
    return b;
}

int read_int(void *p) {
    int *q = p;
    return *q;
}

VoidPtr skip(VoidPtr p, int n) {
    return (char *)p + n;
}

unsigned long long addr_of(void *p) { return (unsigned long long)p; }
void *ptr_of(unsigned long long a) { return (void *)a; }

int main() {
    int x = 42;
    int y = 7;
    double d = 2.5;
    char s[8] = "abcdef";
    struct Box b = { &x, 3 };
    VoidPtr vp = &x;
    VoidPtr arr[3];
    arr[0] = &x;
    arr[1] = &d;
    arr[2] = s;
    int *ip = pick(&x, &y, 1);
    int *ip2 = pick(&x, &y, 0);
    void *vd = pick(&d, &x, 1);
    double *dp = vd;
    char *cp = arr[2];
    int r1 = read_int(vp);
    int r4 = read_int(&y);
    void *sk = skip((void *)&s[0], 2);
    char *skc = sk;
    unsigned long long ad = addr_of(&x);
    int *back = ptr_of(ad);
    void **pp = &vp;
    *pp = &y;
    int r2 = *(int *)*pp;
    b.data = &y;
    int r3 = *(int *)b.data;
    void *nullp = 0;
    void *t1 = 1 ? &x : vp;
    void *t2 = 1 ? vp : &y;
    int *t3 = 0 ? &x : (int *)0;
    void **qd = arr + 1;
    void *qv = qd[0];
    double *qdp = qv;
    printf("%d %d %d\n", *ip, *ip2, r1);
    printf("%d %d %.1f\n", r4, r3, *dp);
    printf("%s %s %d\n", cp, skc, *back);
    printf("%d %d %d\n", vp == (void *)&x, arr[0] == vp, arr[1] != 0);
    printf("%d %d\n", nullp == 0, (int)sizeof(void *));
    printf("%d %d %d\n", t1 == &x, *(int *)t2, t3 == 0);
    printf("%d %.1f\n", (int)sizeof(VoidPtr), *qdp);
    return (int)((*ip + *ip2 + r1 + r2 + r3 + (int)*dp + r4) % 256);
}
