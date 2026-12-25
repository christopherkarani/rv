// swift-tools-version: 6.4
import PackageDescription

// Crypto / swift-crypto is Linux-only. Darwin RVPolicy keeps CryptoKit and
// must not fetch swift-crypto + swift-asn1 (OPE-260 review).
// Pinned exact: Package.resolved is generated on Darwin, where this
// dependency does not exist, so it never carries a Linux pin. A range here
// would float every Linux build (CI and release included) to the newest 4.x.
#if os(Linux)
let extraPackageDependencies: [Package.Dependency] = [
    .package(url: "https://github.com/apple/swift-crypto", exact: "4.5.2"),
]
let policyTargetDependencies: [Target.Dependency] = [
    "RVDomain",
    "RVFileStore",
    "RVHistory",
    .product(name: "Crypto", package: "swift-crypto"),
    .product(name: "OrderedCollections", package: "swift-collections"),
]
// Official Linux tarball has no SQLite3 clang module. OpenCode talks system
// libsqlite3 (no SPM package). Darwin keeps `import SQLite3`.
let scanLinkerSettings: [LinkerSetting] = [
    .linkedLibrary("sqlite3"),
]
#else
let extraPackageDependencies: [Package.Dependency] = []
let policyTargetDependencies: [Target.Dependency] = [
    "RVDomain",
    "RVFileStore",
    "RVHistory",
    .product(name: "OrderedCollections", package: "swift-collections"),
]
let scanLinkerSettings: [LinkerSetting] = []
#endif

// Linux calls that Swift's Glibc module leaves out on some systems.
#if os(Linux)
let linuxSystemTargets: [Target] = [.target(name: "CRVLinux")]
let linuxSystem: [Target.Dependency] = ["CRVLinux"]
#else
let linuxSystemTargets: [Target] = []
let linuxSystem: [Target.Dependency] = []
#endif

// Landlock trampoline: restrict_self + exec in a fresh process. Never
// Landlock the Swift caller (tests / later rvd). Linux-only.
#if os(Linux)
let isolationExecProducts: [Product] = [
    .executable(name: "rv-isolation-exec", targets: ["rv-isolation-exec"]),
]
let isolationExecTargets: [Target] = [
    .executableTarget(
        name: "rv-isolation-exec",
        cSettings: [
            .headerSearchPath("../RVIsolation/include"),
        ]
    ),
]
let isolationTestDependencies: [Target.Dependency] = ["RVIsolation", "RVIsolationCore", "RVSecrets", "RVEgress", "rv-isolation-exec", "RVTestLaws"]
    + linuxSystem
// The products these suites run: the cage's helper, the custodian binary.
let mcpTestHelperDependencies: [Target.Dependency] = ["rv-isolation-exec"]
let cliTestDependencies: [Target.Dependency] = ["RVCLI", "RVService", "RVIsolationCore", "RVSecrets", "RVEgress", "rv-mcp-custodian", "RVTestLaws"]
#else
let isolationExecProducts: [Product] = []
let isolationExecTargets: [Target] = []
let isolationTestDependencies: [Target.Dependency] = ["RVIsolation", "RVIsolationCore", "RVSecrets", "RVEgress", "rv-pty-claim", "RVTestLaws"]
let mcpTestHelperDependencies: [Target.Dependency] = []
let cliTestDependencies: [Target.Dependency] = ["RVCLI", "RVService", "RVIsolationCore", "RVSecrets", "RVEgress", "RVTestLaws"]
#endif

#if os(macOS)
let terminalProbeProducts: [Product] = [
    .executable(name: "rv-terminal-probe", targets: ["RVTerminalProbe"]),
    .executable(name: "rv-pty-claim", targets: ["rv-pty-claim"]),
    .executable(name: "rv-run-probe", targets: ["rv-run-probe"]),
    .executable(name: "rv-mcp-probe", targets: ["rv-mcp-probe"]),
    .executable(name: "rv-mcp-signal-probe", targets: ["rv-mcp-signal-probe"]),
]
let terminalProbeTargets: [Target] = [
    .executableTarget(
        name: "RVTerminalProbe",
        dependencies: ["RVIsolation"],
        path: "Sources/rv-terminal-probe"
    ),
    .executableTarget(name: "rv-pty-claim"),
    // `rv run`'s real signal guard, out of the test process.
    .executableTarget(name: "rv-run-probe", dependencies: ["RVIsolation"]),
    // RVMCPTests' child: signal dispositions out of the test process, and
    // what a caged server can read of its parent.
    .executableTarget(name: "rv-mcp-probe", dependencies: ["RVMCP", "RVIsolation", "RVSecrets"]),
    // RVMCPTests' child for serve's real signals, on macOS and Linux.
    .executableTarget(name: "rv-mcp-signal-probe", dependencies: ["RVMCP"]),
]
let mcpTestDependencies: [Target.Dependency] =
    ["RVMCP", "RVIsolation", "RVSecrets", "RVEgress", "rv-mcp-probe", "rv-mcp-signal-probe", "RVTestLaws"] + mcpTestHelperDependencies
