// opencode 2.x plugin: mirrors each opencode agent's state onto its tmux pane via agent-state
import { execFile } from "node:child_process";
import { readdirSync, readFileSync, readlinkSync, realpathSync } from "node:fs";
import { homedir } from "node:os";
import { basename, join } from "node:path";

const finished = ["session.execution.succeeded", "session.execution.failed", "session.execution.interrupted"];
const types = ["session.execution.started", ...finished, "permission.asked", "permission.replied", "form.created", "form.replied", "form.cancelled"];

function execRun(file, args, opts) {
  return new Promise((resolve) => {
    execFile(file, args, { ...opts, timeout: 5000 }, (err, stdout) => resolve(err ? "" : String(stdout)));
  });
}

function isOpencode(args) {
  return basename(args[0] ?? "") === "opencode" && !args.includes("serve");
}

function listProcs() {
  const procs = [];
  for (const pid of readdirSync("/proc")) {
    if (!/^\d+$/.test(pid)) continue;
    try {
      const args = readFileSync(`/proc/${pid}/cmdline`, "utf8").split("\0").filter(Boolean);
      const stat = readFileSync(`/proc/${pid}/stat`, "utf8");
      const ppid = stat.slice(stat.lastIndexOf(")") + 2).split(" ")[1];
      procs.push({ pid, ppid, args, cwd: isOpencode(args) ? readlinkSync(`/proc/${pid}/cwd`) : undefined });
    } catch {}
  }
  return procs;
}

function isRunning(pid) {
  try {
    return isOpencode(readFileSync(`/proc/${pid}/cmdline`, "utf8").split("\0").filter(Boolean));
  } catch {
    return false;
  }
}

function realpath(dir) {
  try {
    return realpathSync(dir);
  } catch {
    return dir;
  }
}

function permissionMessage(d) {
  if (d.message) return d.message;
  const what = (d.resources ?? []).join(" ");
  return `opencode needs your permission to use ${d.action ?? "a tool"}${what ? `: ${what}` : ""}`;
}

export function createPlugin({ run = execRun, procs = listProcs, alive = isRunning, env = process.env, argv = process.argv, bin = join(homedir(), ".local/bin/agent-state") } = {}) {
  // the background service runs plugins for every TUI and its TMUX_PANE is just the pane that started it
  const shared = argv.includes("serve") && !argv.includes("--stdio");

  return {
    id: "agent-state",
    setup(ctx) {
      const here = ctx?.location?.directory;
      const placed = new Map();
      const running = new Set();
      const asks = new Map();
      let found = null;
      let chain = Promise.resolve();
      const later = (fn) => {
        chain = chain.then(fn).catch(() => {});
      };

      const call = async (file, args, opts) => {
        try {
          return await run(file, args, opts);
        } catch {
          return "";
        }
      };

      // pane_current_command reads "bash" under a wrapper script, so find the TUI process and climb to its pane
      const pane = async () => {
        if (!shared) return env.TMUX_PANE || null;
        if (!here) return null;
        const dirs = new Set([here, realpath(here)]);
        const out = await call("tmux", ["list-panes", "-a", "-F", "#{pane_pid}\t#{pane_id}"], { env });
        const panes = new Map(String(out).split("\n").map((line) => line.split("\t")).filter(([pid, id]) => pid && id));
        // the /proc scan blocks the service every TUI shares, so it only runs once the found TUI or its pane is gone
        if (found && panes.get(found.panePid) === found.pane && alive(found.tuiPid)) return found.pane;
        found = null;
        let all;
        try {
          all = procs();
        } catch {
          return null;
        }
        const parent = new Map(all.map((p) => [String(p.pid), String(p.ppid)]));
        const hits = new Map();
        for (const p of all) {
          if (!isOpencode(p.args) || !dirs.has(p.cwd)) continue;
          for (let pid = String(p.pid), n = 0; pid && n < 64; pid = parent.get(pid), n++) {
            if (panes.has(pid)) {
              hits.set(panes.get(pid), { pane: panes.get(pid), panePid: pid, tuiPid: String(p.pid) });
              break;
            }
          }
        }
        if (hits.size !== 1) return null;
        found = [...hits.values()][0];
        return found.pane;
      };

      const report = async (...args) => {
        const id = await pane();
        if (id) await call(bin, ["set", ...args, "--kind", "opencode"], { env: { ...env, TMUX_PANE: id } });
      };

      const settle = (end) => {
        if (asks.size) return report("needs", "--msg", [...asks.values()].at(-1).msg);
        if (running.size) return report("working");
        if (end) return report("done");
      };

      // the event stream carries every location's sessions, and execution events have no location
      const ours = async (ev, sid) => {
        if (!sid) return false;
        if (!here) return true;
        if (!placed.has(sid)) {
          let dir = ev.location?.directory;
          if (!dir) {
            try {
              const info = await ctx.session.get({ sessionID: sid });
              dir = info?.location?.directory ?? info?.directory;
            } catch {}
          }
          if (!dir) return false;
          placed.set(sid, dir === here);
        }
        return placed.get(sid);
      };

      const ask = async (ev, id, sid, msg) => {
        if (!id || !(await ours(ev, sid))) return;
        running.add(sid);
        asks.set(id, { sid, msg });
        return settle();
      };

      const answer = (id) => {
        if (asks.delete(id)) return settle();
      };

      const handle = async (ev) => {
        const d = ev?.data ?? {};
        if (ev?.type === "session.execution.started") {
          if (!(await ours(ev, d.sessionID))) return;
          running.add(d.sessionID);
          return settle();
        }
        if (finished.includes(ev?.type)) {
          if (!(await ours(ev, d.sessionID))) return;
          running.delete(d.sessionID);
          for (const [id, a] of asks) if (a.sid === d.sessionID) asks.delete(id);
          return settle(true);
        }
        switch (ev?.type) {
          case "permission.asked":
            return ask(ev, d.id, d.sessionID, permissionMessage(d));
          case "form.created":
            return ask(ev, d.form?.id, d.form?.sessionID, d.form?.title || "opencode has a question");
          case "permission.replied":
            return answer(d.requestID);
          case "form.replied":
          case "form.cancelled":
            return answer(d.id);
        }
      };

      later(() => report("idle"));
      (async () => {
        try {
          for await (const ev of ctx.event.subscribe({ types })) later(() => handle(ev));
        } catch {}
      })();
    },
  };
}

export default createPlugin();
