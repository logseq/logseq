import assert from "node:assert/strict";
import test from "node:test";

import { chatGptToolDescriptors } from "./chatgpt_app.mjs";
import {
  logseqIconResponse,
  setLogseqMcpServerInfoIcons,
} from "./logseq_icon.mjs";
import { ensureMcpAcceptHeader } from "./mcp_request.mjs";
import { openAiAppsChallengeResponse } from "./openai_app_challenge.mjs";
import { r2AssetUploadSigner } from "./r2_asset_upload.mjs";
import { semanticRequestBody, semanticRequestUrl } from "./semantic_request.mjs";
import { uploadChatGptAsset } from "./chatgpt_asset_upload.mjs";

test("R2 presigned uploads bind the object, byte length, metadata, and write precondition", async () => {
  const sign = r2AssetUploadSigner({
    R2_ASSET_UPLOAD_BUCKET: "assets",
    R2_ASSET_UPLOAD_ENDPOINT: "https://example.r2.cloudflarestorage.com/",
    R2_ASSET_UPLOAD_ACCESS_KEY_ID: "fixture-access",
    R2_ASSET_UPLOAD_SECRET_ACCESS_KEY: "fixture-secret",
  });
  const headers = {
    "content-type": "text/plain",
    "if-none-match": "*",
    "x-amz-meta-checksum": "fixture",
    "x-amz-meta-size": "209715200",
    "x-amz-meta-type": "bin",
  };
  const signed = new URL(await sign("graph/test asset.bin", 279620315, headers));
  const differentSize = new URL(await sign("graph/test asset.bin", 279620314, headers));
  assert.equal(signed.pathname, "/assets/graph/test%20asset.bin");
  assert.equal(signed.searchParams.get("X-Amz-Expires"), "600");
  assert.equal(signed.searchParams.get("X-Amz-SignedHeaders"),
    "content-length;content-type;host;if-none-match;x-amz-meta-checksum;x-amz-meta-size;x-amz-meta-type");
  assert.notEqual(signed.searchParams.get("X-Amz-Signature"), differentSize.searchParams.get("X-Amz-Signature"));
});

test("OpenAI app domain challenge returns the configured token as plain text", async () => {
  const token = "openai-domain-verification-token";
  const response = openAiAppsChallengeResponse(
    new Request("https://api.logseq.io/.well-known/openai-apps-challenge"),
    { OPENAI_APPS_CHALLENGE: token },
  );

  assert.equal(response.status, 200);
  assert.equal(response.headers.get("content-type"), "text/plain; charset=utf-8");
  assert.equal(response.headers.get("cache-control"), "no-store");
  assert.equal(await response.text(), token);
});

test("OpenAI app domain challenge fails fast when the token is not configured", () => {
  assert.throws(
    () => openAiAppsChallengeResponse(
      new Request("https://api.logseq.io/.well-known/openai-apps-challenge"),
      {},
    ),
    /OPENAI_APPS_CHALLENGE is required/,
  );
});

test("OpenAI app domain challenge route does not match nested paths", async () => {
  const response = openAiAppsChallengeResponse(
    new Request("https://api.logseq.io/mcp/.well-known/openai-apps-challenge"),
    { OPENAI_APPS_CHALLENGE: "token" },
  );

  assert.equal(response, null);
});

test("OpenAI app domain challenge route only handles GET", () => {
  const response = openAiAppsChallengeResponse(
    new Request("https://api.logseq.io/.well-known/openai-apps-challenge", { method: "POST" }),
    { OPENAI_APPS_CHALLENGE: "token" },
  );

  assert.equal(response, null);
});

test("Code Mode derives decoded asset size instead of trusting the agent", () => {
  const url = semanticRequestUrl({
    method: "POST",
    path: "/api/v1/graphs/graph-1/assets",
    query: { encoding: "base64", size: 3, checksum: "a".repeat(64) },
    body: "AQIDBA==",
    rawBody: true,
  }, "https://staging.example/mcp");

  assert.equal(url.searchParams.get("size"), "4");
});