#else
let terminalProbeProducts: [Product] = [
    .executable(name: "rv-terminal-probe", targets: ["RVTerminalProbe"]),
    .executable(name: "rv-mcp-signal-probe", targets: ["rv-mcp-signal-probe"]),
]
let terminalProbeTargets: [Target] = [
    .executableTarget(
        name: "RVTerminalProbe",
        dependencies: ["RVIsolation"],
        path: "Sources/rv-terminal-probe"
    ),
    // RVMCPTests' child for serve's real signals, on macOS and Linux.
    .executableTarget(name: "rv-mcp-signal-probe", dependencies: ["RVMCP"]),
]
let mcpTestDependencies: [Target.Dependency] = ["RVMCP", "RVIsolation", "RVSecrets", "RVEgress", "rv-mcp-signal-probe", "RVTestLaws"] + mcpTestHelperDependencies
#endif

// Test owner presence (docs/security/test-owner-presence.md): rvd checks
// the owner against a password from its environment instead of
// unix_chkpwd, so automated tests can approve owner actions with no person
// present. Compiled in only for a debug build made with
// RV_TEST_OWNER_PRESENCE=1 in the build's environment. A release build
// (-c release) never contains it, whatever the environment;
// Scripts/check-no-test-owner-presence.sh checks the staged binaries.
let testOwnerPresence: [SwiftSetting] = Context.environment["RV_TEST_OWNER_PRESENCE"] == "1"
    ? [.define("RV_TEST_OWNER_PRESENCE", .when(configuration: .debug))]
    : []

// The parts of `rv box` that Linux does not have yet (`LinuxBoxSupport`,
// docs/security/linux-firecracker.md): open in a debug build made with
// RV_LINUX_BOX=1 in the build's environment, never in a release build.
let linuxBox: [SwiftSetting] = Context.environment["RV_LINUX_BOX"] == "1"
    ? [.define("RV_LINUX_BOX", .when(configuration: .debug))]
    : []

// Strict memory safety (SE-0458): every use of an unsafe API is marked
// `unsafe` under an `// unsafe:` comment saying why it holds, and an unmarked
// one fails the build. Modules join this list as they reach zero unmarked
// sites; the agent-rules `memory-safety` check keeps the list from shrinking
// and caps unsafe-API use in modules not on it yet.
let memorySafe: [SwiftSetting] = [
    .strictMemorySafety(),
    .treatWarning("StrictMemorySafety", as: .error),
]

