int fact(int n) {
    int r = 1;
    int i = 2;
    while (i <= n) {
        r = r * i;
        i = i + 1;
    }
    return r;
}
int main() {
    return fact(5);
}