test("Code Mode preserves the plaintext size of encrypted asset packages", () => {
  const encrypted = '["~bAAAAAAAAAAAAAAAA","~b' + btoa("a".repeat(28)) + '"]';
  const url = semanticRequestUrl({
    path: "/api/v1/graphs/graph-1/assets",
    query: { encoding: "base64", size: 12, title: encrypted, checksum: "a".repeat(64) },
    body: btoa(encrypted),
  }, "https://api.logseq.io/mcp");
  assert.equal(url.searchParams.get("size"), "12");
});

test("Code Mode rejects invalid base64 before forwarding", () => {
  assert.throws(() => semanticRequestUrl({
    path: "/api/v1/graphs/graph-1/assets",
    query: { encoding: "base64", size: 1 },
    body: "not base64!",
  }, "https://staging.example/mcp"), /invalid base64/);

});

test("Code Mode always forwards base64 assets as a raw body", () => {
  const options = {
    path: "/api/v1/graphs/graph-1/assets",
    query: { encoding: "base64", size: 3 },
    body: "AQIDBA==",
  };
  const url = semanticRequestUrl(options, "https://staging.example/mcp");

  assert.equal(semanticRequestBody(options, url), "AQIDBA==");
});

test("Code Mode rejects paths that escape /api/v1/ after URL resolution", () => {
  // `new URL` resolves `/..`, so the check must run on the resolved pathname,
  // not on the raw string.
  for (const path of [
    "/api/v1/../../sync/graph-1/admin/reset",
    "/api/v1/../graphs",
    "/api/v1/..\\..\\sync",
    "/sync/graph-1/pull",
    "//evil.example/api/v1/graphs",
  ]) {
    assert.throws(
      () => semanticRequestUrl({ method: "GET", path }, "https://staging.example/mcp"),
      /Only Logseq server API paths are allowed/,
      path,
    );
  }
});

test("ChatGPT tool descriptors declare titles, impact, and per-tool auth", () => {
  const descriptors = chatGptToolDescriptors();
  const search = descriptors.find((tool) => tool.name === "search");
  const execute = descriptors.find((tool) => tool.name === "execute");

  assert.deepEqual(search.annotations, {
    readOnlyHint: true,
    openWorldHint: false,
    destructiveHint: false,
    idempotentHint: true,
  });
  assert.deepEqual(search.securitySchemes, [
    { type: "oauth2", scopes: ["logseq/read", "logseq/write"] },
  ]);
  assert.deepEqual(search._meta.securitySchemes, search.securitySchemes);

  assert.deepEqual(execute.annotations, {
    readOnlyHint: false,
    openWorldHint: false,
    destructiveHint: true,
  });
  assert.deepEqual(execute.securitySchemes, [
    { type: "oauth2", scopes: ["logseq/read", "logseq/write"] },
  ]);
  assert.deepEqual(execute._meta.securitySchemes, execute.securitySchemes);
});

test("ChatGPT tools require DB graph property semantics", () => {
  const descriptors = chatGptToolDescriptors().filter((tool) => ["search", "execute"].includes(tool.name));

  for (const tool of descriptors) {
    assert.match(tool.description, /DB graph/);
    assert.match(tool.description, /typed properties/);
    assert.match(tool.description, /key:: value/);
  }
});

test("ChatGPT tools describe the DB Task workflow", () => {
  const descriptors = chatGptToolDescriptors().filter((tool) => ["search", "execute"].includes(tool.name));

  for (const tool of descriptors) {
    assert.match(tool.description, /\/tasks/);
    assert.match(tool.description, /never use Markdown TODO/);
    assert.match(tool.description, /never use graph search to list tasks/);
  }
});

test("ChatGPT tools direct attachment uploads to the file-aware tool", () => {
  for (const tool of chatGptToolDescriptors().filter((descriptor) => ["search", "execute"].includes(descriptor.name))) {
    assert.match(tool.description, /upload_asset/);
    assert.match(tool.description, /never encode.*base64/i);
  }
});

