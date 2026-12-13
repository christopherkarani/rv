#if os(macOS)
import Darwin
import Dispatch
import Foundation
import Synchronization

/// Compiles a Seatbelt profile with libsandbox before launch, so a profile
/// `sandbox-exec` would refuse is reported with its reason.
extension MCPSandbox {
    private typealias CompileProfile = @convention(c) (
        UnsafePointer<CChar>, UnsafeMutableRawPointer?, UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>
    ) -> UnsafeMutableRawPointer?
    private typealias FreeProfile = @convention(c) (UnsafeMutableRawPointer) -> Void

    /// Two C function pointers, set once when libsandbox is loaded and never
    /// changed; `@convention(c)` types are not Sendable only because the
    /// compiler cannot see that. Each call gets its own buffers.
    // unsafe: @safe because the raw function pointers are private and only called through
    // `errorCompiling`, which passes a live C string and frees what the compiler returns once.
    @safe private struct ProfileCompiler: @unchecked Sendable {
        private let compile: CompileProfile
        private let free: FreeProfile

        init(compile: CompileProfile, free: FreeProfile) {
            // unsafe: stores the two C function pointers; they are only called through errorCompiling.
            unsafe self.compile = compile
            unsafe self.free = free
        }

        /// Nil when `profile` compiles, else the compiler's first error line.
        func errorCompiling(_ profile: String) -> String? {
            var error: UnsafeMutablePointer<CChar>?
            if let compiled = profile.withCString({ unsafe compile($0, nil, &error) }) {  // unsafe: dlopen, dlsym get String arguments as C strings that live for the call; `&` passes pointers to locals (`error`) that outlive the call; C strings are copied into a String at once; memory the C call malloc'd is freed once, after the copy.
                unsafe free(compiled)
                return nil
            }
            guard let error = unsafe error else { return "the profile did not compile" }
            defer { unsafe Darwin.free(error) }
            let text = unsafe String(cString: error)
            let line = text.split(separator: "\n").first.map(String.init) ?? ""
            return line.isEmpty ? "the profile did not compile" : MCPDisplayedText.field(line)
        }
    }

    /// libsandbox's compiler, the one `sandbox-exec -p` runs. Nil when the
    /// symbols are missing; launch then reports what sandbox-exec prints.
    private static let profileCompiler: ProfileCompiler? = {
        guard let library = unsafe dlopen("/usr/lib/libsandbox.1.dylib", RTLD_NOW),
            let compile = unsafe dlsym(library, "sandbox_compile_string"),
            let free = unsafe dlsym(library, "sandbox_free_profile")
        else { return nil }
        return unsafe ProfileCompiler(
            compile: unsafeBitCast(compile, to: CompileProfile.self), free: unsafeBitCast(free, to: FreeProfile.self))
    }()

    /// The largest profile rv compiles. libsandbox's limit is on filter
    /// count, not bytes: measured on macOS 27 it refuses about 2700 deny
    /// rules (~5400 filters) as "profile too large", cleanly, on both the
    /// compile thread and under `sandbox-exec -p`, and the stack it recurses
    /// on grows with that count. Dense short filters reach the limit at fewer
    /// bytes than long ones, so the byte cap is set for the densest shape: at
    /// 288 KiB such a profile is ~2050 rules with a ~1.9 MiB peak stack — over
    /// 4x inside the 8 MB stack `sandbox-exec -p` recompiles on in the child,
    /// ~8x inside `profileCompileStackBytes` — and compiles in about 0.7 s.
    /// The cap is 304 KiB (~2160 such rules, still ~20% under the limit and
    /// about 2 MiB of stack) so a letter-heavy home, which fills about 296 KB
    /// now that both judge Core ML caches are denied (few, long filters, a
    /// far smaller peak), still compiles; an everyday profile is about 24 KB.
    static let maximumProfileBytes = 304 * 1024

    /// The compile's own stack. A 128 KB profile of distinct filters
    /// overflowed a 512 KiB thread (SIGBUS in `expand_logical_conditions`),
    /// the stack `rv mcp serve` and Swift Testing run synchronous code on.
    static let profileCompileStackBytes = 16 << 20

    /// How long a compile may take before the profile is refused. Round 12
    /// measured a profile shape that compiled for over 20 minutes.
    static let profileCompileSeconds = 60

    /// Each compile's answer, by its key, until the caller takes it. A
    /// compile that outlived its caller (and so refused its server) leaves
    /// its one entry behind.
    private static let compileOutcomes = Mutex<[UUID: String?]>([:])

    /// The compiler's first error line for `profile`, or nil when it
    /// compiles. Nothing is applied or launched. It runs on a thread of its
    /// own with `profileCompileStackBytes`, never on the caller's stack, and
    /// a profile over `maximumProfileBytes` or a compile that does not
    /// return in `profileCompileSeconds` is an error.
    static func profileCompileError(_ profile: String) -> String? {
        let size = profile.utf8.count
        if size > maximumProfileBytes {
            return "the profile is \(size) bytes, more than the \(maximumProfileBytes) rv compiles"
        }
        guard let compiler = profileCompiler else { return nil }
        let key = UUID()
        let done = DispatchSemaphore(value: 0)
        let thread = Thread {
            let error = compiler.errorCompiling(profile)
            compileOutcomes.withLock { _ = $0.updateValue(error, forKey: key) }
            done.signal()
        }
        thread.stackSize = profileCompileStackBytes
        thread.start()
        guard done.wait(timeout: .now() + .seconds(profileCompileSeconds)) == .success,
            let error = compileOutcomes.withLock({ $0.removeValue(forKey: key) })
        else { return "the profile did not compile within \(profileCompileSeconds) seconds" }
        return error
    }
}
#endif
