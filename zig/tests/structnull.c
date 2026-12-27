struct Node {
    int val;
    struct Node *next;
};
int count_nodes(struct Node *p) {
    int n = 0;
    while (p) {
        n++;
        p = p->next;
    }
    return n;
}
int main() {
    struct Node a;
    struct Node b;
    a.val = 1;
    a.next = &b;
    b.val = 2;
    b.next = 0;
    struct Node *p = &a;
    int ok1 = (p != 0);
    int ok2 = (b.next == 0);
    int ok3 = !b.next;
    int n = count_nodes(p);
    struct Node *q = (n > 1) ? p : 0;
    printf("%d %d %d\n", ok1, ok2, ok3);
    printf("%d\n", n);
    printf("%d %d\n", q->val, q->next->val);
    return (ok1 + ok2 + ok3) * 10 + n;
}
