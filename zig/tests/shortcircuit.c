int side(int x) {
    return x;
}
int main() {
    int a = 0;
    int r = 0;
    if (0 && side(1)) {
        r = 100;
    }
    if (1 || side(1)) {
        r = r + 20;
    }
    int v = (0 && 1) || (1 && 2);
    a = (7 > 3) && (2 < 4);
    return r + v * 5 + a * 10;
}
