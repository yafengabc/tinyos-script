enum Color { RED, GREEN, BLUE };
enum Flags { F_NONE = 0, F_A = 1, F_B = 2, F_AB = F_A | F_B, F_NEG = -1, F_NEXT };
enum Color gc = GREEN;
int gv = BLUE + F_B;

int sw(enum Color c) {
    switch (c) {
        case RED: return 1;
        case GREEN: return 2;
        case BLUE: return 3;
        default: return 0;
    }
}
int main() {
    enum Color c = BLUE;
    enum Flags f = F_AB;
    int arr[3] = {RED, GREEN, BLUE};
    int s = 0;
    for (int i = 0; i < 3; i++) s += arr[i];
    printf("%d %d %d\n", c, f, F_NEXT);
    printf("%d %d %d\n", sw(RED), sw(c), sw((enum Color)9));
    printf("%d %d %d\n", gc, gv, s);
    printf("%d %d %d\n", (int)sizeof(enum Color), F_NEG, F_AB | F_B);
    return (c + f + sw(c) + s + F_NEXT) % 256;
}
