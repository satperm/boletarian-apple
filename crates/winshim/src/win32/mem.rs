//! Virtual memory: reservations, commits, protection, queries, placeholders and sections.
//!
//! - A reservation is a Mach allocation made with `VM_FLAGS_FIXED` when an address is given (it
//!   fails where anything is mapped, as Windows does), its pages `PROT_NONE`.
//! - Commit = protection (pages are zero until first written); decommit replaces the pages with
//!   fresh `PROT_NONE` zero pages (Windows' recommitted pages read zero).
//! - Placeholders: a reservation; splitting one (`MEM_PRESERVE_PLACEHOLDER`) changes nothing.
//! - Sections (`CreateFileMappingW` without a file) are Mach memory entries; views
//!   (`MapViewOfFile3`) map them over the placeholder with `VM_FLAGS_OVERWRITE`, so aliases share
//!   pages as on Windows.
//! - No write watching: `MEM_WRITE_WATCH` reservations fail and `GetWriteWatch` reports an error
//!   (the port then treats memory as written; write tracking comes back with sections and page
//!   protection, the macOS notes).

use super::{ERROR_INVALID_ADDRESS, ERROR_INVALID_PARAMETER, ERROR_NOT_ENOUGH_MEMORY, ERROR_NOT_SUPPORTED, set_last_error};
use std::ffi::c_void;
use std::sync::atomic::{AtomicBool, Ordering};
use windows_sys::Win32::System::Memory::MEMORY_BASIC_INFORMATION;

const MEM_COMMIT: u32 = 0x1000;
const MEM_RESERVE: u32 = 0x2000;
const MEM_DECOMMIT: u32 = 0x4000;
const MEM_REPLACE_PLACEHOLDER: u32 = 0x4000;
const MEM_RELEASE: u32 = 0x8000;
const MEM_FREE: u32 = 0x10000;
const MEM_PRIVATE: u32 = 0x20000;
const MEM_MAPPED: u32 = 0x40000;
const MEM_RESET: u32 = 0x80000;
const MEM_RESERVE_PLACEHOLDER: u32 = 0x40000;
const MEM_PRESERVE_PLACEHOLDER: u32 = 0x2;
const MEM_WRITE_WATCH: u32 = 0x200000;
const MEM_LARGE_PAGES: u32 = 0x2000_0000;

const PAGE_NOACCESS: u32 = 0x01;
const PAGE_READONLY: u32 = 0x02;
const PAGE_READWRITE: u32 = 0x04;
const PAGE_WRITECOPY: u32 = 0x08;
const PAGE_EXECUTE: u32 = 0x10;
const PAGE_EXECUTE_READ: u32 = 0x20;
const PAGE_EXECUTE_READWRITE: u32 = 0x40;
const PAGE_EXECUTE_WRITECOPY: u32 = 0x80;
const PAGE_GUARD: u32 = 0x100;

/// Windows' allocation granularity (reservations without an address are aligned to it).
const GRANULARITY: usize = 0x1_0000;

type Kern = i32;
unsafe extern "C" {
    static mach_task_self_: u32;
    fn mach_vm_allocate(task: u32, addr: *mut u64, size: u64, flags: i32) -> Kern;
    fn mach_vm_deallocate(task: u32, addr: u64, size: u64) -> Kern;
    fn mach_vm_region(task: u32, addr: *mut u64, size: *mut u64, flavor: i32, info: *mut i32, count: *mut u32, object: *mut u32) -> Kern;
    fn mach_make_memory_entry_64(task: u32, size: *mut u64, offset: u64, permission: i32, handle: *mut u32, parent: u32) -> Kern;
    fn mach_vm_map(task: u32, addr: *mut u64, size: u64, mask: u64, flags: i32, object: u32, offset: u64, copy: i32, cur: i32, max: i32, inherit: u32) -> Kern;
    fn mach_port_deallocate(task: u32, name: u32) -> Kern;
}
const VM_FLAGS_FIXED: i32 = 0;
const VM_FLAGS_ANYWHERE: i32 = 1;
const VM_FLAGS_OVERWRITE: i32 = 0x4000;
const VM_PROT_READ: i32 = 1;
const VM_PROT_WRITE: i32 = 2;
const VM_PROT_EXECUTE: i32 = 4;
const MAP_MEM_NAMED_CREATE: i32 = 0x020000;
const VM_REGION_BASIC_INFO_64: i32 = 9;

