#![feature(simd_ffi)]
#![allow(improper_ctypes_definitions, improper_ctypes)]
use std::arch::aarch64::{uint32x4_t as U32,uint64x2_t as U64,float32x4_t as F32,float64x2_t as F64,uint8x8_t as D8,uint64x1_t as D1,uint8x16_t as Q8,uint16x8_t as Q16,int8x8_t as I8,uint16x4_t as U16X4,int32x2_t as I32X2};
#[cfg(with_f32x2)]
use std::arch::aarch64::float32x2_t as F32X2;
use std::{hint::black_box,mem::transmute};
#[cfg(with_sret)]
#[repr(C)]
struct Big { a:u64,b:u64,c:u64 }
unsafe extern "C" {
    fn c_u32(a:U32,b:U32)->U32;
    fn c_u64(a:U64,b:U64)->U64;
    fn c_f32(a:F32,b:F32)->F32;
    fn c_f64(a:F64,b:F64)->F64;
    fn c_stack(a:U64,b:U64,c:U64,d:U64,e:U64,f:U64,g:U64,h:U64,x:f32,i:U64,k:u64)->U64;
    fn c_check_rust()->i32;
    fn c_flip_d8(v:D8)->D8;
    fn c_d8(v:D8)->D8;
    fn c_d1(v:D1)->D1;
    fn c_q8(v:Q8)->Q8;
    fn c_q16(v:Q16)->Q16;
    fn c_i8(v:I8)->I8;
    fn c_opaque_stack(a:f32,b:f32,c:f32,d:f32,e:f32,f:f32,g:f32,h:f32,x:f32,y:D1,z:Q8,zz:f32,k:u64)->D1;
    fn c_u16x4(v:U16X4)->U16X4;
    fn c_i32x2(v:I32X2)->I32X2;
    #[cfg(with_f32x2)] fn c_f32x2(v:F32X2)->F32X2;
    #[cfg(with_sret)] fn c_vector_sret(v:U64)->Big;
}
#[unsafe(no_mangle)]
pub extern "C" fn rust_u32(a:U32,b:U32)->U32 {
    let a:[u32;4]=unsafe{transmute(a)}; let b:[u32;4]=unsafe{transmute(b)};
    unsafe{transmute([a[0].wrapping_add(b[0]),a[1].wrapping_add(b[1]),a[2].wrapping_add(b[2]),a[3].wrapping_add(b[3])])}
}
#[unsafe(no_mangle)]
pub extern "C" fn rust_u64(a:U64,b:U64)->U64 {
    let a:[u64;2]=unsafe{transmute(a)}; let b:[u64;2]=unsafe{transmute(b)};
    unsafe{transmute([a[0].wrapping_add(b[0]),a[1].wrapping_add(b[1])])}
}
#[unsafe(no_mangle)]
pub extern "C" fn rust_f32(a:F32,b:F32)->F32 {
    let a:[f32;4]=unsafe{transmute(a)}; let b:[f32;4]=unsafe{transmute(b)};
    unsafe{transmute([a[0]+b[0],a[1]+b[1],a[2]+b[2],a[3]+b[3]])}
}
#[unsafe(no_mangle)]
pub extern "C" fn rust_f64(a:F64,b:F64)->F64 {
    let a:[f64;2]=unsafe{transmute(a)}; let b:[f64;2]=unsafe{transmute(b)};
    unsafe{transmute([a[0]+b[0],a[1]+b[1]])}
}
#[unsafe(no_mangle)]
pub extern "C" fn rust_stack(a:U64,b:U64,c:U64,d:U64,e:U64,f:U64,g:U64,h:U64,x:f32,i:U64,k:u64)->U64 {
    let mut q=rust_u64(a,b);
    q=rust_u64(q,c); q=rust_u64(q,d); q=rust_u64(q,e); q=rust_u64(q,f); q=rust_u64(q,g); q=rust_u64(q,h); q=rust_u64(q,i);
    rust_u64(q,unsafe{transmute([x as u64+k;2])})
}
#[unsafe(no_mangle)]
pub extern "C" fn rust_d8(v:D8)->D8 { v }
#[unsafe(no_mangle)]
pub extern "C" fn rust_d1(v:D1)->D1 { v }
#[unsafe(no_mangle)]
pub extern "C" fn rust_q8(v:Q8)->Q8 { v }
#[unsafe(no_mangle)]
pub extern "C" fn rust_q16(v:Q16)->Q16 { v }
#[unsafe(no_mangle)]
pub extern "C" fn rust_i8(v:I8)->I8 { v }
#[unsafe(no_mangle)]
pub extern "C" fn rust_u16x4(v:U16X4)->U16X4 { v }
#[unsafe(no_mangle)]
pub extern "C" fn rust_i32x2(v:I32X2)->I32X2 { v }
#[unsafe(no_mangle)]
pub extern "C" fn rust_opaque_stack(a:f32,b:f32,c:f32,d:f32,e:f32,f:f32,g:f32,h:f32,x:f32,y:D1,z:Q8,zz:f32,k:u64)->D1 {
    let raw:[u64;1]=unsafe{transmute(y)};
    let q:[u8;16]=unsafe{transmute(z)};
    unsafe{transmute([raw[0].wrapping_add((a+b+c+d+e+f+g+h+x+zz) as u64).wrapping_add(q[0] as u64).wrapping_add(q[15] as u64).wrapping_add(k)])}
}
// The external signatures are scalar-only; opaque locals cross a normal
// vector call, not the scalar result boundary.
#[repr(C)]
pub struct ScalarPair { lo:u64, tail:u64 }
#[repr(C)]
pub struct ScalarIndirect { lo:u64, hi:u64, tail:u64 }
#[unsafe(no_mangle)]
pub extern "C" fn rust_local_pair(raw:&[u8;8], tail:u64)->ScalarPair {
    let v:D8=unsafe{c_flip_d8(transmute(*raw))};
    ScalarPair{lo:unsafe{transmute(v)},tail}
}
#[unsafe(no_mangle)]
pub extern "C" fn rust_local_indirect(raw:&[u8;16], tail:u64, flip:unsafe extern "C" fn(Q8)->Q8)->ScalarIndirect {
    let v:Q8=unsafe{flip(transmute(*raw))};
    let a:[u64;2]=unsafe{transmute(v)};
    ScalarIndirect{lo:a[0],hi:a[1],tail}
}
#[inline(never)]
fn indirect_d1(f:unsafe extern "C" fn(D1)->D1,v:D1)->D1 { unsafe{f(v)} }
#[inline(never)]
fn indirect(f:unsafe extern "C" fn(U64,U64)->U64,a:U64,b:U64)->U64 { unsafe{f(a,b)} }
#[inline(never)]
fn q(a:u64,b:u64)->U64 { unsafe{transmute([a,b])} }
fn main() {
    let a:U32=unsafe{transmute(black_box([0xFFFFFFFFu32,7,0x87654321,11]))};
    let b:U32=unsafe{transmute([2u32,13,17,19])};
    assert!(unsafe{transmute::<U32,[u32;4]>(rust_u32(a,b))==transmute::<U32,[u32;4]>(c_u32(a,b))});
    let a=q(0xFEDCBA9876543210,3); let b=q(2,0xABCD0123456789EF);
    let expect=unsafe{transmute::<U64,[u64;2]>(rust_u64(a,b))};
    assert!(expect==unsafe{transmute::<U64,[u64;2]>(c_u64(a,b))});
    assert!(expect==unsafe{transmute::<U64,[u64;2]>(indirect(black_box(c_u64),a,b))});
    assert!(expect==unsafe{transmute::<U64,[u64;2]>(indirect(black_box(rust_u64),a,b))});
    let c=q(5,7); let d=q(11,13); let e=q(17,19); let f=q(23,29); let g=q(31,37); let h=q(41,43); let i=q(47,0x8765432101234567);
    let expected=unsafe{transmute::<U64,[u64;2]>(rust_stack(a,b,c,d,e,f,g,h,9.5,i,53))};
    assert!(expected==unsafe{transmute::<U64,[u64;2]>(c_stack(a,b,c,d,e,f,g,h,9.5,i,53))});
    let f:F32=unsafe{transmute([1.25f32,-2.5,3.75,12.0])};let g:F32=unsafe{transmute([7.5f32,10.0,-0.75,0.25])};
    assert!(unsafe{transmute::<F32,[f32;4]>(rust_f32(f,g))==transmute::<F32,[f32;4]>(c_f32(f,g))});
    let d:F64=unsafe{transmute([1.25f64,-3.5])};let e:F64=unsafe{transmute([7.75f64,-10.25])};
    assert!(unsafe{transmute::<F64,[f64;2]>(rust_f64(d,e))==transmute::<F64,[f64;2]>(c_f64(d,e))});
    assert!(unsafe{c_check_rust()}==0);
    let d8=[1u8,0xFF,3,0xFE,5,0xFD,7,0xFC];
    let q8=[1u8,2,3,4,5,6,7,8,9,10,11,12,13,14,15,255];
    let q16=[1u16,0xFFFE,3,0xFEDC,5,6,7,0x8765];
    let d1=[0xFEDCBA9876543210u64];
    let i8=[-128i8,127,-2,3,-4,5,-6,7];
    assert!(unsafe{transmute::<D8,[u8;8]>(c_d8(rust_d8(transmute(d8))))==d8});
    assert!(unsafe{transmute::<Q8,[u8;16]>(c_q8(rust_q8(transmute(q8))))==q8});
    assert!(unsafe{transmute::<Q16,[u16;8]>(c_q16(rust_q16(transmute(q16))))==q16});
    assert!(unsafe{transmute::<I8,[i8;8]>(c_i8(rust_i8(transmute(i8))))==i8});
    let y:D1=unsafe{transmute(d1)};
    assert!(unsafe{transmute::<D1,[u64;1]>(c_d1(rust_d1(y)))==d1});
    assert!(unsafe{transmute::<D1,[u64;1]>(indirect_d1(black_box(c_d1),y))==d1});
    assert!(unsafe{transmute::<D1,[u64;1]>(indirect_d1(black_box(rust_d1),y))==d1});
    let z:Q8=unsafe{transmute(q8)};
    let expected:[u64;1]=unsafe{transmute(rust_opaque_stack(0.,1.,2.,3.,4.,5.,6.,7.,8.25,y,z,9.5,53))};
    assert!(expected==unsafe{transmute::<D1,[u64;1]>(c_opaque_stack(0.,1.,2.,3.,4.,5.,6.,7.,8.25,y,z,9.5,53))});
    let u16x4=[1u16,2,0x8000,65535];
    assert!(unsafe{transmute::<U16X4,[u16;4]>(c_u16x4(rust_u16x4(transmute(u16x4))))==u16x4});
    let i32x2=[i32::MIN,-7];
    assert!(unsafe{transmute::<I32X2,[i32;2]>(c_i32x2(rust_i32x2(transmute(i32x2))))==i32x2});
    #[cfg(with_f32x2)] {
        let a=[1.5f32,-2.25];
        assert!(unsafe{transmute::<F32X2,[f32;2]>(c_f32x2(transmute(a)))==a});
    }
    #[cfg(with_sret)] {
        let big=unsafe{c_vector_sret(q(7,9))};assert!(big.a==7&&big.b==9&&big.c==16);
    }
    println!("vector ABI ok");
}
