int main() {
    int a = -42;
    unsigned int u = -1;
    long long big = 1234567;
    big = big * 1000000;
    printf("%d %d %u\n", a, 100, u);
    printf("%x %X %ld\n", u, u, 12345);
    printf("|%5d|%-5d|\n", 42, 42);
    printf("|%05d|%05d|\n", -7, 7);
    printf("%s=%d hex=%X\n", "val", 255, 255);
    printf("%c%c%c\n", 'a', 'b', 'c');
    printf("big=%lld\n", big);
    return 0;
}
