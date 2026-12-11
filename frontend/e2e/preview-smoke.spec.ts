import { expect, test, type Page } from "@playwright/test";

const FRONTEND_URL = process.env.KOARYU_E2E_FRONTEND_URL || "http://localhost:4000";
const previewSmokeEnabled = process.env.KOARYU_PREVIEW_SMOKE_E2E === "true";
const previewSmokeTest = previewSmokeEnabled ? test : test.skip;

function expectNoPageErrors(pageErrors: string[]) {
  expect(pageErrors, "expected no uncaught browser page errors").toEqual([]);
}

async function signInToPreview(page: Page) {
  await page.goto(`${FRONTEND_URL}/login`);
  await page.getByLabel("Email").fill("demo@koaryu.local");
  await page.getByLabel("Password").fill("preview-password");

  await Promise.all([
    page.waitForURL("**/dashboard"),
    page.getByRole("button", { name: "Sign in", exact: true }).click(),
  ]);
}

for (const viewport of [
  { name: "desktop", width: 1280, height: 900 },
  { name: "mobile", width: 390, height: 844 },
] as const) {
  previewSmokeTest(`preview dashboard navigation works on ${viewport.name}`, async ({ page }) => {
    const pageErrors: string[] = [];
    page.on("pageerror", (error) => pageErrors.push(error.message));
    await page.setViewportSize({ width: viewport.width, height: viewport.height });

    await signInToPreview(page);

    await expect(
      page.getByRole("heading", { level: 1, name: /^Good (morning|afternoon|evening)/ }),
    ).toBeVisible();
    if (viewport.name === "mobile") {
      await expect(page.locator("aside")).toBeHidden();
    } else {
      await expect(page.locator("aside")).toBeVisible();
    }

    const studentsLink = page
      .getByRole("link", { name: "Students", exact: true })
      .filter({ visible: true });
    await expect(studentsLink).toHaveCount(1);
    await Promise.all([page.waitForURL("**/students"), studentsLink.click()]);
    await expect(page.getByRole("heading", { name: "Students", exact: true })).toBeVisible();
    expectNoPageErrors(pageErrors);
  });
}

previewSmokeTest(
  "dashboard page shells are ready after reload and Connect return",
  async ({ page }) => {
    const pageErrors: string[] = [];
    page.on("pageerror", (error) => pageErrors.push(error.message));
    await page.setViewportSize({ width: 1280, height: 900 });
    await signInToPreview(page);

    for (const [path, heading] of [
      ["/dashboard", /^Good (morning|afternoon|evening)/],
      ["/students", "Students"],
      ["/billing", "Billing"],
      ["/reports", "Reports"],
    ] as const) {
      await page.goto(`${FRONTEND_URL}${path}`);
      await expect(
        page.getByRole("heading", { level: 1, name: heading, exact: typeof heading === "string" }),
      ).toBeVisible();
      if (path === "/billing")
        await expect(page.locator("[data-billing-placeholder]")).toHaveCount(0);
      await page.reload();
      await expect(
        page.getByRole("heading", { level: 1, name: heading, exact: typeof heading === "string" }),
      ).toBeVisible();
      if (path === "/billing")
        await expect(page.locator("[data-billing-placeholder]")).toHaveCount(0);
      await expect(page.getByText(/data is unavailable|reports are unavailable/i)).toHaveCount(0);
    }

    await page.goto(`${FRONTEND_URL}/billing?connect=return`);
    await expect(page.getByRole("heading", { name: "Billing", exact: true })).toBeVisible();
    await expect(page.locator("[data-billing-placeholder]")).toHaveCount(0);
    await expect(page.getByText("Loading billing...", { exact: true })).toHaveCount(0);
    expectNoPageErrors(pageErrors);
  },
);

for (const viewport of [
  { name: "desktop", width: 1280, height: 900 },
  { name: "mobile", width: 390, height: 844 },
] as const) {
  previewSmokeTest(`public marketing pages render on ${viewport.name}`, async ({ page }) => {
    const pageErrors: string[] = [];
    page.on("pageerror", (error) => pageErrors.push(error.message));
    await page.setViewportSize({ width: viewport.width, height: viewport.height });

    const response = await page.goto(`${FRONTEND_URL}/features`);
    expect(response?.ok()).toBeTruthy();
    const main = page.getByRole("main");
    await expect(main.getByRole("heading", { level: 1 })).toBeVisible();

    const workflowGuide = main.getByRole("link", {
      name: "Following an inquiry through enrollment",
      exact: true,
    });
    await expect(workflowGuide).toBeVisible();
    await workflowGuide.click();
    await expect(page).toHaveURL(`${FRONTEND_URL}/use-cases/trial-to-enrollment`);
    await expect(
      main.getByRole("heading", { name: "One inquiry from Tuesday to Monday", exact: true }),
    ).toBeVisible();

    expectNoPageErrors(pageErrors);
  });
}