test("ChatGPT exposes the asset attachment as an OpenAI file parameter", () => {
  const tool = chatGptToolDescriptors().find((descriptor) => descriptor.name === "upload_asset");

  assert.equal(tool.title, "Upload Logseq asset");
  assert.deepEqual(tool._meta["openai/fileParams"], ["file"]);
  assert.equal(tool.inputSchema.properties.file.type, "object");
  assert.deepEqual(tool.inputSchema.properties.file.required, ["download_url", "file_id"]);
  assert.deepEqual(tool.securitySchemes, [{ type: "oauth2", scopes: ["logseq/read", "logseq/write"] }]);
  assert.deepEqual(tool.annotations, {
    readOnlyHint: false,
    openWorldHint: true,
    destructiveHint: false,
    idempotentHint: false,
  });
});

test("ChatGPT asset upload preserves the original bytes and derives metadata", async () => {
  const original = new Uint8Array(106816);
  for (let index = 0; index < original.length; index += 1) original[index] = index % 251;
  const tempObjects = new Map();
  const bucket = {
    async put(key, body) {
      tempObjects.set(key, new Uint8Array(await new Response(body).arrayBuffer()));
    },
    async get(key) {
      const payload = tempObjects.get(key);
      return payload ? { body: new Response(payload).body } : null;
    },
    async delete(key) {
      tempObjects.delete(key);
    },
  };
  let semanticRequest;
  const result = await uploadChatGptAsset({
    graphId: "graph-1",
    pageId: "page-1",
    title: "Logseq Logo 2.0",
    file: {
      download_url: "https://files.openai.example/logo.jpg",
      file_id: "file-1",
      mime_type: "image/jpeg",
      file_name: "logo.jpg",
    },
  }, {
    origin: "https://api.logseq.io",
    authorization: "Bearer token",
    env: { LOGSEQ_SYNC_ASSETS: bucket },
    fetchFile: async () => new Response(original, {
      headers: { "content-length": String(original.byteLength), "content-type": "image/jpeg" },
    }),
    workerFetch: async (request) => {
      if (new URL(request.url).pathname === "/api/v1/graphs") {
        return Response.json({ graphs: [{ "graph-id": "graph-1", "graph-e2ee?": false }] });
      }
      semanticRequest = request;
      const uploaded = new Uint8Array(await request.arrayBuffer());
      assert.deepEqual(uploaded, original);
      return Response.json({ uuid: "asset-1", size: uploaded.byteLength }, { status: 201 });
    },
  });

  const url = new URL(semanticRequest.url);
  assert.equal(url.pathname, "/api/v1/graphs/graph-1/assets");
  assert.equal(url.searchParams.get("file-name"), "logo.jpg");
  assert.equal(url.searchParams.get("page-id"), "page-1");
  assert.equal(url.searchParams.get("title"), "Logseq Logo 2.0");
  assert.equal(url.searchParams.get("size"), "106816");
  assert.equal(url.searchParams.get("checksum"), "2845255da015e951337b70413a1af5b661c59e41cfe5ba4c64dd1b8168143b60");
  assert.equal(semanticRequest.headers.get("authorization"), "Bearer token");
  assert.equal(semanticRequest.headers.get("content-type"), "image/jpeg");
  assert.deepEqual(result, { uuid: "asset-1", size: 106816 });
  assert.equal(tempObjects.size, 0);
});

test("ChatGPT asset upload rejects missing length without buffering the file", async () => {
  await assert.rejects(() => uploadChatGptAsset({
    graphId: "graph-1",
    file: {
      download_url: "https://files.openai.example/logo.jpg",
      file_id: "file-1",
      file_name: "logo.jpg",
    },
  }, {
    origin: "https://api.logseq.io",
    env: { LOGSEQ_SYNC_ASSETS: {} },
    workerFetch: async () => Response.json({ graphs: [{ "graph-id": "graph-1", "graph-e2ee?": false }] }),
    fetchFile: async () => new Response(new Uint8Array([1, 2, 3])),
  }), /content-length/);
});

test("ChatGPT exposes a read-only image asset tool", () => {
  const tool = chatGptToolDescriptors().find((descriptor) => descriptor.name === "get_asset_image");

  assert.equal(tool.title, "Display Logseq image asset");
  assert.deepEqual(tool.annotations, {
    readOnlyHint: true,
    openWorldHint: false,
    destructiveHint: false,
    idempotentHint: true,
  });
  assert.deepEqual(tool.securitySchemes, [{ type: "oauth2", scopes: ["logseq/read"] }]);
});

