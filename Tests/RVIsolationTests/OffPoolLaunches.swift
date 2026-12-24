import Foundation
import RVDomain
@testable import RVIsolation

// The production launch calls block their thread. An async test awaits them
// through these, so a launch never holds a thread of the test's pool.

extension IsolationBackends {
    /// Same door as `apply`, off the cooperative pool.
    static func applyOffPool(
        _ plan: IsolationPlan,
        command: IsolatedCommand,
        io: IsolatedIO = .discard,
        admission: RuntimeAdmissionConfiguration = .failClosed
    ) async -> Result<IsolatedRunResult, IsolationApplyError> {
        await IsolationBlockingWork.perform {
            apply(plan, command: command, io: io, admission: admission)
        }
    }

    static func applyLaunchOffPool(
        _ plan: IsolationPlan,
        command: IsolatedCommand,
        io: IsolatedIO,
        host: HookHost?,
        sessionStore: RuntimeSessionStore,
        admission: RuntimeAdmissionConfiguration = .failClosed
    ) async -> Result<IsolatedRunResult, IsolationApplyError> {
        await IsolationBlockingWork.perform {
            applyLaunch(
                plan,
                command: command,
                io: io,
                host: host,
                sessionStore: sessionStore,
                admission: admission
            )
        }
    }
}

extension IsolationBackend {
    /// Same as `apply`, off the cooperative pool.
    func applyOffPool(
        _ plan: IsolationPlan,
        command: IsolatedCommand,
        io: IsolatedIO = .discard
    ) async -> Result<IsolatedRunResult, IsolationApplyError> {
        let prepare = self.prepare
        let run = self.run
        return await IsolationBlockingWork.perform {
            prepare(plan, command).flatMap { request in
                run(request.withIO(io))
            }
        }
    }
}

func runSeatbeltLaunchOffPool(
    _ request: IsolatedLaunchRequest,
    host: HookHost?,
    sessionStore: RuntimeSessionStore,
    admission: RuntimeAdmissionConfiguration = .failClosed
) async -> Result<IsolatedRunResult, IsolationApplyError> {
    await IsolationBlockingWork.perform {
        runSeatbeltLaunch(
            request,
            host: host,
            sessionStore: sessionStore,
            admission: admission
        )
    }
}

func runLandlockOffPool(
    _ request: IsolatedLaunchRequest,
    executable: URL?
) async -> Result<IsolatedRunResult, IsolationApplyError> {
    await IsolationBlockingWork.perform {
        runLandlock(request, executable: executable)
    }
}

/// Runs blocking isolation work on a Foundation thread.
///
/// A synchronous wait on the cooperative pool pins that thread, so Swift
/// Testing cannot report a suite result. Callers `await` this hop. A thread
/// that is already off the pool runs `body` inline, so a nested call does
/// not start a second thread. Cancellation is the pthread flag the watch
/// loop already polls; `Task.isCancelled` does not cross the hop.
enum IsolationBlockingWork {
    private static let key = "rv.blockingWorkOffPool"

    private static func markOffPool() {
        Thread.current.threadDictionary[key] = true
    }

    private static func clearOffPool() {
        Thread.current.threadDictionary.removeObject(forKey: key)
    }

    private static var isOffPool: Bool {
        (Thread.current.threadDictionary[key] as? Bool) == true
    }

    static func perform<T: Sendable>(_ body: @escaping @Sendable () -> T) async -> T {
        if isOffPool {
            return body()
        }
        let flag = CooperativeLaunchStop.Flag()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<T, Never>) in
                let thread = Thread {
                    markOffPool()
                    CooperativeLaunchStop.install(flag)
                    defer {
                        CooperativeLaunchStop.uninstall()
                        clearOffPool()
                    }
                    continuation.resume(returning: body())
                }
                thread.name = "rv-blocking-work"
                thread.start()
            }
        } onCancel: {
            flag.cancel()
        }
    }
}
