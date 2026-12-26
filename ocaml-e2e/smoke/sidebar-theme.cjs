// Serve the built app on port 3002 and run node --test ocaml-e2e/smoke/sidebar-theme.cjs.
const assert = require('node:assert/strict');
const { test } = require('node:test');
const { chromium } = require('playwright');

test('system appearance updates the mounted sidebar and respects explicit mode', async t => {
  const browser = await chromium.launch();
  t.after(() => browser.close());
  for (const system of [true, false]) {
    const page = await browser.newPage({
      viewport: { width: 1160, height: 710 }, hasTouch: true, colorScheme: 'light', reducedMotion: 'reduce',
    });
    await page.addInitScript(follow => {
      localStorage.setItem('system-theme?', JSON.stringify(follow));
      localStorage.setItem('theme', JSON.stringify('light'));
      localStorage.setItem('ls-left-sidebar-open?', 'true');
      localStorage.setItem('ls-left-sidebar-width-px', '240');
    }, system);
    await page.goto((process.env.LOGSEQ_TEST_URL || 'http://127.0.0.1:3002') + '/#/page/Contents');
    const sidebar = page.locator('#left-sidebar');
    const cards = sidebar.getByRole('button', { name: 'Flashcards' });
    await cards.focus();
    const original = await cards.elementHandle();
    const ink = () => original.evaluate(node => getComputedStyle(node).color);
    const light = await ink();
    for (const colorScheme of ['dark', 'light']) {
      await page.emulateMedia({ colorScheme });
      await page.waitForFunction(expected =>
        matchMedia('(prefers-color-scheme: dark)').matches === (expected === 'dark'), colorScheme);
      await page.waitForFunction(expected =>
        document.documentElement.dataset.theme === expected, system ? colorScheme : 'light');
      assert.equal(await original.evaluate(node => node === document.activeElement), true);
      assert.equal((await sidebar.boundingBox()).width, 240);
      assert.equal((await ink()) === light, !system || colorScheme === 'light');
    }
    await cards.tap();
    await page.getByText('Time to create a card!', { exact: false }).waitFor({ timeout: 8000 });
    await page.close();
  }
});
