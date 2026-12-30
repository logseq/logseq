// Bundles the Melange-emitted CommonJS tree into the files the
// app loads:
//   --mode node    -> static/db-worker-node.js (the standalone daemon
//                     entry spawned by graph-lifecycle; calls
//                     Db_worker_node.main on load — see js_api/entry_node.ml)
//   --mode browser -> static/js/db-worker.js (the worker script the
//                     UI thread spawns; installs the Comlink surface
//                     on load — see js_api/entry_worker.ml)
// Build order: `dune build js_api` (deps/db-worker — plain `dune build`
// does not run the melange emit) then `vite build --mode ...`.
import { execFileSync } from "node:child_process";
import { builtinModules, isBuiltin } from "node:module";
import { resolve } from "node:path";
import { defineConfig } from "vite";
import { browserVectorBackend, externalSqliteWasm } from "./browser-platform.mjs";

const browserEntry = resolve(
  import.meta.dirname,
  "js_api/entry_browser.mjs",
);

const nodeEntry = resolve(
  import.meta.dirname,
  "_build/default/js_api/js_api/js_api/entry_node.js",
);

// Node 22 exposes node:sqlite but some releases omit sqlite from
// builtinModules. isBuiltin is authoritative for prefixed imports; keep the
// explicit list for the browser alias below, which cannot use a predicate.
const builtinModuleNames = [
  ...new Set([
    ...builtinModules,
    ...(isBuiltin("node:sqlite") ? ["sqlite"] : []),
  ]),
];

const nodeBuiltins = [
  ...builtinModuleNames,
  ...builtinModuleNames.map((moduleName) => `node:${moduleName}`),
];

const nodeExternalsStub = resolve(
  import.meta.dirname,
  "stubs/node-externals.mjs",
);

// Match shadow's build-metadata-hook and cli/vite.config.mjs: the
// daemon's /healthz revision must equal the caller's baked revision or
// graph-lifecycle retires the worker as outdated.
function gitRevision() {
  try {
    return execFileSync("git", ["describe", "--long", "--always", "--dirty"], {
      cwd: resolve(import.meta.dirname, "../.."),
      encoding: "utf8",
      stdio: ["ignore", "pipe", "ignore"],
    }).trim();
  } catch {
    return "dev";
  }
}

const buildTime = process.env.LOGSEQ_BUILD_TIME ?? new Date().toISOString();
const revision = process.env.LOGSEQ_REVISION ?? gitRevision();

// The bundle sets its own env defaults before the body runs so
// common-version's runtime env lookup reports the build metadata.
// Guarded: the browser worker has no process global.
const metadataIntro = `typeof process!=="undefined"&&(process.env.LOGSEQ_BUILD_REVISION??=${JSON.stringify(
  revision,
)},process.env.LOGSEQ_BUILD_TIME??=${JSON.stringify(buildTime)});`;

export default defineConfig(({ mode }) => {
  if (mode === "node") {
    return {
      build: {
        lib: {
          entry: nodeEntry,
          formats: ["cjs"],
          fileName: () => "db-worker-node.js",
        },
        outDir: resolve(import.meta.dirname, "../../static"),
        emptyOutDir: false,
        target: "node22",
        minify: true,
        sourcemap: false,
        rollupOptions: {
          // Keytar stays a runtime require and loads only when its
          // credential capability is used.
          external: (id) => id === "keytar" || nodeBuiltins.includes(id),
          output: {
            exports: "auto",
            codeSplitting: false,
            intro: metadataIntro,
          },
        },
      },
    };
  }

  return {
    // Relative base: sqlite-wasm resolves its vfs worker + wasm URLs
    // off import.meta.url, so assets land next to db-worker.js under
    // the app's origin. ES format + code splitting: mobile Safari
    // workers overflow their small stack compiling a single multi-MB
    // classic script (RangeError before the first statement runs);
    // module workers parse chunk files independently.
    base: "./",
    build: {
      lib: {
        entry: browserEntry,
        formats: ["es"],
        fileName: () => "db-worker.js",
      },
      outDir: resolve(import.meta.dirname, "../../static/js"),
      emptyOutDir: false,
      minify: true,
      sourcemap: false,
      rollupOptions: {
        output: {
          intro: metadataIntro,
          chunkFileNames: "chunks/[name]-[hash].js",
          // ES library mode preserves whitespace unless the output itself
          // requests minification. This bundle goes directly to browsers.
          minify: true,
          // Single-file worker: fine-grained chunking split the module
          // graph into ~77 files ~37 levels deep, which resolved as a
          // serial network waterfall at boot — slower startup than the
          // multi-MB parse it was guarding against on mobile Safari.
          advancedChunks: {
            groups: [{ name: "w", test: /[\s\S]*/ }],
          },
        },
      },
    },
    plugins: [browserVectorBackend(), externalSqliteWasm()],
    resolve: {
      alias: [
        // Node-only modules are only reached under Node runtime
        // detection (see runtime/melange/sqlite.ml is_node); stub all
        // node builtins out so the shared melange modules bundle for
        // browser.
        {
          find: new RegExp(
            `^(node:)?(${builtinModuleNames.join("|")})$`,
          ),
          replacement: nodeExternalsStub,
        },
        { find: /^keytar$/, replacement: nodeExternalsStub },
      ],
    },
  };
});
