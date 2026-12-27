int main() {
    char s[6] = {104, 101, 108, 108, 111, 0};
    char *p = s;
    int len = 0;
    while (*p) {
        len++;
        p++;
    }
    char c = s[1];
    return len * 10 + (c - 100);
}
