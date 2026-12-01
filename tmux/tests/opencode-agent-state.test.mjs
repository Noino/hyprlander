// feeds tmux/opencode/agent-state.js fake opencode events and checks the agent-state calls it makes
// run: node --test tmux/tests/opencode-agent-state.test.mjs
import { test } from "node:test";
import assert from "node:assert/strict";
import plugin, { createPlugin } from "../opencode/agent-state.js";

const here = "/work/alpha";
const bin = "/fake/bin/agent-state";

class Channel {
  #items = [];
  #waiting = [];
  push(item) {
    const wake = this.#waiting.shift();
    if (wake) wake({ value: item, done: false });
    else this.#items.push(item);
  }
  [Symbol.asyncIterator]() {
    return {
      next: () =>
        this.#items.length
          ? Promise.resolve({ value: this.#items.shift(), done: false })
          : new Promise((resolve) => this.#waiting.push(resolve)),
    };
  }
}

function harness({ argv = ["bun", "/$bunfs/root/opencode", "--standalone"], env = { TMUX_PANE: "%7" }, panes = "", procs = () => [], alive = () => false, sessions = {}, run, getFails = false } = {}) {
  const calls = [];
  const events = new Channel();
  const fakeRun = run ?? (async (file, args, opts) => {
    if (file === "tmux") return typeof panes === "function" ? panes() : panes;
    calls.push({ file, pane: opts.env.TMUX_PANE, args: args.join(" ") });
    return "";
  });
  const ctx = {
    location: { directory: here },
    event: { subscribe: () => events },
    session: {
      get: async ({ sessionID }) => {
        if (getFails) throw new Error("no such session");
        return { id: sessionID, location: { directory: sessions[sessionID] ?? here } };
      },
    },
  };
  const p = createPlugin({ run: fakeRun, procs, alive, env, argv, bin });
  return { p, ctx, calls, emit: (type, data, location) => events.push({ type, data, ...(location ? { location: { directory: location } } : {}) }) };
}

const settle = () => new Promise((resolve) => setTimeout(resolve, 20));
const sets = (calls) => calls.map((c) => `${c.pane} ${c.args}`);

test("default export is an opencode 2.x plugin definition", () => {
  assert.equal(typeof plugin.id, "string");
  assert.equal(typeof plugin.setup, "function");
});

test("maps a turn with a permission prompt", async () => {
  const h = harness();
  await h.p.setup(h.ctx);
  h.emit("session.execution.started", { sessionID: "ses_1" });
  h.emit("permission.asked", { id: "per_1", sessionID: "ses_1", action: "shell", resources: ["echo hi"] }, here);
  h.emit("permission.replied", { sessionID: "ses_1", requestID: "per_1", reply: "once" }, here);
  h.emit("session.execution.succeeded", { sessionID: "ses_1" });
  await settle();
  assert.deepEqual(sets(h.calls), [
    "%7 set idle --kind opencode",
    "%7 set working --kind opencode",
    "%7 set needs --msg opencode needs your permission to use shell: echo hi --kind opencode",
    "%7 set working --kind opencode",
    "%7 set done --kind opencode",
  ]);
  assert.ok(h.calls.every((c) => c.file === bin));
});

test("uses the permission message when opencode gives one", async () => {
  const h = harness();
  await h.p.setup(h.ctx);
  h.emit("permission.asked", { id: "per_1", sessionID: "ses_1", action: "edit", resources: [], message: "Allow edit of a.txt?" }, here);
  await settle();
  assert.equal(sets(h.calls).at(-1), "%7 set needs --msg Allow edit of a.txt? --kind opencode");
});

test("questions count as needing you", async () => {
  const h = harness();
  await h.p.setup(h.ctx);
  h.emit("session.execution.started", { sessionID: "ses_1" });
  h.emit("form.created", { form: { id: "frm_1", sessionID: "ses_1", title: "Which branch?" } }, here);
  h.emit("form.replied", { id: "frm_1", sessionID: "ses_1" }, here);
  h.emit("form.created", { form: { id: "frm_2", sessionID: "ses_1", title: "Again?" } }, here);
  h.emit("form.cancelled", { id: "frm_2", sessionID: "ses_1" }, here);
  await settle();
  assert.deepEqual(sets(h.calls).slice(1), [
    "%7 set working --kind opencode",
    "%7 set needs --msg Which branch? --kind opencode",
    "%7 set working --kind opencode",
    "%7 set needs --msg Again? --kind opencode",
    "%7 set working --kind opencode",
  ]);
});

test("failed and interrupted runs end as done", async () => {
  for (const end of ["session.execution.failed", "session.execution.interrupted"]) {
    const h = harness();
    await h.p.setup(h.ctx);
    h.emit("session.execution.started", { sessionID: "ses_1" });
    h.emit(end, { sessionID: "ses_1" });
    await settle();
    assert.equal(sets(h.calls).at(-1), "%7 set done --kind opencode", end);
  }
});

test("a finished subagent leaves its parent working", async () => {
  const h = harness();
  await h.p.setup(h.ctx);
  h.emit("session.execution.started", { sessionID: "ses_parent" });
  h.emit("session.execution.started", { sessionID: "ses_child" });
  h.emit("session.execution.succeeded", { sessionID: "ses_child" });
  h.emit("session.execution.succeeded", { sessionID: "ses_parent" });
  await settle();
  assert.deepEqual(sets(h.calls).slice(1), [
    "%7 set working --kind opencode",
    "%7 set working --kind opencode",
    "%7 set working --kind opencode",
    "%7 set done --kind opencode",
  ]);
});

test("a prompt from a run that started before load ends in working", async () => {
  const h = harness();
  await h.p.setup(h.ctx);
  h.emit("permission.asked", { id: "per_1", sessionID: "ses_1", action: "shell", resources: ["ls"] }, here);
  h.emit("permission.replied", { sessionID: "ses_1", requestID: "per_1", reply: "always" }, here);
  await settle();
  assert.equal(sets(h.calls).at(-1), "%7 set working --kind opencode");
});

test("ignores sessions of other directories", async () => {
  const h = harness({ sessions: { ses_other: "/work/beta" } });
  await h.p.setup(h.ctx);
  h.emit("session.execution.started", { sessionID: "ses_other" });
  h.emit("permission.asked", { id: "per_9", sessionID: "ses_x", action: "shell", resources: ["ls"] }, "/work/beta");
  h.emit("session.execution.succeeded", { sessionID: "ses_other" });
  await settle();
  assert.deepEqual(sets(h.calls), ["%7 set idle --kind opencode"]);
});

test("ignores events it cannot place and unknown events", async () => {
  const h = harness({ getFails: true });
  await h.p.setup(h.ctx);
  h.emit("session.execution.started", { sessionID: "ses_1" });
  h.emit("session.text.delta", { sessionID: "ses_1", delta: "hi" });
  h.emit("permission.replied", { sessionID: "ses_1", requestID: "per_unknown", reply: "once" }, here);
  await settle();
  assert.deepEqual(sets(h.calls), ["%7 set idle --kind opencode"]);
});

test("outside tmux it calls nothing", async () => {
  const h = harness({ env: {} });
  await h.p.setup(h.ctx);
  h.emit("session.execution.started", { sessionID: "ses_1" });
  await settle();
  assert.deepEqual(h.calls, []);
});

// pane pids 100, 200, 300; the service itself runs outside any pane
const service = ["bun", "/$bunfs/root/opencode", "serve", "--service"];
const panes = ["100\t%1", "200\t%4", "300\t%5", ""].join("\n");
const tree = [
  { pid: 42, ppid: 1, args: ["/usr/bin/opencode", "serve", "--service"], cwd: "/" },
  { pid: 101, ppid: 100, args: ["opencode"], cwd: "/work/other" },
  { pid: 201, ppid: 200, args: ["bash", "/home/u/hyprlander/tmux/launch-agent", "alpha"], cwd: here },
  { pid: 202, ppid: 201, args: ["opencode", "--session", "alpha"], cwd: here },
  { pid: 301, ppid: 300, args: ["nvim", "."], cwd: here },
];

test("a shared server finds the TUI's pane, not its own TMUX_PANE", async () => {
  const h = harness({ argv: service, env: { TMUX_PANE: "%1" }, panes, procs: () => tree });
  await h.p.setup(h.ctx);
  h.emit("session.execution.started", { sessionID: "ses_1" });
  await settle();
  assert.deepEqual(sets(h.calls), ["%4 set idle --kind opencode", "%4 set working --kind opencode"]);
});

test("a shared server scans /proc once while its TUI stays in the same pane", async () => {
  let scans = 0;
  const h = harness({ argv: service, env: { TMUX_PANE: "%1" }, panes, procs: () => (scans++, tree), alive: (pid) => pid === "202" });
  await h.p.setup(h.ctx);
  h.emit("session.execution.started", { sessionID: "ses_1" });
  h.emit("session.execution.succeeded", { sessionID: "ses_1" });
  await settle();
  assert.deepEqual(sets(h.calls), ["%4 set idle --kind opencode", "%4 set working --kind opencode", "%4 set done --kind opencode"]);
  assert.equal(scans, 1);
});

test("a shared server scans again once the TUI exits or its pane closes", async () => {
  let scans = 0;
  let running = true;
  let listed = panes;
  const moved = [...tree.filter((p) => p.pid !== 202), { pid: 102, ppid: 101, args: ["opencode"], cwd: here }];
  let current = tree;
  const h = harness({ argv: service, env: { TMUX_PANE: "%1" }, panes: () => listed, procs: () => (scans++, current), alive: () => running });
  await h.p.setup(h.ctx);
  await settle();
  running = false;
  current = moved;
  h.emit("session.execution.started", { sessionID: "ses_1" });
  await settle();
  running = true;
  listed = ["200\t%4", "300\t%5", ""].join("\n");
  current = tree;
  h.emit("session.execution.succeeded", { sessionID: "ses_1" });
  await settle();
  assert.deepEqual(sets(h.calls), ["%4 set idle --kind opencode", "%1 set working --kind opencode", "%4 set done --kind opencode"]);
  assert.equal(scans, 3);
});

test("a shared server skips a directory with two opencode TUIs", async () => {
  const second = [...tree, { pid: 302, ppid: 300, args: ["/usr/bin/opencode"], cwd: here }];
  const h = harness({ argv: service, env: { TMUX_PANE: "%1" }, panes, procs: () => second });
  await h.p.setup(h.ctx);
  h.emit("session.execution.started", { sessionID: "ses_1" });
  await settle();
  assert.deepEqual(h.calls, []);
});

test("a shared server skips a TUI outside tmux", async () => {
  const h = harness({ argv: service, env: { TMUX_PANE: "%1" }, panes: "100\t%1\n", procs: () => tree });
  await h.p.setup(h.ctx);
  await settle();
  assert.deepEqual(h.calls, []);
});

test("a shared server survives a failing process scan", async () => {
  const h = harness({ argv: service, env: { TMUX_PANE: "%1" }, panes, procs: () => { throw new Error("no /proc"); } });
  await h.p.setup(h.ctx);
  h.emit("session.execution.started", { sessionID: "ses_1" });
  await settle();
  assert.deepEqual(h.calls, []);
});

test("a private stdio server trusts its TMUX_PANE", async () => {
  const h = harness({ argv: ["bun", "/$bunfs/root/opencode", "serve", "--stdio", "--port", "0"], env: { TMUX_PANE: "%3" } });
  await h.p.setup(h.ctx);
  await settle();
  assert.deepEqual(sets(h.calls), ["%3 set idle --kind opencode"]);
});

test("never throws when running agent-state fails", async () => {
  let n = 0;
  const h = harness({
    run: async () => {
      n++;
      throw new Error("spawn failed");
    },
  });
  await h.p.setup(h.ctx);
  h.emit("session.execution.started", { sessionID: "ses_1" });
  h.emit("session.execution.succeeded", { sessionID: "ses_1" });
  await settle();
  assert.equal(n, 3);
});

test("never throws when the event stream breaks", async () => {
  const p = createPlugin({ run: async () => "", env: { TMUX_PANE: "%7" }, argv: ["opencode"], bin });
  const ctx = {
    location: { directory: here },
    event: {
      subscribe: () => ({
        [Symbol.asyncIterator]: () => ({ next: () => Promise.reject(new Error("stream closed")) }),
      }),
    },
    session: { get: async () => ({}) },
  };
  await p.setup(ctx);
  await p.setup({});
  await settle();
});
