//! The label dwords the command processors' writes (WRITE_DATA, RELEASE_MEM) set, as the executor
//! knows them: which queues write each, the value its own run gave, whether that was since the
//! last sync, and the mark after which guest memory holds it (`Run::passes`).
//!
//! The title writes labels at new addresses all the time (2.5 million different dwords over 40
//! level loads), and nearly none is ever waited on. Kept for good in five maps by address they
//! took 350 MB by then and grew on (2026-12-24). One map now, and a dword goes once nothing can
//! ask about it: no write of it is queued, its value has reached guest memory and it was neither
//! written nor waited on for `KEEP_FLIPS` (the waits' labels move too: 530,000 dwords over 20 loads).
use crate::gpu::fx::Map;
use std::collections::VecDeque;

/// Flips a label is kept after its last write or wait.
const KEEP_FLIPS: u64 = 2000;
/// The last events kept, over all labels (`Labels::events`): ~5 MB.
const EVENTS: usize = 1 << 17;

/// A label's event: `w` a CP write of `queue` run by the executor, `g` the value guest memory held
/// at a sync where it differed from the executor's.
#[derive(Clone, Copy)]
pub(super) struct LabelEv {
    pub kind: u8,
    pub queue: u32,
    pub value: u32,
    pub flip: u64,
    pub us: u64,
}

#[derive(Clone, Copy, Default)]
struct Label {
    due: u64,
    flip: u32,
    value: u32,
    /// The queues that write it, by their place in `Labels::queues`.
    queues: u16,
    /// `value` holds; written since the last sync; `due` holds (one of the executor's own writes); a
    /// wait named it.
    valued: bool,
    fresh: bool,
    own: bool,
    waited: bool,
}

#[derive(Default)]
pub(super) struct Labels {
    m: Map<u64, Label>,
    queues: Vec<u32>,
    prune_at: usize,
    events: VecDeque<(u64, LabelEv)>,
}

impl Labels {
    fn bit(&mut self, q: u32) -> u16 {
        let i = self.queues.iter().position(|&x| x == q).unwrap_or_else(|| {
            self.queues.push(q);
            self.queues.len() - 1
        });
        // (Eight queues are met; past sixteen the last bit stands for all of them.)
        1 << i.min(15)
    }

    /// A write of `n` dwords by queue `q`, submitted at `flip`, not yet run.
    pub fn queued(&mut self, addr: u64, n: u64, q: u32, flip: u64) {
        let b = self.bit(q);
        for k in 0..n {
            let l = self.m.entry(addr + 4 * k).or_default();
            l.queues |= b;
            l.flip = flip as u32;
        }
    }

    /// A wait submitted at `flip` names the label.
    pub fn waited(&mut self, addr: u64, wide: bool, flip: u64) {
        for a in [Some(addr), wide.then_some(addr + 4)].into_iter().flatten() {
            let l = self.m.entry(a).or_default();
            (l.waited, l.flip) = (true, flip as u32);
        }
    }

    /// The executor ran a write of the label; `due`: the mark after which guest memory holds it.
    pub fn wrote(&mut self, addr: u64, due: Option<u64>, e: LabelEv) {
        let l = self.m.entry(addr).or_default();
        (l.value, l.valued, l.fresh, l.flip) = (e.value, true, true, e.flip as u32);
        if let Some(d) = due {
            (l.due, l.own) = (d, true);
        }
        self.note(addr, e);
    }

    /// The value guest memory holds at a sync.
    pub fn synced(&mut self, addr: u64, e: LabelEv) {
        if self.value(addr) != Some(e.value) {
            self.note(addr, e);
        }
        if let Some(l) = self.m.get_mut(&addr) {
            (l.value, l.valued) = (e.value, true);
        }
    }

    /// After a sync: no value counts as written since.
    pub fn unfresh(&mut self) {
        self.m.values_mut().for_each(|l| l.fresh = false);
    }

    fn note(&mut self, addr: u64, e: LabelEv) {
        if self.events.len() == EVENTS {
            self.events.pop_front();
        }
        self.events.push_back((addr, e));
    }

    /// The label's last events, the oldest first, at most six.
    pub fn events(&self, addr: u64) -> Vec<LabelEv> {
        let mut v: Vec<LabelEv> = self.events.iter().rev().filter(|e| e.0 == addr).take(6).map(|e| e.1).collect();
        v.reverse();
        v
    }

    pub fn value(&self, addr: u64) -> Option<u32> {
        self.m.get(&addr).filter(|l| l.valued).map(|l| l.value)
    }

