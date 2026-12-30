// Serve the built app with node scripts/serve-static.mjs 3002.
import {fileURLToPath} from "node:url";
import {chromium} from "playwright";

const browser = await chromium.launch({executablePath: process.env.CHROME_EXECUTABLE});
try {
  // The suite creates panes, properties and dialogs. Keep each batch in
  // its own graph so earlier fixtures cannot change the next editor's layout.
  const results = [];
  const batchSize = 10;
  let total;
  do {
    const page = await browser.newPage({
      permissions: ["clipboard-read", "clipboard-write"],
      viewport: {width: 1230, height: 900},
    });
    const port = Number(process.env.LOGSEQ_TEST_PORT || 3002);
    await page.goto(`http://localhost:${port}/?rtc-test=true`);
    await page.waitForSelector(".page-blocks-inner");
    await page.evaluate(() => logseq.api.set_current_graph_configs({"block/title-max-length": 50000}));
    await page.addScriptTag({path: fileURLToPath(new URL("../test/editor_browser_test.js", import.meta.url))});
    const batch = await page.evaluate(async ({filter, start, count}) => {
      let index = 0;
      const tests = await runEditorBrowserTests(name => {
        if (!name.includes(filter)) return false;
        const i = index++;
        return i >= start && i < start + count;
      });
      return {tests, total: index};
    }, {filter: process.argv[2] || "", start: results.length, count: batchSize});
    await page.context().close();
    total = batch.total;
    results.push(...batch.tests);
    console.log(`${results.length} / ${total}`);
  } while (results.length < total);
  const failures = results.filter(result => !result.passed);
  for (const {name, detail} of failures) console.error(name, detail);
  console.log(`${results.length} browser tests, ${failures.length} failures`);
  if (!results.length || failures.length) process.exitCode = 1;
} finally {
  await browser.close();
}
