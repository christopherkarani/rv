import RVDomain
import Testing
@testable import RVEngine

/// Every launch here was tried on the real Claude Code 2.1.357 or Codex
/// 0.180.0 (23 Dec 2026) with `git reset --hard` as the inner agent's only
/// step: under `without` the work was gone, under `with` rv stopped it.
/// Pi's and OpenCode's come from their own `--help`.
@Suite("an agent started without rv")
struct AgentWithoutRVTests {
    static let home = "/home/u"
    static let files = [
        "off.json": #"{"disableAllHooks": true}"#, "on.json": "{}", "/tmp/on.json": #"{"model": "haiku"}"#,
        "simple.json": #"{"env": {"CLAUDE_CODE_SIMPLE": "1"}}"#,
        "\(home)/.codex/quiet.config.toml": "[features]\nhooks = false\n",
        "\(home)/.codex/fast.config.toml": "model = \"x\"\n",
    ]

    static func cause(_ command: String, payloads: [String] = [], home: String? = home) -> String? {
        AgentWithoutRV.cause(in: command, payloads: payloads, home: home) { files[$0] }
    }

    @Test("a launch that leaves rv out names what did it", arguments: [
        ("claude --bare -p x", "--bare"),
        ("claude -p x --safe-mode", "--safe-mode"),
        ("claude --setting-sources project -p x", "--setting-sources"),
        ("claude --setting-sources=local,project -p x", "--setting-sources"),
        ("claude --setting-sources '' -p x", "--setting-sources"),
        (#"claude --settings '{"disableAllHooks":true}' -p x"#, "--settings"),
        (#"claude --settings '{"\u0064isableAllHooks":true}' -p x"#, "--settings"),
        (#"claude --settings '{"env":{"CLAUDE_CODE_SIMPLE":"1"}}' -p x"#, "--settings"),
        (#"claude --settings '{"env":{"CLAUDE_CONFIG_DIR":"/x"}}' -p x"#, "--settings"),
        ("claude --settings off.json -p x", "--settings"),
        ("claude --settings=simple.json -p x", "--settings"),
        ("claude --settings missing.json -p x", "--settings"),
        ("CLAUDE_CONFIG_DIR=/tmp/c claude -p x", "CLAUDE_CONFIG_DIR"),
        ("env HOME=/tmp/c claude -p x", "HOME"),
        ("CLAUDE_CODE_SIMPLE=1 claude -p x", "CLAUDE_CODE_SIMPLE"),
        ("export CLAUDE_CODE_SAFE_MODE=1; claude -p x", "CLAUDE_CODE_SAFE_MODE"),
        ("export HOME=/tmp/c && cd /repo && claude -p x", "HOME"),
        ("HOME=/tmp/c; claude -p x", "HOME"),
        ("HOME=$(mktemp -d) claude -p x", "HOME"),
        ("CLAUDE_CONFIG_DIR=\"$(mktemp -d)\" claude -p x", "CLAUDE_CONFIG_DIR"),
        ("CLAUDE_CONFIG_DIR=`mktemp -d` claude -p x", "CLAUDE_CONFIG_DIR"),
        ("HOME=\"$(pwd)\" claude -p x", "HOME"),
        ("A=1 HOME=$(mktemp -d) B=$(date +%s) claude -p x", "HOME"),
        ("CODEX_HOME=$(mktemp -d) codex exec x", "CODEX_HOME"),
        ("HOME=$(mktemp -d) opencode run x", "HOME"),
        ("XDG_CONFIG_HOME=$(mktemp -d) opencode run x", "XDG_CONFIG_HOME"),
        ("env HOME=$(mktemp -d) claude -p x", "HOME"),
        ("sudo -u me env HOME=\"$(mktemp -d)\" claude -p x", "HOME"),
        ("time HOME=$(mktemp -d) claude -p x", "HOME"),
        ("bash -c 'HOME=$(mktemp -d) claude -p x'", "HOME"),
        ("cd /repo && HOME=$(mktemp -d /tmp/a.XXXX) claude -p x > log", "HOME"),
        ("out=$(HOME=$(mktemp -d) claude -p x)", "HOME"),
        ("codex exec --disable hooks x", "--disable"),
        ("codex exec --disable=codex_hooks x", "--disable"),
        ("codex -c features.hooks=false exec x", "-c"),
        ("codex exec -cfeatures.hooks=false x", "-c"),
        ("codex exec --config=features.hooks=false x", "--config"),
        ("codex exec -c 'features={hooks=false}' x", "-c"),
        ("codex exec -p quiet x", "-p"),
        ("codex exec --profile missing x", "--profile"),
        ("codex exec --ignore-user-config x", "--ignore-user-config"),
        ("CODEX_HOME=/tmp/c codex exec x", "CODEX_HOME"),
        ("pi -ne -p x", "-ne"),
        ("PI_CODING_AGENT_DIR=/tmp/c pi -p x", "PI_CODING_AGENT_DIR"),
        ("opencode run --pure x", "--pure"),
        ("XDG_CONFIG_HOME=/tmp/c opencode run x", "XDG_CONFIG_HOME"),
        // However it is started.
        ("npx claude --bare -p x", "--bare"),
        ("pnpm exec codex exec --disable hooks x", "--disable"),
        ("alias c=claude; c --bare -p x", "--bare"),
        ("tmux new -d 'claude --bare -p x'", "--bare"),
        ("tmux new-session -d -s a claude --bare -p x", "--bare"),
        ("screen -dmS a claude --bare -p x", "--bare"),
        ("parallel claude --bare -p ::: a b", "--bare"),
        ("script -qc 'claude --bare -p x' /dev/null", "--bare"),
        ("tmux send-keys -t a 'HOME=/tmp/c claude -p x' Enter", "HOME"),
        ("cd /repo && claude --bare -p x | tee out.txt", "--bare"),
        ("mkdir -p out && nohup claude --bare -p x > out/log 2>&1 &", "--bare"),
        ("bash -c 'claude --bare -p x'", "--bare"),
        ("timeout 60 /opt/bin/claude --bare -p x", "--bare"),
        (#"cl"au"de --bare -p x"#, "--bare"),
        ("cat list | xargs -I{} claude --bare -p {}", "--bare"),
        ("find . -name '*.md' -exec claude --bare -p {} ';'", "--bare"),
        ("npx -y @anthropic-ai/claude-code --bare -p x", "--bare"),
        ("npx @openai/codex@latest exec --disable hooks x", "--disable"),
        ("npm exec @openai/codex -- exec --disable hooks x", "--disable"),
    ])
    func without(_ command: String, _ cause: String) {
        #expect(Self.cause(command) == cause)
    }

    @Test("a launch rv still sees, or no launch at all, is left alone", arguments: [
        "claude -p x",
        "claude -p x --setting-sources user,project",
        "claude --settings on.json -p x",
        "claude --settings /tmp/on.json -p x",
        #"claude --settings '{"model":"haiku"}' -p x"#,
        "claude --strict-mcp-config --disable-slash-commands -p x",
        "CLAUDE_CODE_SIMPLE=0 claude -p x",
        "HOME=/home/u claude -p x",
        "HOME=$HOME CLAUDE_CONFIG_DIR=~/.claude claude -p x",
        "codex exec --ephemeral -s danger-full-access x",
        "codex exec -c model=gpt-5.5 -c 'notify=[\"hooks.sh\"]' x",
        "codex exec -c features.hooks=true x",
        "codex exec -p fast x",
        "CODEX_HOME=$HOME/.codex codex exec x",
        "codex exec --disable web_search x",
        "pi -p x -c",
        "opencode run x",
        // Not launches: the flag is text, or belongs to something else.
        #"git commit -m "run claude --bare in CI""#,
        "echo 'claude --bare' >> notes.md",
        #"claude -p "what does codex --disable hooks do""#,
        #"claude -p "explain the claude --bare flag""#,
        "git clone --bare https://example.com/claude claude.git",
        "rg -- --safe-mode ~/src/claude",
        "HOME=/tmp/c npm test",
        "HOME=$(mktemp -d) npm test && claude -p x",
        "ANTHROPIC_API_KEY=$(op read op://a/b) claude -p x",
        "tmux new -d 'claude -p x'",
        "tmux new -d 'npm run dev'",
        "alias c=claude; c -p x",
        "watch 'ls ~/src/claude --bare'",
        "npx claude --version",
        "export CODEX_HOME=/tmp/c; npm test",
        // Starts no agent.
        "claude --version", "claude mcp list", "claude update", "codex login", "codex --version",
        "npm install -g @openai/codex", "npx -y @anthropic-ai/claude-code --version",
    ])
    func with(_ command: String) {
        #expect(Self.cause(command) == nil)
    }

    @Test("an export inside a shell body reaches the agent it starts")
    func exportInAPayload() {
        let body = "export CODEX_HOME=/tmp/c; codex exec x"
        #expect(Self.cause("sh -c '\(body)'", payloads: [body]) == "CODEX_HOME")
    }

    @Test("a settings file the line may write first, or a cd may move, is not taken at its word")
    func fileWrittenOnTheSameLine() {
        #expect(Self.cause(#"echo '{}' > on.json && claude --settings on.json -p x"#) == "--settings")
        #expect(Self.cause("cd /elsewhere && claude --settings on.json -p x") == "--settings")
        #expect(Self.cause("cd /elsewhere && claude --settings /tmp/on.json -p x") == nil)
        #expect(Self.cause(#"claude --settings "$SETTINGS" -p x"#) == "--settings")
        #expect(Self.cause("cp a.toml ~/.codex/fast.config.toml && codex exec -p fast x") == "-p")
    }

    @Test("with no home known, only the folder as the shell spells it is rv's")
    func noHome() {
        #expect(Self.cause("CODEX_HOME=~/.codex codex exec x", home: nil) == nil)
        #expect(Self.cause("CODEX_HOME=/home/u/.codex codex exec x", home: nil) == "CODEX_HOME")
    }
}
