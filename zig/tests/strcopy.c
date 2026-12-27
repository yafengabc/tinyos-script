int main() {
    char src[] = "abcdef";
    char dst[8];
    int i = 0;
    while (src[i]) {
        dst[i] = src[i];
        i++;
    }
    dst[i] = 0;
    printf("%s len=%d\n", dst, i);
    printf("%c%c\n", dst[0], dst[i - 1]);
    return i;
}
