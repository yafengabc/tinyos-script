int main() {
    unsigned int u = -1;
    unsigned int h = u >> 1;
    int sh = (int)(u >> 31);
    unsigned int one = 1;
    int cmp = (-1 < one);
    unsigned int d = 1000000000 % 7;
    unsigned int q = u / 3;
    return (int)(h % 100) + sh + cmp * 10 + (int)d + (int)(q % 100);
}
