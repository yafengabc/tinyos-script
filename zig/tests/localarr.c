int main() {
    int a[5] = {4, 8, 15, 16, 23};
    int s = 0;
    for (int i = 0; i < 5; i++) s += a[i];
    a[2] = 1;
    a[3] = a[2] + 2;
    int b[4] = {7};
    s += a[2] + a[3] + b[0] + b[3];
    return s; /* 66 + 1 + 3 + 7 + 0 = 77 */
}
