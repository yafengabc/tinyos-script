double clamp(double v, double lo, double hi) {
    if (v < lo) return lo;
    if (v > hi) return hi;
    return v;
}
int main() {
    float x = 0.1f;
    float y = x + 0.2f;
    double z = 0.1 + 0.2;
    int c1 = (y == 0.3f);
    int c2 = (y < 0.3f);
    int c3 = (z == 0.3);
    int c4 = (z > 0.3);
    double w = z;
    w++;
    w--;
    w -= 0.05;
    int flag = c1 + c2 + c3 + c4;
    double t = flag > 1 ? 2 : 0.5;
    double v = clamp(7.5, 0.0, 3.25);
    printf("%d %d %d\n", c1, c2, c3);
    printf("%d %.6f\n", c4, t);
    printf("%.3f %.3f %.3f\n", (double)y, w, v);
    return (int)(t + v + w) % 256;
}
