#include <math.h>
#include <stdio.h>

int main(void) {
    double x = 0.5;
    printf("%.4f %.4f %.4f\n", sin(x), cos(x), tan(x));
    printf("%.4f %.4f %.4f\n", asin(x), acos(x), atan(x));
    printf("%.4f %.4f %.4f\n", atan2(x, 1.0), exp(1.0), log(2.5));
    printf("%.4f %.4f %.4f\n", log10(100.0), pow(2.0, 10.0), fmod(7.5, 2.0));
    printf("%.3f %.3f\n", pow(2, 3) + sin(0), fmod(-5.5, 2.0));
    return ((int)pow(3, 2) + (int)log10(100.0)) % 256;
}
