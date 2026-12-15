use std::collections::VecDeque;
use std::sync::{Mutex, MutexGuard, PoisonError};

pub const TEXT_PAGES: usize = 24;
pub const LINK_PAGES: usize = 64;

pub struct Recent<T> {
    limit: usize,
    entries: Mutex<VecDeque<(u32, T)>>,
}

impl<T: Clone> Recent<T> {
    pub fn new(limit: usize) -> Self {
        Self { limit, entries: Mutex::new(VecDeque::new()) }
    }

    fn lock(&self) -> MutexGuard<'_, VecDeque<(u32, T)>> {
        self.entries.lock().unwrap_or_else(PoisonError::into_inner)
    }

    pub fn get(&self, page: u32) -> Option<T> {
        let mut entries = self.lock();
        let index = entries.iter().position(|entry| entry.0 == page)?;
        let entry = entries.remove(index)?;
        let value = entry.1.clone();
        entries.push_back(entry);
        Some(value)
    }

    pub fn insert(&self, page: u32, value: T) {
        let evicted = {
            let mut entries = self.lock();
            let mut evicted = Vec::new();
            if let Some(index) = entries.iter().position(|entry| entry.0 == page) {
                evicted.extend(entries.remove(index));
            }
            entries.push_back((page, value));
            while entries.len() > self.limit {
                evicted.extend(entries.pop_front());
            }
            evicted
        };
        drop(evicted);
    }

    pub fn clear(&self) {
        let dropped = std::mem::take(&mut *self.lock());
        drop(dropped);
    }

    pub fn pages(&self) -> Vec<u32> {
        self.lock().iter().map(|entry| entry.0).collect()
    }
}
