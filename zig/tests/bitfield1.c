struct F {
    unsigned int a : 3;
    unsigned int b : 5;
    unsigned int c : 24;
};

struct G {
    unsigned int a : 3;
    unsigned int : 0;
    unsigned int b : 10;
    int s : 5;
    unsigned char ch : 3;
};

struct H {
    unsigned int x : 20;
    unsigned int y : 20;
};

struct F gf = {5, 19, 100000};
struct G gg = {6, 700, -9, 5};

int sum_g(struct G g) {
    return (int)g.a + (int)g.b + (int)g.s + (int)g.ch;
}

int main() {
    struct F f;
    f.a = 5;
    f.b = 19;
    f.c = 100000;
    printf("%d %d %d\n", (int)sizeof(struct F), (int)f.a, (int)f.b);
    printf("%d\n", (int)f.c);
    f.a += 2;
    f.b++;
    f.c -= 100;
    printf("%d %d %d\n", (int)f.a, (int)f.b, (int)f.c);

    printf("%d %d %d\n", (int)sizeof(struct G), (int)gf.a, (int)gf.b);
    printf("%d\n", (int)gf.c);
    printf("%d %d %d\n", (int)gg.a, (int)gg.b, (int)gg.s);
    printf("%d\n", (int)gg.ch);
    printf("%d\n", sum_g(gg));

    struct G g2;
    g2.a = 1;
    g2.b = 500;
    g2.s = -16;
    g2.ch = 7;
    printf("%d %d %d\n", (int)sizeof(struct G), (int)g2.a, (int)g2.b);
    printf("%d %d %d\n", (int)g2.s, (int)g2.ch, sum_g(g2));
    g2 = gg;
    printf("%d %d %d\n", (int)g2.a, (int)g2.b, (int)g2.s);

    struct H h;
    h.x = 1048575;
    h.y = 777777;
    printf("%d %d %d\n", (int)sizeof(struct H), (int)h.x, (int)h.y);
    h.y = h.x;
    printf("%d %d\n", (int)h.x, (int)h.y);
    return 0;
}
