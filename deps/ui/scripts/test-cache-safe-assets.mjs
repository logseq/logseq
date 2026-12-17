// Verifies the production static asset cache contract after a full web build.

import {createHash} from "node:crypto";
import {existsSync, readdirSync, readFileSync, statSync} from "node:fs";
import {dirname, join, relative, resolve} from "node:path";
import {fileURLToPath} from "node:url";

const uiRoot = resolve(fileURLToPath(new URL("..", import.meta.url)));
const repoRoot = resolve(uiRoot, "../..");
const staticRoot = join(repoRoot, "static");
const indexPath = join(staticRoot, "index.html");
const violations = [];

function fail(message) {
  violations.push(message);
}

function fileHash(path) {
  return createHash("sha256").update(readFileSync(path)).digest("hex").slice(0, 12);
}

function hashDirectory(root) {
  const hash = createHash("sha256");
  const visit = (directory) => {
    for (const entry of readdirSync(directory, {withFileTypes: true})
      .sort((left, right) => left.name.localeCompare(right.name))) {
      const path = join(directory, entry.name);
      if (entry.isDirectory()) visit(path);
      else if (entry.isFile()) {
        hash.update(relative(root, path).replaceAll("\\", "/"));
        hash.update("\0");
        hash.update(readFileSync(path));
        hash.update("\0");
      }
    }
  };
  visit(root);
  return hash.digest("hex").slice(0, 12);
}

function splitUrl(url) {
  const [withoutFragment, fragment = ""] = url.split("#", 2);
  const [path, query = ""] = withoutFragment.split("?", 2);
  return {path, query, fragment};
}

function checkVersionedReference(basePath, url, label) {
  if (!url || /^(?:[a-z]+:)?\/\//i.test(url) || url.startsWith("data:")
      || url.startsWith("#")) return;
  const {path, query} = splitUrl(url);
  if (!path || path.startsWith("/")) return;
  const assetPath = resolve(dirname(basePath), path);
  if (!existsSync(assetPath) || !statSync(assetPath).isFile()) return;
  const match = query.match(/(?:^|&)v=([0-9a-f]{12})(?:&|$)/);
  if (!match) {
    fail(`${label} reference is not content-versioned: ${url}`);
    return;
  }
  if (match[1] !== fileHash(assetPath)) {
    fail(`${label} reference has a stale content version: ${url}`);
  }
}

if (!existsSync(indexPath)) {
  throw new Error("Missing static/index.html; run the full web build first");
}

const html = readFileSync(indexPath, "utf8");
const references = [...html.matchAll(/(?:src|href)=(['"])(\.\/(?:css|img|js)\/[^'"]+)\1/g)]
  .map(([, , url]) => url);
if (references.length === 0) fail("index.html has no local static asset references");
for (const url of references) checkVersionedReference(indexPath, url, "index.html");

const entryReference = references.find((url) => url.includes("/js/main"));
if (!entryReference) fail("index.html does not reference the main entry");
else {
  const {path} = splitUrl(entryReference);
  if (!/main-[A-Za-z0-9_-]+\.js$/.test(path)) {
    fail(`main entry is not content hashed: ${path}`);
  }
  const entryPath = resolve(staticRoot, path.slice(2));
  if (existsSync(entryPath)) {
    const entry = readFileSync(entryPath, "utf8");
    const chunkMatch = entry.match(/ui-chunks\/(code_mirror_ml-[^"'`]+\.js)/);
    if (!chunkMatch) fail("main entry does not lazy-load a separate code_mirror_ml chunk");
    else {
      if (!/^code_mirror_ml-[A-Za-z0-9_-]+\.js$/.test(chunkMatch[1])) {
        fail(`code editor chunk is not content hashed: ${chunkMatch[1]}`);
      }
      if (!existsSync(join(staticRoot, "js", "ui-chunks", chunkMatch[1]))) {
        fail(`lazy code editor chunk is missing: ${chunkMatch[1]}`);
      }
    }
  }
}

for (const url of references.filter((url) => url.includes("/css/"))) {
  const {path} = splitUrl(url);
  const cssPath = resolve(staticRoot, path.slice(2));
  if (!existsSync(cssPath)) continue;
  const css = readFileSync(cssPath, "utf8");
  for (const [, , assetUrl] of css.matchAll(/url\((['"]?)([^'")]+)\1\)/g)) {
    checkVersionedReference(cssPath, assetUrl, `${path} url()`);
  }
}

const manifestMatch = html.match(/window\.__LOGSEQ_CACHE_MANIFEST__=(\{.*?\})<\/script>/);
if (!manifestMatch) {
  fail("index.html does not install the cache manifest");
} else {
  const manifest = JSON.parse(manifestMatch[1]);
  for (const [name, version] of Object.entries(manifest.images || {})) {
    const path = join(staticRoot, name);
    if (!existsSync(path)) fail(`cache manifest references missing image ${name}`);
    else if (fileHash(path) !== version) fail(`cache manifest has a stale image version for ${name}`);
  }
  for (const [key, path] of [["worker", "js/db-worker.js"], ["sqliteWasm", "js/sqlite3.wasm"]]) {
    if (!/^[0-9a-f]{12}$/.test(manifest[key] || "")) {
      fail(`cache manifest has no ${path} content version`);
    } else {
      const assetPath = join(staticRoot, path);
      if (!existsSync(assetPath)) fail(`cache manifest references missing ${path}`);
      else if (fileHash(assetPath) !== manifest[key]) fail(`cache manifest has a stale ${path} version`);
    }
  }
  if (!/^[0-9a-f]{12}$/.test(manifest.pdfJsVersion || "")) {
    fail("cache manifest has no pdf.js content version");
  } else {
    const directory = join(staticRoot, "js", `pdfjs-${manifest.pdfJsVersion}`);
    if (!existsSync(directory)) fail(`versioned pdf.js directory is missing: pdfjs-${manifest.pdfJsVersion}`);
    else if (hashDirectory(directory) !== manifest.pdfJsVersion) {
      fail("versioned pdf.js directory content does not match its manifest hash");
    }
    for (const name of ["pdf.mjs", "pdf.worker.mjs", "pdf_viewer.mjs", "cmaps"]) {
      if (!existsSync(join(directory, name))) fail(`versioned pdf.js directory is missing ${name}`);
    }
  }
}

if (violations.length) {
  console.error(`cache-safe asset contract failed:\n- ${violations.join("\n- ")}`);
  process.exit(1);
}
console.log(`cache-safe asset contract passed (${references.length} index references)`);