let coreLibraryTargets: [Target] = [
    .target(name: "RVDomain", resources: [.embedInCode("Resources/pi")], swiftSettings: linuxBox + memorySafe),
    .target(name: "RVFileStore"),
    // `rv undo`'s copies (workstream H3): the plan from an analysis, the
    // owner-only store, the bounded copier and the hardened git runner.
    .target(name: "RVUndo", dependencies: ["RVDomain"]),
    // The host-process primitives under every isolation module: process
    // tables, spawn and socket helpers, the approval-ask port. Nothing here
    // imports another RVIsolation* module.
    .target(name: "RVIsolationCore", dependencies: ["RVDomain", "RVIPC"] + linuxSystem),
    // Secrets: the store and its providers, the leases a launch gets, and
    // the loopback gateway that swaps a placeholder for the real value. It
    // knows nothing about cages, boxes or workspaces.
    .target(
        name: "RVSecrets",
        dependencies: ["RVDomain", "RVPolicy", "RVIPC", "RVHistory", "RVFileStore", "RVIsolationCore"],
        resources: [.embedInCode("Resources/providers")]
    ),
    // Egress: the loopback proxy a box's requests go through, its policy,
    // pins, upload meter and review queue, and rv's own direct HTTPS GET.
    .target(
        name: "RVEgress",
        dependencies: ["RVDomain", "RVPolicy", "RVIPC", "RVHistory", "RVFileStore", "RVIsolationCore", "RVSecrets"]
            + linuxSystem
    ),
    .target(
        name: "RVIsolation",
        // RVHooks: the OpenCode plugin a box of OpenCode gets (`BoxOpenCodeHome`).
        dependencies: ["RVDomain", "RVPolicy", "RVIPC", "RVHistory", "RVFileStore", "RVHooks", "RVIsolationCore", "RVSecrets", "RVEgress"]
            + linuxSystem,
        // SwiftPM rejects mixed-language targets. The C shim is compiled
        // only into Linux `rv-isolation-exec`.
        exclude: [
            "landlock_apply.c",
            "landlock_confine.c",
            "socket_filter.c",
            "proxy_connector.c",
            "box_cage.c",
            "include",
            "README.md",
        ]
    ),
    .target(name: "RVTheme"),
    .target(name: "RVEngine", dependencies: ["RVDomain"], swiftSettings: memorySafe),
    .target(
        name: "RVPacks",
        dependencies: ["RVDomain"],
        resources: [.copy("Resources/packs")],
        swiftSettings: memorySafe
    ),
    .target(
        name: "RVScan",
        dependencies: ["RVDomain", "RVEngine", "RVPacks"],
        linkerSettings: scanLinkerSettings
    ),
    .target(
        name: "RVPolicy",
        dependencies: policyTargetDependencies
    ),
    .target(
        name: "RVHooks",
        dependencies: ["RVDomain"],
        resources: [.embedInCode("Resources/hosts")]
    ),
    .target(
        name: "RVLaya",
        dependencies: ["RVDomain"],
        linkerSettings: [
            .linkedFramework("CoreML", .when(platforms: [.macOS])),
        ]
    ),
    .target(name: "RVIPC", dependencies: ["RVDomain"]),
    // libxpc wire primitives + the operator-UI client. Peer authentication
    // needs RVIsolation; everything else stays out of the UI's graph.
    .target(name: "RVXPC", dependencies: ["RVDomain", "RVIPC", "RVIsolation"]),
    // The menu bar's read-only core (K1): glyph state, Glance popover model,
    // the events long poll. No SwiftUI, so it builds and tests on Linux.
    .target(name: "RVGlance", dependencies: ["RVDomain", "RVIPC"], swiftSettings: memorySafe),
    .target(name: "RVHistory", dependencies: ["RVDomain", "RVFileStore"]),
    // rv term's pure core: views, navigation and the tally of audit events.
    // No terminal I/O here; the full-screen view sits on top of it.
    .target(name: "RVTerm", dependencies: ["RVDomain", "RVHistory"], swiftSettings: memorySafe),
    .target(name: "RVAnalytics", dependencies: ["RVDomain"]),
    .target(
        name: "RVMCP",
        dependencies: ["RVDomain", "RVFileStore", "RVHistory", "RVIsolation", "RVIsolationCore", "RVPolicy", "RVSecrets", "RVEgress"]
            + linuxSystem,
        swiftSettings: memorySafe
    ),
    // The Laya judge worker pool (docs/architecture/judge-pool.md): wire,
    // supervisor state machine, worker spawner, XPC listener and client.
    // Model-agnostic: it must never depend on RVLaya / Core ML.
    .target(name: "RVJudgePool", dependencies: ["RVDomain", "RVIPC", "RVIsolation"]),
    .target(name: "RVPresentation", dependencies: ["RVDomain", "RVTheme"], swiftSettings: memorySafe),
    .target(name: "RVTUI", dependencies: ["RVDomain", "RVTheme", "RVPresentation"], swiftSettings: memorySafe),
    .target(
        name: "RVWorkspaceTUI",
        dependencies: [
            "RVDomain",
            "RVIsolation",
            "RVTheme",
            .product(name: "SwiftTUICLI", package: "swift-tui"),
            .product(name: "SwiftTerm", package: "SwiftTerm"),
        ]
    ),
]

