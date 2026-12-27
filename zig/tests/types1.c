int main() {
    char c = 120;
    c += 20;
    int a = c;
    unsigned char uc = 250;
    uc += 10;
    int b = uc;
    short s = 30000;
    s += 10000;
    int d = s;
    int x = (unsigned char)-1;
    int y = (char)200;
    return (a + 200) + b + (d % 7 + 7) + (x == 255) + (y == -56) * 3;
}
