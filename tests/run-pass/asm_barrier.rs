// expect-stdout: barrier 22 42 7 9
// zjit: strict

// Comment-only inline assembly that is not `pure, nomem`: a compiler barrier, which zjit writes as the call of the
// single-thread fence helper. zmij, which rust-analyzer formats floats with, hides its table pointers this way.
use std::arch::asm;

fn hidden(mut table: *const u64, mut index: usize) -> u64 {
    unsafe {
        asm!("/*{0}{1}*/", inout(reg) table, inout(reg) index);
        *table.add(index)
    }
}

fn twice(slot: &mut u64) -> u64 {
    *slot = 11;
    unsafe { asm!("/* compiler barrier */") };
    *slot = 22;
    *slot
}

fn main() {
    let table = [5u64, 7, 9];
    let mut slot = 0;
    let stored = twice(&mut slot);
    let mut x = 42u64;
    unsafe { asm!("/*{0}*/", inout(reg) x) };
    println!("barrier {} {} {} {}", stored, x, hidden(table.as_ptr(), 1), hidden(table.as_ptr(), 2));
}
