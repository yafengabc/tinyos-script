#include <stdio.h>

int fn_0(int x);

int fn_1(int x);

int fn_2(int x);

int fn_3(int x);

int fn_4(int x);

int fn_5(int x);

int fn_6(int x);

int fn_7(int x);

int fn_8(int x);

int fn_9(int x);

int fn_10(int x);

int fn_11(int x);

int fn_12(int x);

int fn_13(int x);

int fn_14(int x);

int fn_15(int x);

int fn_16(int x);

int fn_17(int x);

int fn_18(int x);

int fn_19(int x);

int fn_20(int x);

int fn_21(int x);

int fn_22(int x);

int fn_23(int x);

int main(void) {
    int s = 0;
    int i;
    for (i = 0; i < 4; i += 1) {

        s += fn_0(i + 0);

        s += fn_1(i + 1);

        s += fn_2(i + 2);

        s += fn_3(i + 3);

        s += fn_4(i + 4);

        s += fn_5(i + 5);

        s += fn_6(i + 6);

        s += fn_7(i + 7);

        s += fn_8(i + 8);

        s += fn_9(i + 9);

        s += fn_10(i + 10);

        s += fn_11(i + 11);

        s += fn_12(i + 12);

        s += fn_13(i + 13);

        s += fn_14(i + 14);

        s += fn_15(i + 15);

        s += fn_16(i + 16);

        s += fn_17(i + 17);

        s += fn_18(i + 18);

        s += fn_19(i + 19);

        s += fn_20(i + 20);

        s += fn_21(i + 21);

        s += fn_22(i + 22);

        s += fn_23(i + 23);

    }
    printf("many TU sum=%d\n", s);
    return s % 256;
}
