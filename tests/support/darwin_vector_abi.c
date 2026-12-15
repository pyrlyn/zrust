#include <stdint.h>
#define Q(T) T __attribute__((vector_size(16)))
typedef Q(uint32_t) U32;
typedef Q(uint64_t) U64;
typedef Q(float) F32;
typedef Q(double) F64;
typedef uint8_t D8 __attribute__((vector_size(8)));
typedef uint64_t D1 __attribute__((vector_size(8)));
typedef int8_t I8 __attribute__((vector_size(8)));
typedef Q(uint8_t) Q8;
typedef Q(uint16_t) Q16;
typedef uint16_t U16X4 __attribute__((vector_size(8)));
typedef int32_t I32X2 __attribute__((vector_size(8)));
typedef float F32X2 __attribute__((vector_size(8)));
struct big { uint64_t a,b,c; };
extern U32 rust_u32(U32 a,U32 b);
extern U64 rust_u64(U64 a,U64 b);
extern F32 rust_f32(F32 a,F32 b);
extern F64 rust_f64(F64 a,F64 b);
extern U64 rust_stack(U64 a,U64 b,U64 c,U64 d,U64 e,U64 f,U64 g,U64 h,float x,U64 i,uint64_t k);
U32 c_u32(U32 a,U32 b) { return a+b; }
U64 c_u64(U64 a,U64 b) { return a+b; }
F32 c_f32(F32 a,F32 b) { return a+b; }
F64 c_f64(F64 a,F64 b) { return a+b; }
U64 c_stack(U64 a,U64 b,U64 c,U64 d,U64 e,U64 f,U64 g,U64 h,float x,U64 i,uint64_t k) {
    uint64_t v=(uint64_t)x+k;
    return a+b+c+d+e+f+g+h+i+(U64){v,v};
}
D8 c_d8(D8 v) { return v; }
D1 c_d1(D1 v) { return v; }
Q8 c_q8(Q8 v) { return v; }
Q16 c_q16(Q16 v) { return v; }
I8 c_i8(I8 v) { return v; }
U16X4 c_u16x4(U16X4 v) { return v; }
I32X2 c_i32x2(I32X2 v) { return v; }
F32X2 c_f32x2(F32X2 v) { return v; }
extern D8 rust_d8(D8);
extern D1 rust_d1(D1);
extern Q8 rust_q8(Q8);
extern Q16 rust_q16(Q16);
extern I8 rust_i8(I8);
extern U16X4 rust_u16x4(U16X4);
extern I32X2 rust_i32x2(I32X2);
extern D1 rust_opaque_stack(float,float,float,float,float,float,float,float,float,D1,Q8,float,uint64_t);
D1 c_opaque_stack(float a,float b,float c,float d,float e,float f,float g,float h,float x,D1 y,Q8 z,float zz,uint64_t k) {
    return y+(D1){(uint64_t)(a+b+c+d+e+f+g+h+x+zz)+z[0]+z[15]+k};
}
struct big c_vector_sret(U64 v) { return (struct big){v[0],v[1],v[0]+v[1]}; }
D8 c_flip_d8(D8 v) { return v ^ (D8){0x80,0x80,0x80,0x80,0x80,0x80,0x80,0x80}; }
Q8 c_flip_q8(Q8 v) { return v ^ (Q8){0x80,0x80,0x80,0x80,0x80,0x80,0x80,0x80,0x80,0x80,0x80,0x80,0x80,0x80,0x80,0x80}; }
struct scalar_pair { uint64_t lo,tail; };
struct scalar_indirect { uint64_t lo,hi,tail; };
extern struct scalar_pair rust_local_pair(const uint8_t *,uint64_t);
extern struct scalar_indirect rust_local_indirect(const uint8_t *,uint64_t,Q8 (*)(Q8));
static int check_local_results(void) {
    const uint64_t tail=UINT64_C(0xfedcba9876543210);
    for (unsigned pos=0;pos<=16;pos++) {
        uint8_t raw[16];
        uint64_t expected[2]={0,0};
        for (unsigned i=0;i<16;i++) {
            raw[i]=(uint8_t)(i*13)^(pos==i?0x80:0);
            expected[i/8]|=(uint64_t)(raw[i]^0x80)<<(8*(i%8));
        }
        struct scalar_pair p=rust_local_pair(raw,tail);
        struct scalar_indirect q=rust_local_indirect(raw,tail,c_flip_q8);
        if (p.lo!=expected[0]||p.tail!=tail) return 12;
        if (q.lo!=expected[0]||q.hi!=expected[1]||q.tail!=tail) return 13;
    }
    return 0;
}
int c_check_rust(void) {
    U32 a={UINT32_C(0xFFFFFFFF),7,UINT32_C(0x87654321),11},b={2,13,17,19},x=rust_u32(a,b),y=c_u32(a,b);
    for (unsigned i=0;i<4;i++) if(x[i]!=y[i]) return 1;
    U64 q={UINT64_C(0xFEDCBA9876543210),3},r={2,UINT64_C(0xABCD0123456789EF)},p=rust_u64(q,r),s=c_u64(q,r);
    if(p[0]!=s[0]||p[1]!=s[1]) return 2;
    F32 f={1.25f,-2.5f,3.75f,12},g={7.5f,10,-0.75f,0.25f},h=rust_f32(f,g),j=c_f32(f,g);
    for (unsigned i=0;i<4;i++) if(h[i]!=j[i]) return 3;
    F64 d={1.25,-3.5},e={7.75,-10.25},k=rust_f64(d,e),l=c_f64(d,e);
    if(k[0]!=l[0]||k[1]!=l[1]) return 4;
    p=rust_stack(q,r,(U64){5,7},(U64){11,13},(U64){17,19},(U64){23,29},(U64){31,37},(U64){41,43},9.5f,(U64){47,UINT64_C(0x8765432101234567)},53);
    s=c_stack(q,r,(U64){5,7},(U64){11,13},(U64){17,19},(U64){23,29},(U64){31,37},(U64){41,43},9.5f,(U64){47,UINT64_C(0x8765432101234567)},53);
    if(p[0]!=s[0]||p[1]!=s[1]) return 5;
    D8 d8={1,0xff,3,0xfe,5,0xfd,7,0xfc}, d8r=rust_d8(d8);
    for(unsigned i=0;i<8;i++) if(d8r[i]!=d8[i]) return 6;
    D1 d1={UINT64_C(0xFEDCBA9876543210)}, d1r=rust_d1(d1);
    if(d1r[0]!=d1[0]) return 7;
    Q8 q8={1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,255}, q8r=rust_q8(q8);
    for(unsigned i=0;i<16;i++) if(q8r[i]!=q8[i]) return 8;
    Q16 q16={1,0xfffe,3,0xfedc,5,6,7,0x8765}, q16r=rust_q16(q16);
    for(unsigned i=0;i<8;i++) if(q16r[i]!=q16[i]) return 9;
    I8 i8={-128,127,-2,3,-4,5,-6,7}, i8r=rust_i8(i8);
    for(unsigned i=0;i<8;i++) if(i8r[i]!=i8[i]) return 10;
    U16X4 u16x4={1,0xfffe,0x8000,7}, u16x4r=rust_u16x4(u16x4);
    for(unsigned i=0;i<4;i++) if(u16x4r[i]!=u16x4[i]) return 14;
    I32X2 i32x2={INT32_MIN,-7}, i32x2r=rust_i32x2(i32x2);
    for(unsigned i=0;i<2;i++) if(i32x2r[i]!=i32x2[i]) return 15;
    D1 got=rust_opaque_stack(0,1,2,3,4,5,6,7,8.25f,d1,q8,9.5f,53);
    D1 want=c_opaque_stack(0,1,2,3,4,5,6,7,8.25f,d1,q8,9.5f,53);
    if(got[0]!=want[0]) return 11;
    return check_local_results();
}
