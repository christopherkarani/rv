//! Reads SQL, for the tools that are handed it: which statements lose data.

/// Where the ways to write a comment, a string or a command differ.
#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum Dialect {
    Postgres,
    Mysql,
    Sqlite,
}

/// What a statement takes away.
#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum Loss {
    /// A database, a table or a column.
    Whole,
    /// All rows of a table.
    Rows,
    /// What all rows of a table said.
    Values,
}

/// Whether running `text` takes something away. A change that is rolled back
/// takes nothing. Neither does dropping a table that `text` itself made, or
/// one that it puts another in the place of.
pub(crate) fn loses(text: &str, dialect: Dialect, loss: Loss) -> bool {
    let mut lost = Vec::new();
    let mut before = None;
    let mut made = Vec::new();
    for statement in statements(text, dialect) {
        let first = statement.first().copied().unwrap_or("");
        if is(first, "BEGIN") || is(first, "START") {
            before = Some(lost.len());
        } else if is(first, "COMMIT") || is(first, "END") {
            before = None;
        } else if is(first, "ROLLBACK") && !has(&statement, "TO") {
            lost.truncate(before.take().unwrap_or(lost.len()));
        }
        made.extend(new_table(&statement).map(<[&str]>::to_vec));
        if let Some(name) = new_name(&statement) {
            lost.retain(|(_, table): &(Loss, Vec<&str>)| !same(table, name));
        }
        let Some((taken, table)) = taken(&statement) else { continue };
        if made.iter().any(|new| same(new, table)) {
            continue;
        }
        if dialect == Dialect::Mysql && !is(first, "DELETE") && !is(first, "UPDATE") {
            before = None;
        }
        lost.push((taken, table.to_vec()));
    }
    lost.iter().any(|(taken, _)| *taken == loss)
}

fn is(word: &str, keyword: &str) -> bool {
    word.eq_ignore_ascii_case(keyword)
}

fn has(words: &[&str], keyword: &str) -> bool {
    words.iter().any(|word| is(word, keyword))
}

fn same(one: &[&str], other: &[&str]) -> bool {
    one.len() == other.len() && one.iter().zip(other).all(|(a, b)| is(a, b))
}

/// The words after `keywords`, when the statement starts with them. A keyword
/// that ends in `?` may be missing.
fn after<'s, 't>(words: &'s [&'t str], keywords: &[&str]) -> Option<&'s [&'t str]> {
    keywords.iter().try_fold(words, |rest, keyword| {
        let found = rest.first().is_some_and(|word| is(word, keyword.trim_end_matches('?')));
        if found { rest.get(1..) } else { keyword.ends_with('?').then_some(rest) }
    })
}

/// The name a list of words starts with.
fn name<'s, 't>(words: &'s [&'t str]) -> &'s [&'t str] {
    let end = |word: &&str| {
        ["(", ",", "CASCADE", "RESTRICT", "SET", "AS", "RESTART"].iter().any(|end| is(word, end))
    };
    words.get(..words.iter().position(end).unwrap_or(words.len())).unwrap_or(words)
}

fn new_table<'s, 't>(words: &'s [&'t str]) -> Option<&'s [&'t str]> {
    after(words, &["CREATE", "TEMP?", "TEMPORARY?", "UNLOGGED?", "TABLE"])
        .filter(|rest| after(rest, &["IF"]).is_none())
        .map(name)
}

/// `ALTER TABLE … RENAME TO name`.
fn new_name<'s, 't>(words: &'s [&'t str]) -> Option<&'s [&'t str]> {
    after(words, &["ALTER", "TABLE"])?;
    let at = words.windows(2).position(|two| after(two, &["RENAME", "TO"]).is_some())?;
    words.get(at + 2..)
}

/// What a statement takes away, and from which table.
fn taken<'s, 't>(words: &'s [&'t str]) -> Option<(Loss, &'s [&'t str])> {
    if let Some(rest) = after(words, &["TRUNCATE"]) {
        let table = after(rest, &["TABLE?", "ONLY?"]).unwrap_or(rest);
        return Some((Loss::Rows, name(table)));
    }
    if let Some(rest) = after(words, &["ALTER", "TABLE", "IF?", "EXISTS?", "ONLY?"]) {
        let drops = rest.windows(2).any(|two| after(two, &["DROP", "COLUMN"]).is_some());
        return drops.then(|| (Loss::Whole, rest.get(..1).unwrap_or(rest)));
    }
    if let Some(rest) = after(words, &["DROP", "TABLE", "IF?", "EXISTS?"]) {
        return Some((Loss::Whole, name(rest)));
    }
    if ["DATABASE", "SCHEMA", "OWNED"].iter().any(|kind| after(words, &["DROP", kind]).is_some()) {
        return Some((Loss::Whole, &[]));
    }
    every_row(words)
}

/// Whether there is a `WHERE` that is not simply true.
fn names_rows(words: &[&str]) -> bool {
    let at = words.iter().position(|word| is(word, "WHERE"));
    let which = at.and_then(|at| words.get(at + 1..));
    which.is_some_and(|which| {
        ![&["TRUE"][..], &["1"], &["1", "=", "1"]].iter().any(|all| same(which, all))
    })
}

