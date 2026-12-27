#include "cb_multi.h"

int add2(int a, int b) { return a + b; }

int main() {
    IntOp cb = get_static_cb();
    printf("%d %d %d\n", apply_cross(add2, 4, 5), apply_cross(mul10, 3, 4), global_cb(6, 7));
    printf("%d %d %d\n", global_cb_call(2, 9), cb(20, 6), cb == global_cb);
    printf("%d\n", apply_cross(global_cb, 5, 8));
    return (cb(50, 20) + apply_cross(add2, 1, 2)) % 256;
}
