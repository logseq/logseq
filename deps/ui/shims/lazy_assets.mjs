// Lazy static assets — fetched on demand instead of bundled into main.js.
// Kept in a .mjs shim (bound via require() inside function bodies in the
// OCaml sources) so import.meta.glob stays statically analyzable by the
// bundler and the node test build never resolves the specifier.

// One chunk per cljs tongue dict; en stays embedded in Dicts_gen.
const dictLoaders = import.meta.glob(
  ["../../../resources/dicts/*.edn", "!../../../resources/dicts/en.edn"],
  { query: "?raw", import: "default" },
);

// One chunk for the tabler icon-name table — only needed when the icon
// picker opens.
export function loadIconNames() {
  return import("../assets/icon-names.json?raw").then((m) => m.default);
}

// One chunk for the emoji-mart library (data lives in emoji-data.js,
// already external).
export function loadEmojiMart() {
  return import("emoji-mart");
}

// The vendored PDF.js files sit beside the entry bundle, including in
// published graphs. The viewer reads globalThis.pdfjsLib at evaluation.
export async function loadPdfJs() {
  const dir = new URL(/* @vite-ignore */ "./pdfjs/", import.meta.url);
  const lib = await import(/* @vite-ignore */ new URL("pdf.mjs", dir).href);
  await import(/* @vite-ignore */ new URL("pdf_viewer.mjs", dir).href);
  lib.GlobalWorkerOptions.workerSrc = new URL("pdf.worker.mjs", dir).href;
  return new URL("cmaps/", dir).href;
}

// CodeMirror 6 core, language catalog, and editor adapter as one lazy chunk
// fetched before the first editor mounts. Individual language implementations
// remain dynamic chunks inside @codemirror/language-data.
export function loadCmCore() {
  return import("./cm6_editor.mjs");
}

export function loadDictFile(name) {
  const load = dictLoaders[`../../../resources/dicts/${name}`];
  if (!load) return Promise.reject(new Error(`unknown i18n dict ${name}`));
  return load();
}
