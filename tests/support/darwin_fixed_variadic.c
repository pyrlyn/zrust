// Independently compiled C ABI oracle. The fixed-only call takes three GP register
// arguments; the separate extra-argument control actually reads a variadic stack slot.
// Compiler builtin types/va_list avoid a dependency on an SDK header search path.
typedef __INT32_TYPE__ int32_t;
typedef __INT64_TYPE__ int64_t;
typedef __UINT64_TYPE__ uint64_t;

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
