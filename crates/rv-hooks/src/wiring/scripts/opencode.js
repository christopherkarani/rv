
async function check(tool, args, cwd, sessionID) {
  const why = await ask("opencode", { tool, args: args ?? {}, cwd, sessionID });
  if (why !== undefined) throw new Error(why);
}

// OpenCode 1: a call whose hook throws does not run.
export const Rv = async (context) => ({
  "tool.execute.before": async (input, output) => {
    await check(input.tool, output.args, context?.directory, input.sessionID);
  },
});

// OpenCode 2 calls setup.
async function setup(context) {
  await context.tool.hook("execute.before", async (event) => {
    await check(event.tool, event.input, context.location?.directory, event.sessionID);
  });
}

export default { id: "rv", server: Rv, setup };
