import assert from "node:assert/strict";
import { mkdtempSync, readdirSync, readFileSync, rmSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { resolve, join, extname } from "node:path";
import { pathToFileURL } from "node:url";
import { chromium } from "playwright";

const root = resolve("static");
const types = {".html":"text/html", ".js":"text/javascript", ".mjs":"text/javascript", ".css":"text/css", ".wasm":"application/wasm", ".png":"image/png"};
const server = createServer((req, res) => {
  const path = decodeURIComponent(new URL(req.url, "http://local").pathname);
  const file = join(root, path === "/" ? "index.html" : path);
  let payload;
  try {
    payload = readFileSync(file);
  } catch {
    res.writeHead(404);
    res.end();
    return;
  }
  res.writeHead(200, {"content-type":types[extname(file)] ?? "application/octet-stream",
    "Cross-Origin-Opener-Policy":"same-origin", "Cross-Origin-Embedder-Policy":"require-corp"});
  res.end(payload);
});
const close = s => new Promise(r => s.close(r));
const listenEmpty = dir => {
  const s = createServer((req, res) => {
    const path = decodeURIComponent(new URL(req.url, "http://local").pathname);
    const file = join(dir, path === "/" ? "index.html" : path);
    let payload;
    try {
      payload = readFileSync(file);
    } catch {
      res.writeHead(404);
      res.end();
      return;
    }
    res.writeHead(200, {"content-type":"text/html"});
    res.end(payload);
  });
  return new Promise(r => s.listen(0, "127.0.0.1", () => r(s)));
};
await new Promise(r => server.listen(0, "127.0.0.1", r));
const browser = await chromium.launch({headless:true, channel:process.env.PLAYWRIGHT_CHANNEL ?? "chrome"});
try {
  const page = await browser.newPage();
  page.setDefaultTimeout(15000);
  const errors = [];
  page.on("pageerror", error => errors.push(error.stack));
  page.on("console", message => { if (message.type() === "error") console.log("App error:", message.text()); });
  await page.goto(`http://127.0.0.1:${server.address().port}`);
  const deadline = Date.now() + 15000;
  while (!(await page.evaluate(async () => window.logseq?.api &&
    (await window.logseq.api.get_current_graph(null,null,null,null))?.name))) {
    assert.ok(Date.now() < deadline, "Graph boot must finish before export");
    await page.waitForTimeout(50);
  }
  const pngB64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==";
  await page.evaluate(async () => {
    const api = window.logseq.api;
    await api.set_current_graph_configs({"publishing/all-pages-public?":true, "default-home":{"page":"Export home"}},null,null,null);
    await api.create_page("Export other", {}, {}, null);
    await api.insert_block("Export other", "Linked public destination", {}, null);
    await api.create_page("Private export", {"logseq.property/publishing-public?":false}, {}, null);
    await api.insert_block("Private export", "Private export sentinel", {}, null);
    await api.create_page("Export home", {}, {}, null);
    await api.insert_block("Export home", "Published from LUI **bold** 中😀 [[Export other]]", {}, null);
    await api.insert_block("Export home", "Image below", {}, null);
    location.hash = "#/page/Export%20home";
  });
  await page.getByText("Image below", {exact:true}).first().click();
  await page.keyboard.press("End");
  await page.keyboard.type(" /Upload an asset", {delay:35});
  const chooser = page.waitForEvent("filechooser");
  await page.locator("a.menu-link.chosen").filter({hasText:"Upload an asset"}).click();
  await (await chooser).setFiles({name:"leaf.png", mimeType:"image/png", buffer:Buffer.from(pngB64,"base64")});
  await page.locator(".page-blocks-inner img").first().waitFor();
  await page.keyboard.press("Escape");
  await page.keyboard.press("Meta+Shift+p");
  await page.locator(".cp__cmdk-search-input").fill("Export public graph pages as HTML");
  const download = page.waitForEvent("download");
  await page.locator(".cp__cmdk").getByText("Export public graph pages as HTML", {exact:true}).click();
  const result = await download;
  assert.equal(result.suggestedFilename(), "index.html");
  const exportDir = mkdtempSync(join(tmpdir(), "logseq-standalone-export-"));
  let exportServer;
  try {
    assert.deepEqual(readdirSync(exportDir), [], "export fixture starts as an empty folder");
    await result.saveAs(join(exportDir, "index.html"));
    assert.deepEqual(readdirSync(exportDir), ["index.html"], "standalone export must not need companion files");
    const bytes = readFileSync(join(exportDir, "index.html"));
    const html = bytes.toString("utf8");
    assert.ok(bytes.includes(Buffer.from("中😀", "utf8")), "downloaded HTML must be UTF-8 bytes");
    assert.match(html, /Published from LUI/);
    assert.match(html, /<b>bold<\/b>/);
    assert.match(html, /Linked public destination/);
    assert.ok(!html.includes("Private export sentinel"));

    assert.ok(html.includes(`data:image/png;base64,${pngB64}`), "public image must be embedded");
    assert.ok(!html.includes("static/js/main.js"), "standalone export must not reference the app shell");
    assert.ok(!html.includes("<script"), "standalone export must not depend on JavaScript");
    assert.deepEqual(errors, []);

    exportServer = await listenEmpty(exportDir);
    const missing = [];
    const site = await browser.newPage();
    site.on("response", response => { if (response.status() === 404) missing.push(response.url()); });
    await site.goto(`http://127.0.0.1:${exportServer.address().port}`);
    await site.getByText("Published from LUI", {exact:false}).waitFor();
    await site.getByText("Linked public destination", {exact:true}).waitFor();
    assert.equal(await site.getByText("Private export sentinel", {exact:false}).count(), 0);
    await site.waitForFunction(() => {
      const image = document.querySelector('img[src^="data:image/png;base64,"]');
      return image?.complete && image.naturalWidth === 1;
    });
    await site.locator('section a[href^="#/page/"]').filter({hasText:"Export other"}).first().click();
    await site.waitForFunction(() => document.querySelector(":target")?.textContent.includes("Linked public destination"));
    assert.deepEqual(missing, [], "standalone site must not request missing companion files");
    await site.close();

    const filePage = await browser.newPage();
    await filePage.goto(pathToFileURL(join(exportDir, "index.html")).href);
    await filePage.getByText("Published from LUI", {exact:false}).waitFor();
    await filePage.locator('section a[href^="#/page/"]').filter({hasText:"Export other"}).first().click();
    await filePage.waitForFunction(() => document.querySelector(":target")?.textContent.includes("Linked public destination"));
    assert.equal(await filePage.getByText("Private export sentinel", {exact:false}).count(), 0);
    await filePage.close();
    console.log("Publishing export: standalone UTF-8 HTML, embedded public image, navigation, empty folder and file:// passed");
  } finally {
    if (exportServer) await close(exportServer);
    rmSync(exportDir, {recursive:true, force:true});
  }
} finally {
  await browser.close();
  await close(server);
}
