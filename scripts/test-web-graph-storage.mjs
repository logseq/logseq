// Run after pnpm db-worker:build. Each browser uses an isolated OPFS profile.
import assert from "node:assert/strict";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { DatabaseSync } from "node:sqlite";
import test from "node:test";
import { zstdDecompressSync } from "node:zlib";
import { chromium, webkit } from "playwright";
import transit from "transit-js";

const modules = "deps/db-worker/node_modules";
const writer = transit.writer("json");
const reader = transit.reader("json");
const kw = transit.keyword;
const repo = "logseq_db_web-storage";
const site = createServer((req, res) => {
  const path = new URL(req.url, "http://localhost").pathname;
  res.setHeader("Cross-Origin-Opener-Policy", "same-origin");
  res.setHeader("Cross-Origin-Embedder-Policy", "require-corp");
  if (path === "/") return res.writeHead(200, { "content-type": "text/html" }).end("<!doctype html>");
  if (path === "/comlink.mjs")
    return res.writeHead(200, { "content-type": "text/javascript" }).end(readFileSync(modules + "/comlink/dist/esm/comlink.mjs"));
  if (path.endsWith("/sqlite3.wasm"))
    return res.writeHead(200, { "content-type": "application/wasm" }).end(readFileSync(modules + "/@sqlite.org/sqlite-wasm/dist/sqlite3.wasm"));
  if (/^\/(?:(?:chunks|assets)\/)?[\w-]+\.js$/.test(path))
    return res.writeHead(200, { "content-type": "text/javascript" }).end(readFileSync("static/js" + path));
  res.writeHead(404).end();
});

test.before(() => new Promise(resolve => site.listen(0, "127.0.0.1", resolve)));
test.after(() => site.close());

for (const browser of [chromium, webkit]) {
  test(browser.name() + " reopens compressed and legacy graphs", { timeout: 60000 }, async t => {
    const dir = mkdtempSync(join(tmpdir(), "web-graph-"));
    t.after(() => rmSync(dir, { recursive: true, force: true }));
    const context = await browser.launchPersistentContext("", { headless: true });
    t.after(() => context.close());
    const page = await context.newPage();
    await page.goto("http://127.0.0.1:" + site.address().port);
    const invoke = (name, ...args) => page.evaluate(([name, args]) =>
      window.api.remoteInvoke("thread-api/" + name, args), [name, writer.write(args)]);
    const start = async () => {
      await page.evaluate(async () => {
        const comlink = await import("/comlink.mjs");
        window.worker?.terminate();
        window.worker = new Worker("/db-worker.js", { type: "module" });
        comlink.expose({ remoteInvoke: async () => "null" }, window.worker);
        window.api = comlink.wrap(window.worker);
      });
      await invoke("init");
    };
    const open = name => invoke("create-or-open-db", name, transit.map());
    const edit = (name, text) => invoke("transact", name, [
      transit.map([kw("db/ident"), kw("logseq.kv/storage-probe"), kw("kv/value"), text]),
    ], transit.map(), transit.map());
    const query = async name => reader.read(await invoke("q", name, [
      "[:find ?v . :where [?e :db/ident :logseq.kv/storage-probe] [?e :kv/value ?v]]",
    ]));
    const value = "中文🌏".repeat(1000);
    await start();
    await open(repo);
    await edit(repo, value);
    await invoke("close-db", repo);
    await start();
    await open(repo);
    assert.equal(await query(repo), value);

    const file = join(dir, "db.sqlite");
    const bytes = await page.evaluate(async name =>
      Array.from(await window.api.remoteInvokeBinary("thread-api/export-db-binary", name)), repo);
    writeFileSync(file, Buffer.from(bytes));
    const db = new DatabaseSync(file);
    try {
      const rows = db.prepare("select addr,content from kvs where typeof(content)='blob'").all();
      assert(rows.length > 0);
      const update = db.prepare("update kvs set content=? where addr=?");
      for (const { addr, content } of rows) {
        const text = zstdDecompressSync(content).toString();
        JSON.parse(text);
        update.run(text, addr);
      }
      db.exec("drop table kvs_storage; vacuum");
    } finally {
      db.close();
    }

    await invoke("close-db", repo);
    await start();
    const legacy = repo + "-legacy";
    await page.evaluate(([name, data]) =>
      window.api.remoteInvokeBinary("thread-api/import-db-binary", name, new Uint8Array(data)),
    [legacy, Array.from(readFileSync(file))]);
    await open(legacy);
    assert.equal(await query(legacy), value);
    await edit(legacy, "after upgrade");
    await invoke("close-db", legacy);
    await start();
    await open(legacy);
    assert.equal(await query(legacy), "after upgrade");
  });
}
