typedef int (*BinOp)(int, int);
typedef double (*MathOp)(double, double);
typedef void (*Sink)(int);

int add(int a, int b) { return a + b; }
int sub(int a, int b) { return a - b; }
int mul(int a, int b) { return a * b; }
int inc(int x) { return x + 1; }
int square(int x) { return x * x; }
double fdadd(double a, double b) { return a + b; }
double fdmul(double a, double b) { return a * b; }

int note_count = 0;
void note(int x) { note_count += x; }

BinOp gop = add;
int (*gsub)(int, int) = sub;
int (*gs)(int) = square;

struct Handler { BinOp fn; const char *name; };
struct Handler gh = {mul, "mul"};

struct R { int (*fn)(int); };
struct R gr = {square};

int apply(int (*f)(int, int), int a, int b) { return (*f)(a, b); }
int apply2(BinOp f, int a, int b) { return f(a, b); }
BinOp pick_op(int which) {
    if (which == 0) return add;
    if (which == 1) return &sub;
    return 0;
}

int main() {
    BinOp local = sub;
    int (*direct)(int) = inc;
    local = gop;
    direct = gs;
    MathOp mop = fdmul;
    Sink sink = note;

    printf("%d %d %d\n", gop(2, 3), gsub(9, 4), local(7, 2));
    printf("%d %d %d\n", apply(add, 4, 5), apply2(mul, 3, 6), (*local)(10, 3));
    printf("%d %d %d\n", direct(8), gr.fn(5), gh.fn(6, 7));
    printf("%s %d %d\n", gh.name, pick_op(0)(3, 4), pick_op(1)(20, 5));
    printf("%.2f %.2f\n", mop(2.5, 4.0), (fdadd)(1.25, 2.5));
    sink(5);
    (void)note(7);
    printf("%d %d %d\n", note_count, !sink, local == add);
    BinOp t = note_count > 0 ? add : sub;
    printf("%d %d %d\n", t(5, 6), gop == 0, (int)sizeof(BinOp));
    if (gsub != 0) printf("nonnull\n");
    struct Handler lh = {add, "add"};
    lh.fn = mul;
    printf("%d %s\n", lh.fn(9, 4), lh.name);
    goto after;
    note(1000);
after:
    return (gop(1, 2) + gsub(8, 3) + direct(3) + gr.fn(2)) % 256;
}
