// The types both sides of the wide pair interop agree on, compiled into each.
#[derive(Copy, Clone)]
pub struct ActionId(pub u128);
#[derive(Copy, Clone)]
pub struct SigId { pub signal: i32, pub action: ActionId }
// Pairs with the wide half first, with two wide halves, and with a one-bit narrow half.
#[derive(Copy, Clone)]
pub struct Both(pub u128, pub u128);
#[derive(Copy, Clone)]
pub struct Tail(pub i128, pub u32);
#[derive(Copy, Clone)]
pub struct Flagged(pub bool, pub u128);
