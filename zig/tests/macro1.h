#ifndef MACRO1_H
#define MACRO1_H
#define M_BASE 10
#define M_TWICE(x) ((x) * 2)
#define M_LONG(a, b) \
    ((a) + (b) + \
     M_BASE)
#endif
