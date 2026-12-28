
// OpenClaw's tools start in the agent's own folder.
function folder(api, context) {
  try {
    const agent = api.runtime.agent;
    return agent.resolveAgentWorkspaceDir(api.runtime.config.current(), context?.agentId);
  } catch {
    return undefined;
  }
}

export default {
  id: "rv",
  name: "rv",
  description: "Asks rv before a command runs or a file is touched.",
  register(api) {
    api.on("before_tool_call", async (event, context) => {
      const blockReason = await ask("openclaw", {
        toolName: event.toolName,
        toolKind: event.toolKind ?? context?.toolKind,
        params: event.params ?? {},
        cwd: folder(api, context),
        sessionId: context?.sessionId,
        sessionKey: context?.sessionKey,
      });
      if (blockReason !== undefined) return { block: true, blockReason };
    });
  },
};
