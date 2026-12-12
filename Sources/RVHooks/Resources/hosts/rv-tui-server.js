// rv's OpenCode 2 TUI part lives beside this file (tui.js). OpenCode 2
// lists a plugin directory only when it has a server part, so this one does
// nothing: rv's guard is plugins/rv-guard.js, and this directory only
// carries the panel, footer, /rv and stop toasts.
export default {
  id: "rv-tui",
  setup: () => undefined,
};
