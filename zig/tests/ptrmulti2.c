struct Box {
    int v;
    struct Box *ref;
    struct Box **link;
};
int *gp = 0;
int *garr[3] = {0, 0, 0};

int **idpp(int **p) { return p; }

struct Box *pick_box(struct Box *arr, int i) { return &arr[i]; }

int main() {
    int x = 5;
    int *p = &x;
    int **pp = &p;
    int ***ppp = &pp;
    ***ppp = 42;
    int **back = idpp(pp);
    **back += 8;

    int a[5] = {0, 10, 20, 30, 40};
    int *u = &a[1];
    int *v = &a[4];
    long long d1 = v - u;
    long long d2 = u - v;
    int *z = (int *)0;
    int zc = (z == 0);

    struct Box boxes[3] = {{1, 0, 0}, {2, 0, 0}, {3, 0, 0}};
    struct Box *target = &boxes[2];
    boxes[1].link = &target;
    boxes[1].ref = *boxes[1].link;
    int via = ((*boxes[1].link)->v == 3) + (boxes[1].ref->v == 3) * 2;
    *boxes[1].link = &boxes[0];
    int via2 = (*boxes[1].link)->v;

    struct Box *bp = pick_box(boxes, 1);
    struct Box **bpp = &bp;
    int bv = (*bpp)->ref->v;
    int via3 = (bpp != 0) ? (*bpp)->v : -1;

    struct Box *b0 = &boxes[0];
    struct Box *b2 = &boxes[2];
    long long bd = b2 - b0;

    gp = &x;
    garr[1] = &a[2];
    int gv = *garr[1];
    int gpv = *gp;

    printf("%lld %lld %d\n", d1, d2, zc);
    printf("%d %d %d\n", x, **pp, via);
    printf("%lld %d %d\n", bd, gv, gpv);
    printf("%d %d %d\n", via2, bv, via3);
    return (int)(x + d1 - d2 + via + via2) % 256;
}
