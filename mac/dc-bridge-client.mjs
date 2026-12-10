#!/usr/bin/env node
import net from "node:net";

const HOST = "127.0.0.1";
const PORT = Number(process.env.DC_BRIDGE_PORT || 18765);

const socket = net.createConnection({ host: HOST, port: PORT });

socket.on("connect", () => {
  process.stdin.pipe(socket);
  socket.pipe(process.stdout);
});

socket.on("close", () => {
  process.exit(0);
});

socket.on("error", (err) => {
  console.error(`[dc-bridge-client] 无法连接到 ${HOST}:${PORT} (${err.message})，请先在终端启动 dc-bridge-server.mjs`);
  process.exit(1);
});

process.stdin.on("end", () => {
  socket.end();
});