let coreProducts: [Product] = [
    .library(name: "RVDomain", targets: ["RVDomain"]),
    .library(name: "RVFileStore", targets: ["RVFileStore"]),
    .library(name: "RVUndo", targets: ["RVUndo"]),
    .library(name: "RVIsolationCore", targets: ["RVIsolationCore"]),
    .library(name: "RVSecrets", targets: ["RVSecrets"]),
    .library(name: "RVEgress", targets: ["RVEgress"]),
    .library(name: "RVIsolation", targets: ["RVIsolation"]),
    .library(name: "RVEngine", targets: ["RVEngine"]),
    .library(name: "RVPacks", targets: ["RVPacks"]),
    .library(name: "RVScan", targets: ["RVScan"]),
    .library(name: "RVPolicy", targets: ["RVPolicy"]),
    .library(name: "RVHooks", targets: ["RVHooks"]),
    .library(name: "RVLaya", targets: ["RVLaya"]),
    .library(name: "RVIPC", targets: ["RVIPC"]),
    .library(name: "RVXPC", targets: ["RVXPC"]),
    .library(name: "RVGlance", targets: ["RVGlance"]),
    .library(name: "RVPresentation", targets: ["RVPresentation"]),
    .library(name: "RVTheme", targets: ["RVTheme"]),
    .library(name: "RVTUI", targets: ["RVTUI"]),
    .library(name: "RVWorkspaceTUI", targets: ["RVWorkspaceTUI"]),
    .library(name: "RVHistory", targets: ["RVHistory"]),
    .library(name: "RVTerm", targets: ["RVTerm"]),
    .library(name: "RVAnalytics", targets: ["RVAnalytics"]),
    .library(name: "RVMCP", targets: ["RVMCP"]),
    .library(name: "RVJudgePool", targets: ["RVJudgePool"]),
]

let coreTestTargets: [Target] = [
    // Shared test laws (Comparable, …). No dependencies, no `import Testing`;
    // preflight test-target-isolation does not count it.
    .target(name: "RVTestLaws", path: "Tests/RVTestLaws"),
    .testTarget(name: "RVDomainTests", dependencies: ["RVDomain", "RVTestLaws"], swiftSettings: linuxBox),
    .testTarget(name: "RVFileStoreTests", dependencies: ["RVFileStore"]),
    .testTarget(name: "RVUndoTests", dependencies: ["RVUndo"]),
    .testTarget(name: "RVIsolationTests", dependencies: isolationTestDependencies),
    .testTarget(
        name: "RVEngineTests",
        dependencies: ["RVEngine", "RVTestLaws"],
        exclude: ["Fixtures"]
    ),
    .testTarget(name: "RVPacksTests", dependencies: ["RVPacks"]),
    .testTarget(
        name: "RVScanTests",
        dependencies: ["RVScan"],
        exclude: ["Fixtures"],
        linkerSettings: scanLinkerSettings
    ),
    .testTarget(name: "RVPolicyTests", dependencies: ["RVPolicy", "RVHistory", "RVTestLaws"]),
    .testTarget(
        name: "RVHooksTests",
        dependencies: ["RVHooks", "RVEngine"],
        exclude: ["Fixtures"]
    ),
    .testTarget(name: "RVLayaTests", dependencies: ["RVLaya"]),
    .testTarget(name: "RVJudgePoolTests", dependencies: ["RVJudgePool"]),
    .testTarget(name: "RVIPCTests", dependencies: ["RVIPC"]),
    .testTarget(name: "RVGlanceTests", dependencies: ["RVGlance", "RVIPC"]),
    .testTarget(name: "RVPresentationTests", dependencies: ["RVPresentation"]),
    .testTarget(name: "RVThemeTests", dependencies: ["RVTheme", "RVTestLaws"]),
    .testTarget(
        name: "RVTUITests",
        dependencies: ["RVTUI"],
        exclude: ["Fixtures"]
    ),
    .testTarget(
        name: "RVWorkspaceTUITests",
        dependencies: ["RVWorkspaceTUI", "RVIsolation", "RVTestLaws"]
    ),
    .testTarget(name: "RVHistoryTests", dependencies: ["RVHistory"], exclude: ["Fixtures"]),
    .testTarget(name: "RVTermTests", dependencies: ["RVTerm", "RVTestLaws"]),
    .testTarget(name: "RVAnalyticsTests", dependencies: ["RVAnalytics"]),
    .testTarget(name: "RVMCPTests", dependencies: mcpTestDependencies),
    .testTarget(
        name: "RVCorpusTests",
        dependencies: ["RVDomain", "RVEngine", "RVPacks", "RVTestLaws"],
        exclude: ["disk-rule-coverage.json"]
    ),
]

