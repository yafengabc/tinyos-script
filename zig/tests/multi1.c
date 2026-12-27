#include "multi1.h"

int clash(int x);
static int file_var = 9;
static int helper(int x) { return x + file_var; }

int counter(void) {
    static int c = 10;
    return ++c;
}

int main() {
    int c1;
    int c2;
    shared_counter += 10;
    printf("%d %d %d\n", aux1_add(3), aux2_add(4), helper(2));
    printf("%d %d %d\n", call_clash1(3), call_clash2(4), clash(2));
    c1 = counter();
    c2 = counter();
    printf("%d %d %d\n", twice(21), c1, c2);
    return (aux1_add(3) + aux2_add(4) + helper(2) + clash(2)) % 256;
}
