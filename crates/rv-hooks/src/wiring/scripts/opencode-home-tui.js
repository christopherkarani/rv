// OpenCode passes over a model that it cannot use without a word. This says
// it when that model is the person's own.
const wait = (ms) => new Promise((done) => setTimeout(done, ms).unref?.());

async function why({ model, integration }) {
  const provider = OUTSIDE.model.split("/")[0];
  // It asks the models of every provider first, and that takes a moment.
  for (let tries = 0; tries < 20; tries++) {
    await model.sync();
    const known = model.list() ?? [];
    if (known.some((one) => `${one.providerID}/${one.id}` === OUTSIDE.model)) return;
    if (known.length > 0 && tries > 3) break;
    await wait(500);
  }
  if (provider === "claude-agent") {
    return "needs your sign-in to Claude. Start OpenCode again for that.\n/models picks another.";
  }
  await integration.sync();
  const found = integration.list()?.find((one) => one.id === provider);
  if (!found) {
    return "comes from a provider that this box doesn't have. Type /models to pick another.";
  }
  // With a sign-in it is gone for good, here and outside.
  if (found.connections?.length > 0 || provider === "opencode") return;
  return "needs a sign-in in this box. Type /connect.";
}

export default {
  id: "rv-home",
  setup(context) {
    if (!OUTSIDE.model) return;
    const say = (why) => {
      if (!why) return;
      const message = `Your model ${OUTSIDE.model} ${why}`;
      context.ui.toast.show({ title: "rv", message, variant: "info", duration: 12000 });
    };
    why(context.data.location).then(say, () => {});
  },
};