// P2 (OPE-261): RVService + rvd + RVServiceTests on the Linux graph.
// P3 (OPE-262): RVCLI + rv + RVCLITests return. XPC stays #if canImport(XPC).
// RVOperatorUI is SwiftUI/AppKit and ships only on macOS. The conditional
// lets stay above their single use: manifest evaluation is order-sensitive.
#if os(macOS)
let macOSOperatorUITargets: [Target] = [
    .target(
        name: "RVOperatorUI",
        dependencies: ["RVDomain", "RVIPC", "RVXPC"]
    ),
    .executableTarget(
        name: "rv-operator-ui",
        dependencies: ["RVOperatorUI"]
    ),
]
let macOSOperatorUIProducts: [Product] = [
    .library(name: "RVOperatorUI", targets: ["RVOperatorUI"]),
    .executable(name: "rv-operator-ui", targets: ["rv-operator-ui"]),
]
let macOSOperatorUITestTargets: [Target] = [
    .testTarget(name: "RVOperatorUITests", dependencies: ["RVOperatorUI", "RVIPC"]),
]
#else
let macOSOperatorUITargets: [Target] = []
let macOSOperatorUIProducts: [Product] = []
let macOSOperatorUITestTargets: [Target] = []
#endif

// The approvals custodian holds the macOS data-protection keychain item
// behind an authenticated XPC service. macOS-only: Linux keeps its 0600
// file store (honorsGrants=false) and has no custodian process.
#if os(macOS)
let macOSCustodianTargets: [Target] = [
    .target(
        name: "RVMCPCustodianCore",
        dependencies: ["RVMCP", "RVIPC", "RVIsolation", "RVDomain", "RVFileStore", "RVPolicy"]
    ),
    .executableTarget(
        name: "rv-mcp-custodian",
        dependencies: ["RVMCPCustodianCore"]
    ),
]
let macOSCustodianProducts: [Product] = [
    .library(name: "RVMCPCustodianCore", targets: ["RVMCPCustodianCore"]),
    .executable(name: "rv-mcp-custodian", targets: ["rv-mcp-custodian"]),
]
let macOSCustodianTestTargets: [Target] = [
    .testTarget(name: "RVMCPCustodianCoreTests", dependencies: ["RVMCPCustodianCore"]),
]
#else
let macOSCustodianTargets: [Target] = []
let macOSCustodianProducts: [Product] = []
let macOSCustodianTestTargets: [Target] = []
#endif
let serviceLibraryAndDaemon: [Target] = [
    .target(
        name: "RVService",
        dependencies: [
            "RVDomain", "RVEngine", "RVPacks", "RVPolicy", "RVHooks", "RVIPC", "RVHistory",
            "RVAnalytics", "RVIsolation", "RVIsolationCore", "RVSecrets", "RVFileStore", "RVLaya", "RVXPC", "RVJudgePool", "RVUndo",
            // K2: rvd words the unlock sheet's plain line (PlainTemplate)
            // from its own raw copy of the command. Display only.
            "RVGlance",
        ] + linuxSystem,
        swiftSettings: testOwnerPresence + memorySafe
    ),
    .executableTarget(
        name: "rvd",
        dependencies: ["RVService"]
    ),
    .executableTarget(
        name: "rv-workspace-host",
        dependencies: ["RVDomain", "RVIsolation", "RVIsolationCore", "RVEngine", "RVService"]
    ),
    .executableTarget(
        name: "rv-hook-local",
        dependencies: ["RVDomain", "RVService"]
    ),
] + macOSOperatorUITargets + macOSCustodianTargets
let serviceProducts: [Product] = [
    .library(name: "RVService", targets: ["RVService"]),
    .executable(name: "rvd", targets: ["rvd"]),
    .executable(name: "rv-workspace-host", targets: ["rv-workspace-host"]),
    .executable(name: "rv-hook-local", targets: ["rv-hook-local"]),
] + macOSOperatorUIProducts + macOSCustodianProducts
let serviceTestTargets: [Target] = [
    .testTarget(
        name: "RVServiceTests", dependencies: ["RVService", "RVAnalytics", "RVTestLaws"], exclude: ["Fixtures"], swiftSettings: testOwnerPresence),
] + macOSOperatorUITestTargets + macOSCustodianTestTargets

