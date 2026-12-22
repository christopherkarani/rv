/// `"\(error)"` prints `message`, never the case name.
extension MCPLaunchError: CustomStringConvertible {
    public var description: String { message }
}
