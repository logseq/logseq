const {createServer} = require("node:http");
const {WebSocketServer} = require("ws");
const {directPath, ticketVerifier} = require("./direct-ticket.cjs");

async function openDirectRunner(credential, port, wake) {
  const verify = ticketVerifier(credential);
  const http = createServer((_request, response) => response.writeHead(404).end());
  const sockets = new WebSocketServer({noServer: true, maxPayload: 1024, perMessageDeflate: false});
  const subscriptions = new Map();
  let lastWake;
  let lastWakeAt = 0;
  let latest;
  let progressTimer;
  http.on("upgrade", (request, socket, buffer) => {
    const turn = request.url === directPath && !request.headers.origin && verify(request.headers.authorization);
    if (!turn || sockets.clients.size >= 8) {
      socket.end("HTTP/1.1 " + (turn ? "503 Service Unavailable" : "401 Unauthorized") + "\r\nConnection: close\r\n\r\n");
      return;
    }
    sockets.handleUpgrade(request, socket, buffer, client => {
      subscriptions.set(client, turn);
      const deadline = setTimeout(() => client.terminate(), 25 * 60 * 1000);
      deadline.unref();
      client.on("message", () => client.close(1008, "Read-only stream"));
      client.on("error", () => client.terminate());
      client.on("close", () => {
        clearTimeout(deadline);
        subscriptions.delete(client);
      });
      if (latest?.runId === turn.runId && latest.sessionId === turn.sessionId && latest.botId === turn.botId) {
        send(client, latest);
      }
      if (lastWake !== turn.runId || Date.now() - lastWakeAt >= 500) {
        lastWake = turn.runId;
        lastWakeAt = Date.now();
        wake();
      }
    });
  });
  await new Promise((resolve, reject) => {
    http.once("error", reject);
    http.listen(port, "127.0.0.1", resolve);
  });

  function send(client, event) {
    if (client.readyState !== 1) return;
    if (client.bufferedAmount > 64 * 1024) client.terminate();
    else client.send(JSON.stringify(event));
  }

  return {
    port: http.address().port,
    preview(event) {
      latest = event;
      if (progressTimer || subscriptions.size === 0) return;
      progressTimer = setTimeout(() => {
        progressTimer = undefined;
        if (!latest) return;
        for (const [client, turn] of subscriptions) {
          if (turn.runId === latest.runId && turn.sessionId === latest.sessionId && turn.botId === latest.botId) {
            send(client, latest);
          }
        }
      }, 100);
    },
    finish(runId) {
      if (latest?.runId === runId) latest = undefined;
      for (const [client, turn] of subscriptions) {
        if (turn.runId === runId) client.close(1000);
      }
    },
    close() {
      clearTimeout(progressTimer);
      for (const client of sockets.clients) client.terminate();
      sockets.close();
      http.close();
    },
  };
}

module.exports = {openDirectRunner};
