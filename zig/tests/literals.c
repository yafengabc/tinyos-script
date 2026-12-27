int main() {
    int h = 0x1F;
    int o = 077;
    int d = 10;
    return (h + o + d) & 0x7F;
}
