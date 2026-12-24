
export default function (pi) {
  pi.on("tool_call", async (event, context) => {
    const reason = await ask("pi", {
      toolName: event.toolName,
      input: event.input ?? {},
      cwd: context?.cwd,
      sessionId: context?.sessionManager?.getSessionId?.(),
    });
    if (reason !== undefined) return { block: true, reason };
  });
}
