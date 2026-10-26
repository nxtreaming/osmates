// What a ref names: the element object the helper holds from the listing that gave it, never a lookup by an id the
// system reuses, as Windows does RuntimeIds (ADR-0058).

use std::collections::{HashMap, VecDeque};
use std::hash::{DefaultHasher, Hash, Hasher};
use std::time::{Duration, Instant};

use super::walk::Role;

pub const TABLE: usize = 4096;
// Refs live this long after the last accessibility request; then the helper drops them.
pub const KEEP: Duration = Duration::from_secs(600);

#[derive(Debug, Clone, PartialEq)]
pub struct Entry<N> {
    // None for a window listed as denied or unresponsive, which takes no action.
    pub node: Option<N>,
    pub role: Role,
    pub native: String,
    // Its own name, never one taken from the text below it.
    pub name: String,
    pub focus_first: bool,
}

pub struct Refs<N> {
    seed: u64,
    epoch: Option<u64>,
    generation: u64,
    tag: String,
    next: u32,
    entries: HashMap<u32, Entry<N>>,
    // The numbers of each listing, oldest first.
    listings: VecDeque<Vec<u32>>,
    last_used: Option<Instant>,
}

impl<N> Refs<N> {
    pub fn new(seed: u64) -> Refs<N> {
        Refs {
            seed,
            epoch: None,
            generation: 0,
            tag: tag(seed, None, 0),
            next: 1,
            entries: HashMap::new(),
            listings: VecDeque::new(),
            last_used: None,
        }
    }

    #[cfg(test)]
    pub fn tag(&self) -> &str {
        &self.tag
    }

    #[cfg_attr(not(any(windows, test)), expect(dead_code))]
    pub fn holds(&self) -> bool {
        !self.entries.is_empty()
    }

    // A restore replays the helper with its counter, so the tag follows the epoch: a ref given after a snapshot never
    // names an element after the restore. Refs past KEEP go too.
    pub fn begin(&mut self, epoch: u64, now: Instant, room: u32) {
        let expired = self
            .last_used
            .is_some_and(|last| now.saturating_duration_since(last) >= KEEP);
        let spent = self.next.checked_add(room).is_none();
        if self.epoch != Some(epoch) || expired || spent {
            if self.epoch.is_some() {
                self.generation += 1;
            }
            if spent {
                self.next = 1;
            }
            self.epoch = Some(epoch);
            self.tag = tag(self.seed, self.epoch, self.generation);
            self.entries.clear();
            self.listings.clear();
        }
        self.last_used = Some(now);
    }

    // The next number only grows over the helper's life, and begin() makes room for a whole listing.
    pub fn allocate(&mut self) -> (u32, String) {
        let number = self.next;
        self.next += 1;
        (number, format!("{}{number}", self.tag))
    }

    pub fn keep(&mut self, listing: Vec<(u32, Entry<N>)>) {
        let numbers = listing.iter().map(|(number, _)| *number).collect();
        self.entries.extend(listing);
        self.listings.push_back(numbers);
        while self.entries.len() > TABLE && self.listings.len() > 1 {
            for number in self.listings.pop_front().unwrap_or_default() {
                self.entries.remove(&number);
            }
        }
    }

    // A helper that does not end when idle drops its refs KEEP after the last request (ADR-0081).
    pub fn expire(&mut self, now: Instant) {
        if self
            .last_used
            .is_some_and(|last| now.saturating_duration_since(last) >= KEEP)
        {
            self.entries.clear();
            self.listings.clear();
        }
    }

    // The entry a ref names, or why it is stale.
    pub fn find(&self, reference: &str) -> Result<(u32, &Entry<N>), &'static str> {
        let Some(number) = reference
            .strip_prefix(self.tag.as_str())
            .and_then(|digits| digits.parse::<u32>().ok())
        else {
            return Err(
                "it is from another session helper or from before the machine's agent connected again",
            );
        };
        self.entries
            .get(&number)
            .map(|entry| (number, entry))
            .ok_or("the session helper no longer holds it")
    }
}

