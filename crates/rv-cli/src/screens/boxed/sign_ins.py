"""Brings OpenCode's own sign-ins from every project's box, and gives them back.

OpenCode keeps them in its database, together with the chats. Each project's
home has its own database, so a sign-in made with /connect in one would be
missing in all the others. So they also live in a small file of their own,
which every home shares: `in` takes the newer rows from it before OpenCode
starts, and `out` gives this box's newer rows to it once OpenCode has ended.
Rows that went away on one side go away on the other.

Rows move by SQL alone: this program asks for names of tables and columns,
never for a value. Only the four tables of sign-ins come into the small file,
never a chat. Other boxes may write the file from other computers, which do
not see each other's locks, so it is read as a copy and written whole under
another name.

`python3 sign_ins.py in|out <own database> <shared file> [<database from before>]`
"""

import os
import shutil
import sqlite3
import sys
import tempfile
import urllib.parse

# Each table, and what tells its rows apart.
TABLES = {
    "credential": ("id",),
    "account": ("id",),
    "control_account": ("email", "url"),
}
# Which account is in use. It has no time: it follows the accounts.
STATE = "account_state"
TIME = "time_updated"
# How those tables are made: words of the schema, no row.
SCHEMA = "SELECT sql FROM sqlite_master WHERE type = 'table' AND name IN (?, ?, ?, ?)"


def columns(base, schema, table):
    return [row[1] for row in base.execute(f"PRAGMA {schema}.table_info(`{table}`)")]


def tables(base, schema):
    found = base.execute(f"SELECT name FROM {schema}.sqlite_master WHERE type = 'table'")
    return {name for (name,) in found}


def key(names, at):
    return ", ".join(f"{at}.`{name}`" for name in names)


def same(names, one, other):
    return " AND ".join(f"{one}.`{name}` = {other}.`{name}`" for name in names)


def common(base, table, one, other):
    """The columns that both sides have, in one order."""
    theirs = set(columns(base, other, table))
    return [name for name in columns(base, one, table) if name in theirs]


def take(base, into, source, seen=None):
    """Rows of `source` that `into` lacks, or has older. With `seen`, rows that
    `into` had when the two were last the same and that `source` has not
    any more go, and rows `source` lost meanwhile do not come back."""
    changed = False
    there = tables(base, source) & tables(base, into)
    for table, names in TABLES.items():
        if table not in there:
            continue
        all_of_them = common(base, table, into, source)
        if TIME not in all_of_them or not set(names) <= set(all_of_them):
            continue
        listed = ", ".join(f"`{name}`" for name in all_of_them)
        keys = key(names, "n")
        newer = (
            f"INSERT OR REPLACE INTO {into}.`{table}` ({listed}) SELECT {listed} FROM {source}.`{table}` AS n"
            f" WHERE NOT EXISTS (SELECT 1 FROM {into}.`{table}` AS o WHERE {same(names, 'o', 'n')}"
            f" AND o.`{TIME}` >= n.`{TIME}`)"
        )
        if seen is not None:
            # Gone from `into` since: taken away there, not to come back.
            newer += (
                f" AND NOT (({keys}) IN (SELECT {key(names, 's')} FROM {seen}.`{table}` AS s)"
                f" AND ({keys}) NOT IN (SELECT {key(names, 'i')} FROM {into}.`{table}` AS i))"
            )
        base.execute(newer)
        changed |= base.execute("SELECT changes()").fetchone()[0] > 0
        if seen is not None:
            # Taken away in `source` since: so it goes in `into` too.
            gone = ", ".join(f"`{name}`" for name in names)
            base.execute(
                f"DELETE FROM {into}.`{table}` WHERE ({gone}) IN"
                f" (SELECT {gone} FROM {seen}.`{table}`)"
                f" AND ({gone}) NOT IN (SELECT {gone} FROM {source}.`{table}`)"
            )
            changed |= base.execute("SELECT changes()").fetchone()[0] > 0
    if changed and STATE in there:
        listed = ", ".join(f"`{name}`" for name in common(base, STATE, into, source))
        base.execute(f"DELETE FROM {into}.`{STATE}`")
        base.execute(f"INSERT INTO {into}.`{STATE}` ({listed}) SELECT {listed} FROM {source}.`{STATE}`")
    return changed