let cliTargets: [Target] = [
    .target(
        name: "RVCLI",
        dependencies: [
            "RVDomain", "RVEngine", "RVPolicy", "RVHooks", "RVIPC",
            "RVPresentation", "RVScan", "RVTheme", "RVTUI", "RVWorkspaceTUI", "RVService", "RVHistory", "RVTerm",
            "RVAnalytics", "RVIsolation", "RVIsolationCore", "RVSecrets", "RVEgress", "RVMCP", "RVFileStore", "RVXPC", "RVUndo", "RVPacks",
            .product(name: "ArgumentParser", package: "swift-argument-parser"),
        ],
        resources: [
            .embedInCode("Resources/launchd"),
            .embedInCode("Resources/systemd"),
            .embedInCode("Resources/skills"),
        ],
        swiftSettings: testOwnerPresence
    ),
    .executableTarget(
        name: "rv",
        dependencies: [
            "RVCLI",
            .product(name: "ArgumentParser", package: "swift-argument-parser"),
        ]
    ),
    .executableTarget(
        name: "rv-judge",
        dependencies: ["RVLaya", "RVJudgePool"]
    ),
]
let cliProducts: [Product] = [
    .library(name: "RVCLI", targets: ["RVCLI"]),
    .executable(name: "rv", targets: ["rv"]),
    .executable(name: "rv-judge", targets: ["rv-judge"]),
]
// The menu bar app (K1, Menu bar v5): SwiftUI and AppKit, macOS only.
// rv-menu talks to rvd over RVXPC's authenticated client (not RVCLI, which
// carries the write clients) and hands RVGlance a read-only wire; nothing
// in it changes policy. It answers one thing (K2): a stop's allow-once code,
// over the operator-UI channel, after Touch ID.
#if os(macOS)
let macOSMenuTargets: [Target] = [
    .target(name: "RVGlanceUI", dependencies: ["RVGlance", "RVDomain"]),
    // K2: RVOperatorUI for its fresh-LAContext authenticator; the unlock
    // review itself is RVGlance's (Linux-tested) and RVXPC's UI client.
    .executableTarget(
        name: "rv-menu",
        dependencies: ["RVGlanceUI", "RVGlance", "RVXPC", "RVIPC", "RVPolicy", "RVDomain", "RVOperatorUI"]),
]
let macOSMenuProducts: [Product] = [
    .library(name: "RVGlanceUI", targets: ["RVGlanceUI"]),
    .executable(name: "rv-menu", targets: ["rv-menu"]),
]
let macOSMenuTestTargets: [Target] = [
    .testTarget(name: "RVGlanceUITests", dependencies: ["RVGlanceUI", "RVGlance"]),
]
#else
let macOSMenuTargets: [Target] = []
let macOSMenuProducts: [Product] = []
let macOSMenuTestTargets: [Target] = []
#endif

let cliTestTargets: [Target] = [
    .testTarget(
        name: "RVCLITests",
        dependencies: cliTestDependencies,
        swiftSettings: testOwnerPresence,
        linkerSettings: scanLinkerSettings
    ),
]

// libFuzzer harnesses (docs/fuzzing.md). Only in the graph when RV_FUZZ=1,
// so the default build never sees targets without a `main`. Library
// parsing keeps Swift from emitting one; `-sanitize=fuzzer` supplies it.
let fuzzHarness: [SwiftSetting] = [.unsafeFlags(["-parse-as-library"])]
let fuzzTargets: [Target] = Context.environment["RV_FUZZ"] == "1" ? [
    .executableTarget(
        name: "rv-fuzz-gateway-request", dependencies: ["RVSecrets"], path: "Fuzz/GatewayRequest",
        exclude: ["http.dict", "seeds"], swiftSettings: fuzzHarness),
    .executableTarget(
        name: "rv-fuzz-tls-client-hello", dependencies: ["RVEgress"], path: "Fuzz/TLSClientHello",
        exclude: ["seeds"], swiftSettings: fuzzHarness),
    .executableTarget(
        name: "rv-fuzz-normalize", dependencies: ["RVDomain", "RVEngine", "RVPacks"], path: "Fuzz/Normalize",
        exclude: ["shell.dict"], swiftSettings: fuzzHarness),
    .executableTarget(
        name: "rv-fuzz-shell-parse", dependencies: ["RVDomain"], path: "Fuzz/ShellParse",
        exclude: ["seeds"], swiftSettings: fuzzHarness),
    .executableTarget(
        name: "rv-fuzz-mcp-json", dependencies: ["RVMCP"], path: "Fuzz/MCPJSON",
        exclude: ["json.dict", "seeds"], swiftSettings: fuzzHarness),
    .executableTarget(
        name: "rv-fuzz-secret-rewrite", dependencies: ["RVSecrets"], path: "Fuzz/SecretRewrite",
        exclude: ["rewrite.dict", "seeds"], swiftSettings: fuzzHarness),
    .executableTarget(
        name: "rv-fuzz-procfs", dependencies: ["RVIsolationCore"], path: "Fuzz/ProcFS",
        exclude: ["procfs.dict", "seeds"], swiftSettings: fuzzHarness),
] : []

