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
import { existsSync, readdirSync, rmSync } from "node:fs";
import { builtinModules } from "node:module";
import { join, resolve } from "node:path";
import { defineConfig } from "vite";
import { browserVectorBackend } from "../db-worker/browser-platform.mjs";
import { cacheSafeStaticAssets } from "./scripts/cache-static-assets.mjs";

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
