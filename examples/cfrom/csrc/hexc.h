#ifndef HEXC_H
#define HEXC_H
#include <stdbool.h>
typedef struct Counter Counter;
typedef enum { DIR_NORTH, DIR_SOUTH } Dir;
int hex_distance(int q1, int r1, int q2, int r2);
double half(double x);
bool is_even(long n);
const char *greet(const char *name);
Counter *counter_new(int start);
void counter_add(Counter *c, int n);
int counter_get(Counter *c);
int dir_step(Dir d);
#endif
