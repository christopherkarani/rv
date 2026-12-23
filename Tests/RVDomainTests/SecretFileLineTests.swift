import Testing
@testable import RVDomain

/// What counts as a secret on a line of a `.env`, `.npmrc` or `credentials`.
@Suite("Secret file lines")
struct SecretFileLineTests {
    @Test(arguments: [
        ("STRIPE_KEY=sk_fake_4eC39HqLyjWDarjtT1zdp7dc", "sk_fake_4eC39HqLyjWDarjtT1zdp7dc"),
        ("export API_TOKEN=\"abc 123\" # prod", "abc 123"),
        ("DB_PASSWORD=hunter2", "hunter2"),
        ("REDIS_AUTH=hunter2x", "hunter2x"), ("DB_PW=hunter2x", "hunter2x"), ("BASIC=me:pw", "me:pw"),
        ("ADMIN_LOGIN=root:toor", "root:toor"), ("OPENAI_KEY=abc", "abc"),
        ("PASSWORD: correct horse battery", "correct horse battery"),
        ("DATABASE_URL=postgres://app:pw@db/prod", "postgres://app:pw@db/prod"),
        ("//registry.npmjs.org/:_authToken=npm_abcdefghijklmnop", "npm_abcdefghijklmnop"),
        ("aws_secret_access_key = wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY", "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY"),
        ("  \"apiKey\": \"zz-91-XyQ\",", "zz-91-XyQ"),
        ("# OLD_KEY=sk_fake_9s8d7f6g5h4j3k2l1", "sk_fake_9s8d7f6g5h4j3k2l1"),
        ("SENTRY=a8f5f167f44f4964e6c998dee827110c", "a8f5f167f44f4964e6c998dee827110c"),
        ("machine api.github.com login me password ghp_1234567890abcdefghij", "ghp_1234567890abcdefghij"),
        ("MIIEpAIBAAKCAQEA3Tz2mr7SZiAMfQyuvBjM9Oi", "MIIEpAIBAAKCAQEA3Tz2mr7SZiAMfQyuvBjM9Oi"),
    ])
    func aSecretIsFound(line: String, value: String) {
        #expect(SecretFileLine.values(in: line) == [value])
    }

    /// Nothing here is worth a stop.
    @Test(arguments: [
        "", "   ", "# Copy this to .env", "PORT=3000", "NODE_ENV=development", "APP_URL=http://localhost:3000",
        "DEBUG=true", "API_KEY=", "NPM_TOKEN=${NPM_TOKEN}", "TOKEN=$CI_TOKEN", "KEY=op://vault/item/key",
        "STRIPE_KEY=your-key-here", "PASSWORD=changeme", "SECRET=<secret>", "SESSION_DRIVER=file", "TOKEN_TTL=3600",
        "TOKEN=xxxxxxxxxxxxxxxx", "registry=https://registry.npmjs.org/", "[default]", "region = eu-west-1",
        "-----BEGIN OPENSSH PRIVATE KEY-----", "LOG_LEVEL=info", "LOGIN_URL=/login", "ENABLE_LOGIN=true",
    ])
    func aSettingIsNone(line: String) {
        #expect(SecretFileLine.values(in: line) == [])
    }

    @Test func aPieceOfAValueShowsIt() {
        let values = ["sk_fake_4eC39HqLyjWDarjtT1zdp7dc"]
        #expect(SecretFileLine.shows(values, in: "./.env:3:STRIPE_KEY=sk_fake_4eC39HqLyjWDarjtT1zdp7dc"))
        #expect(SecretFileLine.shows(values, in: "4eC39HqLyjWDarjtT1zdp7dc"))
        #expect(SecretFileLine.shows(values, in: "STRIPE_KEY") == false)
        #expect(SecretFileLine.shows(values, in: ".env:3") == false)
        #expect(SecretFileLine.shows([], in: "PORT=3000") == false)
    }
}

@Suite("Unnamed secret read")
struct UnnamedSecretReadTests {
    @Test(arguments: [".env", "packages/api/.env.local", "~/.aws/credentials", "a, b.env"])
    func theReasonCarriesTheFile(file: String) throws {
        let read = try #require(UnnamedSecretRead(reason: UnnamedSecretRead(file: file).reason))
        #expect(read.file == file)
    }

    @Test func theNameIsTheLastPart() {
        #expect(UnnamedSecretRead(file: "packages/api/.env.local").name == ".env.local")
    }

    @Test(arguments: ["", "Access to a sensitive path is not allowed.", "Prints the secrets in", "Prints the secrets in .env"])
    func anotherStopIsNone(reason: String) {
        #expect(UnnamedSecretRead(reason: reason) == nil)
    }
}
