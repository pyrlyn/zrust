// expect-stdout: chain +3:10
// expect-stdout: trait object +1:12
// expect-stdout: function +1:5
// expect-stdout: passed on +2:10
// expect-stdout: operator +1:14
// expect-stdout: caller locations ok
// zjit: strict

// A call is where the name of its callee is, not where the expression begins: in a chain those are different lines.
// rustc's tests have the case of the trait object (tests/ui/rfcs/rfc-2091-track-caller/tracked-trait-obj.rs).

use std::panic::Location;

#[track_caller]
fn show(what: &str, base: u32) {
    let location = Location::caller();
    println!("{what} +{}:{}", location.line() - base, location.column());
}

struct Number(u32);

impl Number {
    fn same(&self) -> &Number {
        self
    }

    #[track_caller]
    fn show(&self, what: &str) {
        show(what, self.0);
    }
}

impl std::ops::Neg for Number {
    type Output = ();

    #[track_caller]
    fn neg(self) {
        show("operator", self.0);
    }
}

trait Shown {
    #[track_caller]
    fn shown(&self, base: u32) {
        show("trait object", base);
    }
}

impl Shown for () {}

#[rustfmt::skip]
fn main() {
    Number(line!())
        .same()
        .same()
        .show("chain");
    let object: &dyn Shown = &(); let base = line!();
    object.shown(base);
    let base = line!();
    show("function", base);
    Number(line!())
        .same()
        .show("passed on");
    let number = Number(line!());
    let () = -number;
    println!("caller locations ok");
}
