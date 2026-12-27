#include "multi1.h"

int shared_counter = 5;
static int secret = 11;

static int clash(int x) { return x + 1; }
static int bump(int x) { return x + secret; }

int aux1_add(int x) { return bump(x) + twice(shared_counter) + SHARED_ADD; }
int call_clash1(int x) { return clash(x); }
