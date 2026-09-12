use itoa::Buffer;

fn main() {
    // `itoa` exists only in the image's cargo registry. If rift's server were
    // running on the host this would not resolve at all.
    let mut buffer = Buffer::new();
    println!("{}", buffer.format(42u32));

    // Planted for the integration suite: `&str` where a `u32` is declared.
    // rust-analyzer reports it from its own type inference, and `cargo check`
    // reports it again as E0308, so either path satisfies the assertion.
    let _wrong: u32 = "not a number";
}
