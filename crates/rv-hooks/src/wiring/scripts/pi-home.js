// Pi passes over a model that it cannot use without a word when it has
// another. This says it when that model is the person's own.
//
// Without any model Pi says so, and the words of the person's packages push
// that off the screen. So this stays above Pi's input until somebody signed
// in, with the command typed in already. Then it chooses the person's model:
// after a sign-in Pi takes one of its own, or none when a package brings the
// provider.
import { readFileSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";

/** Pi wrote its own choice down as the one to start with. */
function keep({ provider, model }) {
  const folder = process.env.PI_CODING_AGENT_DIR || join(homedir(), ".pi/agent");
  const file = join(folder, "settings.json");
  const now = JSON.parse(readFileSync(file, "utf8"));
  if (now.defaultProvider === provider && now.defaultModel === model) return;
  const settings = { ...now, defaultProvider: provider, defaultModel: model };
  writeFileSync(file, JSON.stringify(settings, null, 2));
}

export default function (pi) {
  const { provider, model, thinking } = OUTSIDE;
  let looks;
  pi.on("session_shutdown", () => clearInterval(looks));
  pi.on("session_start", (event, context) => {
    if (!model || !context.hasUI) return;
    const { modelRegistry: known, ui } = context;
    const usable = () => {
      const found = known.find(provider, model);
      return found && known.hasConfiguredAuth(found) ? found : undefined;
    };
    if (usable()) return;
    const name = `${provider}/${model}`;
    const isKnown = Boolean(known.getProvider(provider));
    if (known.getAvailable().length > 0) {
      if (event.reason !== "startup") return;
      const why = isKnown
        ? "needs a sign-in in this box. Type /login."
        : "comes from a provider that this box doesn't have. Type /login for another.";
      ui.notify(`Your model ${name} ${why}`, "info");
      return;
    }
    const [first, then, command] = isKnown
      ? [
          `Sign in once to use ${name}`,
          "Press Enter. Every project's Pi box shares the sign-in.",
          `/login ${provider}`,
        ]
      : [
          "Sign in once to use Pi in boxes",
          `Press Enter. The provider of ${name} isn't in this box, so choose another.`,
          "/login",
        ];
    const { theme } = ui;
    const bar = theme.fg("warning", "▌");
    ui.setWidget("rv", [`${bar} ${theme.bold(first)}`, `${bar} ${theme.fg("dim", then)}`]);
    if (!ui.getEditorText()) ui.setEditorText(command);
    let more = 40;
    looks = setInterval(async () => {
      try {
        if (known.getAvailable().length === 0) return;
        ui.setWidget("rv", undefined);
        // The provider may still be getting the list of its models.
        const found = usable();
        more -= 1;
        if (!found && more > 0) return;
        clearInterval(looks);
        if (!found || !(await pi.setModel(found))) return;
        if (thinking) pi.setThinkingLevel(thinking);
        ui.notify(`Signed in. You're on ${name}.`, "info");
        keep(OUTSIDE);
      } catch {
        // Pi goes on without it.
        clearInterval(looks);
      }
    }, 500);
  });
}
