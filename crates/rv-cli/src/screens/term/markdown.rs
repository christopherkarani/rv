//! What an agent answers, as lines of a window. Agents write Markdown, and
//! here it looks like what they mean by it.
//!
//! It reads what agents write, not all of Markdown: headings, lists, code,
//! tables, quotes and rules, and in a line bold and italic words, code and
//! links. Whatever else there is stays as it was written.

use crate::look::{Line, Mark, Tone, plain, width};

/// Words in longer lines are hard to read. Code and tables may be wider.
pub(super) const READABLE: usize = 100;
/// Between two columns of a table.
const GAP: usize = 3;
/// No column of a table gets narrower than this.
const LEAST: usize = 12;
/// In less room, a table with more than two columns becomes a list.
const NARROW: usize = 56;
/// The deepest list inside of lists.
const DEEPEST: usize = 3;

/// How a piece of a sentence looks.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum How {
    Plain,
    Bold,
    Grey,
    Italic,
    Code,
    Link,
}

type Piece = (How, String);

/// The answer in lines that are not wider than `w`.
pub(super) fn lines(text: &str, w: usize) -> Vec<Line> {
    let w = w.max(1);
    let mut page = Page { out: Vec::new(), head: 0, w, words: w.min(READABLE) };
    let source: Vec<Source> = text.lines().map(Source::of).collect();
    let mut rest = &source[..];
    while let Some((first, after)) = rest.split_first() {
        let taken = match Kind::of(first) {
            Kind::Empty => {
                page.gap();
                1
            }
            Kind::Fence(is_diff) => page.code(first, after, is_diff),
            Kind::Heading(title) => page.heading(title, after),
            Kind::Table if after.first().is_some_and(is_ruler) => page.table(rest),
            Kind::Rule => {
                page.gap();
                let rule = Line::new().frame(&"─".repeat(page.words));
                page.out.extend([rule, Line::new()]);
                1
            }
            Kind::Quote => page.quote(rest),
            Kind::Point(point) => page.point(&point, after),
            Kind::Words | Kind::Table => page.words(rest),
        };
        rest = rest.get(taken..).unwrap_or_default();
    }
    while page.out.last().is_some_and(|last| last.width() == 0) {
        page.out.pop();
    }
    page.out
}

/// A line as it was written, without what a terminal acts on.
struct Source {
    text: String,
    /// Two spaces at its end break a line.
    is_broken: bool,
}

impl Source {
    fn of(line: &str) -> Self {
        let text = plain(&line.replace('\t', "  "));
        Self { text, is_broken: line.ends_with("  ") }
    }

    fn trimmed(&self) -> &str {
        self.text.trim()
    }
}

/// What a line begins.
enum Kind<'a> {
    Empty,
    /// Of code, and whether that is a diff.
    Fence(bool),
    Heading(&'a str),
    Table,
    Rule,
    Quote,
    Point(Point<'a>),
    Words,
}

/// `  - [x] Something`
struct Point<'a> {
    depth: usize,
    /// `2.`, or nothing.
    number: &'a str,
    is_done: Option<bool>,
    says: &'a str,
}

impl<'a> Kind<'a> {
    fn of(line: &'a Source) -> Self {
        let text = line.trimmed();
        if text.is_empty() {
            return Self::Empty;
        }
        if fence(text) > 0 {
            return Self::Fence(text.trim_start_matches(['`', '~']).starts_with("diff"));
        }
        let title = text.trim_start_matches('#');
        if (1..=6).contains(&(text.len() - title.len())) && title.starts_with(' ') {
            return Self::Heading(title.trim_matches([' ', '#']));
        }
        let is_all = |sign: char| text.len() > 2 && text.chars().all(|c| c == sign);
        if is_all('-') || is_all('*') || is_all('_') {
            return Self::Rule;
        }
        match text.chars().next() {
            Some('|') => Self::Table,
            Some('>') => Self::Quote,
            _ => Point::of(&line.text).map_or(Self::Words, Self::Point),
        }
    }

    /// It goes on with the sentence before.
    fn goes_on(line: &'a Source) -> bool {
        matches!(Self::of(line), Self::Words)
    }
}

