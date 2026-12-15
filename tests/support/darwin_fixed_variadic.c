// Independently compiled C ABI oracle. The fixed-only call takes three GP register
// arguments; unnamed promoted values are read via the Apple va_list stack convention.
// Compiler builtin types/va_list avoid a dependency on an SDK header search path.
typedef __INT32_TYPE__ int32_t;
typedef __UINT32_TYPE__ uint32_t;
typedef __INT64_TYPE__ int64_t;
typedef __UINT64_TYPE__ uint64_t;
typedef __INT16_TYPE__ int16_t;

uint64_t zrust_fixed_probe(int32_t a, uint64_t b, const uint64_t *p, ...) {
    return (uint64_t)(int64_t)a ^ b ^ *p;
}

int32_t zrust_extra_probe(int32_t a, ...) {
    __builtin_va_list ap;
    __builtin_va_start(ap, a);
    int32_t b = __builtin_va_arg(ap, int);
    __builtin_va_end(ap);
    return a + b;
}

uint64_t zrust_gp_probe(int32_t a, const uint64_t *p, uint64_t b, ...) {
    __builtin_va_list ap;
    __builtin_va_start(ap, b);
    int32_t c = __builtin_va_arg(ap, int);
    uint32_t d = __builtin_va_arg(ap, unsigned int);
    uint64_t e = __builtin_va_arg(ap, uint64_t);
    const uint64_t *q = __builtin_va_arg(ap, const uint64_t *);
    __builtin_va_end(ap);
    return (uint64_t)(int64_t)a ^ *p ^ b ^ (uint64_t)(int64_t)c ^ ((uint64_t)d << 7) ^ e ^ *q;
}

uint64_t zrust_eight_named(uint64_t a, uint64_t b, uint64_t c, uint64_t d,
                           uint64_t e, uint64_t f, uint64_t g, uint64_t h, ...) {
    __builtin_va_list ap;
    __builtin_va_start(ap, h);
    uint64_t extra = __builtin_va_arg(ap, uint64_t);
    __builtin_va_end(ap);
    return a ^ b ^ c ^ d ^ e ^ f ^ g ^ h ^ extra;
}

uint64_t zrust_fp_extra(uint64_t a, ...) {
    __builtin_va_list ap;
    __builtin_va_start(ap, a);
    double b = __builtin_va_arg(ap, double);
    __builtin_va_end(ap);
    return a + (uint64_t)b;
}

uint64_t zrust_fp_named(double a, ...) {
    __builtin_va_list ap;
    __builtin_va_start(ap, a);
    uint64_t b = __builtin_va_arg(ap, uint64_t);
    __builtin_va_end(ap);
    return (uint64_t)a + b;
}

uint64_t zrust_named_spill(uint64_t a,uint64_t b,uint64_t c,uint64_t d,uint64_t e,
                           uint64_t f,uint64_t g,uint64_t h,uint64_t i, ...) {
    __builtin_va_list ap;
    __builtin_va_start(ap, i);
    uint64_t extra = __builtin_va_arg(ap, uint64_t);
    __builtin_va_end(ap);
    return a + b + c + d + e + f + g + h + i + extra;
}

struct Pair { uint64_t a,b; };
uint64_t zrust_named_aggregate(struct Pair a, ...) {
    __builtin_va_list ap;
    __builtin_va_start(ap, a);
    uint64_t b = __builtin_va_arg(ap, uint64_t);
    __builtin_va_end(ap);
    return a.a + a.b + b;
}

uint64_t zrust_narrow_named(int16_t a, ...) {
    // A narrow named value is deliberately not in the selected subset. The callee
    // does not inspect the ellipsis (C va_start requires a promoted last named arg).
    return (uint64_t)(int64_t)a;
}

uint64_t zrust_extra_cap(uint64_t a, ...) {
    __builtin_va_list ap;
    __builtin_va_start(ap, a);
    for (int i = 0; i < 9; ++i) a += __builtin_va_arg(ap, uint64_t);
    __builtin_va_end(ap);
    return a;
}
uint64_t zrust_extra_sum(uint64_t n, ...) {
    __builtin_va_list ap;
    __builtin_va_start(ap, n);
    uint64_t sum = 0;
    for (uint64_t i = 0; i < n; ++i) sum += __builtin_va_arg(ap, uint64_t);
    __builtin_va_end(ap);
    return sum;
}
