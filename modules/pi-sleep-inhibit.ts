// Pi extension: keeps the laptop from suspending on idle while Pi is working on
// a task. The lock is taken when a run starts and released once Pi has settled,
// i.e. won't continue on its own (retries, compaction, queued messages). A long
// run with no keyboard input would otherwise be cut off by the idle suspend.
//
// Plasma's PowerDevil honors logind "sleep" block locks (systemd-inhibit).
// GNOME's power plugin only honors gnome-session inhibitors, so under GNOME the
// lock is also taken through gnome-session-inhibit. Only suspend is inhibited:
// the screen still dims and locks, and closing the lid or choosing Sleep from
// the menu still suspends.
import { spawn, type ChildProcess } from "node:child_process";
import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";

const WHY = "Pi is working on a task";

export default function (pi: ExtensionAPI) {
  let lock: ChildProcess | undefined;

  function acquire() {
    if (lock) return;
    // tail exits when Pi does, so a Pi that is killed or crashes mid-run
    // doesn't leave the lock behind.
    let argv = ["systemd-inhibit", "--what=sleep", "--who=Pi", `--why=${WHY}`, "--mode=block",
      "tail", `--pid=${process.pid}`, "-f", "/dev/null"];
    if ((process.env.XDG_CURRENT_DESKTOP ?? "").split(":").includes("GNOME")) {
      argv = ["gnome-session-inhibit", "--app-id", "pi", "--reason", WHY, "--inhibit", "suspend", ...argv];
    }
    // In its own process group, away from the terminal's signals, and killed
    // as a group on release.
    const child = spawn(argv[0], argv.slice(1), { detached: true, stdio: "ignore" });
    child.on("error", () => {}); // e.g. not installed: Pi works on unprotected
    child.on("exit", () => {
      if (lock === child) lock = undefined;
    });
    child.unref();
    lock = child;
  }

  function release() {
    const child = lock;
    lock = undefined;
    if (child?.pid === undefined || child.exitCode !== null || child.signalCode !== null) return;
    try {
      process.kill(-child.pid, "SIGTERM");
    } catch {
      // Already gone.
    }
  }

  pi.on("agent_start", async () => acquire());
  pi.on("agent_settled", async () => release());
  pi.on("session_shutdown", async () => release());
}
