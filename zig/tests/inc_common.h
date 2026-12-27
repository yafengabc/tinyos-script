#ifndef INC_COMMON_H
#define INC_COMMON_H
// Common definitions for the preprocessor test.
#define BASE 10 /* ten */
#define TWICE 2
struct Pt { int x; int y; };
static inline int addp(struct Pt *p) { return p->x + p->y + BASE; }
int ext_add(int a, int b);
#endif
