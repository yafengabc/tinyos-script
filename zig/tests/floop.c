double newton_sqrt(double x) {
    double g = x;
    for (int i = 0; i < 30; i++) {
        g = 0.5 * (g + x / g);
    }
    return g;
}
int main() {
    double s = newton_sqrt(2.0);
    double h = 0.0;
    for (double x = 1.0; x <= 4.0; x += 0.5) h += 1.0 / x;
    printf("%.6f %.6f\n", s, h);
    return (int)(s * 1000.0) % 256;
}
