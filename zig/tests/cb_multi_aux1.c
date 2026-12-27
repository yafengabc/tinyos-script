#include "cb_multi.h"

int mul10(int a, int b) { return a * b + b; }
static int sub_local(int a, int b) { return a - b; }

IntOp global_cb = mul10;

IntOp get_static_cb(void) { return sub_local; }
int apply_cross(IntOp op, int a, int b) { return op(a, b); }
int global_cb_call(int a, int b) { return global_cb(a, b); }
