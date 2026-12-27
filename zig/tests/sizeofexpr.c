struct S { int a; char b; double c; };
int garr[5];
int f(int x) { return x + 1; }

int main(void) {
    int x = 3;
    int a[4];
    char *p = 0;
    struct S s;
    int c = 0;
    int v = (c = 1, c + 2, c * 10);
    printf("%d %d %d\n", (int)sizeof(x), (int)sizeof(a), (int)sizeof(garr));
    printf("%d %d %d\n", (int)sizeof(s), (int)sizeof(x + 1.5), (int)sizeof(p));
    printf("%d %d\n", (int)sizeof("hello"), (int)sizeof(f(1)));
    printf("%d %d %d\n", v, c, (int)sizeof(s.a) + (int)sizeof(s.c));
    for (x = 0, c = 0; x < 3; x++, c += 2) {}
    printf("%d %d %d\n", x, c, (int)sizeof(a[0]));
    return (v + c + x) % 256;
}
