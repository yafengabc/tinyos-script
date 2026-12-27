/* b_fn.c — 函数调用 + 多局部变量（mem2reg 能不能值钱的唯一测点）
 *
 * 三个微基准（b_loop / b_loopv / b_sort）的热循环里已经没有一次 [rbp-..] 访存：
 * 值全部被地址折叠 / 局部提升吃进了寄存器。所以 mem2reg 在那三个上必然是 0。
 * 这个基准反过来构造"真的有栈槽"的形状：
 *   - 一个 8 寄存器的小解释器，寄存器是 8 个具名局部变量（不是数组）；
 *   - switch 8 路分派，每个分支读写不同的局部变量，活跃区间跨块；
 *   - 每次迭代还有一次 mix() 调用，调用前后局部变量必须落槽（无 RA 时）。
 * 如果 mem2reg / 局部提升真的有用，它应该主要在这里体现。
 *
 * 口径：zsc 与 gcc -O2 各跑 ≥1 s；全部状态用 unsigned，杜绝有符号溢出 UB，
 */
#include <stdio.h>

static int code[2048];

static int mix(int a, int b) { return (int)(((unsigned)a * 1103515245u + (unsigned)b + 12345u) & 0x7fffffffu); }

int main(void) {
    int i;
    unsigned int seed = 12345u;
    for (i = 0; i < 2048; i++) {
        seed = seed * 1103515245u + 12345u;
        code[i] = (int)((seed >> 8) & 63u);
    }
    unsigned pc = 0, acc = 0;
    unsigned r0 = 1, r1 = 3, r2 = 5, r3 = 7, r4 = 11, r5 = 13, r6 = 17, r7 = 19;
    unsigned steps = 0;
    while (steps < 500000000) {
        unsigned op = (unsigned)code[pc & 2047u];
        unsigned a = op & 3u, b = (op >> 2) & 3u;
        switch (op & 7) {
            case 0: acc += a * r0 + b; break;
            case 1: r1 = (unsigned)mix((int)r1, (int)acc); break;
            case 2: r2 ^= acc + a; acc = (acc << 1) ^ r2; break;
            case 3: r3 += r4 - b; break;
            case 4: r4 = (unsigned)mix((int)r4, (int)b) + r3; break;
            case 5: r5 ^= r6 + a; break;
            case 6: r6 += r5 - acc; break;
            default: r7 = (unsigned)mix((int)(r7 ^ b), (int)acc); break;
        }
        pc += 1u + (op & 3u);
        steps++;
    }
    printf("%u\n", acc + r0 + r1 + r2 + r3 + r4 + r5 + r6 + r7 + pc);
    return 0;
}
