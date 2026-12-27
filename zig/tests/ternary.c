int max(int a, int b) {
    return a > b ? a : b;
}
int main() {
    int x = 17;
    int y = 42;
    int m = max(x, y);
    int sign = x < 0 ? -1 : (x == 0 ? 0 : 1);
    int v = (m > 30 ? m - 16 : m + y) + (sign > 0 ? 10 : 20);
    return v;
}
