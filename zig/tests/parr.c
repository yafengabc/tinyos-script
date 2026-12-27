int dot(int *a, int *b, int n) {
    int s = 0;
    for (int i = 0; i < n; i++) s += a[i] * b[i];
    return s;
}
int main() {
    int x[4] = {1, 2, 3, 4};
    int y[4] = {5, 6, 7, 8};
    return dot(x, y, 4) % 200;
}
