// Serve the built app with `node scripts/serve-static.mjs 3002` from the repo root.
import assert from "node:assert/strict";
import {chromium} from "playwright";

const browser = await chromium.launch({executablePath: process.env.CHROME_EXECUTABLE});
try {
  const page = await browser.newPage();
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
  assert.deepEqual(errors, []);
  console.log("Block composition, selection and persistence passed");
} finally {
  await browser.close();
}