test("ChatGPT image asset tool declares a UI resource for ordinary chat rendering", () => {
  const tool = chatGptToolDescriptors().find((descriptor) => descriptor.name === "get_asset_image");

  assert.ok(tool._meta?.ui);
  assert.equal(tool._meta.ui.resourceUri, "ui://widget/logseq-asset-image.html");
  assert.equal(tool._meta["openai/outputTemplate"], "ui://widget/logseq-asset-image.html");
  assert.equal(tool.outputSchema.type, "object");
  assert.deepEqual(tool.outputSchema.required, ["uuid", "title", "mimeType", "size"]);
});

test("MCP serverInfo advertises the Logseq icon from the worker origin", () => {
  const server = { server: { _serverInfo: { name: "logseq", version: "1.0.0" } } };

  setLogseqMcpServerInfoIcons(server, new Request("https://staging.example/mcp"));

  assert.deepEqual(server.server._serverInfo.icons, [{
    src: "https://staging.example/mcp/icon.png",
    mimeType: "image/png",
    sizes: ["192x192"],
  }]);
});

test("MCP icon response serves a PNG logo", async () => {
  const response = logseqIconResponse();
  const payload = new Uint8Array(await response.arrayBuffer());

  assert.equal(response.headers.get("content-type"), "image/png");
  assert.match(response.headers.get("cache-control"), /public/);
  assert.deepEqual([...payload.slice(0, 8)], [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]);
});

test("MCP requests with JSON-only Accept are upgraded for streamable HTTP discovery", () => {
  const request = new Request("https://staging.example/mcp", {
    method: "POST",
    headers: {
      accept: "application/json",
      "content-type": "application/json",
    },
    body: JSON.stringify({ jsonrpc: "2.0", id: 1, method: "tools/list", params: {} }),
  });

  const upgraded = ensureMcpAcceptHeader(request);

  assert.notEqual(upgraded, request);
  assert.equal(upgraded.headers.get("accept"), "application/json, text/event-stream");
  assert.equal(upgraded.headers.get("content-type"), "application/json");
});

test("MCP requests without Accept are upgraded for streamable HTTP discovery", () => {
  const request = new Request("https://staging.example/mcp", {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ jsonrpc: "2.0", id: 1, method: "tools/list", params: {} }),
  });

  const upgraded = ensureMcpAcceptHeader(request);

  assert.equal(upgraded.headers.get("accept"), "application/json, text/event-stream");
});

test("MCP requests that already support streamable HTTP are preserved", () => {
  const request = new Request("https://staging.example/mcp", {
    method: "POST",
    headers: {
      accept: "application/json, text/event-stream",
      "content-type": "application/json",
    },
    body: JSON.stringify({ jsonrpc: "2.0", id: 1, method: "tools/list", params: {} }),
  });

  assert.equal(ensureMcpAcceptHeader(request), request);
});


test("ChatGPT rejects encrypted graphs before downloading or storing plaintext attachments", async () => {
  let downloads = 0;
  let uploads = 0;
  await assert.rejects(() => uploadChatGptAsset({
    graphId: "graph-1",
    file: { download_url: "https://files.openai.example/logo.jpg", file_id: "file-1" },
  }, {
    origin: "https://api.logseq.io",
    authorization: "Bearer token",
    env: { LOGSEQ_SYNC_ASSETS: {
      put: async (_key, body) => { uploads += 1; await new Response(body).arrayBuffer(); },
      get: async () => ({ body: new Response(new Uint8Array([1, 2, 3])).body }),
      delete: async () => {},
    } },
    workerFetch: async (request) => {
      if (new URL(request.url).pathname !== "/api/v1/graphs") {
        return Response.json({ uuid: "asset-1" }, { status: 201 });
      }
      assert.equal(request.headers.get("authorization"), "Bearer token");
      return Response.json({ graphs: [{ "graph-id": "graph-1", "graph-e2ee?": true }] });
    },
    fetchFile: async () => {
      downloads += 1;
      return new Response(new Uint8Array([1, 2, 3]), { headers: { "content-length": "3" } });
    },
  }), /encrypted graphs/);
  assert.equal(downloads, 0);
  assert.equal(uploads, 0);
});
