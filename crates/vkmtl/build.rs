//! The Objective-C sources (macOS only) and the table of entry points `proc.m` gives out, made
//! from the `vkm_` functions the sources define.

fn main() {
    if std::env::var("CARGO_CFG_TARGET_OS").as_deref() != Ok("macos") {
        return;
    }
    let dir = std::path::PathBuf::from(std::env::var("CARGO_MANIFEST_DIR").unwrap());
    let out = std::path::PathBuf::from(std::env::var("OUT_DIR").unwrap());
    let srcs = ["inst.m", "mem.m", "desc.m", "cmd.m", "gfx.m", "sync.m", "wsi.m", "proc.m", "prof.m", "cache.m", "metallib.m", "libkeep.m", "mfx.m", "fg.m", "alias.m", "cull.m", "vis.m"];
    let mut names = Vec::new();
    for s in srcs {
        let p = dir.join("src").join(s);
        println!("cargo:rerun-if-changed={}", p.display());
        let text = std::fs::read_to_string(&p).unwrap();
        for line in text.lines() {
            if let Some(i) = line.find("VKAPI_CALL vkm_") {
                let rest = &line[i + "VKAPI_CALL vkm_".len()..];
                let name: String = rest.chars().take_while(|c| c.is_ascii_alphanumeric()).collect();
                if name != "GetInstanceProcAddr" && name != "GetDeviceProcAddr" {
                    names.push(name);
                }
            }
        }
    }
    names.sort();
    names.dedup();
    let inc: String = names.iter().map(|n| format!("VKM_PROC({n})\n")).collect();
    std::fs::write(out.join("procs.inc"), inc).unwrap();
    println!("cargo:rerun-if-changed={}", dir.join("src/vkm.h").display());
    println!("cargo:rerun-if-changed={}", dir.join("src/cmd.h").display());

    let mut b = cc::Build::new();
    b.flag("-fobjc-arc").flag("-fno-objc-arc-exceptions").opt_level(2).include(dir.join("../../third_party/Vulkan-Headers/include")).include(&out).flag("-Wno-unused-parameter");
    for s in srcs {
        b.file(dir.join("src").join(s));
    }
    // (The sources that write the programs' texts: the names kept by them, cache.m, go with it.)
    let mut h = 0xcbf29ce484222325u64;
    for s in ["desc.m", "gfx.m", "cache.m", "metallib.m"] {
        // (But for the lines that end in `//~`: they touch no program's text.)
        for l in std::fs::read(dir.join("src").join(s)).unwrap().split_inclusive(|&x| x == b'\n').filter(|l| !l.ends_with(b"//~\n")) {
            for &x in l {
                h = (h ^ x as u64).wrapping_mul(0x100000001b3);
            }
        }
    }
    b.define("VKM_TEXT_SRC", format!("{h:#x}ull").as_str());
    println!("cargo:rustc-env=VKM_TEXT_SRC={h}");
    b.compile("vkmtl");
    println!("cargo:rustc-link-lib=compression");
    for f in ["Metal", "MetalFX", "Foundation", "QuartzCore", "IOKit"] {
        println!("cargo:rustc-link-lib=framework={f}");
    }
}
