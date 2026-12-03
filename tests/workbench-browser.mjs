// Run with a Playwright installation and Chromium.
// Set PLAYWRIGHT_MODULE to an absolute path if Playwright lives outside this checkout.
import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import readline from "node:readline";
import { once } from "node:events";
import { randomUUID } from "node:crypto";
import { fileURLToPath, pathToFileURL } from "node:url";

const source = process.env.PLAYWRIGHT_MODULE;
const { chromium } = await import(source ? pathToFileURL(source).href : "playwright");
const state = await mkdtemp(join(tmpdir(), "interleave-browser-"));
const worktree = fileURLToPath(new URL("../", import.meta.url));
const project = join(state, "interleave", "demo");
const db = join(state, "workbench.sqlite3");
const launchHost = () => spawn(process.env.PYTHON || "python3", [
  "-m", "interleave", "--demo", "--db", db, "--no-browser",
], { cwd: worktree, env: { ...process.env, XDG_STATE_HOME: state }, stdio: ["ignore", "pipe", "inherit"] });
const launchUrl = async (process) => {
  const lines = readline.createInterface({ input: process.stdout });
  try {
    const [url] = await Promise.race([
      once(lines, "line"),
      once(process, "exit").then(([code]) => { throw new Error("Host exited during launch with code " + code); }),
    ]);
    return url;
  } finally {
    lines.close();
  }
};

function samplePDF() {
  const content = "0.275 0.20 0.63 rg 38 82 124 30 re f\n";
  const objects = [
    "<< /Type /Catalog /Pages 2 0 R >>",
    "<< /Type /Pages /Kids [3 0 R 5 0 R] /Count 2 >>",
    "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 200] /Contents 4 0 R >>",
    "<< /Length " + content.length + " >>\nstream\n" + content + "endstream",
    "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 200] /Contents 4 0 R >>",
  ];
  let pdf = "%PDF-1.4\n";
  const offsets = [];
  for (const [index, value] of objects.entries()) {
    offsets.push(pdf.length);
    pdf += (index + 1) + " 0 obj\n" + value + "\nendobj\n";
  }
  const table = pdf.length;
  pdf += "xref\n0 " + (objects.length + 1) + "\n0000000000 65535 f \n";
  for (const offset of offsets) pdf += String(offset).padStart(10, "0") + " 00000 n \n";
  pdf += "trailer\n<< /Size " + (objects.length + 1) + " /Root 1 0 R >>\nstartxref\n" + table + "\n%%EOF\n";
  return pdf;
}

