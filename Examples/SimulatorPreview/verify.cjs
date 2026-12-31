// Run with Node, Playwright and Chrome installed, after running the Swift renderer.
const assert = require("node:assert/strict");
const path = require("node:path");
const { pathToFileURL } = require("node:url");
const { chromium } = require("playwright");

(async () => {
  const browser = await chromium.launch({ channel: "chrome", headless: true });
  try {
    for (const [device, width, height, scale] of [["iPhone", 528, 988, 3], ["iPad", 1410, 1044, 2]]) {
      const page = await browser.newPage({ viewport: { width, height }, deviceScaleFactor: scale, hasTouch: true });
      const errors = [];
      page.on("pageerror", error => errors.push(error.message));
      page.on("console", message => { if (message.type() === "error") errors.push(message.text()); });
      await page.goto(pathToFileURL(path.join(__dirname, device + ".html")).href);
      await page.evaluate(() => document.fonts.ready);
      await page.screenshot({ path: path.join(__dirname, device + ".png") });
      const count = page.locator("#count");
      assert.equal(await count.textContent(), "0");
      for (const [id, expected] of [["plus","1"], ["plus","2"], ["minus","1"], ["reset","0"], ["minus","−1"], ["reset","0"]]) {
        await page.locator("#" + id).tap();
        assert.equal(await count.textContent(), expected);
      }
      await page.setViewportSize({ width: 390, height: 640 });
      await page.locator("#plus").click();
      assert.equal(await count.textContent(), "1");
      await page.locator("#reset").press("Enter");
      assert.equal(await count.textContent(), "0");
      assert.deepEqual(errors, []);
      console.log(device, width * scale, height * scale, "touch, mouse, keyboard OK");
      await page.close();
    }
  } finally { await browser.close(); }
})().catch(error => { console.error(error); process.exitCode = 1; });
