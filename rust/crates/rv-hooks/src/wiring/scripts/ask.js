// Asks rv before this agent runs a command or touches a file.
// Written by rv setup. rv uninstall takes it away.

import { spawn } from "node:child_process";

const RV = "__RV__";
const BROKEN =
  "rv is missing or broken, so nothing ran. Ask your user to install rv again.";

// Why the call must stop, or undefined when it may run. It runs only when rv
// ended well and said nothing. Whatever else happens is a reason to stop.
function ask(agent, call) {
  return new Promise((answer) => {
    let child;
    let said = "";
    const timer = setTimeout(() => {
      answer("rv didn't answer in time, so nothing ran.");
      child?.kill("SIGKILL");
    }, 20000);
    const done = (why) => {
      clearTimeout(timer);
      answer(why);
    };
    try {
      child = spawn(RV, ["hook", agent], { cwd: "/", stdio: ["pipe", "pipe", "ignore"] });
      child.on("error", () => done(BROKEN));
      child.stdin.on("error", () => {});
      child.stdout.setEncoding("utf8");
      child.stdout.on("data", (text) => {
        said += text;
      });
      child.on("close", (code) => {
        if (code === 0 && said.trim() === "") return done(undefined);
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
