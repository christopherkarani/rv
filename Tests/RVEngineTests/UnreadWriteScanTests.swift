import RVDomain
import Testing
@testable import RVEngine

/// Where a program rv cannot read says it writes: only what its text names
/// for sure is a known path, and anything else may be anywhere.
struct UnreadWriteScanTests {
    static let project = UnreadProject(roots: ["/work/app"], folder: [])

    static func python(_ body: String) -> String { "python3 - <<'E'\n\(body)\nE" }

    /// The scan's reading that a write lands, or may land, outside the
    /// project. On the host's lean route nothing stops on it (packs are the
    /// stop list, Chris 21 Dec 2026); the copy kept first reads the same scan.
    static func reachesOutside(_ text: String) -> Bool {
        let scan = UnreadWriteScan(text, project: project)
        return scan.writesOutside || scan.mayReachOutside
    }

    @Test(arguments: [
        python("import json\nprint(json.load(open('a.json')))"),
        python("import os\nfor f in os.listdir('data'): print(open(os.path.join('data',f)).read())"),
        python("import subprocess\nprint(subprocess.run(['git','status'],capture_output=True).stdout)"),
        python("import subprocess as s\nprint(s.check_output('git log --oneline'))"),
        python("print({'a': 1}['a'], 'x'.replace('a','b'))"),
        "node -e 'console.log(require(\"fs\").readFileSync(\"a.txt\",\"utf8\"))'",
        "n=$(grep 'x' f.txt | cut -d: -f1); sed -n \"$((n-2)),$((n+2))p\" f.txt",
        "c(){ sed -E 's/x/y/' | cut -c1-190; }; sed -n '200,345p' /tmp/s.txt | c",
    ])
    func readersWriteNothing(_ text: String) {
        #expect(UnreadWriteScan.writes(in: text, project: Self.project) == .nothing, "\(text)")
    }

    @Test(arguments: [
        (python("open('a.txt','w').write('x')"), ["a.txt"]),
        (python("p='src/a.ts'\ns=open(p).read()\nopen(p,'w').write(s)"), ["src/a.ts"]),
        (python("p='a'\nopen(p,'w')\np='b'\nopen(p,'w')"), ["a", "b"]),
        (python("for p in ['a','b']:\n    open(p,'a').write('x')"), ["a", "b"]),
        (python("import glob\nfor f in sorted(glob.glob('data/*.db')): open(f,'w').close()"), ["data/*.db"]),
        (python("from pathlib import Path\nfor p in Path('src').rglob('*.ts'): p.write_text('x')"), ["src/**/*.ts"]),
        (python("from pathlib import Path\np=Path('a.md')\np.write_text(p.read_text())"), ["a.md"]),
        (python("open('/work/app/x/a','w'); open('/tmp/out','w')"), ["x/a"]),
        ("node -e \"const fs=require('fs');fs.writeFileSync('a.js','x')\"", ["a.js"]),
    ])
    func namedWritesAreKnown(_ text: String, _ paths: [String]) {
        #expect(UnreadWriteScan.writes(in: text, project: Self.project) == .paths(paths), "\(text)")
    }

