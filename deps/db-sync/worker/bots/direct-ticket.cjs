const {createHash, createHmac, timingSafeEqual} = require("node:crypto");

const directPath = "/logseq/runner";
const lifetime = 30_000;
const uuid = /^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/;

function tailnetOrigin(value) {
  if (typeof value !== "string" || value.length > 300) return null;
  try {
    const url = new URL(value);
    return url.protocol === "https:" && value === url.origin &&
      /^(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.){2}ts\.net$/.test(url.hostname)
      ? url.origin : null;
  } catch {
    return null;
  }
}

function signature(key, encoded) {
  return createHmac("sha256", key).update("logseq/bots/direct/v1\0").update(encoded).digest();
}

function makeTicket(key, runnerId, botId, sessionId, runId) {
  const encoded = Buffer.from(JSON.stringify([runnerId, botId, sessionId, runId, Date.now() + lifetime])).toString("base64url");
  return encoded + "." + signature(key, encoded).toString("base64url");
}

function ticketVerifier(credential) {
  const key = createHash("sha256").update(credential).digest();
  const runnerId = credential.split(".")[0];
  return authorization => {
    const pieces = authorization?.match(/^Bearer ([A-Za-z0-9_-]{1,512})\.([A-Za-z0-9_-]{43})$/);
    if (!pieces) return null;
    const [, encoded, signatureText] = pieces;
    const received = Buffer.from(signatureText, "base64url");
    if (received.length !== 32 || !timingSafeEqual(received, signature(key, encoded))) return null;
    try {
      const [device, botId, sessionId, runId, expires] = JSON.parse(Buffer.from(encoded, "base64url"));
      const now = Date.now();
      if (device !== runnerId || ![botId, sessionId, runId].every(id => typeof id === "string" && uuid.test(id)) ||
          !Number.isSafeInteger(expires) || expires <= now || expires > now + lifetime + 5000) return null;
      return {botId, sessionId, runId};
    } catch {
      return null;
    }
  };
}

module.exports = {directPath, tailnetOrigin, makeTicket, ticketVerifier};
