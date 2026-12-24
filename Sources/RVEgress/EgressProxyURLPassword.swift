extension EgressProxyCredential {
    /// The fixed password beside the token in a proxy URL; it carries no
    /// secret. git and pip send Basic proxy auth only for a username with a
    /// password (and prompt otherwise); the proxy reads the username.
    public static let urlPassword = "rv"
}
