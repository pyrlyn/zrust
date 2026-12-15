// expect-stdout: initializers ran: 11
// zjit: strict

// Function pointers in the loader's initializer section, as the `ctor` crate places them (rust-analyzer's `base_db`,
// `hir_def` and others have one each): the loader calls every entry before `main`, in order within an object.
use std::ptr::addr_of_mut;

static mut RAN: u32 = 0;

extern "C" fn first() {
    unsafe { *addr_of_mut!(RAN) += 1 };
}

extern "C" fn second() {
    unsafe { *addr_of_mut!(RAN) *= 11 };
}

#[used]
#[cfg_attr(target_vendor = "apple", unsafe(link_section = "__DATA,__mod_init_func,mod_init_funcs"))]
#[cfg_attr(not(target_vendor = "apple"), unsafe(link_section = ".init_array"))]
static INITIALIZERS: [extern "C" fn(); 2] = [first, second];

fn main() {
    println!("initializers ran: {}", unsafe { *addr_of_mut!(RAN) });
}
