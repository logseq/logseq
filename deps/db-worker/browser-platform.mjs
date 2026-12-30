import { dirname, isAbsolute, resolve } from "node:path";

// The worker always passes sqlite-wasm a locateFile for the separate
// sqlite3.wasm. Vite would otherwise also inline an unused copy as base64.
export function externalSqliteWasm() {
  return {
    name: "external-sqlite-wasm",
    enforce: "pre",
    transform(code, id) {
      if (!/\/sqlite-wasm\/dist\/index\.mjs$/.test(id)) return null;
      const source = 'new URL("sqlite3.wasm", import.meta.url)';
      if (!code.includes(source)) this.error("sqlite-wasm no longer has its default wasm URL");
      return {
        code: code.replace(source, 'new URL(/* @vite-ignore */ "sqlite3.wasm", import.meta.url)'),
        map: null,
      };
    },
  };
}

// Select the browser's absent vector capability before following Node
// imports. Both the worker and publishing read API use this platform boundary.
export function browserVectorBackend() {
  return {
    name: "browser-vector-backend",
    enforce: "pre",
    resolveId(id, importer) {
      if (!isAbsolute(id) && (!id.startsWith(".") || !importer)) return null;
      const file = isAbsolute(id) ? id : resolve(dirname(importer), id);
      if (!/\/runtime\/melange\/(vector_index|embedding)\.js$/.test(file)) return null;
      return file.replace(/\.js$/, "_browser.js");
    },
  };
}
