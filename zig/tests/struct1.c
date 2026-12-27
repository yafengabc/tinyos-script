struct Point {
    int x;
    int y;
};
int main() {
    struct Point p = {3, 4};
    struct Point q;
    q = p;
    q.x = q.x + 10;
    printf("%d %d %d\n", p.x, p.y, q.x);
    printf("%d\n", q.y);
    return q.x + q.y;
}
