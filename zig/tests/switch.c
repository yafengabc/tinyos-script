int classify(int x) {
    int r = 0;
    switch (x) {
        case 0: r = 10; break;
        case 1:
        case 2: r = 20; break;
        case 3: r = 30;
                /* fallthrough */
        case 4: r += 5; break;
        default: r = 99;
    }
    return r;
}
int main() {
    int s = 0;
    for (int i = 0; i <= 6; i++) s += classify(i);
    return s - 200;
}
