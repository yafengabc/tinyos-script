int main() {
    int a = 0xF0;
    int b = 0x0F;
    int c = (a & b) | (1 << 4);
    int d = (a ^ b) >> 2;
    int e = ~0;
    int f = 7;
    f &= 3;
    f |= 8;
    f ^= 1;
    f <<= 2;
    f >>= 1;
    return c + d + e + f + 1;
}
