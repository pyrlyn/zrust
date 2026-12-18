use std::hint::black_box;
#[repr(C)]
pub struct Big { a: i64, b: i64, c: i64 }
// rustc passes it as one `i64`: an 8-byte stack slot, then the `i8` packed after it.
#[repr(C)]
pub struct Tiny { a: u8, b: u8, c: u8 }
// rustc passes it as `[2 x i64]`: two whole stack slots, then the `i8`.
#[repr(C)]
pub struct Twelve { a: u32, b: u32, c: u32 }
// Comes back in s0, s1 and s2, one register more than zjit returns.
#[cfg(with_three_results)]
#[repr(C)]
struct Three { a: f32, b: f32, c: f32 }

type PackedFn = unsafe extern "C" fn(i64,i64,i64,i64,i64,i64,i64,i64,i8,u8,i16,u16,i32,u32) -> Big;
unsafe extern "C" {
    fn c_packed(a:i64,b:i64,c:i64,d:i64,e:i64,f:i64,g:i64,h:i64,i:i8,j:u8,k:i16,l:u16,m:i32,n:u32) -> Big;
    fn c_bool(a:i64,b:i64,c:i64,d:i64,e:i64,f:i64,g:i64,h:i64,i:bool,j:u8,k:u64) -> u64;
    fn c_check_rust() -> i32;
    fn c_cast(a:i64,b:i64,c:i64,d:i64,e:i64,f:i64,g:i64,h:i64,t:Tiny,i:i8) -> i64;
    fn c_twelve(a:i64,b:i64,c:i64,d:i64,e:i64,f:i64,g:i64,h:i64,t:Twelve,i:i8) -> i64;
    fn c_straddle(a:i64,b:i64,c:i64,d:i64,e:i64,f:i64,g:i64,t:Twelve,i:i8) -> i64;
    #[cfg(with_three_results)]
    fn c_three(a:f32) -> Three;
}
#[unsafe(no_mangle)]
pub extern "C" fn rust_packed(a:i64,b:i64,c:i64,d:i64,e:i64,f:i64,g:i64,h:i64,i:i8,j:u8,k:i16,l:u16,m:i32,n:u32) -> Big {
    Big { a:a+2*b+3*c+4*d+5*e+6*f+7*g+8*h, b:i as i64*1000000000+j as i64*1000000+k as i64*1000+l as i64, c:m as i64*3+n as i64*5 }
}
#[unsafe(no_mangle)]
pub extern "C" fn rust_bool(a:i64,b:i64,c:i64,d:i64,e:i64,f:i64,g:i64,h:i64,i:bool,j:u8,k:u64) -> u64 {
    (a+b+c+d+e+f+g+h) as u64 + if i {1000} else {0} + j as u64*7+k
}
#[unsafe(no_mangle)]
pub extern "C" fn rust_cast(a:i64,b:i64,c:i64,d:i64,e:i64,f:i64,g:i64,h:i64,t:Tiny,i:i8) -> i64 {
    a+b+c+d+e+f+g+h+t.a as i64*1000+t.b as i64*10+t.c as i64+i as i64
}
#[unsafe(no_mangle)]
pub extern "C" fn rust_twelve(a:i64,b:i64,c:i64,d:i64,e:i64,f:i64,g:i64,h:i64,t:Twelve,i:i8) -> i64 {
    a+b+c+d+e+f+g+h+t.a as i64*1000+t.b as i64*10+t.c as i64+i as i64
}
// x7 is left, and the struct goes on the stack whole all the same.
#[unsafe(no_mangle)]
pub extern "C" fn rust_straddle(a:i64,b:i64,c:i64,d:i64,e:i64,f:i64,g:i64,t:Twelve,i:i8) -> i64 {
    a+b+c+d+e+f+g+t.a as i64*1000+t.b as i64*10+t.c as i64+i as i64
}
#[inline(never)]
fn indirect(f:PackedFn) -> Big {
    unsafe { f(1,2,3,4,5,6,7,8,-73,243,-32767,65534,-2147483647,4275878553) }
}
fn same(a:&Big,b:&Big) -> bool { a.a==b.a && a.b==b.b && a.c==b.c }
fn main() {
    let one=black_box(1);
    let expected=rust_packed(one,2,3,4,5,6,7,8,-73,243,-32767,65534,-2147483647,4275878553);
    let direct=unsafe { c_packed(one,2,3,4,5,6,7,8,-73,243,-32767,65534,-2147483647,4275878553) };
    assert!(same(&expected,&direct));
    assert!(same(&expected,&indirect(black_box(c_packed))));
    assert!(same(&expected,&indirect(black_box(rust_packed))));
    for b in [false,true] {
        let x=unsafe { c_bool(one,2,3,4,5,6,7,8,b,201,0xFEDCBA9876543210) };
        assert!(x==rust_bool(one,2,3,4,5,6,7,8,b,201,0xFEDCBA9876543210));
    }
    assert!(unsafe { c_check_rust() }==0);
    assert!(unsafe { c_cast(one,2,3,4,5,6,7,8,Tiny{a:11,b:22,c:33},-5) }==11284);
    assert!(unsafe { c_twelve(one,2,3,4,5,6,7,8,Twelve{a:11,b:22,c:33},-5) }==11284);
    assert!(unsafe { c_straddle(one,2,3,4,5,6,7,Twelve{a:11,b:22,c:33},-5) }==11276);
    #[cfg(with_three_results)]
    {
        let three=unsafe { c_three(black_box(1.5)) };
        assert!(three.a==1.5 && three.b==3.0 && three.c==4.5);
    }
    println!("packed named stack ABI ok");
}
