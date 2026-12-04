#![feature(simd_ffi)]
#![allow(improper_ctypes_definitions, improper_ctypes)]
use std::arch::aarch64::{uint32x4_t as U32,uint64x2_t as U64,float32x4_t as F32,float64x2_t as F64};
#[cfg(with_u8)]
use std::arch::aarch64::uint8x16_t as U8;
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
    #[cfg(with_u8)] fn c_u8(v:U8)->U8;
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
    #[cfg(with_u8)] {
        let a=[1u8,2,3,4,5,6,7,8,9,10,11,12,13,14,15,255];
        assert!(unsafe{transmute::<U8,[u8;16]>(c_u8(transmute(a)))==a});
    }
    #[cfg(with_sret)] {
        let big=unsafe{c_vector_sret(q(7,9))};assert!(big.a==7&&big.b==9&&big.c==16);
    }
    println!("vector ABI ok");
}
