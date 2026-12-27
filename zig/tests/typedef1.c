typedef enum { MODE_A, MODE_B = 4, MODE_C } Mode;
typedef struct { int a; int b; } Pair;
typedef struct Node Node;
struct Node { int v; Node *next; };
typedef Node *NodePtr;
typedef unsigned char u8;
typedef long long i64;
typedef int *iptr;
typedef int **ipp;

struct Holder {
    const Pair pair;
    NodePtr head;
    u8 tag;
};

int count(NodePtr p) {
    int n = 0;
    while (p) { n++; p = p->next; }
    return n;
}

NodePtr push(NodePtr head, Node *n) { n->next = head; return n; }

int main() {
    Mode m = MODE_C;
    Pair ps[2] = {{1, 2}, {3, 4}};
    Node nodes[3];
    nodes[0].v = 10; nodes[1].v = 20; nodes[2].v = 30;
    NodePtr head = 0;
    head = push(head, &nodes[0]);
    head = push(head, &nodes[1]);
    head = push(head, &nodes[2]);
    struct Holder h = {ps[0], head, 200};
    i64 big = 987654321;
    big = big * 1000;
    int arr[2] = {7, 8};
    iptr p = arr;
    ipp pp = &p;
    int const *cp = arr;
    printf("%d %d %d\n", m, MODE_A, MODE_B);
    printf("%d %d %d\n", h.pair.b, count(h.head), h.head->next->v);
    printf("%d %d %lld\n", h.tag, **pp, big);
    printf("%d %d\n", *cp, (int)sizeof(Pair));
    return (m + count(h.head) + **pp) % 256;
}