fn task() -> u32 {
    unsafe { mach_task_self_ }
}

/// Ranges (base, size) kept without allocating: the port reserves its guest range from the
/// global allocator's first call. A spin lock (held for a short scan only).
pub struct Ranges {
    lock: AtomicBool,
    v: std::cell::UnsafeCell<([(u64, u64); 8192], usize)>,
}
unsafe impl Sync for Ranges {}

pub struct RangesGuard<'a>(&'a Ranges);
impl Drop for RangesGuard<'_> {
    fn drop(&mut self) {
        self.0.lock.store(false, Ordering::Release);
    }
}
impl RangesGuard<'_> {
    fn v(&self) -> &mut ([(u64, u64); 8192], usize) {
        unsafe { &mut *self.0.v.get() }
    }
    pub fn insert(&self, base: u64, size: u64) {
        let (a, n) = self.v();
        if *n < a.len() {
            a[*n] = (base, size);
            *n += 1;
        }
    }
    pub fn remove(&self, base: u64) -> Option<u64> {
        let (a, n) = self.v();
        let i = a[..*n].iter().position(|(b, _)| *b == base)?;
        let s = a[i].1;
        a[i] = a[*n - 1];
        *n -= 1;
        Some(s)
    }
    /// The range holding `x`.
    pub fn holding(&self, x: u64) -> Option<(u64, u64)> {
        let (a, n) = self.v();
        a[..*n].iter().find(|(b, s)| x >= *b && x < *b + *s).copied()
    }
}
impl Ranges {
    const fn new() -> Ranges {
        Ranges { lock: AtomicBool::new(false), v: std::cell::UnsafeCell::new(([(0, 0); 8192], 0)) }
    }
    pub fn lock(&self) -> RangesGuard<'_> {
        while self.lock.compare_exchange_weak(false, true, Ordering::Acquire, Ordering::Relaxed).is_err() {
            std::hint::spin_loop();
        }
        RangesGuard(self)
    }
}

/// Reservations made here.
static RESERVED: Ranges = Ranges::new();
/// Views mapped over placeholders.
static VIEWS: Ranges = Ranges::new();

fn reservation_of(a: u64) -> Option<(u64, u64)> {
    RESERVED.lock().holding(a)
}

pub fn posix_prot(p: u32) -> i32 {
    // (The native arm64 process: nothing it maps runs as code. The game's x86-64 bytes run lifted,
    // and a call of the host into them faults, which hands it to their lifted function: F4.)
    #[cfg(target_arch = "aarch64")]
    return posix_prot_x86(p) & !libc::PROT_EXEC;
    #[cfg(not(target_arch = "aarch64"))]
    posix_prot_x86(p)
}

fn posix_prot_x86(p: u32) -> i32 {
    match p & 0xff {
        PAGE_NOACCESS => libc::PROT_NONE,
        PAGE_READONLY => libc::PROT_READ,
        PAGE_READWRITE | PAGE_WRITECOPY => libc::PROT_READ | libc::PROT_WRITE,
        PAGE_EXECUTE => libc::PROT_EXEC,
        PAGE_EXECUTE_READ => libc::PROT_READ | libc::PROT_EXEC,
        PAGE_EXECUTE_READWRITE | PAGE_EXECUTE_WRITECOPY => libc::PROT_READ | libc::PROT_WRITE | libc::PROT_EXEC,
        _ => libc::PROT_READ | libc::PROT_WRITE,
    }
}

fn win_prot(vm: i32) -> u32 {
    let (r, w, x) = (vm & VM_PROT_READ != 0, vm & VM_PROT_WRITE != 0, vm & VM_PROT_EXECUTE != 0);
    match (r, w, x) {
        (false, false, false) => PAGE_NOACCESS,
        (_, true, true) => PAGE_EXECUTE_READWRITE,
        (_, false, true) => PAGE_EXECUTE_READ,
        (_, true, false) => PAGE_READWRITE,
        (true, false, false) => PAGE_READONLY,
    }
}

