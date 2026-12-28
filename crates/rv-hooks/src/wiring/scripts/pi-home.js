// Pi passes over a model that it cannot use without a word when it has
// another. This says it when that model is the person's own.
export default function (pi) {
  pi.on("session_start", (event, context) => {
    if (!OUTSIDE.model || event.reason !== "startup" || !context.hasUI) return;
    const { provider, model } = OUTSIDE;
    const known = context.modelRegistry;
    const found = known.find(provider, model);
    if (found && known.hasConfiguredAuth(found)) return;
    const why = known.getProvider(provider)
      ? "needs a sign-in in this box. Type /login."
      : "comes from a provider that this box doesn't have. Type /login for another.";
    context.ui.notify(`Your model ${provider}/${model} ${why}`, "info");
  });
}
