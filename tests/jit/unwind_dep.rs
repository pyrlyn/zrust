// The library of `unwind_main.rs` (docs/ZJIT.md, "JIT mode"), built by zjit alone into one codegen unit per module.
// A panic in `boom` unwinds through `pass`, whose two functions share one compact unwind encoding, and so one record
// once JITLink merges them: whichever of the two lies last in its object lost its unwind info under LLVM 22's
// JITLink, and the panic aborted. `guard` runs a `Drop` on the way.

pub mod guard {
    pub struct Noisy(pub &'static str);

    impl Drop for Noisy {
        fn drop(&mut self) {
            println!("drop {}", self.0);
        }
    }

    #[inline(never)]
    pub fn guarded(n: u32) -> u32 {
        let _g = Noisy("guard");
        super::pass::first(n)
    }
}

pub mod pass {
    #[inline(never)]
    pub fn first(n: u32) -> u32 {
        second(n) + 1
    }

    #[inline(never)]
    pub fn second(n: u32) -> u32 {
        super::boom::boom(n) + 1 // breakpoint
    }
}

pub mod boom {
    #[inline(never)]
    pub fn boom(n: u32) -> u32 {
        if n > 0 {
            panic!("boom {}", n)
        }
        n
    }
}
