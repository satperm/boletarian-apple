//! `metal4-check`: the Metal 4 device layer's self-test (docs/macos/METAL.md, F2c step 1): the
//! mirror at the Vulkan path's span (`MIRROR_SPAN`, 96 GiB), runs mapped deep inside it, data
//! copied in and read back, a run unmapped and mapped again, with the times.

#[cfg(target_os = "macos")]
fn main() {
    const SPAN: u64 = 0x18_0000_0000;
    let t = std::time::Instant::now;
    let gpu = metal4::Gpu::new().unwrap_or_else(|e| panic!("device: {e}"));
    let i = gpu.info();
    println!("device {}: max buffer {:.1} GiB, working set {:.1} GiB", i.name, i.max_buffer as f64 / (1u64 << 30) as f64, i.working_set as f64 / (1u64 << 30) as f64);
    let t0 = t();
    let mut m = metal4::Mirror::new(&gpu, SPAN).unwrap_or_else(|e| panic!("mirror: {e}"));
    println!("mirror {} GiB at {:#x}, tile {} bytes ({:.2} ms)", SPAN >> 30, m.address(), m.tile(), t0.elapsed().as_secs_f64() * 1e3);
    let mut fails = 0;
    for (k, (off, len)) in [(0u64, 1u64 << 20), (50u64 << 30, 64u64 << 20), (SPAN - (4 << 20), 4 << 20), (17u64 << 30, 256u64 << 20)].into_iter().enumerate() {
        let t1 = t();
        if let Err(e) = m.map(off, len) {
            println!("  map {off:#x}+{len:#x}: {e}");
            fails += 1;
            continue;
        }
        let tm = t1.elapsed().as_secs_f64() * 1e3;
        let data: Vec<u8> = (0..len).map(|x| (x as u8) ^ (k as u8 * 37) ^ ((x >> 12) as u8)).collect();
        let t2 = t();
        m.upload(off, &data).unwrap_or_else(|e| panic!("upload: {e}"));
        let tu = t2.elapsed().as_secs_f64() * 1e3;
        let mut back = vec![0u8; len as usize];
        let t3 = t();
        m.read(off, &mut back).unwrap_or_else(|e| panic!("read: {e}"));
        let tr = t3.elapsed().as_secs_f64() * 1e3;
        let ok = back == data;
        fails += (!ok) as u32;
        println!("  run {k}: {:#x} + {} MiB: map {tm:.2} ms, upload {tu:.2} ms ({:.1} GB/s), read {tr:.2} ms: {}", off, len >> 20, len as f64 / tu / 1e6, if ok { "data correct" } else { "DATA WRONG" });
    }
    // A run unmapped and mapped again: its memory is new (contents undefined), the mapping works.
    let off = 50u64 << 30;
    let t4 = t();
    m.unmap(off).unwrap_or_else(|e| panic!("unmap: {e}"));
    m.map(off, 64 << 20).unwrap_or_else(|e| panic!("map again: {e}"));
    let probe = vec![0x5Au8; 4096];
    m.upload(off + 4096, &probe).unwrap_or_else(|e| panic!("upload again: {e}"));
    let mut back = vec![0u8; 4096];
    m.read(off + 4096, &mut back).unwrap_or_else(|e| panic!("read again: {e}"));
    let ok = back == probe;
    fails += (!ok) as u32;
    println!("  unmap + map again + 4 KiB round trip: {:.2} ms: {}", t4.elapsed().as_secs_f64() * 1e3, if ok { "data correct" } else { "DATA WRONG" });
    // Step 2: a compute pipeline in the binding model's form (push constants at buffer 27, set 0
    // binding 0 at buffer 0) writing through a device address into the mirror, as the translated
    // programs do (buffers by address), then the mirror read back.
    const KERNEL: &str = "#include <metal_stdlib>\nusing namespace metal;\n\
        struct PC { ulong at; uint value; uint pad; };\n\
        kernel void main0(constant PC& pc [[buffer(27)]], const device uint* sg [[buffer(0)]], uint i [[thread_position_in_grid]])\n\
        { device uint* p = reinterpret_cast<device uint*>(pc.at); p[i] = pc.value + i * sg[0]; }\n";
    let t5 = t();
    match metal4::Compute::new(&gpu, KERNEL, "main0", false) {
        Err(e) => {
            println!("  compute pipeline: {e}");
            fails += 1;
        }
        Ok(k) => {
            let tc = t5.elapsed().as_secs_f64() * 1e3;
            let mut pc = metal4::Shared::new(&gpu, 4096).expect("push constants");
            let mut sg = metal4::Shared::new(&gpu, 4096).expect("sgpr data");
            let at = (17u64 << 30) + 0x1000;
            pc.bytes()[0..8].copy_from_slice(&(m.address() + at).to_le_bytes());
            pc.bytes()[8..12].copy_from_slice(&0x7000u32.to_le_bytes());
            sg.bytes()[0..4].copy_from_slice(&3u32.to_le_bytes());
            let mut addrs = [0u64; 31];
            addrs[27] = pc.address;
            addrs[0] = sg.address;
            let t6 = t();
            let r = gpu.dispatch(&k, &addrs, [16, 1, 1], [64, 1, 1]);
            let td = t6.elapsed().as_secs_f64() * 1e3;
            let mut back = vec![0u8; 1024 * 4];
            m.read(at, &mut back).unwrap_or_else(|e| panic!("read: {e}"));
            let ok = r.is_ok() && back.chunks_exact(4).enumerate().all(|(i, w)| u32::from_le_bytes([w[0], w[1], w[2], w[3]]) == 0x7000 + 3 * i as u32);
            fails += (!ok) as u32;
            println!("  compute: pipeline {tc:.1} ms, dispatch of 1024 threads into the mirror {td:.2} ms: {}{}", if ok { "data correct" } else { "DATA WRONG" }, r.err().map_or(String::new(), |e| format!(" ({e})")));
        }
    }
    // The heap: three textures' resource ids in an argument buffer at buffer 28 (sampled views),
    // read by index as the translated programs' `spvDescriptorArray` does.
    const HEAP: &str = "#include <metal_stdlib>\nusing namespace metal;\n\
        template<typename T> struct spvDescriptor { T value; };\n\
        struct PC { ulong at; uint index; uint pad; };\n\
        kernel void main0(constant PC& pc [[buffer(27)]], const device spvDescriptor<texture2d<float>>* heap [[buffer(28)]], uint2 g [[thread_position_in_grid]])\n\
        { float4 v = heap[pc.index].value.read(g); device uint* p = reinterpret_cast<device uint*>(pc.at); p[g.y * 8 + g.x] = pack_float_to_unorm4x8(v); }\n";
    match metal4::Compute::new(&gpu, HEAP, "main0", false) {
        Err(e) => {
            println!("  heap pipeline: {e}");
            fails += 1;
        }
        Ok(k) => {
            let texs: Vec<_> = (0..3u8).map(|n| metal4::Texture::rgba8(&gpu, 8, 8, &(0..256).map(|b| (b as u8).wrapping_mul(n + 1)).collect::<Vec<u8>>()).expect("texture")).collect();
            let mut heap = metal4::Shared::new(&gpu, 8 * 1024).expect("heap");
            // (Entry 1000 holds the third texture: an index far into the heap.)
            heap.bytes()[1000 * 8..1001 * 8].copy_from_slice(&texs[2].resource_id.to_le_bytes());
            heap.bytes()[5 * 8..6 * 8].copy_from_slice(&texs[1].resource_id.to_le_bytes());
            let mut pc = metal4::Shared::new(&gpu, 4096).expect("push constants");
            let at = (17u64 << 30) + 0x10000;
            let mut all = true;
            for (index, n) in [(1000u32, 2u8), (5, 1)] {
                pc.bytes()[0..8].copy_from_slice(&(m.address() + at).to_le_bytes());
                pc.bytes()[8..12].copy_from_slice(&index.to_le_bytes());
                let mut addrs = [0u64; 31];
                addrs[27] = pc.address;
                addrs[28] = heap.address;
                let r = gpu.dispatch(&k, &addrs, [1, 1, 1], [8, 8, 1]);
                let mut back = vec![0u8; 256];
                m.read(at, &mut back).unwrap_or_else(|e| panic!("read: {e}"));
                all &= r.is_ok() && back.iter().enumerate().all(|(b, &v)| v == (b as u8).wrapping_mul(n + 1));
            }
            fails += (!all) as u32;
            println!("  heap: textures by index (5, 1000) from the argument buffer: {}", if all { "data correct" } else { "DATA WRONG" });
        }
    }
    // Batches: a 256 MiB upload through a 64 MiB staging ring (4 batches in flight) and a batch
    // of 2,000 small dispatches, each with its own push constants, as the executor records them:
    // the CPU's encoding cost under Rosetta (R6) and the results checked.
    {
        let at = 17u64 << 30;
        let len = 256u64 << 20;
        let chunk = 16u64 << 20;
        let mut ring = metal4::Shared::new(&gpu, (4 * chunk) as usize).expect("staging ring");
        let pattern = |x: u64| ((x * 2654435761) >> 7) as u8;
        let t7 = t();
        let mut waits = [0u64; 4];
        for (n, c0) in (0..len).step_by(chunk as usize).enumerate() {
            let slot = n % 4;
            if waits[slot] != 0 {
                gpu.wait(waits[slot], 10000);
            }
            let dst = &mut ring.bytes()[(slot as u64 * chunk) as usize..((slot as u64 + 1) * chunk) as usize];
            for (i, b) in dst.iter_mut().enumerate() {
                *b = pattern(c0 + i as u64);
            }
            let mut b = metal4::Batch::begin(&gpu).expect("batch");
            b.upload(&m, at + c0, &ring, slot as u64 * chunk, chunk);
            waits[slot] = b.commit();
        }
        let last = *waits.iter().max().unwrap();
        gpu.wait(last, 10000);
        let tu = t7.elapsed().as_secs_f64();
        let mut back = vec![0u8; 1 << 20];
        let mut ok = true;
        for probe in [0u64, 100 << 20, len - (1 << 20)] {
            m.read(at + probe, &mut back).unwrap_or_else(|e| panic!("read: {e}"));
            ok &= back.iter().enumerate().all(|(i, &v)| v == pattern(probe + i as u64));
        }
        fails += (!ok) as u32;
        println!("  staging ring: 256 MiB in 16 MiB batches, CPU fill included: {:.1} ms ({:.1} GB/s): {}", tu * 1e3, len as f64 / tu / 1e9, if ok { "data correct" } else { "DATA WRONG" });
    }
    match metal4::Compute::new(&gpu, KERNEL, "main0", false) {
        Err(e) => println!("  batch pipeline: {e}"),
        Ok(k) => {
            const N: usize = 2000;
            let mut pcs = metal4::Shared::new(&gpu, N * 256).expect("push constants");
            let mut sg = metal4::Shared::new(&gpu, 4096).expect("sgpr data");
            sg.bytes()[0..4].copy_from_slice(&1u32.to_le_bytes());
            let at = (50u64 << 30) + (1 << 20);
            let t8 = t();
            let mut b = metal4::Batch::begin(&gpu).expect("batch");
            for i in 0..N {
                let pc = &mut pcs.bytes()[i * 256..i * 256 + 16];
                pc[0..8].copy_from_slice(&(m.address() + at + i as u64 * 256).to_le_bytes());
                pc[8..12].copy_from_slice(&(i as u32 * 1000).to_le_bytes());
                let mut addrs = [0u64; 31];
                addrs[27] = pcs.address + i as u64 * 256;
                if i == 0 {
                    addrs[0] = sg.address;
                }
                b.dispatch(&k, &addrs, [1, 1, 1], [64, 1, 1]);
            }
            let tenc = t8.elapsed().as_secs_f64();
            let v = b.commit();
            gpu.wait(v, 10000);
            let tall = t8.elapsed().as_secs_f64();
            let mut back = vec![0u8; N * 256];
            m.read(at, &mut back).unwrap_or_else(|e| panic!("read: {e}"));
            let ok = back.chunks_exact(256).enumerate().all(|(i, c)| c.chunks_exact(4).enumerate().all(|(j, w)| u32::from_le_bytes([w[0], w[1], w[2], w[3]]) == i as u32 * 1000 + j as u32));
            fails += (!ok) as u32;
            println!("  batch of {N} dispatches: encoding {:.2} us each, all done in {:.1} ms: {}", tenc * 1e6 / N as f64, tall * 1e3, if ok { "data correct" } else { "DATA WRONG" });
        }
    }
    println!("allocated now {:.1} MiB", gpu.info().allocated as f64 / (1u64 << 20) as f64);
    drop(m);
    println!("{}", if fails == 0 { "metal4-check: ok" } else { "metal4-check: FAILED" });
    std::process::exit(fails as i32);
}

#[cfg(not(target_os = "macos"))]
fn main() {}
