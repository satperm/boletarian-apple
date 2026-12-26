//! The native renderer's Metal 4 back end (docs/macos/METAL.md, F2c), step 1: the device, its
//! MTL4 queue, the residency set and the guest-memory mirror (the Vulkan path's
//! `native::gpu::Mirror`: one placement sparse buffer over the guest's GPU range, pages mapped to
//! placement heaps on demand, copies in and out through shared staging buffers).
#![cfg(target_os = "macos")]

use std::ffi::{c_char, c_int, c_void, CStr};

#[repr(C)]
struct RawGpu(c_void);
#[repr(C)]
struct RawMirror(c_void);

unsafe extern "C" {
    fn ds_gpu_new(err: *mut *mut c_char) -> *mut RawGpu;
    fn ds_gpu_free(g: *mut RawGpu);
    fn ds_gpu_info(g: *mut RawGpu, name: *mut c_char, cap: usize, out: *mut u64);
    fn ds_gpu_wait_idle(g: *mut RawGpu, ms: u64) -> c_int;
    fn ds_mirror_new(g: *mut RawGpu, span: u64, err: *mut *mut c_char) -> *mut RawMirror;
    fn ds_mirror_free(m: *mut RawMirror);
    fn ds_mirror_address(m: *mut RawMirror) -> u64;
    fn ds_mirror_tile(m: *mut RawMirror) -> u64;
    fn ds_mirror_map(m: *mut RawMirror, off: u64, len: u64, err: *mut *mut c_char) -> c_int;
    fn ds_mirror_unmap(m: *mut RawMirror, off: u64, err: *mut *mut c_char) -> c_int;
    fn ds_mirror_upload(m: *mut RawMirror, off: u64, bytes: *const c_void, len: u64, err: *mut *mut c_char) -> c_int;
    fn ds_mirror_read(m: *mut RawMirror, off: u64, bytes: *mut c_void, len: u64, err: *mut *mut c_char) -> c_int;
    fn ds_compute_new(g: *mut RawGpu, src: *const c_char, entry: *const c_char, fast: c_int, err: *mut *mut c_char) -> *mut RawCompute;
    fn ds_compute_free(k: *mut RawCompute);
    fn ds_shared_new(g: *mut RawGpu, len: u64, cpu: *mut *mut c_void, gpu: *mut u64) -> *mut RawShared;
    fn ds_shared_free(g: *mut RawGpu, s: *mut RawShared);
    fn ds_dispatch(g: *mut RawGpu, k: *mut RawCompute, addrs: *const u64, groups: *const u32, local: *const u32, err: *mut *mut c_char) -> c_int;
    fn ds_texture_new_rgba8(g: *mut RawGpu, w: u32, h: u32, bytes: *const c_void, rid: *mut u64) -> *mut RawTexture;
    fn ds_texture_free(g: *mut RawGpu, x: *mut RawTexture);
    fn ds_batch_begin(g: *mut RawGpu, err: *mut *mut c_char) -> *mut RawBatch;
    fn ds_batch_upload(b: *mut RawBatch, m: *mut RawMirror, off: u64, src: *mut RawShared, src_off: u64, len: u64);
    fn ds_batch_download(b: *mut RawBatch, m: *mut RawMirror, off: u64, dst: *mut RawShared, dst_off: u64, len: u64);
    fn ds_batch_dispatch(b: *mut RawBatch, k: *mut RawCompute, addrs: *const u64, groups: *const u32, local: *const u32);
    fn ds_batch_commit(b: *mut RawBatch) -> u64;
    fn ds_gpu_wait(g: *mut RawGpu, value: u64, ms: u64) -> c_int;
    fn ds_gpu_completed(g: *mut RawGpu) -> u64;
    #[link_name = "free"]
    fn libc_free(p: *mut c_void);
}

#[repr(C)]
struct RawBatch(c_void);

/// A recording: copies and dispatches in order, a barrier between each two (docs/macos/METAL.md
/// R1), committed as one command buffer whose completion signals [`Batch::commit`]'s value (the
/// Vulkan path's command buffer and timeline signal).
pub struct Batch<'g> {
    raw: *mut RawBatch,
    _gpu: std::marker::PhantomData<&'g Gpu>,
}

