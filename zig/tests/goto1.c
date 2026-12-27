int main() {
    int i = 0;
    int s = 0;
    int j = 0;
again:
    if (i >= 10) goto done;
    i = i + 1;
    if (i % 2 == 0) goto again;
    s += i;
    goto again;
done:
    printf("sum = %d" " (odd 1..9)\n", s);
    j = 5;
back2:
    j--;
    if (j > 0) goto back2;
    (void)s;
    (void)printf("ok\n");
    return (s + j) % 256;
}
