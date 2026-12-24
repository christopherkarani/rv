//! What a sed script runs and writes: `e command`, `w file`, and the same two
//! as flags of `s`.

use super::Effects;
use crate::RedirectKind;

pub(super) fn effects(script: &str, out: &mut Effects) {
    let mut sed = Sed { rest: script };
    while let Some(command) = sed.next() {
        match command {
            's' => {
                let Some((_, with)) = sed.two_parts() else { return };
                sed.flags(&with, out);
            }
            'y' => {
                sed.two_parts();
            }
            'w' | 'W' => out.open(Some(sed.line().trim().to_owned()), RedirectKind::Overwrite),
            'e' => out.scripts.push(sed.line().to_owned()),
            '#' => {
                sed.line();
            }
            // Text to insert, or a file to read, up to the end of the line.
            'a' | 'i' | 'c' | 'r' | 'R' => {
                while sed.line().ends_with('\\') {}
            }
            ':' | 'b' | 't' | 'T' => {
                let end = sed.rest.find([';', '\n']).unwrap_or(sed.rest.len());
                sed.skip(end);
            }
            _ => {}
        }
    }
}

struct Sed<'s> {
    rest: &'s str,
}

impl<'s> Sed<'s> {
    fn skip(&mut self, bytes: usize) {
        self.rest = self.rest.get(bytes..).unwrap_or("");
    }

    fn take(&mut self) -> Option<char> {
        let c = self.rest.chars().next()?;
        self.skip(c.len_utf8());
        Some(c)
    }

    /// The next command's letter, with the lines it is for left out.
    fn next(&mut self) -> Option<char> {
        loop {
            match self.take()? {
                '/' => {
                    self.part('/')?;
                }
                '\\' => {
                    let mark = self.take()?;
                    self.part(mark)?;
                }
                c if c.is_whitespace() || c.is_ascii_digit() || ";{},!$+~IM".contains(c) => {}
                c => return Some(c),
            }
        }
    }

    /// The text up to the next `mark` that is not escaped or in `[…]`.
    fn part(&mut self, mark: char) -> Option<String> {
        let (mut in_class, mut escaped) = (false, false);
        let mut found = String::new();
        let from = self.rest;
        while let Some(c) = self.take() {
            if c == mark && !escaped && !in_class {
                return Some(found);
            }
            match c {
                '[' if !escaped && !in_class => in_class = self.rest.contains(']'),
                ']' => in_class = false,
                _ => {}
            }
            escaped = c == '\\' && !escaped;
            found.push(c);
        }
        // A lone `[` is no class after all.
        let end = from.find(mark)?;
        self.rest = from.get(end + mark.len_utf8()..)?;
        from.get(..end).map(str::to_owned)
    }

    fn two_parts(&mut self) -> Option<(String, String)> {
        let mark = self.take()?;
        Some((self.part(mark)?, self.part(mark)?))
    }

    fn line(&mut self) -> &'s str {
        let line = self.rest.split('\n').next().unwrap_or("");
        self.skip(line.len() + 1);
        line
    }

    /// The flags after `s/…/…/`.
    fn flags(&mut self, with: &str, out: &mut Effects) {
        while let Some(c) = self.rest.chars().next() {
            match c {
                'w' => {
                    let file = self.line().get(1..).unwrap_or("").trim().to_owned();
                    return out.open(Some(file), RedirectKind::Overwrite);
                }
                // The result is run. It is known when it takes nothing from
                // the line that matched.
                'e' if !with.contains(['&', '\\']) => out.scripts.push(with.to_owned()),
                'a'..='z' | 'A'..='Z' | '0'..='9' => {}
                _ => return,
            }
            self.skip(c.len_utf8());
        }
    }
}