/// `DELETE` that names no rows, and `UPDATE … WHERE true`.
fn every_row<'s, 't>(words: &'s [&'t str]) -> Option<(Loss, &'s [&'t str])> {
    let first = words.first()?;
    let runs = is(first, "WITH") || is(first, "EXPLAIN") && has(words, "ANALYZE");
    if has(words, "LIMIT") || names_rows(words) {
        return None;
    }
    let starts = if runs { 0..words.len() } else { 0..1 };
    starts.filter_map(|at| words.get(at..)).find_map(|rest| {
        if let Some(rest) = after(rest, &["DELETE", "FROM", "ONLY?"]) {
            return Some((Loss::Rows, name(rest)));
        }
        let rest = after(rest, &["UPDATE", "ONLY?"])?;
        let joined = has(rest, "FROM") || has(rest, "JOIN");
        let says_all = has(rest, "SET") && has(rest, "WHERE");
        (says_all && !joined && !name(rest).is_empty()).then(|| (Loss::Values, name(rest)))
    })
}

/// The statements in `text`, each as its words, names, strings and signs.
fn statements(text: &str, dialect: Dialect) -> Vec<Vec<&str>> {
    let mut all = Vec::new();
    let mut words: Vec<&str> = Vec::new();
    let mut rest = text;
    while let Some(first) = rest.chars().next() {
        let line = || rest.find('\n').unwrap_or(rest.len());
        let used = match first {
            ';' if !in_a_body(&words) => {
                all.push(std::mem::take(&mut words));
                1
            }
            '\\' if dialect == Dialect::Postgres => {
                all.push(std::mem::take(&mut words));
                line()
            }
            '.' if dialect == Dialect::Sqlite && words.is_empty() => line(),
            '-' if rest.starts_with("--") => line(),
            '#' if dialect == Dialect::Mysql => line(),
            // MySQL runs what stands in `/*! … */`.
            '/' if rest.starts_with("/*!") && dialect == Dialect::Mysql => {
                3 + rest.chars().skip(3).take_while(char::is_ascii_digit).count()
            }
            '/' if rest.starts_with("/*") => rest.find("*/").map_or(rest.len(), |end| end + 2),
            _ if first.is_whitespace() => first.len_utf8(),
            _ => {
                let used = word(rest, first, dialect);
                let word = rest.get(..used).unwrap_or(rest);
                if words.first().is_some_and(|word| is(word, "DO"))
                    && let Some(body) = body(word)
                {
                    all.extend(statements(body, dialect).into_iter().map(without_block));
                } else {
                    words.push(word);
                }
                used
            }
        };
        rest = rest.get(used..).unwrap_or("");
    }
    all.push(words);
    all
}

/// Whether the `;` here only ends a line of a trigger or a function.
fn in_a_body(words: &[&str]) -> bool {
    let head = words.get(..100).unwrap_or(words);
    let code = ["TRIGGER", "PROCEDURE", "FUNCTION", "EVENT"];
    let makes = after(head, &["CREATE"]).is_some() && code.iter().any(|kind| has(head, kind));
    makes && has(head, "BEGIN") && !words.last().is_some_and(|last| is(last, "END"))
}

/// The text between `$tag$` and `$tag$`.
fn body(word: &str) -> Option<&str> {
    let tag = word.get(..=word.get(1..)?.find('$')? + 1)?;
    word.strip_prefix(tag)?.strip_suffix(tag)
}

/// The first statement of a block of code, without the words that open it.
fn without_block(words: Vec<&str>) -> Vec<&str> {
    let open = words.iter().take_while(|word| is(word, "BEGIN")).count();
    words.into_iter().skip(open).collect()
}

/// How long the word is that `rest` starts with.
fn word(rest: &str, first: char, dialect: Dialect) -> usize {
    match first {
        '\'' | '"' | '`' => {
            let mut escaped = true;
            let end = |(_, c): &(usize, char)| {
                let ends = *c == first && !escaped;
                escaped = *c == '\\' && dialect == Dialect::Mysql && !escaped;
                ends
            };
            rest.char_indices().find(end).map_or(rest.len(), |(at, _)| at + 1)
        }
        '$' if dialect == Dialect::Postgres => dollars(rest).unwrap_or(1),
        _ if is_name(first) => rest.find(|c| !is_name(c)).unwrap_or(rest.len()),
        _ => first.len_utf8(),
    }
}

const fn is_name(c: char) -> bool {
    c.is_ascii_alphanumeric() || c == '_' || !c.is_ascii()
}

/// How long `$tag$ … $tag$` is.
fn dollars(rest: &str) -> Option<usize> {
    let tag =
        rest.get(..=rest.get(1..)?.find(|c| !is_name(c))? + 1).filter(|t| t.ends_with('$'))?;
    let end = rest.get(tag.len()..)?.find(tag);
    Some(end.map_or(rest.len(), |end| end + 2 * tag.len()))
}

#[cfg(test)]
mod tests {
    use super::Dialect::{Mysql, Postgres, Sqlite};
    use super::*;

