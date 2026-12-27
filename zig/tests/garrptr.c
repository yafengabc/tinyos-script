int buf[6];
void fill(int *p, int n, int base) {
    for (int i = 0; i < n; i++) {
        *p = base + i * 2;
        p++;
    }
}
int main() {
    fill(buf, 6, 3);
    int s = 0;
    int *p = buf;
    for (int i = 0; i < 6; i++) s += p[i];
    return s % 199;
}