    @Test(arguments: [
        python("import sys\nopen(sys.argv[1],'w').write('x')"),
        python("import os\nfor f in os.listdir('.'): open(f,'w')"),
        python("p='a.txt'\np=input()\nopen(p,'w')"),
        python("p='a.txt'\nfor p, q in x: open(p,'w')"),
        python("a, p = 'a', b\nopen(p,'w')"),
        python("with x() as p: open(p,'w')\np='a'"),
        python("def f(p): open(p,'w')\np='a'"),
        python("open(p, m).write('x')"),
        python("import os\nopen(os.path.join(a,os.path.join(b,c(d))),'w')"),
        python("import os\nopen(os.path.join(d,f), mode).write('')"),
        python("o=open\no('a','w')"),
        python("import mytool\nmytool.run()"),
        python("import subprocess\nsubprocess.run(cmd)"),
        python("import subprocess as s\ns.run(['sed','-i','x','a'])"),
        python("from subprocess import run\nrun(['git','status'])"),
        python("import subprocess\nsubprocess.run(['git','diff','--output=x'])"),
        python("import os\nos.system('make')"),
        python("import sqlite3\nsqlite3.connect(name).execute('x')"),
        python("import mmap"),
        python("import urllib.request\nurllib.request.urlretrieve(u,'data/dev.db')"),
        python("import io\nio.FileIO('a','w').write(b)"),
        python("import xml.etree.ElementTree as E\nt=E.parse('a.xml')\nt.write('b.xml')"),
        // A second value the text gives the name another way.
        python("p='a.txt'\np: str = q\nopen(p,'w')"),
        python("p='a.txt'\ndef f(\n    p\n):\n    open(p,'w')"),
        "node -e \"const fs=require('fs');let p='a';const s=({p})=>fs.writeFileSync(p,'x')\"",
        "node -e \"require('child_process').execSync('make')\"",
        "node -e \"import {writeFileSync as w} from 'fs'; w('a','b')\"",
        "node -e \"require('rimraf').sync(process.argv[1])\"",
        "ruby -e 'puts 1'",
        "$CMD --now",
        ". ./env.sh; go_now",
        "f(){ cp \"$1\" x; }; f a",
        "f(){ echo x > \"$1\"; }; f a",
        "echo x > $OUT/a; $(cat cmd)",
    ])
    func anythingElseMayWriteAnywhere(_ text: String) {
        guard case .anywhere = UnreadWriteScan.writes(in: text, project: Self.project) else {
            Issue.record("\(text): \(UnreadWriteScan.writes(in: text, project: Self.project))")
            return
        }
    }

    @Test("home is outside the project in every spelling", arguments: [
        "source ./h.sh; go \"$HOME/Documents\"",
        "source ./h.sh; go ${HOME}/Documents",
        "source ./h.sh; go /opt/tool/etc",
        python("import mytool, os\nmytool.save(os.environ['HOME']+'/x')"),
        python("import mytool, os\nmytool.save(os.getenv('HOME')+'/x')"),
        python("import mytool\nfrom pathlib import Path\nmytool.save(Path.home()/'x')"),
        "node -e \"require('tool').save(process.env.HOME+'/x')\"",
        "node -e \"require('tool').save(require('os').homedir()+'/x')\"",
    ])
    func homeIsOutside(_ text: String) {
        #expect(Self.reachesOutside(text), "\(text)")
    }

    @Test("a path the shell hands the program in a name is outside under any root", arguments: [
        "OUT=/data/x python3 -c 'import os; open(os.environ[\"OUT\"],\"w\").write(\"x\")'",
        "OUT=\"/data/x\" node -e 'require(\"fs\").writeFileSync(process.env.OUT,\"x\")'",
        "export OUT=/workspace2/x && python3 - <<'E'\nimport os\nopen(os.environ['OUT'],'w')\nE",
        "OUT=/data/x; python3 - \"$OUT\" <<'E'\nimport sys\nopen(sys.argv[1],'w')\nE",
    ])
    func aPathHandedOverIsOutside(_ text: String) {
        #expect(Self.reachesOutside(text), "\(text)")
    }

    /// Main's `HardStopScan` stopped this on its kept-path check (`/etc/`),
    /// not on the write scan; build 36 removed that scan (Chris, 21 Dec:
    /// packs are the stop list). Open question for Chris from the build-36
    /// merge; kept as main wrote it, as a known issue, until he says.
    @Test func aSystemPathHandedOverIsAQuestion() {
        let text = "OUT=/etc/hosts python3 -c 'import os; open(os.environ[\"OUT\"],\"w\").write(\"x\")'"
        withKnownIssue("Open question for Chris (build 36 merge): main's text scan stopped this") {
            #expect(Self.reachesOutside(text), "\(text)")
        }
    }

