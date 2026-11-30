// expect-stdout: boxed slice
// expect-stdout: drop 1
// expect-stdout: drop 2
// expect-stdout: empty slice
// expect-stdout: tail in place
// expect-stdout: drop 3
// expect-stdout: drop 4
// expect-stdout: drop 5
// expect-stdout: done
// zjit: strict
//
// Values without a size of their own are dropped through a wide pointer: their glue takes the length next to the
// address.

use std::hint::black_box;
use std::mem::ManuallyDrop;

struct Noisy(u32);

impl Drop for Noisy {
    fn drop(&mut self) {
        println!("drop {}", self.0);
    }
}

// The fields exist only to be dropped.
#[allow(dead_code)]
struct Tail<T: ?Sized> {
    head: Noisy,
    tail: T,
}

fn main() {
    println!("boxed slice");
    let slice: Box<[Noisy]> = black_box(vec![Noisy(1), Noisy(2)]).into_boxed_slice();
    drop(slice);

    println!("empty slice");
    let empty: Box<[Noisy]> = black_box(Vec::new()).into_boxed_slice();
    drop(empty);

    // In place and not in a box: freeing one asks for the size of the value, which is not supported yet.
    println!("tail in place");
    let mut kept = ManuallyDrop::new(Tail { head: Noisy(3), tail: [Noisy(4), Noisy(5)] });
    let unsized_tail: *mut Tail<[Noisy]> = &mut *kept;
    // SAFETY: `kept` is never dropped on its own and is not used again.
    unsafe { std::ptr::drop_in_place(black_box(unsized_tail)) };

    println!("done");
}
