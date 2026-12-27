struct Pt {
    int x;
    int y;
};

struct Big {
    int a[3];
    double d;
    int tag;
};

struct Pt from_aux(struct Pt p);
int aux_sum(struct Big b);
