// Serve the built app with `node scripts/serve-static.mjs 3002` from the repo root.
import assert from "node:assert/strict";
import {chromium} from "playwright";

const browser = await chromium.launch({executablePath: process.env.CHROME_EXECUTABLE});
try {
  const page = await browser.newPage({permissions: ["clipboard-read", "clipboard-write"]});
  const errors = [];
  page.on("pageerror", error => errors.push(error.message));
  const port = Number(process.env.LOGSEQ_TEST_PORT || 3002);
  await page.goto(`http://localhost:${port}/?rtc-test=true`);
  await page.waitForSelector(".page-blocks-inner");
  await page.waitForFunction(() => typeof window.logseq?.api?.create_page === "function");
  const createBlock = text => page.evaluate(async text => {
    const name = "Block input " + crypto.randomUUID();
    const page = await logseq.api.create_page(name, {}, {});
    const block = await logseq.api.append_block_in_page(name, text, {});
    location.hash = "#/page/" + page.uuid;
    return block.uuid;
  }, text);
  const id = await createBlock("🦉中");
  const edit = async id => {
    await page.locator("#block-content-" + id).click();
    await page.waitForFunction(id => document.activeElement?.id === "edit-block-" + id, id);
    await page.keyboard.press("End");
  };
  const cdp = await page.context().newCDPSession(page);
  const mark = text => cdp.send("Input.imeSetComposition", {
    text, selectionStart: text.length, selectionEnd: text.length,
  });
  const commit = text => cdp.send("Input.insertText", {text});
  const expectText = text => page.waitForFunction(expected =>
    document.querySelector(".block-editor")?.textContent.replaceAll("\u200b", "") === expected &&
    document.querySelector(".ed-input")?.__lsEd.caret_off === expected.length, text);

  await edit(id);
  await expectText("🦉中");
  await mark("ni");
  await expectText("🦉中ni");
  await commit("你");
  await expectText("🦉中你");
  await mark("hang");
  await expectText("🦉中你hang");
  await mark("");
  await expectText("🦉中你");
  await mark("かな");
  await commit("仮名");
  await expectText("🦉中你仮名");
  await mark("한");
  await commit("한");
  await expectText("🦉中你仮名한");
  await commit("👩‍💻");
  await expectText("🦉中你仮名한👩‍💻");
  await page.keyboard.press("Backspace");
  await expectText("🦉中你仮名한");
  await page.keyboard.press("Shift+ArrowLeft");
  await commit("글");
  const saved = "🦉中你仮名글";
  await expectText(saved);
  await page.keyboard.press("Escape");
  await page.waitForFunction(async ([id, expected]) =>
    (await logseq.api.get_block(id)).content === expected, [id, saved]);
  await page.reload();
  await edit(id);
  await expectText(saved);
  const editorText = () => page.locator(".block-editor").evaluate(el => el.textContent.replaceAll("\u200b", ""));
  for (const collapse of [false, true]) {
    const uuid = await createBlock("one two");
    await edit(uuid);
    for (const key of ["Home", "Shift+ArrowRight", "Shift+ArrowRight", "x"])
      await page.keyboard.press(key);
    assert.equal(await editorText(), "xe two");
    await page.keyboard.press("ControlOrMeta+z");
    await page.waitForSelector(".ed-sel");
    if (collapse) await page.keyboard.press("ArrowRight");
    await page.keyboard.press("q");
    const expected = collapse ? "onqe two" : "qe two";
    assert.equal(await editorText(), expected);
    await page.keyboard.press("Escape");
    await page.waitForFunction(async ([id, text]) =>
      (await logseq.api.get_block(id)).content === text, [uuid, expected]);
  }
  for (const palette of [false, true]) {
    const uuid = await createBlock("one 😀");
    await edit(uuid);
    await page.keyboard.press("ControlOrMeta+Shift+c");
    await page.waitForFunction(async () => await navigator.clipboard.readText() === "one 😀");
    await page.keyboard.press("Shift+ArrowLeft");
    await page.keyboard.press("ControlOrMeta+Shift+c");
    await page.waitForFunction(async () => await navigator.clipboard.readText() === "😀");
    if (palette) {
      await page.keyboard.press("ControlOrMeta+Shift+p");
      await page.locator(".cp__cmdk-item-main-text").getByTestId("HTML Link").first().click();
    } else {
      await page.keyboard.press("ControlOrMeta+l");
    }
    await page.waitForFunction(() => document.querySelector(".block-editor")?.textContent
      .replaceAll("\u200b", "") === "one [😀]()");
    await page.keyboard.type("url");
    assert.equal(await editorText(), "one [😀](url)");
    await page.keyboard.press("Escape");
    await page.waitForFunction(async id => (await logseq.api.get_block(id)).content === "one [😀](url)", uuid);
  }
  const block = await createBlock("label");
  await edit(block);
  await page.keyboard.press("Escape");
  await page.keyboard.press("ControlOrMeta+Shift+p");
  await page.locator(".cp__cmdk-item-main-text").getByTestId("HTML Link").first().click();
  await page.waitForFunction(() => document.activeElement.matches(".ed-input"));
  assert.equal(await editorText(), "label[]()");
  await page.keyboard.press("Escape");
  await page.keyboard.press("ControlOrMeta+k");
  const search = page.locator(".cp__cmdk-search-input:focus");
  await page.waitForFunction(() => document.activeElement.matches(".cp__cmdk-search-input"));
  await page.keyboard.type("one");
  await page.waitForSelector(".cp__cmdk-item-main-text");
  await search.press("ControlOrMeta+a");
  await search.press("ControlOrMeta+c");
  assert.equal(await page.evaluate(() => navigator.clipboard.readText()), "one");
  assert.equal(await search.inputValue(), "one");
  await search.press("ControlOrMeta+x");
  assert.equal(await search.inputValue(), "");
  await page.keyboard.press("Escape");
  await page.waitForFunction(() => !document.activeElement.matches(".cp__cmdk-search-input"));

  // Keep the conversion unfocused until the typed characters have arrived.
  const code = await createBlock("");
  await edit(code);
  let release;
  const held = new Promise(resolve => { release = resolve; });
  await page.route("**/code_mirror_ml-*.js", async route => {
    await held;
    await route.continue();
  });
  const loading = page.waitForRequest("**/code_mirror_ml-*.js");
  await page.keyboard.type("```");
  await loading;
  await page.keyboard.type("ghx");
  await page.keyboard.press("Backspace");
  await page.keyboard.type("`");
  release();
  await page.waitForSelector(".cm-content:focus");
  await page.keyboard.type("z");
  assert.equal(await page.locator(".cm-content:focus").textContent(), "gh`z");
  await page.keyboard.press("Escape");
  await page.waitForFunction(async id => (await logseq.api.get_block(id)).content === "gh`z", code);

  await page.waitForSelector(".cm-content:focus", {state: "detached"});
  const expectSource = async (id, text) => {
    await page.waitForFunction(async ([id, text]) => {
      const cm = document.activeElement.closest(".CodeMirror")?.CodeMirror;
      const block = await logseq.api.get_block(id);
      return cm?.getValue() === text && block.content === text;
    }, [id, text]);
    const rows = await page.evaluate(async id => {
      const block = await logseq.api.get_block(id);
      return (await logseq.api.get_page_blocks_tree(block.pageUuid))
        .map(row => [row.uuid, row.tags?.some(tag => tag.title === "Task")]);
    }, id);
    assert.deepEqual(rows, [[id, false]]);
    assert.equal(await page.locator("a.menu-link").count(), 0);
  };
  const sourceKeys = async () => {
    await page.keyboard.type(" /");
    for (const key of ["b", "i", "Shift+h", "Shift+s", "k", "Shift+p", "Enter"])
      await page.keyboard.press("ControlOrMeta+" + key);
    await page.keyboard.type("y");
    await page.keyboard.press("Shift+Enter");
    await page.keyboard.type("z");
  };
  await page.locator(".cm-content").click();
  await page.keyboard.press("End");
  await sourceKeys();
  await expectSource(code, "gh`z /\ny\nz");
  await page.keyboard.press("Escape");
  await page.waitForSelector(".cm-content:focus", {state: "detached"});

  // Hold the math editor's first mount, including a paste and Mod-Enter.
  const math = await createBlock("");
  await page.reload();
  await edit(math);
  const pending = new Promise(resolve => { release = resolve; });
  await page.route("**/code_mirror_ml-*.js", async route => {
    await pending;
    await route.continue();
  });
  const mathLoading = page.waitForRequest("**/code_mirror_ml-*.js");
  await page.evaluate(() => navigator.clipboard.writeText("x/"));
  await page.keyboard.type("/math block");
  await page.locator("a.menu-link.chosen").filter({hasText: /math block/i}).first().waitFor();
  await page.keyboard.press("Enter");
  await mathLoading;
  await page.keyboard.press("ControlOrMeta+k");
  await page.keyboard.press("ControlOrMeta+v");
  await page.keyboard.press("ControlOrMeta+Enter");
  await page.keyboard.type("ab");
  await page.keyboard.press("Backspace");
  release();
  await page.waitForSelector(".cm-content:focus");
  await expectSource(math, "x/\na");
  await page.keyboard.press("Shift+ArrowLeft");
  await commit("【");
  await mark("【");
  await commit("【");
  await expectSource(math, "x/\n【【");
  await sourceKeys();
  await expectSource(math, "x/\n【【 /\ny\nz");
  await page.keyboard.press("Escape");
  await page.waitForSelector("#block-content-" + math + " .latex");
  await page.locator("#block-content-" + math + " .latex").click();
  await expectSource(math, "x/\n【【 /\ny\nz");
  await page.keyboard.press("Escape");

  await page.waitForSelector(".cm-content:focus", {state: "detached"});
  await page.keyboard.press("ControlOrMeta+k");
  await page.waitForSelector(".cp__cmdk-search-input:focus");
  await page.keyboard.press("Escape");
  await page.waitForSelector(".cp__cmdk-search-input:focus", {state: "detached"});

  const date = await createBlock("Date");
  await edit(date);
  await page.keyboard.type(" /date picker");
  await page.locator("a.menu-link.chosen").filter({hasText: /date picker/i}).first().waitFor();
  await page.keyboard.press("Enter");
  await page.waitForSelector(".ui__calendar-day:focus");
  const tomorrow = await page.evaluate(() => {
    const d = new Date();
    d.setDate(d.getDate() + 1);
    return [d.getFullYear(), d.getMonth() + 1, d.getDate()];
  });
  await page.keyboard.press("ArrowRight");
  await page.keyboard.press("Enter");
  await page.waitForFunction(() => document.querySelector(".block-editor")?.textContent.includes("[["));
  const journal = (await editorText()).split("[[")[1].split("]]")[0];
  const selected = new Date(journal.replace(/(\d+)(st|nd|rd|th)/, "$1"));
  assert.deepEqual([selected.getFullYear(), selected.getMonth() + 1, selected.getDate()], tomorrow);
  assert.deepEqual(errors, []);
  console.log("Block composition, selection and persistence passed");
} finally {
  await browser.close();
}
