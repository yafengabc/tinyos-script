#include "multi1.h"

static int secret = 100;
static int bump(int x) { return x + secret; }

int clash(int x) { return x * 10; }
int aux2_add(int x) { return bump(x) + shared_counter + twice(1) + SHARED_ADD; }
int call_clash2(int x) { return clash(x); }