    pub fn fresh(&self, addr: u64) -> bool {
        self.m.get(&addr).is_some_and(|l| l.fresh)
    }

    /// The mark of the executor's last own write of the label, if it wrote it.
    pub fn due(&self, addr: u64) -> Option<u64> {
        self.m.get(&addr).filter(|l| l.own).map(|l| l.due)
    }

    /// Whether another queue than `q` writes the label.
    pub fn other_writer(&self, q: u32, addr: u64) -> bool {
        self.m.get(&addr).is_some_and(|l| {
            let mine = self.queues.iter().position(|&x| x == q).filter(|&i| i < 15).map_or(0, |i| 1u16 << i);
            l.queues & !mine != 0
        })
    }

    pub fn writers(&self, addr: u64) -> Option<Vec<u32>> {
        let l = self.m.get(&addr).filter(|l| l.queues != 0)?;
        Some(self.queues.iter().enumerate().filter(|(i, _)| l.queues & (1 << i.min(&15)) != 0).map(|(_, &q)| q).collect())
    }

    pub fn addrs(&self) -> Vec<u64> {
        self.m.iter().filter(|(_, l)| l.queues != 0).map(|(&a, _)| a).collect()
    }

    /// Whether the map has doubled since it was last pruned.
    pub fn prune_due(&self) -> bool {
        self.m.len() > self.prune_at.max(1 << 14)
    }

    /// Drops the labels nothing can ask about: `done`: the last mark guest memory is past,
    /// `queued`: whether a write of the label is still queued.
    pub fn prune(&mut self, flip: u64, done: u64, queued: impl Fn(u64) -> bool) {
        self.m.retain(|&a, l| l.flip as u64 + KEEP_FLIPS > flip || (l.own && l.due > done) || queued(a));
        self.prune_at = 2 * self.m.len();
        if self.m.capacity() > 8 * self.m.len().max(1 << 12) {
            self.m.shrink_to(4 * self.m.len());
        }
    }

    /// The labels, those waited on (the statistics' line).
    pub fn sizes(&self) -> (usize, usize) {
        (self.m.len(), self.m.values().filter(|l| l.waited).count())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ev(queue: u32, value: u32, flip: u64) -> LabelEv {
        LabelEv { kind: b'w', queue, value, flip, us: 0 }
    }

    #[test]
    fn labels_kept_while_asked_about() {
        let mut l = Labels::default();
        for a in [0x100u64, 0x200, 0x300, 0x400, 0x500] {
            l.queued(a, 1, 0x28, 1);
        }
        l.queued(0x100, 1, u32::MAX, 1);
        l.waited(0x200, false, 1);
        l.wrote(0x200, Some(5), ev(0x28, 7, 1));
        l.wrote(0x300, Some(90), ev(0x28, 8, 1));
        l.wrote(0x500, Some(5), ev(0x28, 9, 1));
        assert!(l.other_writer(0x28, 0x100) && l.other_writer(0x30, 0x200) && !l.other_writer(0x28, 0x200));
        assert_eq!(l.writers(0x100), Some(vec![0x28, u32::MAX]));
        assert_eq!((l.value(0x200), l.due(0x200), l.fresh(0x200)), (Some(7), Some(5), true));
        assert_eq!((l.value(0x400), l.due(0x400), l.fresh(0x400)), (None, None, false));
        l.prune(KEEP_FLIPS, 50, |_| false);
        assert_eq!(l.sizes().0, 5, "written lately: all kept");
        l.waited(0x200, false, 5);
        l.prune(KEEP_FLIPS + 1, 50, |a| a == 0x400);
        let mut left: Vec<u64> = l.addrs();
        left.sort_unstable();
        // 0x200 was waited on later, 0x300 is not yet in guest memory, 0x400 queued.
        assert_eq!(left, [0x200, 0x300, 0x400]);
        l.wrote(0x300, Some(40), ev(0x28, 8, 1));
        l.prune(KEEP_FLIPS + 5, 50, |_| false);
        assert_eq!(l.sizes(), (0, 0));
        l.queued(0x200, 1, 0x28, 9);
        l.wrote(0x200, Some(60), ev(0x28, 7, 9));
        l.unfresh();
        assert!(!l.fresh(0x200) && l.value(0x200) == Some(7));
        l.synced(0x200, LabelEv { kind: b'g', ..ev(0, 6, 9) });
        assert_eq!(l.value(0x200), Some(6));
        assert_eq!(l.events(0x200).iter().map(|e| e.value).collect::<Vec<_>>(), [7, 7, 6]);
    }
}
