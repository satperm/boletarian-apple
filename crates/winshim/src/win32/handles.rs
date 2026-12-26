//! Kernel object handles: events, mutexes, waitable timers, threads (own and opened by id) and
//! file mappings. One lock guards every object's state; a waiter registers its thread's parker on
//! the handles it waits on, and a change wakes those parkers only (one condition variable for
//! every waiter woke all of them at each change: the job workers' sleeps, a waitable timer each
//! 200 us, kept ~13 threads in that lock, 2026-12-17).

use parking_lot_free::{Condvar, Mutex};
use std::collections::HashMap;
use std::time::Instant;

/// std's lock types under the names used here (no extra dependency).
mod parking_lot_free {
    pub use std::sync::{Condvar, Mutex};
}

pub type Handle = *mut core::ffi::c_void;

pub const PSEUDO_PROCESS: isize = -1;
pub const PSEUDO_THREAD: isize = -2;

pub enum Obj {
    Event { manual: bool, set: bool },
    Mutex { owner: Option<u32>, count: u32 },
    Timer { manual: bool, due: Option<Instant>, signaled: bool },
    /// A thread this shim started (`CreateThread`): its exit code once it ended.
    Thread { tid: u32, exit: Option<u32>, suspended_start: Option<std::sync::Arc<(Mutex<bool>, Condvar)>> },
    /// A thread opened by id (`OpenThread`): its Mach port.
    ThreadRef { tid: u32 },
    /// A section (`CreateFileMappingW`): a Mach memory entry of `size` bytes.
    Mapping { entry: u32, size: u64 },
    Process,
}

pub struct Table {
    pub objs: HashMap<usize, (Obj, Option<String>)>,
    pub next: usize,
    /// The parkers of the threads waiting on each handle.
    pub waiters: HashMap<usize, Vec<std::sync::Arc<Parker>>>,
}

/// A waiting thread's flag and condition variable.
#[derive(Default)]
pub struct Parker {
    pub woken: Mutex<bool>,
    pub cv: Condvar,
}

pub static TABLE: Mutex<Option<Table>> = Mutex::new(None);

pub fn with<R>(f: impl FnOnce(&mut Table) -> R) -> R {
    let mut g = TABLE.lock().unwrap_or_else(|e| e.into_inner());
    let t = g.get_or_insert_with(|| Table { objs: HashMap::new(), next: 0x1000, waiters: HashMap::new() });
    f(t)
}

impl Table {
    pub fn insert(&mut self, o: Obj, name: Option<String>) -> Handle {
        let h = self.next;
        self.next += 4;
        self.objs.insert(h, (o, name));
        h as Handle
    }

    pub fn by_name(&self, name: &str) -> Option<usize> {
        self.objs.iter().find(|(_, (_, n))| n.as_deref() == Some(name)).map(|(h, _)| *h)
    }
}

/// Wakes the threads waiting on `h` (they check their objects again).
pub fn notify(h: usize) {
    let ps = with(|t| t.waiters.get(&h).cloned().unwrap_or_default());
    for p in ps {
        *p.woken.lock().unwrap_or_else(|e| e.into_inner()) = true;
        p.cv.notify_one();
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn CloseHandle(h: Handle) -> i32 {
    let k = h as usize;
    if h as isize == PSEUDO_PROCESS || h as isize == PSEUDO_THREAD {
        return 1;
    }
    with(|t| {
        if let Some((Obj::Mapping { entry, .. }, _)) = t.objs.remove(&k) {
            super::mem::release_entry(entry);
        }
    });
    1
}
