// expect-stdout: 10
//
// `build.zig` also compiles this twice in one incremental directory, the second time with `--cfg edited`: the edit
// gives `scale::double` a call it did not have, so the crate's partitioning into codegen units changes, and the units
// of the other modules must still be taken from the first compilation.

// The second compilation's `--cfg` is the test's own, declared nowhere.
#![allow(unexpected_cfgs)]

mod offset {
    pub fn add(x: u32) -> u32 {
        x + 1
    }
}

mod scale {
    #[cfg(not(edited))]
    pub fn double(x: u32) -> u32 {
        x * 2
    }

    #[cfg(edited)]
    pub fn double(x: u32) -> u32 {
        std::hint::black_box(x) * 3
    }
}

mod total {
    pub fn of(values: &[u32]) -> u32 {
        values.iter().sum::<u32>() + super::offset::add(1)
    }
}

fn main() {
    println!("{}", scale::double(total::of(&[1, 2])));
}
