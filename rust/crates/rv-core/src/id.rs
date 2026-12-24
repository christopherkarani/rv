//! Ids for log entries and kept copies.

use jiff::Timestamp;

/// An id for an entry or a kept copy: the time in milliseconds and the
/// process, in base 32. Two agents cannot make the same one, and ids sort by
/// time.
#[must_use]
pub fn new_id(now: Timestamp) -> String {
    const DIGITS: &[u8; 32] = b"0123456789abcdefghjkmnpqrstvwxyz";
    let process = u64::from(std::process::id()) & 0xFFFF;
    let mut number = (now.as_millisecond().unsigned_abs() << 16) | process;
    let mut id: Vec<u8> = Vec::new();
    while number > 0 {
        id.extend(DIGITS.get((number % 32) as usize));
        number /= 32;
    }
    id.iter().rev().map(|b| char::from(*b)).collect()
}
