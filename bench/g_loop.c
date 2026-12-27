#include <time.h>
int main() {
    int i;
    int s;
    long t0;
    long t1;
    s = 0;
    i = 0;
    t0 = clock();
    while (i < 200000000) { s = s + i * 3; i = i + 1; }
    t1 = clock();
    printf("loop=%d us=%d\n", s, (int)(t1 - t0));
    return 0;
}
