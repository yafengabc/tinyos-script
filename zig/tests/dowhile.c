int main() {
    int n = 0;
    int s = 0;
    do {
        n++;
        if (n == 3) continue;
        s += n;
    } while (n < 6);
    return s;
}
