
// Sessions that helpers of the agent work in, by id. The person does not talk
// to those.
const helpers = new Map();

async function isHelper(id, parent) {
  if (!helpers.has(id)) helpers.set(id, Boolean(await parent(id)));
  return helpers.get(id);
}

const say = (session_id, cwd, hook_event_name, more) =>
  tell("opencode", { hook_event_name, session_id, cwd, ...more });

const waits = (message) => ({ notification_type: "agent_needs_input", message });

const allowed = (one) => {
  const what = one.patterns ?? one.resources ?? one.metadata?.command ?? [];
  return waits(`May it do this? ${one.permission ?? one.action ?? ""} ${[what].flat().join(" ")}`);
};

// OpenCode 1.
export const RvHear = async (context) => {
  const { client, directory } = context;
  const parent = async (id) => (await client.session.get({ path: { id } })).data?.parentID;
  const mine = async (id) => id && !(await isHelper(id, parent));
  return {
    "chat.message": quietly(async (input, output) => {
      if (!(await mine(input.sessionID))) return;
      await say(input.sessionID, directory, "UserPromptSubmit", { prompt: words(output.parts) });
    }),
    "tool.execute.after": quietly(async (input, output) => {
      if (input.tool !== "bash") return;
      await say(input.sessionID, directory, "PostToolUse", {
        tool_input: { command: input.args?.command },
        exit: output.metadata?.exit,
        tool_response: end(output.output),
      });
    }),
    event: quietly(async ({ event }) => {
      const about = event.properties ?? {};
      if (event.type === "permission.asked") {
        await say(about.sessionID, directory, "Notification", allowed(about));
      } else if (event.type === "question.asked") {
        const asks = (about.questions ?? []).map((one) => one.question).join(" ");
        await say(about.sessionID, directory, "Notification", waits(asks));
      } else if (event.type === "session.idle") {
        const id = about.sessionID;
        if (!(await mine(id))) return;
        const all = (await client.session.messages({ path: { id } })).data ?? [];
        const last = all.filter((one) => one.info?.role === "assistant").at(-1);
        const error = last?.info?.error;
        const left = error?.name === "MessageAbortedError";
        await say(id, directory, error && !left ? "StopFailure" : "Stop", {
          last_assistant_message: left ? "" : words(last?.parts) || error?.data?.message || "",
        });
      }
    }),
  };
};

// OpenCode 2 calls setup.
async function setup(context) {
  const directory = context.location?.directory;
  const parent = async (id) => {
    const answer = await context.session.get({ sessionID: id });
    return (answer?.data ?? answer)?.parentID;
  };
  const mine = async (id) => id && !(await isHelper(id, parent));
  await context.session.hook(
    "prompt",
    quietly(async (event) => {
      if (!(await mine(event.sessionID))) return;
      await say(event.sessionID, directory, "UserPromptSubmit", { prompt: event.prompt?.text });
    }),
  );
  await context.tool.hook(
    "execute.after",
    quietly(async (event) => {
      if (event.tool !== "bash" && event.tool !== "shell") return;
      const result = event.result ?? event.error ?? {};
      await say(event.sessionID, directory, "PostToolUse", {
        tool_input: { command: event.input?.command },
        exit: event.status === "error" ? 1 : (result.metadata?.exit ?? result.exit),
        tool_response: end(words(result.content) || result.message),
      });
    }),
  );
  const done = (id, event, answer) =>
    say(id, directory, event, { last_assistant_message: answer ?? "" });
  await context.session.hook(
    "experimental.idle",
    quietly(async (event) => {
      if (!(await mine(event.sessionID))) return;
      const answer = await context.session.context({ sessionID: event.sessionID });
      const all = answer?.data ?? answer ?? [];
      const last = all.filter((one) => one.type === "assistant").at(-1);
      await done(event.sessionID, "Stop", words(last?.content));
    }),
  );
  const listen = quietly(async () => {
    for await (const event of context.event.subscribe()) {
      await heard(event).catch(() => {});
    }
  });
  const heard = async (event) => {
    const about = event.data ?? {};
    const id = about.sessionID ?? about.form?.sessionID;
    if (event.type === "permission.asked") {
      await say(id, directory, "Notification", allowed(about));
    } else if (event.type === "form.created") {
      await say(id, directory, "Notification", waits(about.form?.title ?? ""));
    } else if (event.type === "session.execution.failed" && (await mine(id))) {
      await done(id, "StopFailure", about.error?.message);
    } else if (event.type === "session.execution.interrupted" && (await mine(id))) {
      await done(id, "Stop");
    }
  };
  // Not waited for: it goes on as long as OpenCode does.
  listen();
}

export default { id: "rv-hear", server: RvHear, setup };
