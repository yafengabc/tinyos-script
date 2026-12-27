int main() {
    int s = 0;
    for (int i = 0; i < 20; i++) {
        if (i % 3 == 0) continue;
        if (i > 15) break;
        s += i;
    }
    return s;
}
