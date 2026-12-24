import Foundation
import Testing
@testable import RVIsolation
@testable import RVSecrets

/// gh in the box: the request-head rewrite rv-microvm runs on the Mac end
/// of the guest's gh socket. Only api.github.com goes on, with the
/// gateway's route in front of the path; anything unclear is refused.
@Suite("gh in the box: relay rewrite")
struct BoxGitHubRelayTests {
    static func text(_ head: BoxGitHubRelay.Head) -> String? {
        switch head {
        case .forward(let bytes): String(decoding: bytes, as: UTF8.self)
        case .refuse(let bytes): String(decoding: bytes, as: UTF8.self)
        case .incomplete: nil
        }
    }

    static func rewrite(_ text: String) -> BoxGitHubRelay.Head { BoxGitHubRelay.rewrite(Array(text.utf8)) }

    @Test func aRESTReadGetsTheGatewayRouteAndKeepsEverythingElse() {
        let head = "GET /repos/chris/rv/pulls?state=open HTTP/1.1\r\nHost: api.github.com\r\n"
            + "Authorization: token rvph_x\r\nConnection: close\r\n\r\n"
        guard case .forward(let bytes) = Self.rewrite(head) else {
            Issue.record("expected the request to go on")
            return
        }
        #expect(String(decoding: bytes, as: UTF8.self) == "GET /s/RV_GH_GITHUB/repos/chris/rv/pulls?state=open HTTP/1.1\r\n"
            + "Host: api.github.com\r\nAuthorization: token rvph_x\r\nConnection: close\r\n\r\n")
    }

    @Test func bodyBytesThatCameWithTheHeadGoOnUntouched() {
        let body = #"{"query":"query { viewer { login } }"}"#
        let head = "POST /graphql HTTP/1.1\r\nHost: api.github.com:443\r\nContent-Length: \(body.utf8.count)\r\n\r\n" + body
        let forwarded = Self.text(Self.rewrite(head))
        #expect(forwarded?.hasPrefix("POST /s/RV_GH_GITHUB/graphql HTTP/1.1\r\n") == true)
        #expect(forwarded?.hasSuffix("\r\n\r\n" + body) == true)
    }

    @Test func anUnfinishedHeadWaitsAndAnOversizedOneIsRefused() {
        #expect(Self.rewrite("GET /user HTTP/1.1\r\nHost: api.git") == .incomplete)
        #expect(BoxGitHubRelay.rewrite([]) == .incomplete)
        let huge = "GET /user HTTP/1.1\r\nX-Pad: " + String(repeating: "a", count: BoxGitHubRelay.maximumHeadBytes)
        #expect(Self.text(Self.rewrite(huge))?.hasPrefix("HTTP/1.1 431 ") == true)
    }

    @Test(arguments: [
        "objects.githubusercontent.com", "github.com", "uploads.github.com", "api.github.com.evil.test",
        "API.GITHUB.COM.", "127.0.0.1:8080",
    ])
    func otherHostsAreNotPassedOn(_ host: String) {
        let answer = Self.text(Self.rewrite("GET /x HTTP/1.1\r\nHost: \(host)\r\n\r\n")) ?? ""
        #expect(answer.hasPrefix("HTTP/1.1 4"), "\(host): \(answer)")
        #expect(answer.contains("Connection: close"))
    }

    @Test func theRedirectHostIsNamedInTheAnswer() {
        let answer = Self.text(Self.rewrite("GET /x HTTP/1.1\r\nHost: objects.githubusercontent.com\r\n\r\n")) ?? ""
        #expect(answer.hasPrefix("HTTP/1.1 421 "))
        #expect(answer.contains("api.github.com only, not objects.githubusercontent.com"))
    }

    @Test(arguments: [
        // No Host, two Hosts, a folded line that could hide one.
        "GET /x HTTP/1.1\r\nAccept: */*\r\n\r\n",
        "GET /x HTTP/1.1\r\nHost: api.github.com\r\nhost: evil.test\r\n\r\n",
        "GET /x HTTP/1.1\r\nHost: api.github.com\r\n Host: evil.test\r\n\r\n",
        "GET /x HTTP/1.1\r\nHost: api.github.com\r\nNoColon\r\n\r\n",
        // Request lines this reader does not take.
        "GET https://api.github.com/x HTTP/1.1\r\nHost: api.github.com\r\n\r\n",
        "CONNECT api.github.com:443 HTTP/1.1\r\nHost: api.github.com\r\n\r\n",
        "GET  /x HTTP/1.1\r\nHost: api.github.com\r\n\r\n",
        "get /x HTTP/1.1\r\nHost: api.github.com\r\n\r\n",
        "GET /x HTTP/2\r\nHost: api.github.com\r\n\r\n",
        "GET /x\tHTTP/1.1\r\nHost: api.github.com\r\n\r\n",
        "GET /x HTTP/1.1\r\nHost: api.github.com evil\r\n\r\n",
    ])
    func unclearRequestsAreRefused(_ head: String) {
        let answer = Self.text(Self.rewrite(head)) ?? ""
        #expect(answer.hasPrefix("HTTP/1.1 4"), "\(head.debugDescription): \(answer)")
    }

    @Test func theRefusalIsAWholeHTTPResponse() {
        let answer = BoxGitHubRelay.response(421, "Misdirected Request", "rv: no")
        let text = String(decoding: answer, as: UTF8.self)
        #expect(text == "HTTP/1.1 421 Misdirected Request\r\nContent-Type: text/plain; charset=utf-8\r\n"
            + "Content-Length: 7\r\nConnection: close\r\n\r\nrv: no\n")
    }
}
