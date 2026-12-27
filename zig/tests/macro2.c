#define MAX(a, b) ((a) > (b) ? (a) : (b))
#define ADD(a, b) ((a) + (b))
#define STR(x) #x
#define XSTR(x) STR(x)
#define CAT(a, b) a##b
#define XCAT(a, b) CAT(a, b)
#define PASTE3(a, b, c) a##b##c
#define EMPTY()
#define CALL(f, x) f(x)
#define INC(x) ((x) + 1)
#define SUMVAR(first, ...) ((first) + (__VA_ARGS__))
#define SUM3(a, b, ...) ((a) + (b) + (__VA_ARGS__))
#define FIRSTVAR(first, ...) (first)
#define SELF(x) SELF(x)

#define cat_target 42
#define M_CONST 5

#if MAX(3, 4) == 4 && ADD(1, 2) == 3
#define M_OK 1
#else
#define M_OK 0
#endif

int main(void) {
    int foo1 = 7;
    int CAT(foo, 2) = 11;
    int PASTE3(bar, 1, 2) = 13;
    int x = MAX(MAX(1, 9), 4);
    int y = XCAT(M, _CONST);
    int z = CALL(INC, 6);
    printf("%d %d %d\n", x, y, z);
    printf("%d %d %d\n", foo1, foo2, bar12);
    printf("%s %s\n", STR(hello world), STR("a\nb"));
    printf("%s\n", XSTR(M_CONST));
    printf("%d %d %d\n", SUMVAR(1, 2), SUM3(1, 2, 3), FIRSTVAR(8, 9, 10));
    printf("%d %d %d\n", EMPTY() 4, M_OK, XCAT(cat, _target));
    return (x + y + z + foo1 + foo2 + bar12 + M_OK) % 256;
}
