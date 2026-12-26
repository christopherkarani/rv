
export default function (pi) {
  pi.on("tool_call", async (event, context) => {
    const call = {
      toolName: event.toolName,
      input: event.input ?? {},
      cwd: context?.cwd,
      sessionId: context?.sessionManager?.getSessionId?.(),
    };
    const reason = await ask("pi", call, (line) => {
      if (context?.hasUI) context.ui.notify(line, "info");
    });
    if (reason !== undefined) return { block: true, reason };
  });
}
