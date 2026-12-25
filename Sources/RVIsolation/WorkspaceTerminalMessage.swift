#if os(macOS)
import Foundation

func workspaceTerminalMessage(
    _ notice: TerminalNotice,
    runtime: UUID,
    exitReasons: Bool
) -> WorkspaceControlResponseFrame {
    switch notice {
    case .replayBegin(let batch, let truncated, let byteCount):
        WorkspaceControlResponseFrame(
            ok: true,
            payload: .terminalReplayBegin(.init(
                runtime: runtime,
                batch: batch,
                truncated: truncated,
                replayLength: byteCount
            ))
        )
    case .replay(let sequence, let bytes):
        WorkspaceControlResponseFrame(
            ok: true,
            payload: .terminalReplay(.init(
                runtime: runtime,
                sequence: sequence,
                bytes: TerminalBytesCodec.encode(bytes)
            ))
        )
    case .replayEnd(let batch):
        WorkspaceControlResponseFrame(
            ok: true,
            payload: .terminalReplayEnd(.init(runtime: runtime, batch: batch))
        )
    case .output(let sequence, let bytes):
        WorkspaceControlResponseFrame(
            ok: true,
            payload: .terminalOutput(.init(
                runtime: runtime,
                sequence: sequence,
                bytes: TerminalBytesCodec.encode(bytes)
            ))
        )
    case .inputOwner(let owned):
        WorkspaceControlResponseFrame(
            ok: true,
            payload: .terminalInputOwner(.init(runtime: runtime, inputOwner: owned))
        )
    case .window(let rows, let columns):
        WorkspaceControlResponseFrame(
            ok: true,
            payload: .terminalWindow(.init(runtime: runtime, rows: rows, columns: columns))
        )
    case .exited(let status, let timedOutAfter):
        WorkspaceControlResponseFrame(
            ok: true,
            payload: .runtimeExited(.init(
                runtime: runtime, running: false, exitStatus: status,
                timedOutAfter: exitReasons ? timedOutAfter : nil
            ))
        )
    case .overflow:
        WorkspaceControlResponseFrame(
            ok: true,
            payload: .terminalOverflow(.init(runtime: runtime))
        )
    }
}
#endif
