import Testing

@testable import RVDomain

/// Plan 4.5, review round 2: an upload is counted by registrable domain
/// (or address block), and every unknown site together has a budget too.
@Suite("Upload meter counts sites, not host names")
struct UploadSiteTests {
    @Test(arguments: [
        ("a.paste.example", "paste.example"),
        ("PASTE.example.", "paste.example"),
        ("x.y.bucket.co.uk", "bucket.co.uk"),
        ("co.uk", "co.uk"),
        ("localhost", "localhost"),
        ("203.0.113.9", "203.0.113.0/24"),
        ("203.0.113.200", "203.0.113.0/24"),
        ("[2001:db8::1]", "[ipv6]"),
        ("2001:db8:ffff::2", "[ipv6]"),
    ])
    func sites(_ host: String, _ site: String) {
        #expect(UploadSite.of(host) == site)
    }

    @Test func subdomainsAndNeighbouringAddressesShareOneCount() {
        var meter = UnknownHostUploadMeter(threshold: 1000, budget: 1_000_000)
        #expect(meter.record(host: "a.paste.example", bytes: 600) == .counting(total: 600))
        #expect(meter.record(host: "b.paste.example", bytes: 600) == .askNow(total: 1200))
        #expect(meter.record(host: "c.paste.example", bytes: 1) == .awaitingAnswer)
        #expect(meter.record(host: "198.51.100.1", bytes: 600) == .counting(total: 600))
        #expect(meter.record(host: "198.51.100.2", bytes: 600) == .askNow(total: 1200))
        meter.answer(.allowed, for: "z.paste.example")
        #expect(meter.record(host: "d.paste.example", bytes: 5_000) == .allowed)
    }

    @Test func manySmallSitesAskOnceAboutNewHosts() {
        var meter = UnknownHostUploadMeter(threshold: 1000, budget: 2500)
        #expect(meter.budget == 2500)
        #expect(meter.record(host: "one.example", bytes: 900) == .counting(total: 900))
        #expect(meter.record(host: "two.example", bytes: 900) == .counting(total: 900))
        #expect(meter.record(host: "three.example", bytes: 900) == .askAllNow(total: 2700))
        #expect(UnknownHostUploadMeter.askKey(host: "three.example", event: .askAllNow(total: 2700)) == "*")
        #expect(meter.record(host: "four.example", bytes: 1) == .awaitingAnswer)
        #expect(meter.pendingKey(host: "four.example") == UnknownHostUploadMeter.allSites)
        // Yes: only the per-site asks are left.
        meter.answer(.allowed, for: UnknownHostUploadMeter.allSites)
        #expect(meter.record(host: "four.example", bytes: 900) == .counting(total: 900))
        #expect(meter.record(host: "four.example", bytes: 200) == .askNow(total: 1100))
        // No: every site not already allowed is refused.
        var refusing = UnknownHostUploadMeter(threshold: 1000, budget: 100)
        #expect(refusing.record(host: "one.example", bytes: 200) == .askAllNow(total: 200))
        refusing.answer(.allowed, for: "kept.example")
        refusing.answer(.refused, for: UnknownHostUploadMeter.allSites)
        #expect(refusing.record(host: "two.example", bytes: 1) == .refused)
        #expect(refusing.record(host: "kept.example", bytes: 1) == .allowed)
        #expect(UnknownHostUploadMeter().budget == 4 * UnknownHostUploadMeter.threshold)
    }

    @Test func onlyTheGoogleAPIsAgentsNeedAreKnown() {
        #expect(KnownDeveloperHosts.contains("generativelanguage.googleapis.com"))
        #expect(KnownDeveloperHosts.contains("oauth2.googleapis.com"))
        #expect(KnownDeveloperHosts.contains("storage.googleapis.com") == false)
        #expect(KnownDeveloperHosts.contains("googleapis.com") == false)
        var meter = UnknownHostUploadMeter(threshold: 10)
        #expect(meter.record(host: "storage.googleapis.com", bytes: 11) == .askNow(total: 11))
    }
}
