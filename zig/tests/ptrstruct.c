struct Bag {
    int *nums[3];
    int n;
};

int *get_first(int *a);
int **get_ref(int **pp);

struct Bag *fill(struct Bag *b, int *a, int n) {
    for (int i = 0; i < n; i++) b->nums[i] = &a[i];
    b->n = n;
    return b;
}

int *get_first(int *a) { return &a[0]; }

int **get_ref(int **pp) { return pp; }

void bump_all(struct Bag *b, int k) {
    for (int i = 0; i < b->n; i++) *b->nums[i] += k;
}

int main() {
    int vals[3] = {5, 6, 7};
    struct Bag bag = {{&vals[0], &vals[1], &vals[2]}, 3};
    struct Bag *pb = fill(&bag, vals, 3);
    bump_all(pb, 10);
    int s = 0;
    for (int i = 0; i < pb->n; i++) s += *pb->nums[i];
    int **ref = get_ref(pb->nums);
    int rv = **ref;
    int fv = *get_first(vals);
    struct Bag **ppb = &pb;
    (*ppb)->n = 2;
    int **castp = (int **)ref;
    printf("%d %d %d\n", s, rv, fv);
    printf("%d %d %d\n", pb->n, **castp, *get_first(vals));
    printf("%d\n", pb == &bag);
    return s % 256;
}
