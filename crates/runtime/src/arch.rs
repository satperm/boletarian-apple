//! What the runtime asks of the processor, on both of the macOS port's targets (the macOS notes,
//! F4): x86-64 under Rosetta 2 and the native arm64 process.

/// The time stamp counter: `rdtsc` on x86-64; on arm64 the generic timer scaled to 1 GHz, the rate
/// Rosetta 2 gives `rdtsc` (and the one the game's tick delays were measured against there).
#[inline(always)]
pub fn rdtsc() -> u64 {
    #[cfg(target_arch = "x86_64")]
    unsafe {
        core::arch::x86_64::_rdtsc()
    }
    #[cfg(target_arch = "aarch64")]
    {
        // (The timer's rate read once: that register alone took 3.5 ns, the counter 0.6.)
        static HZ: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
        let v: u64;
        unsafe { core::arch::asm!("mrs {}, cntvct_el0", out(reg) v, options(nomem, nostack)) };
        let mut f = HZ.load(std::sync::atomic::Ordering::Relaxed);
        if f == 0 {
            unsafe { core::arch::asm!("mrs {}, cntfrq_el0", out(reg) f, options(nomem, nostack)) };
            HZ.store(f, std::sync::atomic::Ordering::Relaxed);
        }
        if f == 1_000_000_000 {
            v
        } else if f == 24_000_000 {
            v * 125 / 3
        } else {
            ((v as u128) * 1_000_000_000 / f as u128) as u64
        }
    }
}
