#include <stdint.h>
#include <stdbool.h>
struct big { int64_t a, b, c; };
struct tiny { uint8_t a, b, c; };
struct twelve { uint32_t a, b, c; };
typedef struct big (*packed_fn)(int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int8_t,uint8_t,int16_t,uint16_t,int32_t,uint32_t);
extern struct big rust_packed(int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int8_t,uint8_t,int16_t,uint16_t,int32_t,uint32_t);
extern uint64_t rust_bool(int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,bool,uint8_t,uint64_t);
int64_t c_cast(int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,struct tiny,int8_t);
struct three { float a, b, c; };
int64_t c_twelve(int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,struct twelve,int8_t);
extern int64_t rust_twelve(int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,struct twelve,int8_t);
int64_t c_straddle(int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,struct twelve,int8_t);
extern int64_t rust_straddle(int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,struct twelve,int8_t);
extern int64_t rust_cast(int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,struct tiny,int8_t);
struct big c_packed(int64_t a,int64_t b,int64_t c,int64_t d,int64_t e,int64_t f,int64_t g,int64_t h,int8_t i,uint8_t j,int16_t k,uint16_t l,int32_t m,uint32_t n) {
    return (struct big){a+2*b+3*c+4*d+5*e+6*f+7*g+8*h, (int64_t)i*1000000000+(int64_t)j*1000000+(int64_t)k*1000+l, (int64_t)m*3+(int64_t)n*5};
}
uint64_t c_bool(int64_t a,int64_t b,int64_t c,int64_t d,int64_t e,int64_t f,int64_t g,int64_t h,bool i,uint8_t j,uint64_t k) {
    return (uint64_t)(a+b+c+d+e+f+g+h)+(i?1000:0)+(uint64_t)j*7+k;
}
int c_check_rust(void) {
    struct big x = c_packed(1,2,3,4,5,6,7,8,-73,243,-32767,65534,-2147483647,4275878553U);
    struct big y = rust_packed(1,2,3,4,5,6,7,8,-73,243,-32767,65534,-2147483647,4275878553U);
    if (x.a!=y.a || x.b!=y.b || x.c!=y.c) return 1;
    if (rust_bool(1,2,3,4,5,6,7,8,true,201,UINT64_C(0xFEDCBA9876543210)) != c_bool(1,2,3,4,5,6,7,8,true,201,UINT64_C(0xFEDCBA9876543210))) return 2;
    if (rust_bool(1,2,3,4,5,6,7,8,false,201,UINT64_C(0xFEDCBA9876543210)) != c_bool(1,2,3,4,5,6,7,8,false,201,UINT64_C(0xFEDCBA9876543210))) return 3;
    if (rust_cast(1,2,3,4,5,6,7,8,(struct tiny){201,7,99},-128) != c_cast(1,2,3,4,5,6,7,8,(struct tiny){201,7,99},-128)) return 4;
    if (rust_twelve(1,2,3,4,5,6,7,8,(struct twelve){4275878553U,7,99},-128) != c_twelve(1,2,3,4,5,6,7,8,(struct twelve){4275878553U,7,99},-128)) return 5;
    if (rust_straddle(1,2,3,4,5,6,7,(struct twelve){4275878553U,7,99},-128) != c_straddle(1,2,3,4,5,6,7,(struct twelve){4275878553U,7,99},-128)) return 6;
    return 0;
}
int64_t c_cast(int64_t a,int64_t b,int64_t c,int64_t d,int64_t e,int64_t f,int64_t g,int64_t h,struct tiny t,int8_t i) {
    return a+b+c+d+e+f+g+h+t.a*1000+t.b*10+t.c+i;
}
int64_t c_twelve(int64_t a,int64_t b,int64_t c,int64_t d,int64_t e,int64_t f,int64_t g,int64_t h,struct twelve t,int8_t i) {
    return a+b+c+d+e+f+g+h+(int64_t)t.a*1000+(int64_t)t.b*10+t.c+i;
}
int64_t c_straddle(int64_t a,int64_t b,int64_t c,int64_t d,int64_t e,int64_t f,int64_t g,struct twelve t,int8_t i) {
    return a+b+c+d+e+f+g+(int64_t)t.a*1000+(int64_t)t.b*10+t.c+i;
}
struct three c_three(float a) {
    return (struct three){a, a*2, a*3};
}

/* Four doubles are a homogeneous floating-point aggregate on Apple AArch64. */
struct hfa4 { double a, b, c, d; };
typedef struct hfa4 (*hfa4_fn)(double);
struct hfa4 c_hfa4(double x) {
    return (struct hfa4){x, x + 1.5, x * -2.0, x + 8.0};
}
void c_read_rust_hfa4(hfa4_fn get, double x, double *out) {
    struct hfa4 v = get(x);
    out[0] = v.a;
    out[1] = v.b;
    out[2] = v.c;
    out[3] = v.d;
}
