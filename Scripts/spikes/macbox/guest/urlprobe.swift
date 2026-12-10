// guest/urlprobe.swift — what Apple's URL loading does in the guest (spike S1).
//   urlprobe URL                 the default session: system proxy settings only
//   urlprobe URL HOST PORT       a session told to use that proxy
// Prints the network path Apple's stack sees, then the HTTP status or the error.
import Foundation
import Network

let arguments = CommandLine.arguments
guard arguments.count == 2 || arguments.count == 4, let url = URL(string: arguments[1]) else {
    print("usage: urlprobe URL [PROXYHOST PROXYPORT]")
    exit(2)
}

let pathSeen = DispatchSemaphore(value: 0)
let monitor = NWPathMonitor()
monitor.pathUpdateHandler = { path in
    let names = path.availableInterfaces.map { $0.name }.joined(separator: ",")
    print("path=\(path.status) interfaces=[\(names)] expensive=\(path.isExpensive)")
    pathSeen.signal()
}
monitor.start(queue: DispatchQueue(label: "path"))
_ = pathSeen.wait(timeout: .now() + 5)
monitor.cancel()

let configuration = URLSessionConfiguration.ephemeral
configuration.timeoutIntervalForRequest = 25
configuration.timeoutIntervalForResource = 40
configuration.waitsForConnectivity = false
if arguments.count == 4, let port = Int(arguments[3]) {
    configuration.connectionProxyDictionary = [
        "HTTPEnable": 1, "HTTPProxy": arguments[2], "HTTPPort": port,
        "HTTPSEnable": 1, "HTTPSProxy": arguments[2], "HTTPSPort": port,
    ]
}
let done = DispatchSemaphore(value: 0)
var status = 1
URLSession(configuration: configuration).dataTask(with: url) { _, response, error in
    if let http = response as? HTTPURLResponse {
        print("http=\(http.statusCode)")
        status = (200..<400).contains(http.statusCode) ? 0 : 1
    } else {
        let failure = error as NSError?
        print("error=\(failure?.domain ?? "?")/\(failure?.code ?? 0) \(failure?.localizedDescription ?? "no response")")
    }
    done.signal()
}.resume()
_ = done.wait(timeout: .now() + 45)
exit(Int32(status))
