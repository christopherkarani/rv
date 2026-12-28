
async function check(tool, args, cwd, sessionID, tell) {
  const why = await ask("opencode", { tool, args: args ?? {}, cwd, sessionID }, tell);
  if (why !== undefined) throw new Error(why);
}

// OpenCode 1: a call whose hook throws does not run.
export const Rv = async (context) => ({
  "tool.execute.before": async (input, output) => {
    const tell = (message) => {
      const shown = context?.client?.tui?.showToast({ body: { message, variant: "info" } });
      shown?.catch?.(() => {});
    };
    await check(input.tool, output.args, context?.directory, input.sessionID, tell);
  },
});

// OpenCode 2 calls setup. It has no way to show a line from here.
async function setup(context) {
  await context.tool.hook("execute.before", async (event) => {
    await check(event.tool, event.input, context.location?.directory, event.sessionID);
  });
}

export default { id: "rv", server: Rv, setup };
