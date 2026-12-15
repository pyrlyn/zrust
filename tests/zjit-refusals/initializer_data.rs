// A static in the loader's initializer section that is not an array of function pointers: the loader would call its
// bytes, so zjit refuses it rather than write it there. Compiled under `ZRUST_BACKEND=zjit` only, never run.
#[cfg(pointer)]
static DATA: u64 = 5;
#[cfg(pointer)]
type Entry = &'static u64;
#[cfg(pointer)]
const VALUE: Entry = &DATA;

#[cfg(not(pointer))]
type Entry = u64;
#[cfg(not(pointer))]
const VALUE: Entry = 5;

#[used]
#[cfg_attr(target_vendor = "apple", unsafe(link_section = "__DATA,__mod_init_func,mod_init_funcs"))]
#[cfg_attr(not(target_vendor = "apple"), unsafe(link_section = ".init_array"))]
static NOT_CODE: Entry = VALUE;

fn main() {}
