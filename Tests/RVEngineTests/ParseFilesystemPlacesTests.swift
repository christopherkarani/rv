import Testing
@testable import RVEngine

/// Where copies, downloads and unpackers put what they are given, and what
/// it is called there.
@Suite("Where a command puts files")
struct ParseFilesystemPlacesTests {
    private func parse(_ line: String) -> ParsedFilesystemCommand? {
        parseFilesystemCommand(line.split(separator: " ").map(String.init))
    }

    @Test("GNU's tools under their Homebrew names, and other builds of the same tool", arguments: [
        ("grm -r x", "rm -r x"), ("gmv a b", "mv a b"), ("gcp -t d a", "cp -t d a"), ("gln -s a b", "ln -s a b"),
        ("ginstall a b", "install a b"), ("gchmod 600 x", "chmod 600 x"), ("gshred -u x", "shred -u x"),
        ("gdd of=x", "dd of=x"), ("gtee x", "tee x"), ("gtruncate -s0 x", "truncate -s0 x"),
        ("bsdtar -xf a.tar -C d", "tar -xf a.tar -C d"), ("gtar -xf a.tar", "tar -xf a.tar"),
        ("7za x a.7z -od", "7z x a.7z -od"), ("bsdcpio -i", "cpio -i"), ("/opt/homebrew/bin/grm x", "rm x"),
    ])
    func otherNames(line: String, plain: String) throws {
        let (parsed, expected) = (try #require(parse(line)), try #require(parse(plain)))
        #expect(parsed.operation == expected.operation)
        #expect(parsed.paths == expected.paths)
        #expect(parsed.sources == expected.sources)
    }

    @Test("7z and cpio", arguments: [
        ("7z x a.7z", ["."]), ("7z e a.7z -y -oout", ["out"]), ("7z a a.7z src", ["a.7z"]), ("7z -h", nil),
        ("7z l a.7z", nil), ("7z t a.7z", nil), ("7z x -so a.7z", nil),
        ("cpio -idm", ["."]), ("cpio -i -D out", ["out"]), ("cpio --extract --directory=out", ["out"]),
        ("cpio -pdm out", ["out"]), ("cpio -o -O a.cpio", ["a.cpio"]), ("cpio -it", nil), ("cpio -o", nil),
    ] as [(String, [String]?)])
    func unpackers(line: String, paths: [String]?) { #expect(parse(line)?.paths == paths) }

    @Test("scp writes its last word, unless that is another machine's", arguments: [
        ("scp host:a.txt b.txt", ["b.txt"]), ("scp -r -P 22 host:src .", ["."]), ("scp a.txt host:", nil),
        ("scp a.txt host:/x/b.txt", nil), ("scp a.txt", nil),
    ] as [(String, [String]?)])
    func scp(line: String, paths: [String]?) { #expect(parse(line)?.paths == paths) }

    @Test("a source keeps its name in a folder, or is said to lose it", arguments: [
        ("cp a b d", ["a", "b"]), ("cp -t d a b", ["a", "b"]), ("cp -rT a d", ["a/"]), ("install -m 755 a d/", ["a"]),
        ("install -t d a", ["a"]), ("scp host:x/a.txt d", ["host:x/a.txt"]), ("rsync -a host:a d/", ["host:a"]),
        // Names no word gives.
        ("cp --parents x/a d", []), ("rsync -aR x/a d", []), ("rsync -a --files-from=l x/ d", []), ("rsync -a rsync://h/m d", []),
        ("curl -O https://h/a.txt", ["https://h/a.txt"]), ("curl -OJ https://h/a.txt", []),
        ("wget -P d https://h/a.txt", ["https://h/a.txt"]), ("wget -P d -r https://h/", []), ("wget -P d -i list", []),
    ])
    func sources(line: String, sources: [String]) { #expect(parse(line)?.sources == sources) }

    @Test("`gunzip x.gz` writes `x` too")
    func decompressed() {
        #expect(parse("gunzip -f a/x.json.gz")?.paths == ["a/x.json.gz", "a/x.json"])
        #expect(parse("gzip a/x.json")?.paths == ["a/x.json"])
    }
}
