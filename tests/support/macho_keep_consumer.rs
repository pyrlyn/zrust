fn main() {
    let value = zrust_keep_macro::identity!(40 + 2);
    assert!(value == 42);
    println!("proc macro retained ok");
}
