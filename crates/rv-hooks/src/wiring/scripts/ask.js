// Asks rv before this agent runs a command or touches a file.
// Written by rv setup. rv uninstall takes it away.

import { spawn } from "node:child_process";

const RV = "__RV__";
const BROKEN =
  "rv is missing or broken, so nothing ran. Ask your user to install rv again.";

// Why the call must stop, or undefined when it may run. It runs only when rv
// ended well and said nothing. Whatever else happens is a reason to stop.
// `tell` gets the line that rv has for the person, if it has one.
function ask(agent, call, tell) {
  return new Promise((answer) => {
    let child;
    let said = "";
    let aside = "";
    const timer = setTimeout(() => {
      answer("rv didn't answer in time, so nothing ran.");
      child?.kill("SIGKILL");
    }, 20000);
    const done = (why) => {
      clearTimeout(timer);
      answer(why);
    };
    try {
      child = spawn(RV, ["hook", agent], { cwd: "/", stdio: ["pipe", "pipe", "pipe"] });
      child.on("error", () => done(BROKEN));
      child.stdin.on("error", () => {});
      child.stdout.setEncoding("utf8");
      child.stdout.on("data", (text) => {
        said += text;
      });
      child.stderr.setEncoding("utf8");
      child.stderr.on("data", (text) => {
        aside += text;
      });
      child.on("close", (code) => {
        if (code === 0 && said.trim() === "") {
          done(undefined);
          const line = aside.trim();
          if (!tell || !line.startsWith("rv kept ") || line.includes("\n")) return;
          try {
            tell(line);
          } catch {}
          return;
        }
        try {
          done(JSON.parse(said).reason || BROKEN);
        } catch {
          done(BROKEN);
        }
      });
      child.stdin.end(JSON.stringify(call));
    } catch {
      done(BROKEN);
    }
  });
}
