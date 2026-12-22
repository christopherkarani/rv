import RVDomain
import Testing

@Suite("which pushes rewrite a shared branch")
struct SharedBranchPushTests {
    private func push(_ spec: String?, _ force: GitPushForce = .force) -> GitAction { .push(remote: "origin", refspec: spec, force: force) }

    @Test(arguments: ["main", "master", "feature:main", "+HEAD:refs/heads/main", "refs/heads/master", "*", "$BRANCH", "+refs/heads/*:refs/heads/*"])
    func rewrites(_ spec: String) { #expect(push(spec).rewritesSharedBranch(currentBranch: "feature")) }

    @Test(arguments: ["feature", "main:feature", "HEAD", "@", "refs/heads/feature"])
    func spares(_ spec: String) { #expect(push(spec).rewritesSharedBranch(currentBranch: "feature") == false) }

    @Test func theCurrentBranchCounts_andNotKnowingItIsYes() {
        #expect(push(nil).rewritesSharedBranch(currentBranch: "main"))
        #expect(push(nil).rewritesSharedBranch(currentBranch: nil))
        #expect(push("HEAD").rewritesSharedBranch(currentBranch: "main"))
        #expect(push("main", .none).rewritesSharedBranch(currentBranch: "main") == false)
        #expect(push("+main", .none).rewritesSharedBranch(currentBranch: "feature"))
        #expect(GitAction.pushUnparsed(args: []).rewritesSharedBranch(currentBranch: "feature"))
    }
}