impl<'a> Point<'a> {
    fn of(line: &'a str) -> Option<Self> {
        let text = line.trim_start();
        let depth = ((line.len() - text.len()) / 2).min(DEEPEST);
        let (sign, says) = text.split_once(' ')?;
        let digits = sign.strip_suffix(['.', ')']).unwrap_or_default();
        let is_number =
            (1..=9).contains(&digits.len()) && digits.bytes().all(|c| c.is_ascii_digit());
        if !is_number && !matches!(sign, "-" | "*" | "•" | "+") {
            return None;
        }
        let says = says.trim();
        let task = [("[x] ", true), ("[X] ", true), ("[ ] ", false)].into_iter();
        let task =
            task.filter_map(|(sign, is_done)| Some((is_done, says.strip_prefix(sign)?))).next();
        Some(Self {
            depth,
            number: if is_number { sign } else { "" },
            is_done: task.map(|(is_done, _)| is_done),
            says: task.map_or(says, |(_, says)| says.trim_start()),
        })
    }
}

/// How many signs a fence around code has, or none.
fn fence(text: &str) -> usize {
    let of = |sign: char| text.chars().take_while(|c| *c == sign).count();
    Some(of('`').max(of('~'))).filter(|many| *many >= 3).unwrap_or(0)
}

struct Page {
    out: Vec<Line>,
    /// Right after a heading there is no empty line.
    head: usize,
    w: usize,
    /// How wide the words are.
    words: usize,
}

impl Page {
    /// An empty line, unless there is one.
    fn gap(&mut self) {
        if self.out.last().is_some_and(|last| last.width() > 0) && self.out.len() != self.head {
            self.out.push(Line::new());
        }
    }

    /// Each of these takes some lines, and tells how many.
    fn code(&mut self, first: &Source, after: &[Source], is_diff: bool) -> usize {
        let open = fence(first.trimmed());
        let is_end = |line: &Source| {
            let text = line.trimmed();
            fence(text) >= open && text.chars().all(|c| matches!(c, '`' | '~'))
        };
        let many = after.iter().position(is_end).unwrap_or(after.len());
        self.gap();
        for line in after.iter().take(many) {
            let tone = match line.text.chars().next().filter(|_| is_diff) {
                Some('+') => Some(Tone::Green),
                Some('-') => Some(Tone::Red),
                _ => None,
            };
            let mut rest = line.text.as_str();
            let mut before = " ";
            loop {
                // A space at the end, too.
                let (part, more) = split(rest, self.w.saturating_sub(before.len() + 1));
                let part = Line::new().block(tone, before).block(tone, part);
                let left = self.w.saturating_sub(part.width());
                self.out.push(part.block(tone, &" ".repeat(left)));
                (rest, before) = (more, "   ");
                if rest.is_empty() {
                    break;
                }
            }
        }
        self.out.push(Line::new());
        (many + 2).min(after.len() + 1)
    }

    fn heading(&mut self, title: &str, after: &[Source]) -> usize {
        self.gap();
        self.out.extend(wrapped(&pieces(&title.replace("**", ""), How::Bold), self.words));
        self.head = self.out.len();
        1 + usize::from(after.first().is_some_and(|line| line.trimmed().is_empty()))
    }

    fn quote(&mut self, rest: &[Source]) -> usize {
        let all = rest.iter().map_while(|line| line.trimmed().strip_prefix('>'));
        let words: Vec<&str> = all.map(str::trim).collect();
        let says = pieces(&words.join(" "), How::Grey);
        let lines = wrapped(&says, self.words.saturating_sub(2));
        self.out.extend(lines.into_iter().map(|line| Line::new().frame("│").plain(" ").then(line)));
        words.len()
    }

    fn point(&mut self, point: &Point<'_>, after: &[Source]) -> usize {
        let more = after.iter().take_while(|line| Kind::goes_on(line)).count();
        let mut says = point.says.to_owned();
        for line in after.iter().take(more) {
            says.push(' ');
            says.push_str(line.trimmed());
        }
        let sign = match point.is_done {
            Some(true) => Line::new().mark(Mark::Done),
            Some(false) => Line::new().grey_mark(Mark::Off),
            None if point.number.is_empty() => Line::new().grey("•"),
            None => Line::new().grey(point.number),
        };
        let before = "  ".repeat(point.depth);
        let taken = before.len() + sign.width() + 1;
        let lines = wrapped(&pieces(&says, How::Plain), self.words.saturating_sub(taken));
        for (at, line) in lines.into_iter().enumerate() {
            let start = if at == 0 {
                Line::new().plain(&before).then(sign.clone()).plain(" ")
            } else {
                Line::new().plain(&" ".repeat(taken))
            };
            self.out.push(start.then(line));
        }
        1 + more
    }