// The approvals custodian on Linux: a key daemon under its own system
// account and a root helper that checks the owner's password with PAM
// (docs/security/mcp-linux-custodian.md). Its decisions live in RVMCP.
#if os(Linux)
let linuxCustodianTargets: [Target] = [
    .target(name: "CRVPAM"),
    .executableTarget(
        name: "rv-mcp-custodian",
        dependencies: ["RVMCP", "CRVPAM"],
        path: "Sources/rv-mcp-custodian-linux"
    ),
]
let linuxCustodianProducts: [Product] = [
    .executable(name: "rv-mcp-custodian", targets: ["rv-mcp-custodian"])
]
// The box VM's holder. On macOS Packages/rv-microvm compiles the same
// sources with Containerization behind them; that package needs macOS, so
// on Linux they build here, and Firecracker will stand behind them.
let boxHostTargets: [Target] = [
    .target(
        name: "RVMicroVMCore",
        path: "Packages/rv-microvm/Sources/RVMicroVMCore",
        exclude: [
            "MacVMChannel.swift", "MacVMHost.swift", "MacVMImage.swift", "MacVMProtocol.swift", "MacVMRuns.swift",
            "MacVMSession.swift",
        ]
    ),
    // Never RVIsolation too: RVMicroVMCore holds the same types under its
    // own module.
    .target(name: "RVBoxHost", dependencies: ["RVMicroVMCore", "CRVLinux"]),
    // Firecracker behind the holder.
    .target(
        name: "RVFirecracker",
        dependencies: ["RVBoxHost", "RVMicroVMCore", .product(name: "Crypto", package: "swift-crypto")],
        swiftSettings: memorySafe
    ),
    // The same command line as the Mac's (Packages/rv-microvm).
    .executableTarget(
        name: "rv-microvm",
        dependencies: [
            "RVFirecracker", "RVBoxHost", "RVMicroVMCore",
            .product(name: "ArgumentParser", package: "swift-argument-parser"),
        ]
    ),
]
let boxHostProducts: [Product] = [
    .executable(name: "rv-microvm", targets: ["rv-microvm"])
]
// The channel is tested against the holder's sockets, the machine against the
// guest plan's device names, and the limits through the real helper.
let firecrackerTestDependencies: [Target.Dependency] = [
    "RVFirecracker", "RVBoxHost", "RVMicroVMCore", "RVTestLaws", "rv-isolation-exec",
    .product(name: "Crypto", package: "swift-crypto"),
]
let boxHostTestTargets: [Target] = [
    .testTarget(name: "RVBoxHostTests", dependencies: ["RVBoxHost", "RVMicroVMCore"]),
    .testTarget(name: "RVFirecrackerTests", dependencies: firecrackerTestDependencies),
]
let boxHostFuzzTargets: [Target] = Context.environment["RV_FUZZ"] == "1" ? [
    .executableTarget(
        name: "rv-fuzz-guest-frames", dependencies: ["RVFirecracker"], path: "Fuzz/GuestFrames",
        exclude: ["seeds"], swiftSettings: fuzzHarness),
    .executableTarget(
        name: "rv-fuzz-folder-share", dependencies: ["RVFirecracker"], path: "Fuzz/FolderShare",
        exclude: ["seeds"], swiftSettings: fuzzHarness),
] : []
#else
let boxHostTargets: [Target] = []
let boxHostProducts: [Product] = []
let boxHostTestTargets: [Target] = []
let boxHostFuzzTargets: [Target] = []
let linuxCustodianTargets: [Target] = []
let linuxCustodianProducts: [Product] = []
#endif

