// Tells rv what this agent was asked, how its commands ended and that it is
// done, for rv's log. Nothing here can stop the agent.
// Written by rv setup. rv uninstall takes it away.

import { spawn } from "node:child_process";

const RV = "__RV__";

// Settles when rv has written it down, and at the latest after 5 seconds.
function tell(agent, what) {
  return new Promise((done) => {
    let child;
    const timer = setTimeout(() => {
      done();
      child?.kill("SIGKILL");
    }, 5000);
    const end = () => {
      clearTimeout(timer);
      done();
    };
    try {
      child = spawn(RV, ["hear", agent], { cwd: "/", stdio: ["pipe", "ignore", "ignore"] });
      child.on("error", end);
      child.on("close", end);
      child.stdin.on("error", () => {});
      child.stdin.end(JSON.stringify(what));
    } catch {
      end();
    }
  });
}

// The words in a message, without pictures, thoughts and what the agent's own
// program put in.
function words(parts) {
  if (typeof parts === "string") return parts;
  const texts = (parts ?? []).filter((one) => one?.type === "text" && !one.synthetic);
  return texts.map((one) => one.text).join("\n");
}

// Test programs sum up at the end.
const end = (text) => String(text ?? "").slice(-20000);

// Whatever goes wrong in here stays in here.
const quietly = (run) => async (...all) => {
  try {
    await run(...all);
  } catch {}
};