    @Test("a file call, a command or a redirect names a path under any root", arguments: [
        python("open('/data/x', encoding='utf8', mode='w').write('x')"),
        python("open(file='/data/x', mode='w').write('x')"),
        python("from pathlib import Path\nPath('/data/x').open('w')"),
        python("from pathlib import Path\nPath('/data/x').open(encoding='utf8', mode='w')"),
        python("from pathlib import Path\n(Path('/data') / n).write_text('x')"),
        python("import os\nos.open('/data/x', os.O_WRONLY)"),
        python("import os\nos.rename('a', '/data/x')"),
        python("import os\nos.replace(a, '/data/x')"),
        python("import os\nos.symlink('a', '/data/x')"),
        python("import os\nos.truncate('/data/x', 0)"),
        python("import os\nopen(os.path.join('/data', n), 'w')"),
        python("import os\nd = '/data/out'\nfor n in x: open(os.path.join(d, n), 'w')"),
        python("import shutil\nshutil.move('a', '/data/x')"),
        python("import shutil\nshutil.copy(a[0], '/data/x')"),
        python("open(f'/data/{n}', 'w')"),
        python("import pandas as pd\ndf.to_csv('/data/x.csv')"),
        python("import subprocess\nsubprocess.run(['cp', 'a', '/data/x'])"),
        python("import os\nos.system('cp a /data/x')"),
        python("import os\nos.system('echo a > /data/x')"),
        "node -e \"const fs=require('fs');fs.renameSync('a','/data/x')\"",
        "node -e \"const fs=require('fs');fs.copyFileSync(a,'/data/x')\"",
        "node -e \"const fs=require('fs');fs.writeFileSync(`/data/${n}`,'x')\"",
        "f(){ cp \"$1\" /data/x; }; f a",
        "f(){ echo x > /data/x; }; f a",
    ])
    func aFileCallNamesAnyRoot(_ text: String) {
        #expect(Self.reachesOutside(text), "\(text)")
    }

    @Test("a keyword read is still a read", arguments: [
        python("print(open('/data/x', encoding='utf8').read())"),
        python("print(open('/data/x', encoding='utf8', mode='rb').read())"),
        python("import sys\nopen(sys.argv[1], 'w').write(open('/data/x', encoding='utf8').read())"),
        python("import sys\ns=open(sys.argv[1]).read().replace('/api/a','/api/b')\nopen(sys.argv[1],'w').write(s)"),
        python("import sys\nurl='/api/a'\nopen(sys.argv[1],'w').write(url)"),
    ])
    func aReadOfAnyRootRuns(_ text: String) {
        #expect(Self.reachesOutside(text) == false, "\(text)")
    }

    @Test func aModeAfterOtherKeywordsIsAWrite() {
        let text = Self.python("open('a.txt', encoding='utf8', mode='w').write('x')")
        #expect(UnreadWriteScan.writes(in: text, project: Self.project) == .paths(["a.txt"]))
    }

    @Test("project and temp paths, search lists and a program's own routes run", arguments: [
        "OUT=/work/app/x python3 -c 'import os; open(os.environ[\"OUT\"],\"w\").write(\"x\")'",
        "OUT=/tmp/x python3 -c 'import os; open(os.environ[\"OUT\"],\"w\").write(\"x\")'",
        "PATH=/tools/bin:$PATH python3 -c 'import sys; open(sys.argv[1],\"w\").write(\"x\")' a",
        "OUT=/data/x python3 -c 'import os; print(open(os.environ[\"OUT\"]).read())'",
        "python3 - a <<'E'\nimport sys\nroute='/api/users'\nopen(sys.argv[1],'w').write(route)\nE",
        "node -e 'const re=/data/g; require(\"fs\").writeFileSync(process.argv[1],\"x\".replace(re,\"\"))' a",
    ])
    func aNamedPathThatIsNoOutsideWriteRuns(_ text: String) {
        #expect(Self.reachesOutside(text) == false, "\(text)")
    }

    @Test("a program in home that only reads, or runs, changes nothing there", arguments: [
        python("import os\nprint(open(os.environ['HOME']+'/x').read())"),
        "$HOME/bin/tool --check",
    ])
    func readingHomeRuns(_ text: String) {
        #expect(Self.reachesOutside(text) == false, "\(text)")
    }

    @Test func twoReadingsOfOneProgramCountTogether() {
        #expect(UnreadWrites.nothing.joined(with: .paths(["a"])) == .paths(["a"]))
        #expect(UnreadWrites.paths(["b"]).joined(with: .paths(["a", "b"])) == .paths(["a", "b"]))
        #expect(UnreadWrites.paths(["b"]).joined(with: .anywhere(named: ["x"])) == .anywhere(named: ["x"]))
        #expect(UnreadWrites.anywhere(named: []).joined(with: .nothing) == .anywhere(named: []))
    }

    @Test func aRebuiltFolderCountsOnlyWhenNamed() {
        #expect(UnreadWriteScan.writes(in: "$CMD node_modules/x", project: nil) == .anywhere(named: ["node_modules"]))
        #expect(UnreadWriteScan.writes(in: "$CMD", project: nil) == .anywhere(named: []))
    }
}
