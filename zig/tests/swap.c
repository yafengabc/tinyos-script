void swap(int *a, int *b) {
    int t = *a;
    *a = *b;
    *b = t;
}
int main() {
    int x = 11;
    int y = 29;
    swap(&x, &y);
    return x * 5 + y; /* 55 + 11 = 66 */
}
