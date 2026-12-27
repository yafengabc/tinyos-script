/* b_sw.c — 16 路随机 switch：比较链 vs 跳转表的交叉点在哪
 *
 * b_fn 里只有 7 路（case 0..6 + default），实测跳转表反而慢 1.4%。
 * 这个基准把路数抬到 16，用来判断"跳转表没用"是路数太少还是机制问题。
 *
 * 口径同 b_fn：全部 unsigned，500M 步，每路工作量一样（只是常量不同），
 * 这样两版之间唯一的差别就是分派本身。
 */
#include <stdio.h>

static unsigned code[2048];

int main(void) {
    int i;
    unsigned int seed = 12345u;
    for (i = 0; i < 2048; i++) {
        seed = seed * 1103515245u + 12345u;
        code[i] = (seed >> 8) & 63u;
    }
    unsigned pc = 0, acc = 0;
    unsigned r0 = 1, r1 = 3, r2 = 5, r3 = 7, r4 = 11, r5 = 13, r6 = 17, r7 = 19;
    unsigned steps = 0;
    while (steps < 500000000) {
        unsigned op = code[pc & 2047u];
        unsigned a = op & 3u, b = (op >> 2) & 3u;
        switch (steps & 15u) {
            case 0:  r0 += a + b; break;
            case 1:  r1 ^= a * 3u + b; break;
            case 2:  r2 += a * 5u - b; break;
            case 3:  r3 ^= a + b * 7u; break;
            case 4:  r4 += a * 9u + b; break;
            case 5:  r5 ^= a * 11u + b; break;
            case 6:  r6 += a * 13u - b; break;
            case 7:  r7 ^= a * 15u + b; break;
            case 8:  acc += a * 17u + b; break;
            case 9:  acc ^= a * 19u + b; break;
            case 10: r0 += a * 21u - b; break;
            case 11: r1 ^= a * 23u + b; break;
            case 12: r2 += a * 25u + b; break;
            case 13: r3 ^= a * 27u + b; break;
            case 14: r4 += a * 29u - b; break;
            default: r5 ^= a * 31u + b; break;
        }
        pc += 1u + (op & 3u);
        steps++;
    }
    printf("%u\n", acc + r0 + r1 + r2 + r3 + r4 + r5 + r6 + r7 + pc);
    return 0;
}
