struct Node {
    int val;
    struct Node *next;
};
struct P2 {
    int x;
    int y;
};
struct Rect {
    struct P2 a;
    struct P2 b;
    int tag;
};
struct Mixed {
    char c;
    int i;
    double d;
    short s;
    char name[6];
};

struct Node gnodes[3] = {{10, 0}, {20, 0}, {30, 0}};
struct Rect gbox = {{1, 2}, {11, 22}, 99};
struct Mixed gm = {'A', 7, 2.5, -3, "hello"};

int sum_nodes(struct Node *p, int n) {
    int s = 0;
    for (int i = 0; i < n; i++) {
        s += p->val;
        p++;
    }
    return s;
}

void scale_p2(struct P2 *p, int k) {
    p->x = p->x * k;
    p->y *= k;
}

int main() {
    struct Node nodes[3];
    nodes[0].val = 10;
    nodes[1].val = 20;
    nodes[2].val = 31;
    nodes[0].next = &nodes[1];
    nodes[1].next = &nodes[2];
    nodes[2].next = 0;

    int s = 0;
    struct Node *cur = &nodes[0];
    for (int i = 0; i < 3; i++) {
        s += cur->val;
        cur = cur->next;
    }

    struct Rect r = {{1, 2}, {3, 4}, 7};
    struct Rect c = r;
    c.a.x = 100;
    scale_p2(&r.b, 5);
    int *px = &r.a.y;
    *px = *px + 1;

    struct Mixed m = {'Z', 42, 1.25, -9, "world"};
    struct Mixed m2 = {'Q'};
    struct Mixed m3 = m;
    m3.name[0] = 'W';
    m3.i += 8;

    int sz = sizeof(struct Mixed) + sizeof(struct Rect) + sizeof(struct P2) + sizeof(struct Node *);
    printf("%d %d\n", s, sum_nodes(gnodes, 3));
    printf("%d %d %d\n", r.a.x, r.a.y, r.b.x);
    printf("%d %d %d\n", r.b.y, c.a.x, c.tag);
    printf("%d %d %.2f\n", m.i, m.s, m.d);
    printf("%s %s %c\n", m.name, m3.name, m3.c);
    printf("%d %d %.1f\n", m2.i, m2.s, m2.d);
    printf("%d %d %d\n", m3.i, gbox.b.y, gbox.tag);
    printf("%c %.2f %s\n", gm.c, gm.d, gm.name);
    printf("%d\n", sz);
    return s + sum_nodes(gnodes, 3) + gbox.b.y + gm.i;
}
