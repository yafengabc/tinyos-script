#include <time.h>
int main() {
    int t0; int t1;
    t0 = clock();
    t1 = clock();
    printf("d=%d clk=%d\n", t1 - t0, CLOCKS_PER_SEC);
    return 0;
}
