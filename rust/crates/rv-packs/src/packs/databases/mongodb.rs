//! MongoDB: the shell and `mongorestore`.

use super::{drop, empty, restore_over, told};
use crate::{Call, Grammar, Rule, Style, Tool, on};

pub(super) const CLIENT: Tool = Tool::new(&["mongosh", "mongo"], GRAMMAR, RULES);

const GRAMMAR: Grammar = Grammar::new(
    Style::Gnu,
    "-f|--file= --eval= --host= --port= -u|--username= -p|--password= \
     --authenticationDatabase= --authenticationMechanism= --tlsCertificateKeyFile= \
     --tlsCertificateKeyFilePassword= --tlsCAFile= --tlsCRLFile= --apiVersion=",
);

/// Whether the script calls one of these methods, however it is spaced.
fn calls(call: &Call, methods: &[&str]) -> bool {
    let mut script = told(call.run, call.values("--eval"));
    script.retain(|c| !c.is_whitespace());
    methods.iter().any(|method| script.contains(method))
}

const RULES: &[Rule] = &[
    drop()
        .on(&[on("").when(|call| calls(call, &[".dropDatabase(", ".drop("]))])
        .instead("mongodump --db DATABASE", "writes a copy first")
        .source(
            "https://www.mongodb.com/docs/manual/reference/method/db.dropDatabase/ \"Removes the \
             current database, deleting the associated data files\", db.collection.drop/",
        )
        .stops(&[
            "mongosh app --eval 'db.dropDatabase()'",
            "mongosh --quiet --eval 'db.users.drop()' mongodb://db/app",
            "echo 'db.users.drop()' | mongosh app",
        ])
        .runs(&[
            "mongosh app --eval 'db.users.find()'",
            "mongosh app --eval 'db.users.dropIndex(\"name\")'",
            "mongosh app drop.js",
        ]),
    empty()
        .on(&[on("").when(|call| calls(call, &[".deleteMany({})", ".remove({})"]))])
        .instead("mongodump --db DATABASE --collection NAME", "writes a copy first")
        .source(
            "https://www.mongodb.com/docs/manual/reference/method/db.collection.deleteMany/ \"To \
             delete all documents in a collection, pass in an empty document\"",
        )
        .stops(&["mongosh app --eval 'db.users.deleteMany( { } )'"])
        .runs(&["mongosh app --eval 'db.users.deleteMany({ age: 3 })'"]),
];

pub(super) const RESTORE: Tool = Tool::new(
    &["mongorestore", "mongoimport"],
    Grammar::new(Style::Gnu, "--drop --dryRun --uri= -h|--host= -d|--db= -c|--collection= --dir="),
    &[restore_over()
        .on(&[on("").with("--drop").unless("--dryRun")])
        .instead("mongorestore --nsFrom 'app.*' --nsTo 'copy.*'", "restores next to what is there")
        .source(
            "https://www.mongodb.com/docs/database-tools/mongorestore/ --drop, \
             mongoimport/ --drop",
        )
        .stops(&["mongorestore --drop dump/", "mongoimport -d app -c users --drop users.json"])
        .runs(&["mongorestore dump/", "mongorestore --drop --dryRun -v dump/"])],
);
