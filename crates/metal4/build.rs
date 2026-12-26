//! The Objective-C device layer (`src/mtl4.m`), macOS only.

fn main() {
    if std::env::var("CARGO_CFG_TARGET_OS").as_deref() != Ok("macos") {
        return;
    }
    cc::Build::new().file("src/mtl4.m").flag("-fobjc-arc").flag("-fno-objc-exceptions").opt_level(2).compile("ds_metal4");
    println!("cargo:rerun-if-changed=src/mtl4.m");
    println!("cargo:rustc-link-lib=framework=Metal");
    println!("cargo:rustc-link-lib=framework=Foundation");
}
