int add3(int a, int b, int c) {
    return a + b + c;
}
int mul(int a, int b) {
    return a * b;
}
int main() {
    return add3(1, 2, mul(3, 4));
}