    fn is_lost(text: &str, dialect: Dialect) -> Option<Loss> {
        [Loss::Whole, Loss::Rows, Loss::Values].into_iter().find(|loss| loses(text, dialect, *loss))
    }

    #[test]
    fn reads_what_is_lost() {
        for (text, loss) in [
            ("drop table users", Loss::Whole),
            ("SELECT 1; DROP DATABASE IF EXISTS app;", Loss::Whole),
            ("-- tidy up\nDrop\nSchema public cascade", Loss::Whole),
            ("ALTER TABLE users DROP COLUMN email", Loss::Whole),
            ("ALTER TABLE a ADD b int, DROP COLUMN c", Loss::Whole),
            ("TRUNCATE users, orders RESTART IDENTITY", Loss::Rows),
            ("DELETE FROM users", Loss::Rows),
            ("delete from only \"users\";", Loss::Rows),
            ("DELETE FROM a /* WHERE id = 1 */", Loss::Rows),
            ("DELETE FROM a RETURNING 'where'", Loss::Rows),
            ("WITH old AS (DELETE FROM a RETURNING *) SELECT 1", Loss::Rows),
            ("EXPLAIN ANALYZE DELETE FROM a", Loss::Rows),
            ("DELETE FROM a WHERE true;", Loss::Rows),
            ("DELETE FROM a WHERE 1=1", Loss::Rows),
            ("BEGIN; DELETE FROM a; COMMIT", Loss::Rows),
            ("BEGIN; ROLLBACK; DELETE FROM a", Loss::Rows),
            ("CREATE TABLE b (id int); DROP TABLE a", Loss::Whole),
            ("CREATE TABLE IF NOT EXISTS a (id int); DROP TABLE a", Loss::Whole),
            ("UPDATE users SET admin = true WHERE true", Loss::Values),
            ("UPDATE users SET admin = true WHERE 1 = 1", Loss::Values),
        ] {
            for dialect in [Postgres, Mysql, Sqlite] {
                assert!(is_lost(text, dialect) == Some(loss), "{text}");
            }
        }
        assert!(is_lost("DO $x$ BEGIN DROP TABLE a; END $x$;", Postgres).is_some());
        assert!(is_lost("SELECT 1 \\g\nDROP TABLE a", Postgres).is_some());
        assert!(is_lost("/*!40000 DROP DATABASE IF EXISTS a */;", Mysql).is_some());
        assert!(is_lost("BEGIN; DROP TABLE a; ROLLBACK", Mysql).is_some());
        assert!(is_lost(".mode csv\nDROP TABLE a;", Sqlite).is_some());
    }

    #[test]
    fn reads_what_is_not() {
        for text in [
            "",
            "SELECT 'DROP TABLE users'",
            "SELECT * FROM users -- DROP TABLE users",
            "/* DELETE FROM users; */ SELECT 1",
            "INSERT INTO log VALUES ('it''s; DELETE FROM users')",
            "SELECT \"drop\" FROM \"table\"",
            "DELETE FROM users WHERE id = 1",
            "DELETE FROM users USING old WHERE users.id = old.id",
            "WITH old AS (SELECT 1) DELETE FROM a WHERE id IN (SELECT * FROM old)",
            "EXPLAIN DELETE FROM users",
            "BEGIN; DELETE FROM users; SELECT count(*) FROM users; ROLLBACK;",
            "CREATE TEMP TABLE t (id int); INSERT INTO t VALUES (1); DROP TABLE t;",
            "CREATE TABLE t AS SELECT 1; DELETE FROM t",
            "CREATE TABLE b AS SELECT * FROM a; DROP TABLE a; ALTER TABLE b RENAME TO a;",
            "DELETE FROM a WHERE 1=1 AND id = 2",
            "DROP INDEX by_name",
            "DROP VIEW IF EXISTS v",
            "ALTER TABLE users DROP CONSTRAINT one",
            "UPDATE users SET admin = true",
            "UPDATE users SET admin = true WHERE id = 1",
            "UPDATE a SET n = b.n FROM b",
            "WITH n AS (SELECT 1) INSERT INTO a SELECT * FROM n ON CONFLICT (id) DO UPDATE SET b = 1",
            "CREATE TRIGGER t AFTER DELETE ON a BEGIN DELETE FROM b; END; SELECT 1",
            "GRANT DELETE, TRUNCATE ON users TO app",
        ] {
            for dialect in [Postgres, Mysql, Sqlite] {
                assert!(is_lost(text, dialect).is_none(), "{text}");
            }
        }
        let postgres = "CREATE FUNCTION f() RETURNS void AS $$ BEGIN DROP TABLE a; END $$";
        assert!(is_lost(postgres, Postgres).is_none());
        assert!(is_lost("\\echo DROP TABLE a;\nSELECT $1", Postgres).is_none());
        assert!(is_lost("SELECT 'it\\'s; DROP TABLE a;'", Mysql).is_none());
        assert!(is_lost("# DROP TABLE a;\nSELECT truncate(1.5, 1)", Mysql).is_none());
        assert!(is_lost(".print DROP TABLE a;\nSELECT 1", Sqlite).is_none());
    }
}
