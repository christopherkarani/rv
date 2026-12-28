
export default function (pi) {
  let last;
  const say = (context, event, more) =>
    tell("pi", {
      hook_event_name: event,
      session_id: context?.sessionManager?.getSessionId?.(),
      cwd: context?.cwd,
      ...more,
    });
  const on = (name, run) => pi.on(name, quietly(run));
  on("input", async (event, context) => {
    if (event.source !== "extension") {
      await say(context, "UserPromptSubmit", { prompt: event.text });
    }
  });
  on("tool_result", async (event, context) => {
    if (event.toolName !== "bash") return;
    await say(context, "PostToolUse", {
      tool_input: { command: event.input?.command },
      exit: event.isError ? 1 : 0,
      tool_response: { stdout: end(words(event.content)) },
    });
  });
  on("ui_prompt_start", async (event, context) => {
    await say(context, "Notification", {
      notification_type: "agent_needs_input",
      message: event.title ?? "",
    });
  });
  on("agent_end", (event) => {
    last = (event.messages ?? []).filter((one) => one.role === "assistant").at(-1);
  });
  on("agent_settled", async (event, context) => {
    const failed = !event.aborted && last?.stopReason === "error";
    await say(context, failed ? "StopFailure" : "Stop", {
      last_assistant_message: event.aborted ? "" : words(last?.content) || last?.errorMessage || "",
    });
    last = undefined;
  });
  on("session_shutdown", (event, context) => say(context, "SessionEnd"));
}
