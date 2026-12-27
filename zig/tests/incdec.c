int main() {
    int i = 5;
    int a = i++;
    int b = ++i;
    int c = i--;
    int d = --i;
    return a + b * 2 + c * 3 + d * 4;
}