def remember(base, own, other, seen):
    """Which rows this box and the shared file both had when they were last
    the same: what went from one of them later was taken away there."""
    there = tables(base, other) if other else set()
    for table, names in TABLES.items():
        if table not in tables(base, own):
            continue
        listed = ", ".join(f"`{name}`" for name in names)
        both = f"({listed}) IN (SELECT {listed} FROM {other}.`{table}`)" if table in there else "0"
        base.execute(f"DROP TABLE IF EXISTS {seen}.`{table}`")
        base.execute(f"CREATE TABLE {seen}.`{table}` AS SELECT {listed} FROM {own}.`{table}` WHERE {both}")


def make_shared(own_path, path):
    """A new small file with the four tables as the database has them, empty."""
    own = sqlite3.connect(uri(own_path, "?mode=ro"), uri=True)
    made = own.execute(SCHEMA, [*TABLES, STATE]).fetchall()
    own.close()
    new = sqlite3.connect(path)
    for (sql,) in made:
        new.execute(sql)
    new.commit()
    new.close()


def copy_of(path, folder):
    """The shared file as it is now, or None."""
    to = os.path.join(folder, "shared.db")
    try:
        shutil.copyfile(path, to)
    except FileNotFoundError:
        return None
    return to


def uri(path, mode=""):
    return "file:" + urllib.parse.quote(os.path.abspath(path)) + mode


def open_own(own):
    # With an address, so that the others are read as such too.
    base = sqlite3.connect(uri(own), timeout=5, uri=True)
    if "credential" not in tables(base, "main"):
        raise ValueError("another kind of OpenCode")
    return base


def attach(base, path, name, read_only=False):
    base.execute(f"ATTACH DATABASE ? AS {name}", (uri(path, "?mode=ro" if read_only else ""),))


def attach_seen(base, own):
    attach(base, own + ".sign-ins", "seen")
    for table, names in TABLES.items():
        if table in tables(base, "main"):
            listed = ", ".join(f"`{name}`" for name in names)
            base.execute(
                f"CREATE TABLE IF NOT EXISTS seen.`{table}` AS SELECT {listed} FROM main.`{table}` WHERE 0"
            )


def pull(own, shared, before, folder):
    base = open_own(own)
    attach_seen(base, own)
    if before:
        attach(base, before, "before", read_only=True)
    copy = copy_of(shared, folder)
    if copy:
        attach(base, copy, "shared", read_only=True)
    with base:
        if before:
            take(base, "main", "before")
        if copy:
            take(base, "main", "shared", "seen")
        remember(base, "main", "shared" if copy else None, "seen")
    base.close()


def push(own, shared, folder):
    new = os.path.join(folder, "new.db")
    if not copy_of(shared, folder):
        make_shared(own, new)
    else:
        os.rename(os.path.join(folder, "shared.db"), new)
    base = open_own(own)
    attach_seen(base, own)
    attach(base, new, "shared")
    with base:
        changed = take(base, "shared", "main", "seen")
        # And what other boxes did meanwhile, so that both are the same.
        take(base, "main", "shared", "seen")
        remember(base, "main", "shared", "seen")
    base.close()
    if changed:
        # One whole file, which no other computer has open.
        single = sqlite3.connect(new)
        single.execute("PRAGMA journal_mode = DELETE")
        single.execute("VACUUM")
        single.close()
        os.makedirs(os.path.dirname(shared), exist_ok=True)
        half = shared + f".half-{os.getpid()}"
        shutil.copyfile(new, half)
        with open(half, "rb") as file:
            os.fsync(file.fileno())
        os.rename(half, shared)


def main(way, own, shared, before=None):
    os.umask(0o077)
    if not os.path.exists(own):
        return
    with tempfile.TemporaryDirectory() as folder:
        if way == "in":
            pull(own, shared, before, folder)
            if before:
                # What came from before is shared at once.
                push(own, shared, folder)
        elif way == "out":
            push(own, shared, folder)


main(*sys.argv[1:])
