//! SPIRV-Cross (third_party/SPIRV-Cross, the MSL back end's files) and the shim built into one
//! static library; on macOS the Metal compile helper with it.

fn main() {
    let root = std::path::PathBuf::from(std::env::var("CARGO_MANIFEST_DIR").unwrap()).join("../../third_party/SPIRV-Cross");
    // (The translator's build: a hash of its sources, the key of the MSL kept across runs,
    // vkmtl's `cache.m`; a change to SPIRV-Cross or the shim makes a new cache.)
    let mut h: u64 = 0xcbf29ce484222325;
    let mut eat = |p: &std::path::Path| {
        for b in std::fs::read(p).unwrap_or_default() {
            h = (h ^ b as u64).wrapping_mul(0x100000001b3);
        }
    };
    for f in ["spirv_cross.cpp", "spirv_parser.cpp", "spirv_cross_parsed_ir.cpp", "spirv_cfg.cpp", "spirv_glsl.cpp", "spirv_msl.cpp", "spirv_msl.hpp", "spirv_glsl.hpp", "spirv_cross.hpp"] {
        eat(&root.join(f));
    }
    eat(std::path::Path::new("src/shim.cpp"));
    let mut b = cc::Build::new();
    b.define("DS_MSL_BUILD", format!("0x{h:016x}ULL").as_str());
    b.cpp(true).std("c++17").include(&root).opt_level(2).warnings(false);
    for f in ["spirv_cross.cpp", "spirv_parser.cpp", "spirv_cross_parsed_ir.cpp", "spirv_cfg.cpp", "spirv_glsl.cpp", "spirv_msl.cpp"] {
        b.file(root.join(f));
        println!("cargo:rerun-if-changed={}", root.join(f).display());
    }
    b.file("src/shim.cpp");
    println!("cargo:rerun-if-changed=src/shim.cpp");
    b.compile("ds_spirv_cross");

    if std::env::var("CARGO_CFG_TARGET_OS").as_deref() == Ok("macos") {
        cc::Build::new().file("src/mtl.m").flag("-fobjc-arc").opt_level(2).compile("ds_mtl_check");
        println!("cargo:rerun-if-changed=src/mtl.m");
        println!("cargo:rustc-link-lib=framework=Metal");
        println!("cargo:rustc-link-lib=framework=Foundation");
    }
}
