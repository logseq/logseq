#!/usr/bin/env node
// Rewrites stable static asset references with content-version query strings.
// Vite runs this after bundling; the CSS build also runs it so rebuilding CSS
// after Vite cannot leave stale or unversioned asset references behind.
import { createHash } from "node:crypto";
import { copyFileSync, cpSync, existsSync, readdirSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs";
import { dirname, join, relative, resolve } from "node:path";
import { pathToFileURL } from "node:url";

function fileHash(path) {
  return createHash("sha256").update(readFileSync(path)).digest("hex").slice(0, 12);
}

function withVersion(url, hash) {
  const [withoutFragment, fragment = ""] = url.split("#", 2);
  const [path] = withoutFragment.split("?", 1);
  return `${path}?v=${hash}${fragment ? `#${fragment}` : ""}`;
}

function hashDirectory(root) {
  const hash = createHash("sha256");
  const visit = (directory) => {
    for (const entry of readdirSync(directory, { withFileTypes: true })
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

function versionPdfJsDirectory(staticRoot) {
  const jsDir = resolve(staticRoot, "js");
  const source = resolve(jsDir, "pdfjs");
  if (!existsSync(source)) return null;
  const hash = hashDirectory(source);
  const target = resolve(jsDir, `pdfjs-${hash}`);
  if (existsSync(target)) rmSync(target, { recursive: true, force: true });
  cpSync(source, target, { recursive: true });
  for (const entry of readdirSync(jsDir, { withFileTypes: true })) {
    if (/^pdfjs-[0-9a-f]{12}$/.test(entry.name) && entry.name !== `pdfjs-${hash}`) {
      rmSync(join(jsDir, entry.name), { recursive: true, force: true });
    }
  }
  return hash;
}

function imageAssetVersions(staticRoot) {
  const imgRoot = resolve(staticRoot, "img");
  if (!existsSync(imgRoot)) return {};
  const versions = {};
  const visit = (directory) => {
    for (const entry of readdirSync(directory, { withFileTypes: true })
        .sort((left, right) => left.name.localeCompare(right.name))) {
      const path = join(directory, entry.name);
      if (entry.isDirectory()) visit(path);
      else if (entry.isFile()) {
        const name = `img/${relative(imgRoot, path).replaceAll("\\", "/")}`;
        versions[name] = fileHash(path);
      }
    }
  };
  visit(imgRoot);
  return versions;
}

function emittedEntry(outDir, bundle) {
  const bundleEntry = Object.values(bundle || {}).find((output) =>
    output.type === "chunk" && output.isEntry);
  if (bundleEntry) return bundleEntry;
  if (!existsSync(outDir)) return null;
  const fileName = readdirSync(outDir)
    .filter((name) => /^main-[A-Za-z0-9_-]+\.js$/.test(name))
    .sort()
    .at(-1);
  return fileName ? { fileName } : null;
}

export function cacheSafeStaticAssets(outDir, bundle) {
  const staticRoot = resolve(outDir, "..");
  const indexPath = resolve(staticRoot, "index.html");
  if (!existsSync(indexPath)) return;

  const hashLocalAsset = (basePath, url) => {
    if (!url || /^(?:[a-z]+:)?\/\//i.test(url) || url.startsWith("data:")
        || url.startsWith("#")) return url;
    const clean = url.split("#", 1)[0].split("?", 1)[0];
    if (!clean || clean.startsWith("/")) return url;
    const assetPath = resolve(dirname(basePath), clean);
    return existsSync(assetPath) && statSync(assetPath).isFile()
      ? withVersion(url, fileHash(assetPath))
      : url;
  };

  const cssDir = resolve(staticRoot, "css");
  if (existsSync(cssDir)) {
    for (const name of ["tabler-icons.min.css", "inter.css", "style.css"]) {
      const cssPath = resolve(cssDir, name);
      if (!existsSync(cssPath)) continue;
      const css = readFileSync(cssPath, "utf8");
      const rewritten = css.replace(/url\((['"]?)([^'")]+)\1\)/g,
        (match, quote, url) => `url(${quote}${hashLocalAsset(cssPath, url)}${quote})`);
      if (rewritten !== css) writeFileSync(cssPath, rewritten);
    }
  }

  let html = readFileSync(indexPath, "utf8");
  const entry = emittedEntry(outDir, bundle);
  if (entry) {
    html = html.replace(/\.\/js\/(?:main(?:-[A-Za-z0-9_-]+)?\.js)(?:\?v=[0-9a-f]+)?/,
      `./js/${entry.fileName}`);
    // Publishing still references its historical stable module path. Keep it as
    // a compatibility copy; the application shell itself uses the hashed entry.
    copyFileSync(resolve(outDir, entry.fileName), resolve(outDir, "main.js"));
    const sourceMap = resolve(outDir, `${entry.fileName}.map`);
    if (existsSync(sourceMap)) copyFileSync(sourceMap, resolve(outDir, "main.js.map"));
  }
  html = html.replace(
    /(src|href)=(['"])(\.\/(?:css|img|js)\/[^'"]+)\2/g,
    (match, attr, quote, url) => `${attr}=${quote}${hashLocalAsset(indexPath, url)}${quote}`,
  );
  html = html.replace(/<script>window\.__LOGSEQ_CACHE_MANIFEST__=.*?<\/script>\n?/, "");
  const pdfJsVersion = versionPdfJsDirectory(staticRoot);
  const hashIfPresent = (path) => existsSync(path) ? fileHash(path) : null;
  const manifest = {
    images: imageAssetVersions(staticRoot),
    pdfJsVersion,
    worker: hashIfPresent(resolve(staticRoot, "js/db-worker.js")),
    sqliteWasm: hashIfPresent(resolve(staticRoot, "js/sqlite3.wasm")),
  };
  const injection = `<script>window.__LOGSEQ_CACHE_MANIFEST__=${JSON.stringify(manifest)}</script>\n`;
  const anchor = '<script src="./js/magic_portal.js';
  const anchorAt = html.indexOf(anchor);
  html = anchorAt >= 0
    ? html.slice(0, anchorAt) + injection + html.slice(anchorAt)
    : injection + html;
  writeFileSync(indexPath, html);
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  cacheSafeStaticAssets(resolve(import.meta.dirname, "../../../static/js"));
}