const host = launchHost();
let browser;
try {
  const url = await launchUrl(host);
  const location = new URL(url);
  const credentials = { Authorization: "Bearer " + location.hash.slice(1) };
  const queryState = async () => {
    const result = await fetch(location.origin + "/api/state", { headers: credentials });
    assert.equal(result.status, 200);
    return result.json();
  };
  const hostCommand = async (action, fields) => {
    const result = await fetch(location.origin + "/api/command", {
      method: "POST", headers: { ...credentials, "Content-Type": "application/json", Origin: location.origin },
      body: JSON.stringify({ action, op_id: randomUUID(), ...fields }),
    });
    assert.equal(result.status, 200);
    return result.json();
  };
  browser = await chromium.launch({ executablePath: process.env.CHROMIUM_PATH || undefined });
  const desktop = await browser.newPage({ viewport: { width: 1440, height: 1000 } });
  desktop.setDefaultTimeout(10_000);
  const errors = [];
  desktop.on("pageerror", (error) => errors.push(error.message));
  await desktop.goto(url);
  await desktop.getByText("Host online", { exact: true }).waitFor();
  assert.equal(new URL(desktop.url()).hash, "");
  await desktop.getByRole("link", { name: "Skip to workbench" }).focus();
  await desktop.keyboard.press("Enter");
  await desktop.reload();
  await desktop.getByText("Host online", { exact: true }).waitFor();
  assert.equal(new URL(desktop.url()).hash, "#main-content");
  const prompt = desktop.locator("#prompt");
  const engine = desktop.locator("#engine");

  await engine.selectOption("fixture-question");
  await prompt.fill("Review Juniper observations");
  await prompt.press("Tab");
  await desktop.keyboard.press("Enter");
  await desktop.getByRole("button", { name: /Which label should/ }).waitFor();

  await desktop.getByRole("button", { name: "New run", exact: true }).click();
  await engine.selectOption("fixture-approval");
  await prompt.fill("Inspect the proposed station change");
  await desktop.getByRole("button", { name: "Start run", exact: true }).click();
  const approval = desktop.getByRole("button", { name: /Change the station label to Juniper North/ });
  await approval.waitFor();

  await desktop.getByRole("button", { name: /Which label should/ }).click();
  assert.equal(await desktop.evaluate(() => document.activeElement.classList.contains("request")), true);
  await desktop.getByRole("button", { name: "Reply", exact: true }).click();
  await desktop.getByLabel("Your reply").fill("Juniper Central");
  await desktop.getByRole("button", { name: "Send reply" }).click();
  await desktop.getByText("Recorded the label: Juniper Central", { exact: true }).waitFor();

  await approval.click();
  await desktop.getByRole("button", { name: "Review approval" }).click();
  const modal = desktop.getByRole("dialog");
  await modal.getByText("station.json", { exact: true }).waitFor();
  assert.match(await modal.getByText(/^[a-f0-9]{64}$/).textContent(), /^[a-f0-9]{64}$/);
  await modal.getByRole("button", { name: "Deny request" }).click();
  await desktop.getByText(/Demo response: deny/).waitFor();
  assert.equal(await readFile(join(project, "station.json"), "utf8"), '{"station":"Juniper","sample_count":7}\n');

  await desktop.getByRole("button", { name: /station\.diff/ }).click();
  const files = desktop.getByRole("complementary", { name: "Conversation inspector" });
  const diff = files.getByLabel("Unified diff");
  assert.match(await diff.textContent(), /\+.*Juniper North/);
  await files.getByRole("button", { name: "Back to files" }).click();
  await prompt.fill("Summarize the seven observations");
  await desktop.getByRole("button", { name: "Queue follow-up" }).click();
  await desktop.getByText("Summarize the seven observations", { exact: true }).waitFor();
  const queued = (await queryState()).queue.find((item) => item.text === "Summarize the seven observations");
  const priorRuns = (await queryState()).runs.length;
  await files.getByRole("button", { name: "Dispatch", exact: true }).click();
  await modal.getByText(/Fixture · Approvals · Offline/).waitFor();
  await modal.getByText(queued.text, { exact: true }).waitFor();
  await hostCommand("queue_edit", { id: queued.id, expected_text: queued.text, text: "Changed in another tab" });
  await modal.getByRole("button", { name: "Dispatch", exact: true }).click();
  await modal.getByRole("alert").waitFor();
  assert.equal((await queryState()).runs.length, priorRuns);
  await modal.getByRole("button", { name: "Cancel" }).click();
  await hostCommand("queue_edit", { id: queued.id, expected_text: "Changed in another tab", text: queued.text });

  await prompt.fill("Compare with the second engine");
  await desktop.getByText("Draft saved", { exact: true }).waitFor();
  await desktop.reload();
  await desktop.getByText("Host online", { exact: true }).waitFor();
  assert.equal(await prompt.inputValue(), "Compare with the second engine");
  await desktop.getByRole("navigation", { name: "Conversation details" }).getByRole("button", { name: /^Queue/ }).click();
  await desktop.getByText("Summarize the seven observations", { exact: true }).waitFor();

  await engine.selectOption("fixture-question");
  await desktop.getByRole("button", { name: "Preview handoff" }).click();
  await modal.getByLabel("station.json", { exact: true }).check();
  await modal.getByRole("button", { name: "Review transfer" }).click();
  await modal.getByText(/Artifact: station.json \(revision/).waitFor();
  await modal.getByText("Destination · Fixture · Questions · Offline", { exact: true }).waitFor();
  await modal.getByRole("button", { name: "Start on Fixture · Questions" }).click();
  await desktop.getByRole("heading", { name: "Inspect the proposed station change", exact: true }).waitFor();
  await desktop.getByText("2 runs", { exact: true }).waitFor();

  await desktop.getByRole("button", { name: "Board", exact: true }).click();
  await desktop.getByLabel("Board engine").selectOption("fixture-question");
  await desktop.getByLabel("Board status").selectOption("waiting");
  await desktop.getByRole("button", { name: /Inspect the proposed station change/ }).waitFor();

  await desktop.getByRole("button", { name: "Files", exact: true }).click();
  await desktop.getByRole("button", { name: /station\.json/ }).click();
  await files.getByRole("button", { name: "Edit source" }).click();
  await modal.getByLabel("Source", { exact: true }).fill('{"station":"Proposed"}');
  await writeFile(join(project, "station.json"), '{"station":"On disk"}\n');
  await modal.getByRole("button", { name: "Save source" }).click();
  await modal.getByText("Current source", { exact: true }).waitFor();
  await modal.getByText('{"station":"On disk"}', { exact: true }).waitFor();
  assert.equal(await modal.getByLabel("Source", { exact: true }).inputValue(), '{"station":"Proposed"}');
  await modal.getByRole("button", { name: "Cancel" }).click();
  await files.getByRole("button", { name: "Back to files" }).click();
  const previewRequests = [];
  desktop.on("request", (request) => {
    if (request.url().includes("/preview-resource")) previewRequests.push(request.url());
  });
  await writeFile(join(project, "summary.html"), '<h1>Juniper station</h1><img src="/preview-resource"><form><button>Ignore</button></form>');
  await desktop.getByRole("button", { name: /summary\.html/ }).click();
  await files.getByRole("heading", { name: "Juniper station", exact: true }).waitFor();
  assert.equal(await files.locator("img, form").count(), 0);
  assert.deepEqual(previewRequests, []);
  await files.getByRole("button", { name: "Back to files" }).click();

  await writeFile(join(project, "station.pdf"), samplePDF());
  await files.getByRole("button", { name: /station\.pdf/ }).click();
  await files.getByRole("button", { name: "Download PDF" }).waitFor();
  const pdfImage = files.getByRole("img", { name: "Page 1 of station.pdf", exact: true });
  if (await pdfImage.count()) {
    await pdfImage.waitFor();
    assert.equal(await pdfImage.evaluate(async (image) => {
      await image.decode();
      return image.naturalWidth > 0 && image.naturalHeight > 0;
    }), true);
    await files.getByRole("button", { name: "Next page", exact: true }).click();
    await files.getByRole("img", { name: "Page 2 of station.pdf", exact: true }).waitFor();
    assert.equal(await files.getByRole("button", { name: "Next page", exact: true }).isDisabled(), true);
  } else {
    assert.equal(process.env.REQUIRE_PDF_PREVIEW, undefined, "PDF raster preview must be available");
  }
  await files.getByRole("button", { name: "Back to files" }).click();

  await desktop.getByRole("button", { name: "Data", exact: true }).click();
  await desktop.getByRole("button", { name: "Export archive" }).click();
  await modal.getByLabel("Review Juniper observations").check();
  await modal.getByRole("button", { name: "Review archive" }).click();
  const editor = modal.getByLabel("Archive JSON");
  const exported = await editor.inputValue();
  assert.match(exported, /Review Juniper observations/);
  assert.doesNotMatch(exported, /Inspect the proposed station change/);
  assert.match(exported, /\n {2}"/);
  const redacted = JSON.parse(exported);
  redacted.conversations[0].title = "Revue Junipér 🌿";
  await editor.fill(JSON.stringify(redacted, null, 2));
  const downloadEvent = desktop.waitForEvent("download");
  await modal.getByRole("button", { name: "Download archive" }).click();
  const saved = await downloadEvent;
  const compact = await readFile(await saved.path(), "utf8");
  assert.doesNotMatch(compact, /\n|\r|[^\x00-\x7f]/);
  assert.deepEqual(JSON.parse(compact), redacted);
  assert.match(compact, /\\u00e9/);
  await desktop.locator("#import-file").setInputFiles({
    name: saved.suggestedFilename(), mimeType: "application/json", buffer: Buffer.from(compact),
  });
  await modal.getByRole("button", { name: "Import archive" }).click();
  await desktop.getByText(/Archive imported/).waitFor();

  const mobile = await browser.newPage({ viewport: { width: 390, height: 844 }, isMobile: true, hasTouch: true });
  mobile.on("pageerror", (error) => errors.push(error.message));
  await mobile.goto(url);
  await mobile.getByText("Host online", { exact: true }).waitFor();
  await mobile.getByRole("button", { name: /Which label should/ }).click();
  await mobile.getByRole("button", { name: "Reply", exact: true }).click();
  assert.equal(await mobile.evaluate(() => document.documentElement.scrollWidth <= innerWidth), true);
  assert.equal(await mobile.getByRole("dialog").getByLabel("Your reply").evaluate((item) => item === document.activeElement), true);
  await mobile.getByRole("dialog").getByRole("button", { name: "Cancel" }).click();
  if (process.env.WORKBENCH_SCREENSHOTS) {
    await desktop.getByRole("button", { name: /^Inbox/ }).click();
    await desktop.getByRole("button", { name: /Which label should/ }).click();
    await desktop.screenshot({ path: join(process.env.WORKBENCH_SCREENSHOTS, "desktop.png"), fullPage: true });
    await mobile.screenshot({ path: join(process.env.WORKBENCH_SCREENSHOTS, "mobile.png"), fullPage: true });
  }
  const intercepted = [];
  let drop = "after";
  await desktop.route("**/api/command", async (route) => {
    const body = route.request().postDataJSON();
    if (body.action !== "start") return route.continue();
    intercepted.push(body);
    const fault = drop;
    drop = "";
    if (fault === "after") {
      const result = await route.fetch();
      assert.equal(result.status(), 200);
    }
    return fault ? route.abort("failed") : route.continue();
  });
  await desktop.getByRole("button", { name: "New run", exact: true }).click();
  await engine.selectOption("fixture-question");
  await prompt.fill("Recover a committed run");
  await desktop.getByRole("button", { name: "Start run", exact: true }).click();
  await desktop.getByRole("heading", { name: "Check last action" }).waitFor();
  assert.equal(await desktop.getByRole("button", { name: "Start run", exact: true }).isDisabled(), true);
  await desktop.reload();
  await desktop.getByRole("button", { name: "Check delivery", exact: true }).click();
  await desktop.getByRole("heading", { name: "Recover a committed run", exact: true }).waitFor();
  assert.equal((await queryState()).conversations.filter((item) => item.title === "Recover a committed run").length, 1);
  assert.equal(intercepted.length, 1);

  drop = "before";
  await desktop.getByRole("button", { name: "New run", exact: true }).click();
  await engine.selectOption("fixture-question");
  await prompt.fill("Retry the exact recovered request");
  await desktop.getByRole("button", { name: "Start run", exact: true }).click();
  await desktop.getByRole("button", { name: "Check delivery", exact: true }).click();
  await desktop.getByRole("button", { name: "Retry same action", exact: true }).click();
  await desktop.getByRole("heading", { name: "Retry the exact recovered request", exact: true }).waitFor();
  assert.equal((await queryState()).conversations.filter((item) => item.title === "Retry the exact recovered request").length, 1);
  assert.equal(intercepted.length, 3);
  assert.deepEqual(intercepted[1], intercepted[2]);
  for (const body of intercepted) {
    assert.equal(body.expected_account, "Offline");
    assert.equal(body.expected_model, "");
  }
  assert.deepEqual(errors, []);
  console.log("Workbench browser check passed at 1440px and 390px.");
} finally {
  if (browser) await browser.close();
  if (host.exitCode === null && host.signalCode === null) {
    host.kill();
    await once(host, "exit");
  }
  await rm(state, { recursive: true, force: true });
}
