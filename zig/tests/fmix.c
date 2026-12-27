double mix(int a, double b, int c, double d) {
    return a * b + c * d;
}
float fmix(float x, float y) {
    return x * y + 1.5f;
}
int take(double x) {
    return (int)(x * 10.0) % 251;
}
int main() {
    double r = mix(2, 1.5, 3, 0.25);
    float f = fmix(2.0f, 3.0f);
    int t = take(r);
    printf("%.2f %.2f %d\n", r, (double)f, t);
    return t;
}
