// expect-exit: 0
// rustc-flags: -C panic=abort -C default-linker-libraries

#![no_std]
#![no_main]

use core::panic::PanicInfo;

unsafe extern "C" {
    fn abort() -> !;
}

// A check that panics is a failed test, not one that hangs.
#[panic_handler]
fn panic(_info: &PanicInfo) -> ! {
    unsafe { abort() }
}

// libcore is compiled to unwind, and on Linux its unwind tables name this function even where panics abort. `std`
// defines it; a `no_std` program that reaches libcore's panic functions has to.
#[unsafe(no_mangle)]
pub extern "C" fn rust_eh_personality() {}

// Trait objects: the casts that make one, calls through its vtable, and its destructor.

use core::mem::ManuallyDrop;
use core::ptr;

// What the destructors have added up so far.
static mut DROPPED: u32 = 0;

fn dropped() -> u32 {
    unsafe {
        let dropped = DROPPED;
        DROPPED = 0;
        dropped
    }
}

trait Shape {
    fn area(&self) -> u32;
    fn grow(&mut self, by: u32);
    // A provided method has a slot of its own in every vtable, whether the type replaces it or not.
    fn sides(&self) -> u32 {
        4
    }
    fn weight(&self, density: u64, extra: u8) -> u64 {
        self.area() as u64 * density + extra as u64
    }
}

struct Square(u32);

struct Rect {
    width: u32,
    height: u32,
}

struct Triangle {
    base: u32,
    height: u32,
}

// A type of no bytes: all its object carries is the vtable.
struct Point;

impl Shape for Square {
    fn area(&self) -> u32 {
        self.0 * self.0
    }
    fn grow(&mut self, by: u32) {
        self.0 += by;
    }
}

impl Shape for Rect {
    fn area(&self) -> u32 {
        self.width * self.height
    }
    fn grow(&mut self, by: u32) {
        self.width += by;
        self.height += by;
    }
    fn weight(&self, density: u64, _extra: u8) -> u64 {
        density
    }
}

impl Shape for Triangle {
    fn area(&self) -> u32 {
        self.base * self.height / 2
    }
    fn grow(&mut self, by: u32) {
        self.base += by;
    }
    fn sides(&self) -> u32 {
        3
    }
}

impl Drop for Triangle {
    fn drop(&mut self) {
        unsafe {
            DROPPED += self.base;
        }
    }
}

impl Shape for Point {
    fn area(&self) -> u32 {
        0
    }
    fn grow(&mut self, _by: u32) {}
    fn sides(&self) -> u32 {
        0
    }
}

// Results of every shape a function returns one in: a register, two, and memory the caller gives.
trait Maker {
    fn pair(&self, seed: u64) -> (u64, u64);
    fn many(&self, seed: u64) -> [u64; 5];
    fn part<'a>(&self, of: &'a [u32]) -> &'a [u32];
    fn wide(&self, a: u128, b: f64, c: i8) -> u128;
}

struct Doubler(u64);

impl Maker for Doubler {
    fn pair(&self, seed: u64) -> (u64, u64) {
        (seed, seed * self.0)
    }
    fn many(&self, seed: u64) -> [u64; 5] {
        [seed, seed * self.0, 3, 4, self.0]
    }
    fn part<'a>(&self, of: &'a [u32]) -> &'a [u32] {
        match of {
            [_, rest @ ..] => rest,
            [] => of,
        }
    }
    fn wide(&self, a: u128, b: f64, c: i8) -> u128 {
        (a * self.0 as u128 + b as u128).wrapping_add(c as i128 as u128)
    }
}

trait Named {
    fn id(&self) -> u32;
}

trait Tagged {
    fn tag(&self) -> u8;
}

// The vtable of a trait with two supertraits holds the whole vtable of the second: the one of the first is its
// own beginning.
trait Labelled: Named + Tagged {
    fn label(&self) -> u32 {
        self.id() * 10 + self.tag() as u32
    }
}

struct Item(u32);

impl Named for Item {
    fn id(&self) -> u32 {
        self.0
    }
}

impl Tagged for Item {
    fn tag(&self) -> u8 {
        7
    }
}

impl Labelled for Item {}

struct Holder<T: ?Sized> {
    shape: T,
}

static SHAPES: [&(dyn Shape + Sync); 3] = [&Square(3), &Rect { width: 2, height: 5 }, &Point];

const UNIT: &dyn Shape = &Square(1);

#[inline(never)]
fn area(shape: &dyn Shape) -> u32 {
    shape.area()
}

