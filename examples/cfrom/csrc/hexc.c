#include "hexc.h"
#include <stdio.h>
#include <stdlib.h>
struct Counter { int n; };
static int iabs(int x) { return x < 0 ? -x : x; }
int hex_distance(int q1, int r1, int q2, int r2) {
    int dq = q1 - q2, dr = r1 - r2;
    return (iabs(dq) + iabs(dr) + iabs(dq + dr)) / 2;
}
double half(double x) { return x / 2; }
bool is_even(long n) { return n % 2 == 0; }
const char *greet(const char *name) { static char buf[64]; snprintf(buf, sizeof buf, "hello %s", name); return buf; }
Counter *counter_new(int start) { Counter *c = malloc(sizeof *c); c->n = start; return c; }
void counter_add(Counter *c, int n) { c->n += n; }
int counter_get(Counter *c) { return c->n; }
int dir_step(Dir d) { return d == DIR_NORTH ? -1 : 1; }
