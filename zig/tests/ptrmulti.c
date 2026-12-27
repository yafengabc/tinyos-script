struct Item { int id; double val; };

int *gptr;
int gvals[4] = {10, 20, 30, 40};

int *pick(int *a, int i) { return &a[i]; }

void swap(int **a, int **b) {
    int *t = *a;
    *a = *b;
    *b = t;
}

int sum_range(int *begin, int *end) {
    int s = 0;
    int *p = begin;
    while (p < end) { s += *p; p++; }
    return s;
}

struct Item *find_item(struct Item *arr, int n, int id) {
    for (int i = 0; i < n; i++) {
        if (arr[i].id == id) return &arr[i];
    }
    return 0;
}

int main() {
    int a[4] = {1, 2, 3, 4};
    int *p = &a[0];
    int *q = &a[3];
    long long d = q - p;
    int s = sum_range(p, &a[4]);
    int x = 7, y = 9;
    int *px = &x;
    int *py = &y;
    int **pp = &px;
    **pp = 11;
    swap(&px, &py);
    int via = **pp;
    *pp = &x;
    int v2 = **pp;
    struct Item items[3] = {{1, 1.5}, {2, 2.5}, {3, 3.5}};
    struct Item *it = find_item(items, 3, 2);
    struct Item *none = find_item(items, 3, 9);
    int *ar[3] = {&a[0], &a[1], &a[2]};
    int **pa = ar;
    pa[1] = &a[3];
    int r = *ar[1];
    gptr = &a[1];
    int gv = *gptr;
    printf("%lld %d\n", q - p, s);
    printf("%d %d %d\n", *px, *py, via);
    printf("%d %.1f %d\n", x, it->val, none == 0);
    printf("%d %d %.1f\n", v2, r, items[0].val);
    printf("%d %d %d\n", a[1], pick(a, 2)[0], gv);
    return (int)(d + s + *px + *py + r) % 256;
}
