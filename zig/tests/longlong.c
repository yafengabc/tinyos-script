long long mul(long long a, long long b) {
    return a * b;
}
long long add(long long a, long long b) {
    return a + b;
}
int main() {
    long long x = 100000;
    long long y = mul(x, x);
    long long z = add(y, -y / 3);
    long long w = z >> 3;
    return (int)(w % 251);
}
