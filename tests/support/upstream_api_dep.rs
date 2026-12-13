pub fn helper(x: u32) -> u32 { x * 3 }
pub struct Thing(pub u32);
impl Thing { pub fn get(&self) -> u32 { self.0 } }
