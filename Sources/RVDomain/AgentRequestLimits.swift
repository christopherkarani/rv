/// Upper bound for a process-request command, in UTF-8 bytes.
/// Must stay equal to `commandByteCap` in RVEngine (asserted there).
package enum AgentRequestLimits {
    package static let maxCommandUTF8Count = 65_536
}
