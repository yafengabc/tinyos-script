int main() {
    int i = 0;
    int s = 0;
    for (; i < 5; ) {
        s += i;
        i++;
    }
    int j = 0;
    for (j = 0; ; j++) {
        if (j == 3) break;
        s += 10;
    }
    return s;
}
