#include "structval1.h"

struct Pt from_aux(struct Pt p) {
    struct Pt r;
    r.x = p.y + 100;
    r.y = p.x + 200;
    return r;
}

int aux_sum(struct Big b) {
    return b.tag + b.a[0] + b.a[2];
}
