#ifndef CB_MULTI_H
#define CB_MULTI_H
typedef int (*IntOp)(int, int);
int add2(int a, int b);
int mul10(int a, int b);
int apply_cross(IntOp op, int a, int b);
extern IntOp global_cb;
IntOp get_static_cb(void);
int global_cb_call(int a, int b);
#endif
