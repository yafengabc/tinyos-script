int main() {
    unsigned char a[4] = {250, 251, 252, 253};
    int s = 0;
    for (int i = 0; i < 4; i++) {
        a[i]++;
        s += a[i];
    }
    return s % 251;
}