impl<'g> Batch<'g> {
    pub fn begin(gpu: &'g Gpu) -> Result<Batch<'g>, String> {
        let mut err = std::ptr::null_mut();
        let raw = unsafe { ds_batch_begin(gpu.0, &mut err) };
        if raw.is_null() {
            return Err(take_err(err, "batch"));
        }
        Ok(Batch { raw, _gpu: std::marker::PhantomData })
    }

    /// The shared buffer's [src_off, +len) into the mirror at `off` (mapped).
    pub fn upload(&mut self, m: &Mirror, off: u64, src: &Shared, src_off: u64, len: u64) {
        unsafe { ds_batch_upload(self.raw, m.raw, off, src.raw, src_off, len) }
    }

    /// The mirror's [off, +len) into the shared buffer at `dst_off`.
    pub fn download(&mut self, m: &Mirror, off: u64, dst: &Shared, dst_off: u64, len: u64) {
        unsafe { ds_batch_download(self.raw, m.raw, off, dst.raw, dst_off, len) }
    }

    /// A dispatch; `addrs[i]` 0 keeps the batch's earlier binding at index i.
    pub fn dispatch(&mut self, k: &Compute, addrs: &[u64; 31], groups: [u32; 3], local: [u32; 3]) {
        unsafe { ds_batch_dispatch(self.raw, k.0, addrs.as_ptr(), groups.as_ptr(), local.as_ptr()) }
    }

    /// Commits; the value the queue's event reaches when the batch is done ([`Gpu::wait`]).
    pub fn commit(self) -> u64 {
        let v = unsafe { ds_batch_commit(self.raw) };
        std::mem::forget(self);
        v
    }
}

impl Drop for Batch<'_> {
    fn drop(&mut self) {
        // (An uncommitted batch is committed empty-handed: its commands still run.)
        unsafe { ds_batch_commit(self.raw) };
    }
}

impl Gpu {
    /// Waits until the batch that returned `value` is done (`ms`: 0 waits forever).
    pub fn wait(&self, value: u64, ms: u64) -> bool {
        unsafe { ds_gpu_wait(self.0, value, ms) == 0 }
    }

    /// The last value the queue reached.
    pub fn completed(&self) -> u64 {
        unsafe { ds_gpu_completed(self.0) }
    }
}

#[repr(C)]
struct RawTexture(c_void);

/// A resident texture and its resource id (the heap's entry).
pub struct Texture<'g> {
    raw: *mut RawTexture,
    gpu: &'g Gpu,
    pub resource_id: u64,
}

impl<'g> Texture<'g> {
    /// An RGBA8 2D texture filled from `bytes` (w*h*4).
    pub fn rgba8(gpu: &'g Gpu, w: u32, h: u32, bytes: &[u8]) -> Option<Texture<'g>> {
        assert_eq!(bytes.len(), (w * h * 4) as usize);
        let mut rid = 0;
        let raw = unsafe { ds_texture_new_rgba8(gpu.0, w, h, bytes.as_ptr().cast(), &mut rid) };
        (!raw.is_null()).then(|| Texture { raw, gpu, resource_id: rid })
    }
}

impl Drop for Texture<'_> {
    fn drop(&mut self) {
        unsafe { ds_texture_free(self.gpu.0, self.raw) }
    }
}

#[repr(C)]
struct RawCompute(c_void);
#[repr(C)]
struct RawShared(c_void);

/// A compute pipeline from a program's MSL (`msl::to_msl`; entry point `main0`).
pub struct Compute(*mut RawCompute);

impl Compute {
    pub fn new(gpu: &Gpu, msl: &str, entry: &str, fast: bool) -> Result<Compute, String> {
        let src = std::ffi::CString::new(msl).map_err(|_| "NUL in MSL".to_string())?;
        let entry = std::ffi::CString::new(entry).map_err(|_| "NUL in entry".to_string())?;
        let mut err = std::ptr::null_mut();
        let k = unsafe { ds_compute_new(gpu.0, src.as_ptr(), entry.as_ptr(), fast as c_int, &mut err) };
        if k.is_null() {
            return Err(take_err(err, "compute pipeline"));
        }
        Ok(Compute(k))
    }
}

impl Drop for Compute {
    fn drop(&mut self) {
        unsafe { ds_compute_free(self.0) }
    }
}

/// A resident CPU-visible buffer (push constants, SGPR data, staging).
pub struct Shared<'g> {
    raw: *mut RawShared,
    gpu: &'g Gpu,
    pub cpu: *mut u8,
    pub address: u64,
    pub len: usize,
}

impl<'g> Shared<'g> {
    pub fn new(gpu: &'g Gpu, len: usize) -> Option<Shared<'g>> {
        let (mut cpu, mut address) = (std::ptr::null_mut(), 0u64);
        let raw = unsafe { ds_shared_new(gpu.0, len as u64, &mut cpu, &mut address) };
        (!raw.is_null()).then(|| Shared { raw, gpu, cpu: cpu.cast(), address, len })
    }

    pub fn bytes(&mut self) -> &mut [u8] {
        unsafe { std::slice::from_raw_parts_mut(self.cpu, self.len) }
    }
}

impl Drop for Shared<'_> {
    fn drop(&mut self) {
        unsafe { ds_shared_free(self.gpu.0, self.raw) }
    }
}

