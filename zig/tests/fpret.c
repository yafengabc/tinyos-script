int plus3(int x) { return x + 3; }
int mul3(int x) { return x * 3; }

int (*choose_fp(int k))(int) {
    return k ? mul3 : plus3;
}
