// Browser contract test for the lazy codemirror-ml editor chunk.
// Run after `pnpm build:production` or another Vite build that emits static/js/ui-chunks.

import {existsSync, readFileSync} from "node:fs";
import {createServer} from "node:http";
import {extname, join, normalize, resolve} from "node:path";
import {fileURLToPath} from "node:url";
import {chromium} from "playwright";

const uiRoot = resolve(fileURLToPath(new URL("..", import.meta.url)));
const repoRoot = resolve(uiRoot, "../..");
const staticRoot = join(repoRoot, "static");
const chunksDir = join(staticRoot, "js", "ui-chunks");

if (!existsSync(chunksDir)) {
  throw new Error("Missing static/js/ui-chunks; run deps/ui build first");
}

const indexHtml = readFileSync(join(staticRoot, "index.html"), "utf8");
const entryMatch = indexHtml.match(/\.\/js\/(main-[^"']+\.js|main\.js)(?:\?v=[0-9a-f]+)?/);
if (!entryMatch) {
  throw new Error("Missing main entry reference in static/index.html");
}
const entry = readFileSync(join(staticRoot, "js", entryMatch[1]), "utf8");
const chunkMatch = entry.match(/ui-chunks\/(code_mirror_ml-[^"'`]+\.js)/);
if (!chunkMatch) {
  throw new Error("Missing lazy code_mirror_ml chunk reference in the main bundle");
}
const chunk = chunkMatch[1];
if (!existsSync(join(chunksDir, chunk))) {
  throw new Error(`Referenced lazy chunk is missing: ${chunk}`);
}

const types = new Map([
  [".html", "text/html; charset=utf-8"],
  [".js", "text/javascript; charset=utf-8"],
  [".css", "text/css; charset=utf-8"],
  [".svg", "image/svg+xml"],
  [".png", "image/png"],
  [".woff2", "font/woff2"],
]);

const pageHtml = `<!doctype html><meta charset="utf-8"><body><script type="module">
import * as CM from '/js/ui-chunks/${chunk}';
window.CM = CM;
window.cmLoaded = true;
</script>`;

const server = createServer((request, response) => {
  const url = new URL(request.url || "/", "http://localhost");
  if (url.pathname === "/cm-test") {
    response.writeHead(200, {"content-type": "text/html; charset=utf-8"});
    response.end(pageHtml);
    return;
  }
  const path = normalize(join(staticRoot, decodeURIComponent(url.pathname)));
  if (!path.startsWith(staticRoot) || !existsSync(path)) {
    response.writeHead(404);
    response.end("not found");
    return;
  }
  response.writeHead(200, {"content-type": types.get(extname(path)) || "application/octet-stream"});
  response.end(readFileSync(path));
});

function chromeExecutable() {
  if (process.env.CHROME_EXECUTABLE) return process.env.CHROME_EXECUTABLE;
  for (const candidate of [
    "/home/ubuntu/.local/bin/google-chrome",
    "/usr/bin/google-chrome",
    "/usr/bin/chromium",
    "/usr/bin/chromium-browser",
  ]) {
    if (existsSync(candidate)) return candidate;
  }
  return undefined;
}

function assert(condition, message) {
  if (!condition) throw new Error(message);
}

await new Promise((resolveListen) => server.listen(0, "127.0.0.1", resolveListen));
const {port} = server.address();
let browser;
try {
  const executablePath = chromeExecutable();
  browser = await chromium.launch({
    headless: true,
    ...(executablePath ? {executablePath} : {}),
  });
  const page = await browser.newPage();
  const pageErrors = [];
  page.on("pageerror", (error) => pageErrors.push(String(error)));
  await page.goto(`http://127.0.0.1:${port}/cm-test`);
  await page.waitForFunction(() => window.cmLoaded === true);

  const initial = await page.evaluate(() => {
    const CM = window.CM;
    const host = document.createElement("div");
    document.body.appendChild(host);
    const textarea = document.createElement("textarea");
    host.appendChild(textarea);
    const changes = [];
    const events = [];
    const value = "const answer = 42;\n// 😀 emoji";
    textarea.value = value;
    const editor = CM.createEditor(textarea, {
      id: "cm-contract",
      lang: "javascript",
      options: {
        lineWrapping: true,
        lineNumbers: true,
        readOnly: false,
        autoCloseBrackets: true,
        matchBrackets: true,
        styleActiveLine: true,
        tabSize: 4,
        indentUnit: 2,
      },
      onChange: () => changes.push(editor.getValue()),
      onFocus: () => events.push("focus"),
      onBlur: () => events.push("blur"),
      onEscape: () => events.push("escape"),
      onCompositionStart: () => events.push("compositionstart"),
      onCompositionEnd: () => events.push("compositionend"),
    });
    window.fixture = {CM, host, textarea, editor, changes, events, value};
    return {
      detached: textarea.parentElement === null,
      wrapperInHost: host.contains(editor.getWrapperElement()),
      inputInWrapper: editor.getWrapperElement().contains(editor.getInputField()),
      value: editor.getValue(),
      length: editor.docLength(),
      utf16Length: value.length,
      compat: typeof editor.getWrapperElement().CodeMirror?.getValue === "function",
      compatValue: editor.getWrapperElement().CodeMirror?.getValue(),
      languageNames: CM.languageNames,
    };
  });

  assert(initial.detached, "createEditor must replace the textarea");
  assert(initial.wrapperInHost && initial.inputInWrapper, "editor DOM must mount in the textarea parent");
  assert(initial.value === initial.compatValue, "CM5 compatibility object must expose the document");
  assert(initial.length === initial.utf16Length, "document length must use UTF-16 units");
  assert(initial.compat, "wrapper must expose the CM5 compatibility object");
  assert(Array.isArray(initial.languageNames) && initial.languageNames[0] === "Plain Text"
    && initial.languageNames.includes("JavaScript") && initial.languageNames.includes("Ruby"),
    "languageNames must expose the shared OCaml mode catalog");

  await page.click(".cm-content");
  await page.evaluate(() => {
    const {CM, editor} = window.fixture;
    editor.setCursorOffset( editor.docLength());
  });
  await page.keyboard.type("x");
  await page.waitForFunction(() => window.fixture.changes.length > 0);
  const typed = await page.evaluate(() => ({
    changes: window.fixture.changes.length,
    value: window.fixture.editor.getValue(),
    selectionStart: window.fixture.editor.selectionStart(),
    focused: window.fixture.editor.hasFocus(),
  }));
  assert(typed.value.endsWith("x"), `typing must update the editor document: ${JSON.stringify(typed)}`);
  assert(typed.selectionStart === typed.value.length, "selection must track the typed character in UTF-16 units");
  assert(typed.focused, "clicking the content must focus the editor");

  await page.evaluate(() => {
    const {editor} = window.fixture;
    editor.setValue("function f() {\nreturn 1;\n}");
    editor.setCursorOffset(15);
  });
  const code = () => page.evaluate(() => window.fixture.editor.getValue());
  await page.keyboard.press("Tab");
  assert(await code() === "function f() {\n\treturn 1;\n}", "Tab inserts a literal tab at the caret");
  await page.keyboard.press("ControlOrMeta+a");
  await page.keyboard.press("Tab");
  assert(await code() === "  function f() {\n      return 1;\n  }", "Tab adds one indent unit to selected lines");
  await page.keyboard.press("Shift+Tab");
  assert(await code() === "function f() {\n  return 1;\n}", "Shift-Tab restores syntax indentation");
  await page.evaluate(() => window.fixture.editor.setCursorOffset(14));
  await page.keyboard.press("Enter");
  assert(await code() === "function f() {\n  \n  return 1;\n}", "Enter indents the new blank line");
  await page.keyboard.press("Backspace");
  assert(await code() === "function f() {\n \n  return 1;\n}", "Backspace removes one space, not a whole indent");

  const controlled = await page.evaluate(() => {
    const {CM, editor, changes} = window.fixture;
    const before = changes.length;
    editor.setValue( "controlled\r\n😀");
    return {
      before,
      after: changes.length,
      value: editor.getValue(),
      cursor: editor.selectionStart(),
    };
  });
  assert(controlled.after === controlled.before, "controlled setValue must suppress onChange");
  assert(controlled.value === "controlled\n😀", "controlled setValue must normalize CRLF");

  await page.evaluate(() => {
    const {CM, editor} = window.fixture;
    editor.setCursorOffset( editor.docLength());
    editor.applyOptions( {readOnly: true, lineNumbers: false, tabSize: 8, indentUnit: 3});
  });
  const options = await page.evaluate(() => window.fixture.editor.currentOptions());
  assert(options.readOnly === true && options.lineNumbers === false, "applyOptions must update boolean options");
  assert(options.tabSize === 8 && options.indentUnit === 3, "applyOptions must update indentation options");
  const typedWhileReadOnly = await page.evaluate(() => window.fixture.editor.getValue());
  await page.keyboard.type("z");
  const afterReadOnly = await page.evaluate(() => window.fixture.editor.getValue());
  assert(afterReadOnly === typedWhileReadOnly, "readOnly must reject typing");
  await page.evaluate(() => window.fixture.editor.applyOptions( {readOnly: false}));

  const composition = await page.evaluate(() => {
    const {CM, editor, changes} = window.fixture;
    editor.setValue( "");
    changes.length = 0;
    editor.setCursorOffset( 0);
    editor.focus();
    editor.getInputField().dispatchEvent(new CompositionEvent("compositionstart", {bubbles: true, data: ""}));
    return true;
  });
  assert(composition, "failed to start composition fixture");
  await page.keyboard.type("ni");
  const duringComposition = await page.evaluate(() => ({
    composing: window.fixture.editor.isComposing(),
    changes: window.fixture.changes.length,
    value: window.fixture.editor.getValue(),
  }));
  await page.evaluate(() => {
    const {CM, editor} = window.fixture;
    editor.getInputField().dispatchEvent(new CompositionEvent("compositionend", {bubbles: true, data: "ni"}));
  });
  const afterComposition = await page.evaluate(() => ({
    composing: window.fixture.editor.isComposing(),
    changes: window.fixture.changes.length,
    value: window.fixture.editor.getValue(),
  }));
  assert(duringComposition.changes === 0, `composition input must not emit intermediate onChange: ${JSON.stringify(duringComposition)}`);
  assert(afterComposition.changes === 1, `compositionend must emit exactly one coalesced onChange: ${JSON.stringify(afterComposition)}`);
  assert(afterComposition.value === "ni", "composition input must remain in the document");
  const compositionEvents = await page.evaluate(() => window.fixture.events.filter((name) => name.startsWith("composition")));
  assert(compositionEvents.join(",") === "compositionstart,compositionend", "composition callbacks must fire in order");

  const language = await page.evaluate(async () => {
    const {CM, editor} = window.fixture;
    editor.setValue( "def answer\n  42\nend\n");
    editor.setLanguage( "ruby");
    await new Promise((resolve) => setTimeout(resolve, 250));
    const rubyHighlighted = editor.getWrapperElement().querySelector(".cm-keyword, .cm-def, .cm-number") !== null;
    editor.setLanguage( "javascript");
    await new Promise((resolve) => setTimeout(resolve, 250));
    editor.setLanguage( "definitely-not-a-language");
    return {rubyHighlighted};
  });
  assert(language.rubyHighlighted, "legacy Ruby mode must install syntax token classes");

  await page.keyboard.press("Escape");
  const events = await page.evaluate(() => window.fixture.events);
  assert(events.includes("escape"), "Escape key must invoke onEscape");


  const lifecycle = await page.evaluate(() => {
    const {host, editor} = window.fixture;
    editor.destroy();
    const disconnected = !host.contains(editor.getWrapperElement());
    const textarea = document.createElement("textarea");
    textarea.value = "second";
    host.appendChild(textarea);
    const second = window.CM.createEditor(textarea, {id: "cm-second", lang: "", options: {}});
    const remounted = host.contains(second.getWrapperElement()) && second.getValue() === "second";
    second.destroy();
    return {disconnected, remounted};
  });
  assert(lifecycle.disconnected, "destroy must remove the editor wrapper");
  assert(lifecycle.remounted, "a host must support a fresh editor after destroy");

  assert(/code_mirror_ml-[A-Za-z0-9_-]+\.js$/.test(chunk), "lazy editor chunk must carry a content hash");

  assert(pageErrors.length === 0, `page errors: ${pageErrors.join("; ")}`);
  console.log("codemirror-ml web contract passed");
} finally {
  if (browser) await browser.close();
  server.close();
}