impl Gpu {
    /// One dispatch with buffer index i bound to `addrs[i]` (0: unset), run and waited for.
    pub fn dispatch(&self, k: &Compute, addrs: &[u64; 31], groups: [u32; 3], local: [u32; 3]) -> Result<(), String> {
        let mut err = std::ptr::null_mut();
        check(unsafe { ds_dispatch(self.0, k.0, addrs.as_ptr(), groups.as_ptr(), local.as_ptr(), &mut err) }, err, "dispatch")
    }
}

fn take_err(p: *mut c_char, what: &str) -> String {
    if p.is_null() {
        return format!("{what} failed");
    }
    let s = unsafe { CStr::from_ptr(p) }.to_string_lossy().into_owned();
    unsafe { libc_free(p.cast()) };
    s
}

fn check(rc: c_int, err: *mut c_char, what: &str) -> Result<(), String> {
    if rc == 0 {
        Ok(())
    } else {
        Err(take_err(err, what))
    }
}

/// The device and its queue.
pub struct Gpu(*mut RawGpu);

// (The layer's objects are used from one thread at a time: the executor's.)
unsafe impl Send for Gpu {}

/// The device's name and limits.
pub struct Info {
    pub name: String,
    pub max_buffer: u64,
    pub working_set: u64,
    pub allocated: u64,
}

impl Gpu {
    pub fn new() -> Result<Gpu, String> {
        let mut err = std::ptr::null_mut();
        let g = unsafe { ds_gpu_new(&mut err) };
        if g.is_null() {
            return Err(take_err(err, "device"));
        }
        Ok(Gpu(g))
    }

    pub fn info(&self) -> Info {
        let mut name = [0 as c_char; 128];
        let mut v = [0u64; 3];
        unsafe { ds_gpu_info(self.0, name.as_mut_ptr(), name.len(), v.as_mut_ptr()) };
        Info { name: unsafe { CStr::from_ptr(name.as_ptr()) }.to_string_lossy().into_owned(), max_buffer: v[0], working_set: v[1], allocated: v[2] }
    }

    /// Waits for the queue's work so far (`ms`: 0 waits forever).
    pub fn wait_idle(&self, ms: u64) -> bool {
        unsafe { ds_gpu_wait_idle(self.0, ms) == 0 }
    }
}

impl Drop for Gpu {
    fn drop(&mut self) {
        unsafe { ds_gpu_free(self.0) }
    }
}

/// The guest-memory mirror: device address = [`Mirror::address`] + (guest - base).
pub struct Mirror<'g> {
    raw: *mut RawMirror,
    _gpu: std::marker::PhantomData<&'g Gpu>,
}

impl<'g> Mirror<'g> {
    /// A mirror of `span` bytes (64 KiB pages).
    pub fn new(gpu: &'g Gpu, span: u64) -> Result<Mirror<'g>, String> {
        let mut err = std::ptr::null_mut();
        let m = unsafe { ds_mirror_new(gpu.0, span, &mut err) };
        if m.is_null() {
            return Err(take_err(err, "mirror"));
        }
        Ok(Mirror { raw: m, _gpu: std::marker::PhantomData })
    }

    pub fn address(&self) -> u64 {
        unsafe { ds_mirror_address(self.raw) }
    }

    /// The mapping granule (bytes).
    pub fn tile(&self) -> u64 {
        unsafe { ds_mirror_tile(self.raw) }
    }

    /// Maps [off, off + len) (tile aligned) to memory of its own; waits for the mapping.
    pub fn map(&mut self, off: u64, len: u64) -> Result<(), String> {
        let mut err = std::ptr::null_mut();
        check(unsafe { ds_mirror_map(self.raw, off, len, &mut err) }, err, "map")
    }

    /// Unmaps the run [`Mirror::map`] mapped at `off` and frees its memory.
    pub fn unmap(&mut self, off: u64) -> Result<(), String> {
        let mut err = std::ptr::null_mut();
        check(unsafe { ds_mirror_unmap(self.raw, off, &mut err) }, err, "unmap")
    }

    /// Copies `bytes` to [off, off + len) (mapped) and waits for the copy.
    pub fn upload(&mut self, off: u64, bytes: &[u8]) -> Result<(), String> {
        let mut err = std::ptr::null_mut();
        check(unsafe { ds_mirror_upload(self.raw, off, bytes.as_ptr().cast(), bytes.len() as u64, &mut err) }, err, "upload")
    }

    /// Reads [off, off + out.len()) (mapped) into `out`.
    pub fn read(&self, off: u64, out: &mut [u8]) -> Result<(), String> {
        let mut err = std::ptr::null_mut();
        check(unsafe { ds_mirror_read(self.raw, off, out.as_mut_ptr().cast(), out.len() as u64, &mut err) }, err, "read")
    }
}

impl Drop for Mirror<'_> {
    fn drop(&mut self) {
        unsafe { ds_mirror_free(self.raw) }
    }
}
