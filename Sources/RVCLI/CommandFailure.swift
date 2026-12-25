struct CommandFailure: Error, Equatable, ExpressibleByStringInterpolation {
    let message: String
    /// 1, or `ConfigChangeRefusal.exitCode` when the change was refused at the write.
    var exitCode: Int32 = 1
    /// The owner was asked and said no; false for every other failure.
    var ownerDeclined = false

    init(_ message: String, exitCode: Int32 = 1, ownerDeclined: Bool = false) {
        self.message = message
        self.exitCode = exitCode
        self.ownerDeclined = ownerDeclined
    }

    init(stringLiteral value: String) {
        message = value
    }
}