// Five lowercase letters from the helper's random seed, the epoch and how many tags the helper had before.
fn tag(seed: u64, epoch: Option<u64>, generation: u64) -> String {
    let mut hasher = DefaultHasher::new();
    (seed, epoch, generation).hash(&mut hasher);
    let mut bits = hasher.finish();
    (0..5)
        .map(|_| {
            let letter = b'a' + (bits % 26) as u8;
            bits /= 26;
            letter as char
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn entry(name: &str) -> Entry<u32> {
        Entry {
            node: Some(1),
            role: Role::Button,
            native: "Button".into(),
            name: name.into(),
            focus_first: true,
        }
    }

    #[test]
    fn a_tag_follows_the_seed_and_the_epoch() {
        let now = Instant::now();
        let mut first = Refs::<u32>::new(7);
        first.begin(1, now, 10);
        let mut again = Refs::<u32>::new(7);
        again.begin(1, now, 10);
        assert_eq!(first.tag(), again.tag(), "the same seed and epoch");
        let tag = first.tag().to_string();
        assert!(tag.len() == 5 && tag.bytes().all(|byte| byte.is_ascii_lowercase()));
        first.begin(2, now, 10);
        assert_ne!(first.tag(), tag, "another epoch");
        let mut other = Refs::<u32>::new(8);
        other.begin(1, now, 10);
        assert_ne!(other.tag(), tag, "another seed");
    }

    #[test]
    fn numbers_never_repeat_and_a_new_epoch_drops_every_ref() {
        let now = Instant::now();
        let mut refs = Refs::<u32>::new(3);
        refs.begin(1, now, 2);
        let (one, first) = refs.allocate();
        let (two, _) = refs.allocate();
        assert_eq!((one, two), (1, 2));
        refs.keep(vec![(one, entry("OK")), (two, entry("Cancel"))]);
        assert_eq!(refs.find(&first).unwrap().1.name, "OK");
        refs.begin(1, now, 1);
        let (three, _) = refs.allocate();
        assert_eq!(three, 3, "the same epoch goes on counting");
        assert!(refs.find(&first).is_ok());

        refs.begin(2, now, 1);
        assert!(!refs.holds());
        assert_eq!(
            refs.allocate().0,
            4,
            "numbers go on growing under a new tag"
        );
        assert_eq!(
            refs.find(&first).unwrap_err(),
            "it is from another session helper or from before the machine's agent connected again"
        );
    }

    #[test]
    fn the_oldest_listing_goes_first() {
        let now = Instant::now();
        let mut refs = Refs::<u32>::new(3);
        refs.begin(1, now, 0);
        let mut listings = Vec::new();
        for _ in 0..3 {
            let listing: Vec<_> = (0..2000).map(|_| (refs.allocate().0, entry("x"))).collect();
            listings.push(listing[0].0);
            refs.keep(listing);
        }
        let name = |number: u32| format!("{}{number}", refs.tag());
        assert_eq!(
            refs.find(&name(listings[0])).unwrap_err(),
            "the session helper no longer holds it"
        );
        assert!(refs.find(&name(listings[1])).is_ok());
        assert!(refs.find(&name(listings[2])).is_ok());
        assert_eq!(refs.entries.len(), 4000);
    }

    #[test]
    fn refs_go_after_ten_minutes_without_a_request() {
        let start = Instant::now();
        let mut refs = Refs::<u32>::new(3);
        refs.begin(1, start, 1);
        let (number, name) = refs.allocate();
        refs.keep(vec![(number, entry("OK"))]);
        refs.begin(1, start + Duration::from_secs(599), 0);
        assert!(refs.find(&name).is_ok());
        refs.begin(1, start + Duration::from_secs(599) + KEEP, 0);
        assert!(refs.find(&name).is_err());
        assert!(!refs.holds());
    }

    #[test]
    fn a_counter_near_its_end_takes_a_new_tag() {
        let now = Instant::now();
        let mut refs = Refs::<u32>::new(3);
        refs.begin(1, now, 0);
        let tag = refs.tag().to_string();
        refs.next = u32::MAX - 5;
        refs.begin(1, now, 10);
        assert_ne!(refs.tag(), tag);
        assert_eq!(refs.allocate().0, 1);
    }
}
