// A program run in JIT mode (docs/ZJIT.md, "JIT mode"): built with `-Z tls-model=emulated -C prefer-dynamic
// -C linker=zrust-jit-ld` into several codegen units, then run through its launcher. It checks what the runner
// provides: the program's own arguments, emulated thread-locals in two threads, a thread-local of `std` named from
// the program (`RandomState::new`), panics through zjit frames of several units, and running itself again.

use std::cell::Cell;
use std::collections::HashMap;

thread_local!(static COUNT: Cell<u32> = const { Cell::new(1) });

mod a {
    pub struct Loud(pub u32);
    impl Drop for Loud {
        fn drop(&mut self) {
            if self.0 == 9 {
                panic!("in drop");
            }
        }
    }
}

mod b {
    #[inline(never)]
    pub fn drop_panics() {
        let v = vec![super::a::Loud(9), super::a::Loud(1)];
        drop(v);
    }
}

mod c {
    #[inline(never)]
    pub fn boom(n: u32) -> u32 {
        if n > 0 {
            panic!("boom")
        }
        n
    }

    #[inline(never)]
    pub fn with_cleanup(n: u32) -> u32 {
        let _a = super::a::Loud(n);
        boom(n)
    }
}

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    if args.first().map(String::as_str) == Some("again") {
        println!("run again with {:?}", &args[1..]);
        return;
    }
    println!("args {:?}", args);
    COUNT.with(|n| n.set(n.get() + 41));
    let other = std::thread::spawn(|| COUNT.with(|n| n.get())).join().unwrap();
    println!("tls {} {}", COUNT.with(|n| n.get()), other);
    let mut map = HashMap::new();
    map.insert("std", 1);
    println!("std tls {}", map["std"]);
    std::panic::set_hook(Box::new(|_| {}));
    println!("cleanup caught {}", std::panic::catch_unwind(|| c::with_cleanup(std::hint::black_box(1))).is_err());
    println!("drop caught {}", std::panic::catch_unwind(b::drop_panics).is_err());
    let again = std::process::Command::new(std::env::current_exe().unwrap()).args(["again", "x"]).output().unwrap();
    print!("{}", String::from_utf8_lossy(&again.stdout));
}
