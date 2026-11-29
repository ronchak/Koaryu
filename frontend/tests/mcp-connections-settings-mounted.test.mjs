import assert from "node:assert/strict";
import { before, after, test } from "node:test";
import { chromium } from "@playwright/test";
import { mountSettings, flush } from "./helpers/settings-clear-mounted.mjs";

let browser;
before(async () => {
  browser = await chromium.launch();
});
after(async () => {
  await browser?.close();
});

const indexLabels = (p) =>
  p.getByRole("navigation", { name: "Settings section index" }).locator("strong").allTextContents();

async function assertHidden(p) {
  assert.equal(await p.locator("#ai-connections").count(), 0);
  assert.doesNotMatch(await p.locator("#root").innerText(), /AI connections|assistant/i);
  assert.ok(!(await indexLabels(p)).includes("AI connections"));
}

for (const mode of ["off", "error"]) {
  test(`connector ${mode}: Settings shows no AI connections section or index entry`, async () => {
    const { p, errors } = await mountSettings(browser, { aiConnections: mode });
    try {
      await p.waitForFunction(() => f.aiReads > 0);
      await flush(p);
      await assertHidden(p);
      assert.deepEqual(errors, []);
    } finally {
      await p.close();
    }
  });
}

test("connector loading: nothing appears until the server answers enabled", async () => {
  const { p, errors } = await mountSettings(browser, { aiConnections: "hold" });
  try {
    await p.waitForFunction(() => typeof f.releaseAi === "function");
    await flush(p);
    await assertHidden(p);
    await p.evaluate(() => f.releaseAi());
    await p.locator("#ai-connections").getByText("No assistants connected yet.").waitFor();
    assert.deepEqual(errors, []);
  } finally {
    await p.close();
  }
});

test("connector on: Settings lists and renders the AI connections section after Staff & roles", async () => {
  const { p, errors } = await mountSettings(browser, { aiConnections: "on" });
  try {
    await p.locator("#ai-connections").getByText("No assistants connected yet.").waitFor();
    assert.deepEqual(await indexLabels(p), [
      "Studio",
      "Programs",
      "Staff & roles",
      "AI connections",
      "Data controls",
    ]);
    assert.equal(
      await p
        .locator("#ai-connections")
        .getByRole("link", { name: "Setup instructions" })
        .getAttribute("href"),
      "/help/ai-connections",
    );
    assert.deepEqual(errors, []);
  } finally {
    await p.close();
  }
});

test("preview mode: Settings shows no AI connections section and makes no connector request", async () => {
  const { p, errors } = await mountSettings(browser, { preview: true, aiConnections: "on" });
  try {
    await flush(p);
    await assertHidden(p);
    assert.equal(await p.evaluate(() => f.aiReads ?? 0), 0);
    assert.deepEqual(errors, []);
  } finally {
    await p.close();
  }
});
