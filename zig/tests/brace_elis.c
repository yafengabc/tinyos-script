
int gm[2][3] = {1, 2, 3, 4, 5, 6};
int gm2[2][3] = {{1, 2}, {4, 5}};
int gpart[3][2] = {{9}, 8};
struct P { int a; int b; };
struct Box { int v[3]; struct P p[2]; int tail; };
struct Box gbox = {1, 2, 3, 4, 5, 6, 7};
struct Box gbox2 = {{1, 2}, {{3, 4}, {5, 6}}, 7};
struct P gp2[3] = {1, 2, 3};
char gs[8] = "abc";

int main(void) {
    int lm[3][4] = {1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12};
    int lm2[2][3] = {{1, 2}, {4, 5}};
    int lp[3][2] = {{7}, 8};
    struct Box lb = {10, 20, 30, 40, 50, 60, 70};
    struct Box lb2 = {{1, 2}, {3, 4}, 5};
    int uarr[] = {11, 22, 33, 44};
    char ls[] = "hi";

    printf("%d %d %d\n", gm[1][2], gm2[1][0], gm2[1][1]);
    printf("%d\n", gm2[0][2]);
    printf("%d %d %d\n", gpart[0][0], gpart[0][1], gpart[1][0]);
    printf("%d\n", gpart[2][1]);
    printf("%d %d %d\n", gbox.v[2], gbox.p[0].a, gbox.p[1].b);
    printf("%d %d\n", gbox.tail, gbox2.p[0].b);
    printf("%d %d %d\n", gs[0], gs[3], gs[7]);
    printf("%d\n", (int)sizeof(uarr) / (int)sizeof(uarr[0]));
    printf("%d %d %d\n", lm[2][3], lm2[1][1], lm2[1][2]);
    printf("%d %d\n", lp[0][1], lp[1][0]);
    printf("%d %d %d\n", lb.v[1], lb.p[1].a, lb.tail);
    printf("%d %d\n", lb2.v[2], lb2.tail);
    printf("%d %d %d\n", uarr[3], (int)sizeof(ls), (int)sizeof(uarr));
    printf("%c\n", ls[1]);
    printf("%d %d %d\n", gp2[0].a, gp2[1].a, gp2[1].b);
    return (gm[1][2] + gm2[0][2] + gbox.tail + uarr[1]) % 256;
}
