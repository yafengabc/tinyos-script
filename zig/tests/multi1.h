#ifndef MULTI1_H
#define MULTI1_H
#define SHARED_ADD 3
extern int shared_counter;
int aux1_add(int x);
int aux2_add(int x);
int call_clash1(int x);
int call_clash2(int x);
static inline int twice(int x) { return x * 2; }
#endif