let package = Package(
    name: "rv",
    platforms: [
        .macOS(.v15),
    ],
    products: coreProducts + isolationExecProducts + terminalProbeProducts + serviceProducts + cliProducts
        + linuxCustodianProducts + boxHostProducts + macOSMenuProducts,
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser", from: "1.7.0"),
        // Fork of 0.14.0 with RV's small public bracketed-paste hook (View.onPaste).
        .package(url: "https://github.com/christopherkarani/swift-tui.git", exact: "0.14.0-rv1"),
        .package(url: "https://github.com/migueldeicaza/SwiftTerm", exact: "1.19.0"),
        // SwiftTUI requires 1.6.0 or newer. 1.7.0 emits Swift 6.4 borrow
        // runtime calls unavailable on the macOS 26 release runner.
        .package(url: "https://github.com/apple/swift-collections.git", exact: "1.6.0"),
    ] + extraPackageDependencies,
    targets: linuxSystemTargets + coreLibraryTargets + isolationExecTargets + terminalProbeTargets + serviceLibraryAndDaemon + cliTargets
        + linuxCustodianTargets + boxHostTargets + boxHostTestTargets + coreTestTargets + serviceTestTargets + cliTestTargets + fuzzTargets
        + boxHostFuzzTargets + macOSMenuTargets + macOSMenuTestTargets,
    swiftLanguageModes: [.v6]
)

// Every Swift target builds warning-free on macOS and Linux: a warning (a
// deprecated call, an unused result, a dead branch, a needless `await`)
// fails the build. A deliberate exception is a `@diagnose` attribute on the
// one declaration that needs it, naming the diagnostic group and a reason:
//
//     @diagnose(DeprecatedDeclaration, as: warning, reason: "no replacement before macOS 26")
//
// Never a module-wide flag. Group names are in the bracket the compiler
// prints after each warning, e.g. [#DeprecatedDeclaration].
//
// Every file in this package imports the modules it uses (SE-0444,
// MemberImportVisibility). Packages/ has its own manifests.
// Without it, a file compiles only because some other file in the module
// imported what it needs, and moving or deleting that file breaks the build
// somewhere unrelated.
for target in package.targets where [.regular, .executable, .test].contains(target.type) {
    target.swiftSettings = (target.swiftSettings ?? []) + [
        .treatAllWarnings(as: .error),
        .enableUpcomingFeature("MemberImportVisibility"),
    ]
}

// CI's Linux tests (pr.yml, and the mutation jobs that share its build) set
// RV_OPTIMIZE_DECISIONS=1: the corpus suites judge tens of thousands of
// commands, and unoptimized that was most of the job. Debug builds only,
// `assert` still checked. The modules are the ones a verdict runs through.
if Context.environment["RV_OPTIMIZE_DECISIONS"] == "1" {
    let decisions: Set<String> = ["RVDomain", "RVEngine", "RVPacks", "RVScan", "RVPolicy", "RVHooks", "RVService"]
    for target in package.targets where decisions.contains(target.name) {
        target.swiftSettings = (target.swiftSettings ?? []) + [
            .unsafeFlags(["-O", "-assert-config", "Debug"], .when(configuration: .debug)),
        ]
    }
}

// CI's pull request runs split the Linux tests over several runners (pr.yml):
// RV_TEST_SHARD keeps one shard's test targets, so `swift build --build-tests`
// compiles and links only those. Programs are never dropped: the suites run
// them. `rest` is every test target no other shard names, so a new one is
// always in exactly one shard. Unset, or `all`, keeps them all (main's run).
let testShards: [String: Set<String>] = [
    "service": ["RVServiceTests"],
    "cli": ["RVCLITests"],
    "isolation": ["RVIsolationTests", "RVMCPTests"],
]
if let shard = Context.environment["RV_TEST_SHARD"], !shard.isEmpty, shard != "all" {
    let named = testShards.values.reduce(into: Set<String>()) { $0.formUnion($1) }
    package.targets.removeAll { target in
        guard target.type == .test else { return false }
        if shard == "rest" { return named.contains(target.name) }
        guard let kept = testShards[shard] else { fatalError("RV_TEST_SHARD=\(shard) is not a shard") }
        return !kept.contains(target.name)
    }
}