/// Fresh `PROT_NONE` zero pages over [a, a+n) (decommit; a view taken away).
fn discard(a: u64, n: u64) -> bool {
    if let Some(h) = HOOKS.get() {
        (h.1)(a, n);
    }
    let p = unsafe { libc::mmap(a as *mut c_void, n as usize, libc::PROT_NONE, libc::MAP_PRIVATE | libc::MAP_ANON | libc::MAP_FIXED, -1, 0) };
    p != libc::MAP_FAILED
}

fn reserve(addr: u64, size: u64) -> Option<u64> {
    let size = (size + 0xfff) & !0xfff;
    let base = if addr != 0 {
        let mut a = addr & !0xfff;
        if unsafe { mach_vm_allocate(task(), &mut a, size, VM_FLAGS_FIXED) } != 0 {
            set_last_error(ERROR_INVALID_ADDRESS);
            return None;
        }
        a
    } else {
        // Aligned to the allocation granularity: over-allocate and trim.
        let mut a = 0u64;
        let big = size + GRANULARITY as u64;
        if unsafe { mach_vm_allocate(task(), &mut a, big, VM_FLAGS_ANYWHERE) } != 0 {
            set_last_error(ERROR_NOT_ENOUGH_MEMORY);
            return None;
        }
        let b = (a + GRANULARITY as u64 - 1) & !(GRANULARITY as u64 - 1);
        unsafe {
            if b > a {
                mach_vm_deallocate(task(), a, b - a);
            }
            let end = a + big;
            if end > b + size {
                mach_vm_deallocate(task(), b + size, end - (b + size));
            }
        }
        b
    };
    unsafe { libc::mprotect(base as *mut c_void, size as usize, libc::PROT_NONE) };
    RESERVED.lock().insert(base, size);
    Some(base)
}

/// Called at every commit (its pages about to be opened) and every decommit or release (its pages
/// gone): the guest's memory as the GPU's own (`native::gpu::alias_start`).
pub type Hook = fn(u64, u64) -> bool;
static HOOKS: std::sync::OnceLock<(Hook, Hook)> = std::sync::OnceLock::new();

pub fn set_hooks(commit: Hook, gone: Hook) {
    let _ = HOOKS.set((commit, gone));
}

