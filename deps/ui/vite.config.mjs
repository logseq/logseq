// Bundles the Melange-emitted ESM tree into hashed web assets (+ lazy
// chunks for i18n dicts and the codemirror-ml editor), loaded by
// resources/index.html as a module script.
// Build order: `dune build js_api` (in deps/db-worker),
// `dune build js_app` (in deps/ui), then `vite build`.
// Modes:
//   vite build                      -> dev bundle: readable, full sourcemaps,
//                                    logseq_dev=true (cljs dev? equivalent)
//   vite build --mode production    -> release bundle: minified, hidden
//     (npm run build:production)      sourcemap, logseq_dev=false
// vite defaults env.mode to "production" for every build, so the flag is
// detected on argv, not through ConfigEnv.mode.
import { execSync } from "node:child_process";
import { createHash } from "node:crypto";
import { existsSync, copyFileSync, cpSync, readdirSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs";
import { builtinModules } from "node:module";
import { dirname, join, relative, resolve } from "node:path";
import { defineConfig } from "vite";
import { browserVectorBackend } from "../db-worker/browser-platform.mjs";

const entry = resolve(
  import.meta.dirname,
  "_build/default/js_app/js_app/js_app/main.js",
);

let revision = "";
try {
  revision = execSync("git rev-parse --short=9 HEAD", {
    cwd: import.meta.dirname,
  })
    .toString()
    .trim();
} catch {}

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

function cleanGeneratedAssets(outDir) {
  // Rolldown cannot empty these shared output directories. Hashed web
  // artifacts are confined to ui-chunks/ui-assets plus main-*.js, so remove stale
  // copies before every build instead of letting them accumulate.
  for (const directory of [resolve(outDir, "ui-chunks"), resolve(outDir, "ui-assets")]) {
    rmSync(directory, { recursive: true, force: true });
  }
  if (!existsSync(outDir)) return;
  for (const entry of readdirSync(outDir, { withFileTypes: true })) {
    if (/^main-[A-Za-z0-9_-]+\.js(?:\.map)?$/.test(entry.name)) {
      rmSync(join(outDir, entry.name), { force: true });
    }
  }
}

function cacheSafeStaticAssets(outDir, bundle) {
  // Vite hashes the JavaScript it emits. The application shell still references
  // static resources by stable paths, so rewrite those references in the copied
  // index and in CSS url() references with content-version query strings.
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
  const entry = Object.values(bundle || {}).find((output) =>
    output.type === "chunk" && output.isEntry);
  if (entry) {
    html = html.replace(/\.\/js\/(?:main(?:-[A-Za-z0-9_-]+)?\.js)(?:\?v=[0-9a-f]+)?/,
      `./js/${entry.fileName}`);
    // Publishing still references its historical stable module path. Keep it as
    // a compatibility copy; the application shell itself uses the hashed entry.
    copyFileSync(resolve(outDir, entry.fileName), resolve(outDir, "main.js"));
    const sourceMap = resolve(outDir, `${entry.fileName}.map`);
    if (existsSync(sourceMap)) copyFileSync(sourceMap, resolve(outDir, "main.js.map"));
  }
  const rewritten = html.replace(
    /(src|href)=(['"])(\.\/(?:css|img|js)\/[^'"]+)\2/g,
    (match, attr, quote, url) => `${attr}=${quote}${hashLocalAsset(indexPath, url)}${quote}`,
  );
  html = rewritten;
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

function cliMode() {
  const args = process.argv.slice(2);
  const idx = args.indexOf("--mode");
  if (idx !== -1) return args[idx + 1];
  const inline = args.find((arg) => arg.startsWith("--mode="));
  return inline ? inline.slice("--mode=".length) : undefined;
}

export default defineConfig(() => {
  const desktop = cliMode() === "desktop";
  const production = desktop || cliMode() === "production";
  return {
    plugins: [browserVectorBackend(), {
      name: "cache-safe-static-assets",
      outputOptions(options) {
        if (options.dir) cleanGeneratedAssets(options.dir);
      },
      writeBundle(outputOptions, bundle) {
        if (outputOptions.dir) cacheSafeStaticAssets(outputOptions.dir, bundle);
      },
    }, ...(desktop ? [{
      name: "native-desktop-database-contract",
      generateBundle(_options, bundle) {
        for (const [name, output] of Object.entries(bundle)) {
          if (/\.wasm$/i.test(name) || (output.type === "chunk" &&
              /sqlite3InitModule|OpfsSAHPool|sqlite3\.wasm|sqlite-wasm/.test(output.code))) {
            throw new Error(`Browser SQLite/WASM entered the native desktop bundle: ${name}`);
          }
        }
        this.emitFile({type: "asset", fileName: "desktop-build.json",
          source: JSON.stringify({database: "native-sqlite", browser_worker: false})});
      },
    }] : [])],
    resolve: {
      alias: [
        { find: new RegExp(`^(node:)?(${builtinModules.join("|")})$`),
          replacement: resolve(import.meta.dirname, "../db-worker/stubs/node-externals.mjs") },
        // Node-only native addon; Melange secret_store only loads it under
        // Node detection. Mirror db-worker vite so the browser UI bundle
        // never tries to parse keytar.node.
        { find: /^keytar$/,
          replacement: resolve(import.meta.dirname, "../db-worker/stubs/node-externals.mjs") },
        { find: "lui-shims/publishing-db",
          replacement: resolve(import.meta.dirname,
            desktop ? "desktop/publishing_native.mjs" : "shims/publishing_db.mjs") },
        {
          // Stdlib.Printf -> mini interpreter (shims/printf.js), so the
          // full camlinternalFormat runtime stays out of the bundle.
          // Matches "melange/printf.js" and relative "./printf.js"
          // specifiers; nothing else in the tree is named printf.js.
          find: /^(.*\/)?printf\.js$/,
          replacement: resolve(import.meta.dirname, "shims/printf.js"),
        },
        {
          // Lazy dict/asset chunk loaders (shims/lazy_assets.mjs).
          find: "lui-shims/lazy-assets",
          replacement: resolve(import.meta.dirname, "shims/lazy_assets.mjs"),
        },
      ],
    },
    define: {
      "globalThis.logseq_revision": JSON.stringify(revision),
      // cljs config/dev? = dev-release? || goog.DEBUG — true in dev
      // bundles, false in release.
      logseq_dev: production ? "false" : "true",
      // @tanstack/virtual-core's esm build reads process.env.NODE_ENV;
      // browsers have no process, so substitute a literal.
      "process.env.NODE_ENV": '"production"',
    },
    build: {
      lib: {
        entry,
        formats: ["es"],
      },
      outDir: resolve(import.meta.dirname, desktop ? "../../_build/desktop-web/ui-js" : "../../static/js"),
      emptyOutDir: desktop,
      minify: production,
      // cljs release emitted main.js.map next to the bundle and the
      // deploy pipeline stripped it before shipping; "hidden" keeps the
      // map on disk for symbolication without a sourceMappingURL comment
      // in the shipped file.
      sourcemap: production ? "hidden" : true,
      rollupOptions: {
        output: {
          entryFileNames: desktop ? "main.js" : "[name]-[hash].js",
          chunkFileNames: "ui-chunks/[name]-[hash].js",
          assetFileNames: "ui-assets/[name]-[hash][ext]",
          // These are application bundles. Vite's ES library default
          // preserves whitespace for downstream library consumers.
          // A single wide glyph otherwise widens the entire script source in V8.
          ...(production ? { minify: { codegen: { asciiOnly: true, removeWhitespace: true } } } : {}),
        },
      },
    },
  };
});