#[inline(never)]
fn grow(shape: &mut dyn Shape, by: u32) {
    shape.grow(by);
}

#[inline(never)]
fn total(shapes: &[&(dyn Shape + Sync)]) -> u32 {
    let mut sum = 0;
    for index in 0..shapes.len() {
        sum += shapes[index].area() + shapes[index].sides();
    }
    sum
}

#[inline(never)]
fn pick<'a>(first: bool, a: &'a dyn Shape, b: &'a dyn Shape) -> &'a dyn Shape {
    if first { a } else { b }
}

#[inline(never)]
fn sides<T: Shape + ?Sized>(shape: &T) -> u32 {
    shape.sides()
}

#[inline(never)]
fn named(labelled: &dyn Labelled) -> &dyn Named {
    labelled
}

#[inline(never)]
fn tagged(labelled: &dyn Labelled) -> &dyn Tagged {
    labelled
}

#[inline(never)]
fn held(holder: &Holder<dyn Shape>) -> u32 {
    holder.shape.area()
}

#[unsafe(no_mangle)]
pub extern "C" fn main(one: i32, _arguments: *const *const u8) -> i32 {
    let one = one as u32;
    let mut square = Square(one + 2);
    let mut rect = Rect { width: one + 1, height: 5 };

    if area(&square) != 9 || area(&rect) != 10 || area(&Point) != 0 || area(UNIT) != 1 {
        return 1;
    }
    grow(&mut square, one);
    grow(&mut rect, 2);
    grow(&mut Point, 2);
    if square.0 != 4 || rect.width != 4 || rect.height != 7 {
        return 2;
    }
    if pick(one == 1, &square, &rect).area() != 16 || pick(one == 2, &square, &rect).area() != 28 {
        return 3;
    }

    // A provided method, kept by one type and replaced by another, and one that calls back into the type.
    let triangle = Triangle { base: 6, height: one + 2 };
    if sides(&square) != 4 || sides(&triangle) != 3 || sides::<dyn Shape>(&triangle) != 3 || sides(UNIT) != 4 {
        return 4;
    }
    let shape: &dyn Shape = &square;
    if shape.weight(3, 5) != 53 || pick(false, shape, &rect).weight(3, 5) != 3 {
        return 5;
    }

    // Vtables a constant points at, and an object that gives up a marker trait.
    if total(&SHAPES) != 9 + 4 + 10 + 4 || total(&[&square, &Point]) != 20 {
        return 6;
    }
    let plain: &dyn Shape = SHAPES[one as usize];
    if plain.area() != 10 {
        return 7;
    }

    let maker: &dyn Maker = &Doubler(one as u64 + 1);
    let (first, second) = maker.pair(21);
    let many = maker.many(4);
    if first != 21 || second != 42 || many[1] != 8 || many[4] != 2 {
        return 8;
    }
    let numbers = [one, 2, 3];
    let part = maker.part(&numbers);
    if part.len() != 2 || part[0] != 2 || maker.part(&[]).len() != 0 {
        return 9;
    }
    if maker.wide(1 << 100, 2.5, -1) != (1 << 101) + 1 {
        return 10;
    }

    // From an object of a trait to an object of one of its supertraits.
    let item = Item(one + 3);
    let labelled: &dyn Labelled = &item;
    if labelled.label() != 47 || labelled.id() != 4 || labelled.tag() != 7 {
        return 11;
    }
    if named(labelled).id() != 4 || tagged(labelled).tag() != 7 {
        return 12;
    }

    // An object as the last field of a struct.
    let holder = Holder { shape: Rect { width: one, height: 9 } };
    if held(&holder) != 9 || held(&Holder { shape: Point }) != 0 {
        return 13;
    }

    // Through raw pointers: the call, the data pointer alone, and the destructor the vtable names.
    let mut kept = ManuallyDrop::new(Triangle { base: 5, height: one });
    let raw: *mut dyn Shape = &mut *kept as *mut Triangle;
    unsafe {
        (*raw).grow(one);
        if (*raw).area() != 3 || raw as *mut u8 != &raw mut *kept as *mut u8 {
            return 14;
        }
        if dropped() != 0 {
            return 15;
        }
        ptr::drop_in_place(raw);
    }
    if dropped() != 6 {
        return 16;
    }
    // A type with nothing to drop has no destructor in its vtable.
    let raw: *mut dyn Shape = &raw mut square;
    unsafe {
        ptr::drop_in_place(raw);
    }
    drop(triangle);
    if dropped() != 6 || square.0 != 4 {
        return 17;
    }
    0
}
