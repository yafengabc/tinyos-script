int (*choose_fp(int))(int);

int main(void) {
    int (*p)(int) = choose_fp(1);
    printf("%d %d %d\n", choose_fp(0)(10), p(7), choose_fp(1)(p(4)));
    return (choose_fp(0)(5) + p(5)) % 256;
}
