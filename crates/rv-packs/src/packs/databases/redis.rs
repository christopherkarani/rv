//! Redis and Valkey: the command line.

use super::{empty, told};
use crate::{Call, Grammar, Style, Tool, on};

pub(super) const CLIENT: Tool = Tool::new(
    &["redis-cli", "valkey-cli"],
    Grammar::new(
        Style::Gnu,
        "-h= -p= -s= -a|--pass= --user= -u= -r= -i= -n= -d= -D= --sni= --cacert= --cacertdir= \
         --cert= --key= --tls-ciphers= --tls-ciphersuites= --show-pushes= --eval= --cluster",
    ),
    &[empty()
        .on(&[on("").unless("--eval|--cluster").when(flushes)])
        .instead("redis-cli --scan", "shows what is in it")
        .source(
            "https://redis.io/docs/latest/commands/flushall/ \"Delete all the keys of all the \
             existing databases\", flushdb/",
        )
        .stops(&[
            "redis-cli FLUSHALL",
            "redis-cli -h cache -n 2 -a secret flushdb async",
            "echo flushall | redis-cli",
            "redis-cli <<EOF\nSELECT 2\nFLUSHDB\nEOF",
        ])
        .runs(&[
            "redis-cli info",
            "redis-cli get flushall",
            "redis-cli del session:1",
            "echo flushall | redis-cli -x set note",
        ])],
);

fn flushes(call: &Call) -> bool {
    let said = call.words().first().map(|word| word.text.as_str());
    told(call.run, said.into_iter())
        .lines()
        .filter_map(|line| line.split_whitespace().next())
        .any(|name| ["FLUSHALL", "FLUSHDB"].iter().any(|flush| flush.eq_ignore_ascii_case(name)))
}
