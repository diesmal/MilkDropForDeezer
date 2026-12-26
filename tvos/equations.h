// Support for the translated preset equations. The helpers follow Butterchurn's own definitions.
#include <math.h>
#include <stdint.h>
#include <string.h>
#include <stdlib.h>

typedef struct { struct Span { double *p; int n; } own, shared; } Mem;
typedef void (*EquationFn)(double *restrict, const Mem *);
typedef struct { char kind; uint32_t hash; int length; EquationFn fn; const char *const *names; int count; } Equation;

static double gNowhere;
static inline double *mem(struct Span s, double i) {
    if (i >= 0 && i < s.n) return s.p + (int)i;
    gNowhere = NAN; return &gNowhere;
}
static uint64_t gSeed = 0x9E3779B97F4A7C15ull;
static inline double random01(void) {
    gSeed ^= gSeed << 13; gSeed ^= gSeed >> 7; gSeed ^= gSeed << 17;
    return (double)(gSeed >> 11) * 0x1p-53;
}
static inline int js_int(double x) { return isfinite(x) ? (int)(int64_t)fmod(x, 4294967296.0) : 0; }
static inline double js_min(double a, double b) { return a != a || b != b ? NAN : a < b ? a : b; }
static inline double js_max(double a, double b) { return a != a || b != b ? NAN : a > b ? a : b; }
static inline double js_sqr(double x) { return x * x; }
static inline double js_sqrt(double x) { return sqrt(fabs(x)); }
static inline double js_log10(double x) { return log(x) * 0.4342944819032518; }
static inline double js_sign(double x) { return x > 0 ? 1 : x < 0 ? -1 : 0; }
static inline double js_rand(double x) { double f = floor(x); return f < 1 ? random01() : random01() * f; }
static inline double js_randint(double x) { return floor(js_rand(x)); }
static inline double js_bnot(double x) { return fabs(x) < 0.00001; }
static inline double js_pow(double x, double y) { double z = pow(x, y); return isfinite(z) ? z : 0; }
static inline double js_div(double x, double y) { return y == 0 ? 0 : x / y; }
static inline double js_mod(double x, double y) { return y == 0 ? 0 : fmod(floor(x), floor(y)); }
static inline double js_bitor(double x, double y) { return js_int(floor(x)) | js_int(floor(y)); }
static inline double js_bitand(double x, double y) { return js_int(floor(x)) & js_int(floor(y)); }
static inline double js_sigmoid(double x, double y) { double t = 1 + exp(-x * y); return fabs(t) > 0.00001 ? 1 / t : 0; }
static inline double js_bor(double x, double y) { return fabs(x) > 0.00001 || fabs(y) > 0.00001; }
static inline double js_band(double x, double y) { return fabs(x) > 0.00001 && fabs(y) > 0.00001; }
static inline double js_equal(double x, double y) { return fabs(x - y) < 0.00001; }
static inline double js_above(double x, double y) { return x > y; }
static inline double js_below(double x, double y) { return x < y; }

#include "equations.inc"

static int FindEquation(char kind, const char *src) {
    uint32_t h = 2166136261u; int n = 0;
    for (; src[n]; n++) h = (h ^ (uint8_t)src[n]) * 16777619u;
    for (int i = 0; i < (int)(sizeof kEquations / sizeof *kEquations); i++)
        if (kEquations[i].kind == kind && kEquations[i].hash == h && kEquations[i].length == n) return i;
    return -1;
}
