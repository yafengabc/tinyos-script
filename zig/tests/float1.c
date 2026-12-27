int main() {
    double a = 1.5;
    double b = 2.25;
    double c = a + b * 2.0;
    double d = c / 3.0;
    int i = (int)(d * 100.0);
    printf("%.3f %.3f %d\n", c, d, i);
    return i;
}