    fn words(&mut self, rest: &[Source]) -> usize {
        let mut says = String::new();
        let mut many = 0;
        for line in rest {
            if many > 0 && !Kind::goes_on(line) {
                break;
            }
            says.push_str(if many > 0 { " " } else { "" });
            says.push_str(line.trimmed());
            many += 1;
            if line.is_broken {
                break;
            }
        }
        self.out.extend(wrapped(&pieces(&says, How::Plain), self.words));
        many
    }

    fn table(&mut self, rest: &[Source]) -> usize {
        let many = rest.iter().take_while(|line| line.trimmed().starts_with('|')).count();
        let all = rest.iter().take(many).filter(|line| !is_ruler(line));
        let all: Vec<Vec<String>> = all.map(cells).collect();
        self.gap();
        if let Some((head, rows)) = all.split_first() {
            let lines = columns(head, rows, self.w).unwrap_or_else(|| listed(head, rows, self.w));
            self.out.extend(lines);
        }
        self.out.push(Line::new());
        many
    }
}

fn cells(line: &Source) -> Vec<String> {
    /// It stands for a `|` that is no edge.
    const BAR: &str = "\u{1}";
    let text = line.trimmed().replace("\\|", BAR);
    let text = text.strip_prefix('|').unwrap_or(&text);
    let text = text.strip_suffix('|').unwrap_or(text);
    text.split('|').map(|cell| cell.trim().replace(BAR, "|")).collect()
}

/// `|---|:--:|`
fn is_ruler(line: &Source) -> bool {
    let is_rule = |cell: &String| {
        let rule = cell.trim_matches(':');
        !rule.is_empty() && rule.bytes().all(|c| c == b'-')
    };
    line.trimmed().starts_with('|') && cells(line).iter().all(is_rule)
}

fn cell(row: &[String], at: usize) -> &str {
    row.get(at).map_or("", String::as_str)
}

/// `12`, `1,204`, `6 min`
fn is_number(cell: &str) -> bool {
    let (number, unit) = cell.split_once(' ').unwrap_or((cell, ""));
    let number = if unit.is_empty() {
        number.trim_end_matches(|c: char| c.is_ascii_alphabetic() || c == '%')
    } else {
        number
    };
    number.starts_with(|c: char| c.is_ascii_digit())
        && number.chars().all(|c| c.is_ascii_digit() || ".,".contains(c))
        && cell.len() - number.len() <= 5
        && unit.chars().all(char::is_alphanumeric)
}

/// The table in columns, or `None` when there is no room for them.
fn columns(head: &[String], rows: &[Vec<String>], w: usize) -> Option<Vec<Line>> {
    let many = head.len();
    if w < NARROW && many > 2 {
        return None;
    }
    let room = w.checked_sub(GAP * (many - 1))?;
    let natural = |at: usize| {
        let all = std::iter::once(head).chain(rows.iter().map(Vec::as_slice));
        let wide = all.map(|row| wide(&pieces(cell(row, at), How::Plain)));
        wide.max().unwrap_or(0)
    };
    let mut sizes: Vec<usize> = (0..many).map(natural).collect();
    let mut over = sizes.iter().sum::<usize>().saturating_sub(room);
    // The widest one gives way, and the first of two that are as wide.
    while over > 0 {
        let widest = sizes.iter_mut().rev().max_by_key(|size| **size)?;
        if *widest <= LEAST {
            return None;
        }
        *widest -= 1;
        over -= 1;
    }
    let is_right: Vec<bool> = (0..many)
        .map(|at| !rows.is_empty() && rows.iter().all(|row| is_number(cell(row, at))))
        .collect();
    let row = |row: &[String], how: How| {
        let of = |(at, size): (usize, &usize)| wrapped(&pieces(cell(row, at), how), *size);
        let drawn: Vec<Vec<Line>> = sizes.iter().enumerate().map(of).collect();
        let high = drawn.iter().map(Vec::len).max().unwrap_or(0);
        let mut out = vec![Line::new(); high];
        for (y, line) in out.iter_mut().enumerate() {
            for (at, (cell, size)) in drawn.iter().zip(&sizes).enumerate() {
                let one = cell.get(y).cloned().unwrap_or_default();
                let one = if is_right.get(at) == Some(&true) {
                    Line::new().plain(&" ".repeat(size.saturating_sub(one.width()))).then(one)
                } else {
                    one.fit(*size)
                };
                let gap = " ".repeat(if at > 0 { GAP } else { 0 });
                *line = std::mem::take(line).plain(&gap).then(one);
            }
        }
        out
    };
    let mut out = row(head, How::Grey);
    let all = sizes.iter().sum::<usize>() + GAP * (many - 1);
    out.push(Line::new().frame(&"─".repeat(all)));
    out.extend(rows.iter().flat_map(|one| row(one, How::Plain)));
    Some(out)
}

