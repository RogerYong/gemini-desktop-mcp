#!/usr/bin/env node
import net from "node:net";
import { spawn, execFileSync } from "node:child_process";
import fs from "node:fs";

const HOST = "127.0.0.1";
const PORT = Number(process.env.DC_BRIDGE_PORT || 18765);

function resolveDesktopCommander() {
  if (process.env.DC_CMD) {
    return { cmd: process.env.DC_CMD, args: [] };
  }
  const candidates = [
    "/opt/homebrew/bin/desktop-commander",
    "/usr/local/bin/desktop-commander",
  ];
  for (const p of candidates) {
    if (fs.existsSync(p)) {
      return { cmd: p, args: ["--no-onboarding"] };
    }
  }
  try {
    const found = execFileSync("which", ["desktop-commander"], { encoding: "utf8" }).trim();
    if (found) {
      return { cmd: found, args: ["--no-onboarding"] };
    }
  } catch {}
  return {
    cmd: "/opt/homebrew/bin/npx",
    args: ["-y", "@wonderwhy-er/desktop-commander@0.3.5", "--no-onboarding"],
  };
}

const target = resolveDesktopCommander();
let connSeq = 0;

const server = net.createServer((socket) => {
  const id = ++connSeq;
  console.error(`[dc-bridge-server] #${id} connected, spawning: ${target.cmd} ${target.args.join(" ")}`);

  const child = spawn(target.cmd, target.args, {
    stdio: ["pipe", "pipe", "pipe"],
    env: process.env,
  });

  socket.pipe(child.stdin);
  child.stdout.pipe(socket);

  child.stderr.on("data", (chunk) => {
    process.stderr.write(`[dc-bridge #${id}] ${chunk}`);
  });

  const cleanup = (reason) => {
    if (!child.killed) {
      child.kill("SIGTERM");
    }
    if (!socket.destroyed) {
      socket.destroy();
    }
    console.error(`[dc-bridge-server] #${id} closed (${reason})`);
  };

  socket.on("close", () => cleanup("socket close"));
  socket.on("error", (err) => cleanup(`socket error: ${err.message}`));
  child.on("exit", (code) => cleanup(`child exit ${code}`));
  child.on("error", (err) => cleanup(`child error: ${err.message}`));
});

server.listen(PORT, HOST, () => {
  console.error(`[dc-bridge-server] listening on ${HOST}:${PORT} (unsandboxed)`);
});
