import Testing
import RVDomain

/// The second check on a redacted command: what may still hold a key is
/// flagged (and dropped by the caller); a placeholder and ordinary text
/// are not.
struct SecretResidueTests {
    @Test(arguments: [
        "deploy --value Q7xk29LmP0aZr8TbYw3N",
        "deploy f9a1c3e5b7d9f1a3c5e7b9d1f3a5c7e9",
        "curl -d 'password=hunter2' https://x.example",
        #"curl -d '{"apiKey":"abcd1234"}' https://x.example"#,
        "export CLIENT_SECRET=whatever1",
        "echo dGhpcyBpcyBhIHRlc3Qgc3RyaW5nIGJhc2U2NCBibG9iIQ== | base64 -d",
        "cat <<EOF\n-----BEGIN RSA PRIVATE KEY-----\nEOF",
    ])
    func flagsWhatMayStillBeAKey(_ command: String) {
        #expect(SecretResidue.mayHoldSecret(command))
    }

    @Test(arguments: [
        "deploy --api-key [redacted] --env prod",
        "export CLIENT_SECRET=[redacted]",
        #"curl -d '{"apiKey":"[redacted]"}' https://x.example"#,
        "git checkout 3f2c9a1b7d4e5f60718293a4b5c6d7e8f9012345",
        "docker pull app@sha256:9b2f4c1e0d3a5b6c7d8e9f00112233445566778899aabbccddeeff0011223344",
        "swift test --filter ServiceRuntimeAnalyticsTests",
        "rv log 123e4567-e89b-12d3-a456-426614174000",
        "llm --max-tokens 2048 prompt",
        "docker login --password-stdin -u bob",
        "cd ~/CodingProjects/rv && git status --short",
    ])
    func leavesPlaceholdersAndOrdinaryText(_ command: String) {
        #expect(SecretResidue.mayHoldSecret(command) == false)
    }
}
