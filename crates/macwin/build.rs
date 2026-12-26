//! The Cocoa part (macOS only).

fn main() {
    if std::env::var("CARGO_CFG_TARGET_OS").as_deref() != Ok("macos") {
        return;
    }
    println!("cargo:rerun-if-changed=src/macwin.m");
    cc::Build::new().file("src/macwin.m").flag("-fobjc-arc").opt_level(2).compile("macwin");
    for f in ["Cocoa", "QuartzCore", "Metal", "CoreGraphics", "GameController", "CoreHaptics", "CoreAudio"] {
        println!("cargo:rustc-link-lib=framework={f}");
    }
}
