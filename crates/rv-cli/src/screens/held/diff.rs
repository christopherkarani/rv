//! What is different between two texts, line by line.

/// A line of either text.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Line<'a> {
    Both(&'a str),
    New(&'a str),
    Gone(&'a str),
}

/// More steps than this take too long. Then the whole middle counts as
/// different.
const MOST: usize = 4_000_000;

/// The lines of `new`, with those of `old` that are not in it where they were.
pub(super) fn between<'a>(old: &'a str, new: &'a str) -> Vec<Line<'a>> {
    let (mut old, mut new): (Vec<&str>, Vec<&str>) = (old.lines().collect(), new.lines().collect());
    let start = old.iter().zip(&new).take_while(|(a, b)| a == b).count();
    let before = new.drain(..start).map(Line::Both).collect::<Vec<_>>();
    old.drain(..start);
    let end = old.iter().rev().zip(new.iter().rev()).take_while(|(a, b)| a == b).count();
    old.truncate(old.len() - end);
    let after = new.split_off(new.len() - end);
    let mut lines = before;
    lines.extend(middle(&old, &new));
    lines.extend(after.into_iter().map(Line::Both));
    lines
}

/// The usual way: the longest row of lines that both have in this order.
fn middle<'a>(old: &[&'a str], new: &[&'a str]) -> Vec<Line<'a>> {
    let wide = new.len() + 1;
    if old.len().saturating_mul(new.len()) > MOST {
        let gone = old.iter().map(|line| Line::Gone(line));
        return gone.chain(new.iter().map(|line| Line::New(line))).collect();
    }
    // How many lines both have from here on.
    let mut common = vec![0_u32; (old.len() + 1) * wide];
    let at = |common: &[u32], a: usize, b: usize| common.get(a * wide + b).copied().unwrap_or(0);
    for (a, one) in old.iter().enumerate().rev() {
        for (b, other) in new.iter().enumerate().rev() {
            let most = if one == other {
                at(&common, a + 1, b + 1) + 1
            } else {
                at(&common, a + 1, b).max(at(&common, a, b + 1))
            };
            if let Some(cell) = common.get_mut(a * wide + b) {
                *cell = most;
            }
        }
    }
    let (mut a, mut b) = (0, 0);
    let mut lines = Vec::new();
    loop {
        match (old.get(a), new.get(b)) {
            (Some(one), Some(other)) if one == other => {
                lines.push(Line::Both(other));
                (a, b) = (a + 1, b + 1);
            }
            (Some(one), other)
                if other.is_none() || at(&common, a + 1, b) >= at(&common, a, b + 1) =>
            {
                lines.push(Line::Gone(one));
                a += 1;
            }
            (_, Some(other)) => {
                lines.push(Line::New(other));
                b += 1;
            }
            _ => return lines,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn says(old: &str, new: &str) -> String {
        let line = |line: &Line<'_>| match line {
            Line::Both(text) => format!(" {text}"),
            Line::New(text) => format!("+{text}"),
            Line::Gone(text) => format!("-{text}"),
        };
        between(old, new).iter().map(line).collect::<Vec<_>>().join(",")
    }

    #[test]
    fn a_line_stands_where_it_was() {
        assert_eq!(says("", ""), "");
        assert_eq!(says("a\nb", "a\nb\n"), " a, b");
        assert_eq!(says("", "a\nb"), "+a,+b");
        assert_eq!(says("a\nb", ""), "-a,-b");
        assert_eq!(says("a\nb\nc\nd", "a\nB\nc\nd"), " a,-b,+B, c, d");
        assert_eq!(says("a\nb\nc\nd\ne", "a\nc\nx\ne"), " a,-b, c,-d,+x, e");
        assert_eq!(says("x\nx", "x\nx\nx"), " x, x,+x");
    }

    #[test]
    fn two_long_texts_that_share_nothing_are_told_at_once() {
        let many = |name: &str| (0..3_000).map(|n| format!("{name}{n}\n")).collect::<String>();
        assert_eq!(between(&many("a"), &many("b")).len(), 6_000);
    }
}