fn commit(a: u64, n: u64, prot: u32) -> bool {
    let a0 = a & !0xfff;
    let n = ((a + n + 0xfff) & !0xfff) - a0;
    if let Some(h) = HOOKS.get() {
        if !(h.0)(a0, n) {
            return false;
        }
    }
    unsafe { libc::mprotect(a0 as *mut c_void, n as usize, posix_prot(prot)) == 0 }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn VirtualAlloc(addr: *const c_void, size: usize, kind: u32, prot: u32) -> *mut c_void {
    let a = addr as u64;
    if kind & (MEM_WRITE_WATCH | MEM_LARGE_PAGES) != 0 {
        set_last_error(ERROR_NOT_SUPPORTED);
        return std::ptr::null_mut();
    }
    if kind & MEM_RESET != 0 {
        unsafe { libc::madvise(addr as *mut c_void, size, libc::MADV_FREE) };
        return addr as *mut c_void;
    }
    if kind & MEM_RESERVE != 0 {
        let Some(b) = reserve(a, size as u64) else {
            return std::ptr::null_mut();
        };
        if kind & MEM_COMMIT != 0 && !commit(b, size as u64, prot) {
            set_last_error(ERROR_NOT_ENOUGH_MEMORY);
            return std::ptr::null_mut();
        }
        return b as *mut c_void;
    }
    if kind & MEM_COMMIT != 0 {
        if a == 0 {
            return unsafe { VirtualAlloc(addr, size, MEM_RESERVE | MEM_COMMIT, prot) };
        }
        if reservation_of(a).is_none() && !mapped(a) {
            set_last_error(ERROR_INVALID_ADDRESS);
            return std::ptr::null_mut();
        }
        if !commit(a, size as u64, prot) {
            set_last_error(ERROR_NOT_ENOUGH_MEMORY);
            return std::ptr::null_mut();
        }
        return (a & !0xfff) as *mut c_void;
    }
    set_last_error(ERROR_INVALID_PARAMETER);
    std::ptr::null_mut()
}

/// Whether anything is mapped at `a` (memory this shim did not reserve, e.g. a guard region).
fn mapped(a: u64) -> bool {
    region(a).is_some_and(|(s, _, _)| s <= a)
}

/// The Mach region at or above `a`: (start, size, protection).
fn region(a: u64) -> Option<(u64, u64, i32)> {
    let mut addr = a;
    let mut size = 0u64;
    let mut info = [0i32; 16];
    let mut count = 9u32; // VM_REGION_BASIC_INFO_COUNT_64
    let mut obj = 0u32;
    let r = unsafe { mach_vm_region(task(), &mut addr, &mut size, VM_REGION_BASIC_INFO_64, info.as_mut_ptr(), &mut count, &mut obj) };
    (r == 0).then_some((addr, size, info[0]))
}

/// `VirtualAlloc2`: placeholders (`MEM_RESERVE_PLACEHOLDER`) are reservations; a commit replacing
/// a placeholder (`MEM_REPLACE_PLACEHOLDER`) is a commit. Process handles other than this
/// process's and extended parameters are not supported.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn VirtualAlloc2(_process: *mut c_void, addr: *const c_void, size: usize, kind: u32, prot: u32, _ext: *mut c_void, _n: u32) -> *mut c_void {
    let k = kind & !(MEM_RESERVE_PLACEHOLDER | MEM_REPLACE_PLACEHOLDER);
    if kind & MEM_REPLACE_PLACEHOLDER != 0 {
        let a = addr as u64;
        if kind & MEM_WRITE_WATCH != 0 {
            set_last_error(ERROR_NOT_SUPPORTED);
            return std::ptr::null_mut();
        }
        if !commit(a, size as u64, prot) {
            return std::ptr::null_mut();
        }
        return addr as *mut c_void;
    }
    unsafe { VirtualAlloc(addr, size, k, prot) }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn VirtualFree(addr: *mut c_void, size: usize, kind: u32) -> i32 {
    let a = addr as u64;
    if kind & MEM_RELEASE != 0 {
        if kind & MEM_PRESERVE_PLACEHOLDER != 0 {
            // Splitting a placeholder: the reservation stays as it is, one region.
            return 1;
        }
        let g = RESERVED.lock();
        let Some(n) = g.remove(a) else {
            // Release of part of a reservation (after a split): free that part.
            if let Some((b, s)) = g.holding(a) {
                let n = if size == 0 { b + s - a } else { size as u64 };
                g.remove(b);
                if a > b {
                    g.insert(b, a - b);
                }
                if a + n < b + s {
                    g.insert(a + n, b + s - (a + n));
                }
                drop(g);
                unsafe { mach_vm_deallocate(task(), a, n) };
                return 1;
            }
            set_last_error(ERROR_INVALID_ADDRESS);
            return 0;
        };
        drop(g);
        unsafe { mach_vm_deallocate(task(), a, n) };
        return 1;
    }
    if kind & MEM_DECOMMIT != 0 {
        let n = if size == 0 { reservation_of(a).map_or(0, |(b, s)| b + s - a) } else { size as u64 };
        let a0 = a & !0xfff;
        let n = ((a + n + 0xfff) & !0xfff) - a0;
        return discard(a0, n) as i32;
    }
    set_last_error(ERROR_INVALID_PARAMETER);
    0
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn VirtualProtect(addr: *const c_void, size: usize, prot: u32, old: *mut u32) -> i32 {
    let a = addr as u64;
    if !old.is_null() {
        let o = region(a).filter(|(s, _, _)| *s <= a).map_or(PAGE_NOACCESS, |(_, _, p)| win_prot(p));
        unsafe { *old = o };
    }
    if prot & PAGE_GUARD != 0 {
        // Guard pages: no access (the port uses them for stack ends only).
        return commit(a, size as u64, PAGE_NOACCESS) as i32;
    }
    commit(a, size as u64, prot) as i32
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn VirtualProtectEx(_process: *mut c_void, addr: *const c_void, size: usize, prot: u32, old: *mut u32) -> i32 {
    unsafe { VirtualProtect(addr, size, prot, old) }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn VirtualQuery(addr: *const c_void, out: *mut MEMORY_BASIC_INFORMATION, len: usize) -> usize {
    if len < std::mem::size_of::<MEMORY_BASIC_INFORMATION>() {
        set_last_error(ERROR_INVALID_PARAMETER);
        return 0;
    }
    let a = (addr as u64) & !0xfff;
    let res = reservation_of(a);
    let view = VIEWS.lock().holding(a).is_some();
    let mut m: MEMORY_BASIC_INFORMATION = unsafe { std::mem::zeroed() };
    m.BaseAddress = a as *mut c_void;
    match region(a) {
        Some((s, n, p)) if s <= a => {
            let end = s + n;
            // Inside a reservation the region ends at the reservation's end at most.
            let end = res.map_or(end, |(b, rs)| end.min(b + rs));
            m.AllocationBase = res.map_or(s, |(b, _)| b) as *mut c_void;
            m.AllocationProtect = PAGE_NOACCESS;
            m.RegionSize = (end - a) as usize;
            m.State = if p == 0 { MEM_RESERVE } else { MEM_COMMIT };
            m.Protect = if p == 0 { 0 } else { win_prot(p) };
            m.Type = if view { MEM_MAPPED } else { MEM_PRIVATE };
        }
        next => {
            // Free up to the next region (or the end of the user range).
            let end = next.map_or(0x8000_0000_0000, |(s, _, _)| s);
            // (Past the user range, as a fault report's query of a wild address: no region.)
            if end <= a {
                return 0;
            }
            m.AllocationBase = std::ptr::null_mut();
            m.RegionSize = (end - a) as usize;
            m.State = MEM_FREE;
            m.Protect = PAGE_NOACCESS;
        }
    }
    unsafe { *out = m };
    std::mem::size_of::<MEMORY_BASIC_INFORMATION>()
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn VirtualQueryEx(_process: *mut c_void, addr: *const c_void, out: *mut MEMORY_BASIC_INFORMATION, len: usize) -> usize {
    unsafe { VirtualQuery(addr, out, len) }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn GetWriteWatch(_flags: u32, _base: *const c_void, _size: usize, _addrs: *mut *mut c_void, _count: *mut usize, _gran: *mut u32) -> u32 {
    1 // failed: no write watching here
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn FlushInstructionCache(_process: *mut c_void, _addr: *const c_void, _size: usize) -> i32 {
    1 // x86-64 (Rosetta keeps its translations coherent with writes to code)
}

// ---------------------------------------------------------------------------------------------
// Sections

/// `CreateFileMappingW` without a file: a Mach memory entry of the size (named mappings are this
/// process's only).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn CreateFileMappingW(file: *mut c_void, _attrs: *const c_void, _prot: u32, hi: u32, lo: u32, name: *const u16) -> *mut c_void {
    if file as isize != -1 {
        set_last_error(ERROR_NOT_SUPPORTED);
        return std::ptr::null_mut();
    }
    let name = unsafe { super::wstr(name) };
    if let Some(n) = &name
        && let Some(h) = super::handles::with(|t| t.by_name(n))
    {
        set_last_error(super::ERROR_ALREADY_EXISTS);
        return h as *mut c_void;
    }
    let mut size = (((hi as u64) << 32 | lo as u64) + 0xfff) & !0xfff;
    let mut entry = 0u32;
    let r = unsafe { mach_make_memory_entry_64(task(), &mut size, 0, MAP_MEM_NAMED_CREATE | VM_PROT_READ | VM_PROT_WRITE | VM_PROT_EXECUTE, &mut entry, 0) };
    if r != 0 {
        set_last_error(ERROR_NOT_ENOUGH_MEMORY);
        return std::ptr::null_mut();
    }
    set_last_error(0);
    super::handles::with(|t| t.insert(super::handles::Obj::Mapping { entry, size }, name))
}

pub fn release_entry(entry: u32) {
    unsafe { mach_port_deallocate(task(), entry) };
}

fn entry_of(h: *mut c_void) -> Option<(u32, u64)> {
    super::handles::with(|t| match t.objs.get(&(h as usize)) {
        Some((super::handles::Obj::Mapping { entry, size }, _)) => Some((*entry, *size)),
        _ => None,
    })
}

fn map_view(entry: u32, at: u64, off: u64, n: u64, prot: u32) -> *mut c_void {
    let mut a = at;
    let vm = match posix_prot(prot) {
        p if p == libc::PROT_NONE => 0,
        p => (if p & libc::PROT_READ != 0 { VM_PROT_READ } else { 0 }) | (if p & libc::PROT_WRITE != 0 { VM_PROT_WRITE } else { 0 }) | (if p & libc::PROT_EXEC != 0 { VM_PROT_EXECUTE } else { 0 }),
    };
    let flags = if at != 0 { VM_FLAGS_FIXED | VM_FLAGS_OVERWRITE } else { VM_FLAGS_ANYWHERE };
    let r = unsafe { mach_vm_map(task(), &mut a, n, 0, flags, entry, off, 0, vm, VM_PROT_READ | VM_PROT_WRITE | VM_PROT_EXECUTE, 1 /* VM_INHERIT_COPY */) };
    if r != 0 {
        set_last_error(ERROR_INVALID_ADDRESS);
        return std::ptr::null_mut();
    }
    VIEWS.lock().insert(a, n);
    a as *mut c_void
}

/// `MapViewOfFile3`: a view at `addr` (over a placeholder, `MEM_REPLACE_PLACEHOLDER`) or anywhere.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn MapViewOfFile3(h: *mut c_void, _process: *mut c_void, addr: *const c_void, off: u64, size: usize, _kind: u32, prot: u32, _ext: *mut c_void, _n: u32) -> *mut c_void {
    let Some((entry, total)) = entry_of(h) else {
        set_last_error(super::ERROR_INVALID_HANDLE);
        return std::ptr::null_mut();
    };
    let n = if size == 0 { total - off } else { size as u64 };
    map_view(entry, addr as u64, off, n, prot)
}

/// `MapViewOfFile` (desired access: FILE_MAP_WRITE 2, FILE_MAP_READ 4, FILE_MAP_EXECUTE 0x20).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn MapViewOfFile(h: *mut c_void, access: u32, hi: u32, lo: u32, size: usize) -> *mut c_void {
    let Some((entry, total)) = entry_of(h) else {
        set_last_error(super::ERROR_INVALID_HANDLE);
        return std::ptr::null_mut();
    };
    let off = (hi as u64) << 32 | lo as u64;
    let n = if size == 0 { total - off } else { size as u64 };
    let prot = if access & 0x20 != 0 { PAGE_EXECUTE_READWRITE } else if access & 2 != 0 { PAGE_READWRITE } else { PAGE_READONLY };
    map_view(entry, 0, off, n, prot)
}

/// `UnmapViewOfFile2`: with `MEM_PRESERVE_PLACEHOLDER` the range becomes a reservation again.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn UnmapViewOfFile2(_process: *mut c_void, addr: *const c_void, flags: u32) -> i32 {
    let a = addr as u64;
    let Some(n) = VIEWS.lock().remove(a) else {
        set_last_error(ERROR_INVALID_ADDRESS);
        return 0;
    };
    if flags & MEM_PRESERVE_PLACEHOLDER != 0 || reservation_of(a).is_some() {
        discard(a, n) as i32
    } else {
        (unsafe { mach_vm_deallocate(task(), a, n) } == 0) as i32
    }
}

/// `OpenFileMappingW`: named mappings of this process only.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn OpenFileMappingW(_access: u32, _inherit: i32, name: *const u16) -> *mut c_void {
    unsafe { super::sync::OpenEventW(0, 0, name) }
}