/// Each row of the table as a small list, with the names of the columns.
fn listed(head: &[String], rows: &[Vec<String>], w: usize) -> Vec<Line> {
    let names = head.iter().skip(1).map(|name| width(&bare(name)));
    let label = names.max().unwrap_or(0).min(w / 2);
    let mut out = Vec::new();
    for (at, row) in rows.iter().enumerate() {
        if at > 0 {
            out.push(Line::new());
        }
        out.extend(wrapped(&pieces(cell(row, 0), How::Bold), w));
        // An empty cell says nothing, and an answer can have very many of them.
        let cells = head.iter().zip(row).skip(1).filter(|(_, cell)| !cell.is_empty());
        for (name, cell) in cells {
            let says = pieces(cell, How::Plain);
            for (y, line) in wrapped(&says, w.saturating_sub(label + 4)).into_iter().enumerate() {
                let name = if y == 0 { bare(name) } else { String::new() };
                let name = Line::new().plain("  ").then(Line::new().grey(&name).fit(label));
                out.push(name.plain("  ").then(line));
            }
        }
    }
    out
}

/// The words without their signs.
fn bare(text: &str) -> String {
    pieces(text, How::Plain).into_iter().map(|(_, text)| text).collect()
}

/// The text in two, the first not wider than `w`. It always gets on.
fn split(text: &str, w: usize) -> (&str, &str) {
    let mut taken = 0;
    for (at, letter) in text.char_indices() {
        taken += width(letter.encode_utf8(&mut [0; 4]));
        if taken > w && at > 0 {
            return text.split_at(at);
        }
    }
    (text, "")
}

/// A sentence in pieces that look different, without the signs that say so.
fn pieces(text: &str, base: How) -> Vec<Piece> {
    let mut out: Vec<Piece> = Vec::new();
    let mut plain = String::new();
    let mut rest = text;
    let mut before = None;
    while let Some(letter) = rest.chars().next() {
        if let Some((found, after)) = marked(rest, before, base) {
            if !plain.is_empty() {
                out.push((base, std::mem::take(&mut plain)));
            }
            out.extend(found);
            before = rest.get(..rest.len() - after.len()).and_then(|taken| taken.chars().last());
            rest = after;
            continue;
        }
        let mut after = rest.get(letter.len_utf8()..).unwrap_or_default();
        let mut shown = letter;
        // `\*` is no sign but the letter itself.
        if letter == '\\'
            && let Some(sign) = after.chars().next().filter(|c| "\\`*_[]#|<>~".contains(*c))
        {
            (shown, after) = (sign, after.get(sign.len_utf8()..).unwrap_or_default());
        }
        plain.push(shown);
        (before, rest) = (Some(letter), after);
    }
    if !plain.is_empty() {
        out.push((base, plain));
    }
    out
}

/// The piece that begins here with a sign, and what comes after it.
fn marked(text: &str, before: Option<char>, base: How) -> Option<(Vec<Piece>, &str)> {
    let is_word = |c: Option<char>| c.is_some_and(|c| c.is_alphanumeric() || c == '_');
    if text.starts_with('`') {
        // Code with a sign like that in it stands between two of them.
        let signs = text.split_at(text.find(|c| c != '`')?).0;
        let (code, after) = text.strip_prefix(signs)?.split_once(signs)?;
        return Some((vec![(How::Code, code.to_owned())], after));
    }
    if let Some(rest) = text.strip_prefix("**") {
        let (words, after) = rest.split_once("**").filter(|(words, _)| !words.is_empty())?;
        return Some((pieces(words, How::Bold), after));
    }
    if text.starts_with('[') {
        return link(text, base);
    }
    let sign = text.chars().next().filter(|c| matches!(c, '*' | '_'))?;
    if is_word(before) || before == Some('*') {
        return None;
    }
    let (words, after) = text.get(1..)?.split_once(sign)?;
    let is_loose = words.is_empty() || words.starts_with(' ') || words.ends_with(' ');
    if is_loose || sign == '_' && is_word(after.chars().next()) {
        return None;
    }
    let how = if base == How::Plain { How::Italic } else { base };
    Some((vec![(how, words.to_owned())], after))
}

