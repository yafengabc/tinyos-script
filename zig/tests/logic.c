int main() {
    int x = 5;
    int y = 0;
    if (x > 3 && y == 0) {
        y = 10;
    }
    if (x < 3 || y == 10) {
        y = y + 20;
    }
    if (!(x == 5)) {
        y = 99;
    }
    int b = (x == 5) + (y == 30);
    return y + b;
}