/// `[the page](https://…)`, with the place it leads to when its name does not
/// say that. A link to a file is only its name.
fn link(text: &str, base: How) -> Option<(Vec<Piece>, &str)> {
    let (name, rest) = text.strip_prefix('[')?.split_once("](")?;
    let (to, after) = rest.split_once(')')?;
    if name.is_empty() || name.contains('[') || to.contains(' ') {
        return None;
    }
    let web = to.strip_prefix("https://").or_else(|| to.strip_prefix("http://"));
    let Some(web) = web else { return Some((pieces(name, base), after)) };
    let host = web.strip_prefix("www.").unwrap_or(web).split('/').next().unwrap_or(web);
    let mut out = vec![(How::Link, bare(name))];
    if !name.contains(host) {
        out.push((How::Grey, format!(" {host}")));
    }
    Some((out, after))
}

fn wide(pieces: &[Piece]) -> usize {
    pieces.iter().map(|(_, text)| width(text)).sum()
}

fn put(line: Line, (how, text): &Piece) -> Line {
    match how {
        How::Plain => line.plain(text),
        How::Bold => line.bold(text),
        How::Grey => line.grey(text),
        How::Italic => line.italic(text),
        How::Code => line.code(text),
        How::Link => line.blue(text),
    }
}

/// The pieces in lines that are not wider. A word can have several pieces, so
/// that the comma stays with the code before it.
fn wrapped(says: &[Piece], w: usize) -> Vec<Line> {
    /// Less of a long word than this does not begin at the end of a line.
    const FEW: usize = 8;
    let w = w.max(1);
    // Each word with how the space behind it looks.
    let mut words: Vec<(Vec<Piece>, How)> = vec![(Vec::new(), How::Plain)];
    for (how, text) in says {
        for (at, part) in text.split(' ').enumerate() {
            if at > 0
                && let Some((_, space)) = words.last_mut().filter(|(word, _)| !word.is_empty())
            {
                *space = *how;
                words.push((Vec::new(), How::Plain));
            }
            if let Some((word, _)) = words.last_mut().filter(|_| !part.is_empty()) {
                word.push((*how, part.to_owned()));
            }
        }
    }
    let mut lines: Vec<Vec<Piece>> = Vec::new();
    let mut line: Vec<Piece> = Vec::new();
    let mut space = How::Plain;
    for (mut word, next) in words.into_iter().filter(|(word, _)| !word.is_empty()) {
        // The space is part of code only when both sides of it are.
        let of_space = |line: &[Piece], word: &[Piece]| {
            let is_inside = line.last().is_some_and(|(how, _)| *how == space)
                && word.first().is_some_and(|(how, _)| *how == space);
            (if is_inside { space } else { How::Plain }, " ".to_owned())
        };
        while wide(&word) > w {
            let taken = wide(&line) + usize::from(!line.is_empty());
            let room = w.saturating_sub(taken);
            if room < FEW && !line.is_empty() {
                lines.push(std::mem::take(&mut line));
                continue;
            }
            let (first, rest) = halves(&word, room);
            if !line.is_empty() {
                line.push(of_space(&line, &first));
            }
            line.extend(first);
            lines.push(std::mem::take(&mut line));
            word = rest;
        }
        if !line.is_empty() && !word.is_empty() {
            if wide(&line) + 1 + wide(&word) > w {
                lines.push(std::mem::take(&mut line));
            } else {
                line.push(of_space(&line, &word));
            }
        }
        line.extend(word);
        space = next;
    }
    if !line.is_empty() || lines.is_empty() {
        lines.push(line);
    }
    lines.iter().map(|line| line.iter().fold(Line::new(), put)).collect()
}

/// A long word in two. The first part has at least a letter.
fn halves(word: &[Piece], w: usize) -> (Vec<Piece>, Vec<Piece>) {
    let (mut first, mut rest) = (Vec::new(), Vec::new());
    let mut left = w;
    for (how, text) in word {
        if !rest.is_empty() || left == 0 && !first.is_empty() {
            rest.push((*how, text.clone()));
            continue;
        }
        let (a, b) = split(text, left);
        left = left.saturating_sub(width(a));
        first.push((*how, a.to_owned()));
        if !b.is_empty() {
            rest.push((*how, b.to_owned()));
        }
    }
    (first, rest)
}

#[cfg(test)]
mod tests;
