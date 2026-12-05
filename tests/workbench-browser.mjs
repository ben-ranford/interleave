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

function contrast(foreground, background) {
  const luminance = (rgb) => {
    const channels = rgb.match(/\d+/g).map((value) => {
      const level = Number(value) / 255;
      return level <= 0.04045 ? level / 12.92 : ((level + 0.055) / 1.055) ** 2.4;
    });
    return 0.2126 * channels[0] + 0.7152 * channels[1] + 0.0722 * channels[2];
  };
  const values = [luminance(foreground), luminance(background)];
  return (Math.max(...values) + 0.05) / (Math.min(...values) + 0.05);
}

function mixedBoardState(snapshot) {
  const states = ["starting", "running", "awaiting_input", "interrupted", "failed", "cancelled", "succeeded", "reconciled", "imported"];
  const runs = Array.from({ length: 45 }, (_, index) => ({
    id: "board-run-" + index, conversation_id: "board-conversation-" + Math.floor(index / 2),
    engine: index === 0 ? "fixture-approval" : "fixture-question",
    status: states[index % states.length], created: 1760000000 + index,
  }));
  const conversations = Array.from({ length: 23 }, (_, index) => ({
    id: "board-conversation-" + index, engine: "fixture-question", title: "Demo conversation " + index,
  }));
  const queue = Array.from({ length: 5 }, (_, index) => ({
    id: "board-follow-up-" + index, conversation_id: "board-conversation-" + index,
    text: "Demo follow-up " + index, position: 1, status: index < 3 ? "queued" : "uncertain",
    ...(index === 0 ? { run_id: "board-run-0" } : {}),
  }));
  const events = [
    { id: 1, run_id: "board-run-6", kind: "user", text: "Initial project goal" },
    { id: 2, run_id: "board-run-7", kind: "user", text: "Later run text with an artifact" },
  ];
  return { ...snapshot, conversations, runs, queue, requests: [], receipts: [], events };
}

async function verifyBoard(browser, url, liveSnapshot) {
  const wide = await browser.newPage({ viewport: { width: 1440, height: 1000 } });
  const compact = await browser.newPage({ viewport: { width: 390, height: 844 }, isMobile: true, hasTouch: true });
  const emptyState = { ...liveSnapshot, conversations: [], runs: [], queue: [], requests: [], receipts: [], events: [] };
  let snapshot = emptyState;
  let connected = true;
  const commands = [];
  try {
    for (const page of [wide, compact]) {
      await page.route("**/api/state", (route) => connected ? route.fulfill({ json: snapshot }) : route.abort());
      await page.route("**/api/command", (route) => {
        commands.push(route.request().postDataJSON());
        return route.abort();
      });
      await page.goto(url);
      await page.getByText("Host online", { exact: true }).waitFor();
      assert.equal(await page.getByRole("button", { name: "Board", exact: true }).getAttribute("aria-pressed"), "true");
      assert.equal(await page.locator("#task-details").isHidden(), true);
      assert.equal(await page.getByLabel("Board engine").count(), 0);
      await page.getByText("Live updates", { exact: true }).waitFor();
      const board = page.getByRole("region", { name: "Board columns" });
      assert.deepEqual(await board.locator("h3").allTextContents(), [
        "Running0", "Needs input0", "Queued0", "Review or recover0", "Finished0",
      ]);
    }
    snapshot = mixedBoardState(liveSnapshot);
    const wideBoard = wide.getByRole("region", { name: "Board columns" });
    const narrowBoard = compact.getByRole("region", { name: "Board columns" });
    for (const board of [wideBoard, narrowBoard]) {
      await board.locator(".board-cards button").first().waitFor();
      assert.deepEqual(await board.locator("h3").allTextContents(), [
        "Running10", "Needs input5", "Queued3", "Review or recover17", "Finished15",
      ]);
      assert.equal(await board.locator('.board-cards button[data-focus^="board-board-run-"]').getByText("Demo conversation 0", { exact: true }).count(), 2);
      assert.equal(await board.locator("#board-lane-other").getByText("Failed", { exact: true }).count(), 5);
      assert.equal(await board.locator("#board-lane-other").getByText("Cancelled", { exact: true }).count(), 5);
      assert.equal(await board.locator("#board-lane-other").getByText("Needs review", { exact: true }).count(), 2);
    }
    assert.equal(await wideBoard.evaluate((board) => board.scrollWidth === board.clientWidth), true);
    const bounds = await wideBoard.locator("h3").evaluateAll((headings) => headings.map((item) => item.getBoundingClientRect().top));
    assert.equal(new Set(bounds).size, 1);

    const finishedCards = wideBoard.locator("#board-lane-done .board-cards");
    await finishedCards.evaluate((lane) => { lane.scrollTop = 400; });
    const finishedScroll = await finishedCards.evaluate((lane) => lane.scrollTop);
    assert(finishedScroll > 0);
    await wide.getByLabel("Board engine").selectOption("fixture-approval");
    assert.equal(await finishedCards.evaluate((lane) => lane.scrollTop), 0);
    await wide.getByLabel("Board engine").selectOption("");
    assert.equal(await finishedCards.evaluate((lane) => lane.scrollTop), finishedScroll);
    await wide.getByLabel("Board engine").selectOption("fixture-approval");
    assert.deepEqual(await wideBoard.locator("h3").allTextContents(), [
      "Running1", "Needs input0", "Queued1", "Review or recover0", "Finished0",
    ]);
    await wide.getByLabel("Board status").selectOption("waiting");
    await wide.getByText("No results match these filters.").waitFor();
    await wide.getByRole("button", { name: "Clear filters" }).click();
    assert.equal(await wide.getByLabel("Board engine").inputValue(), "");
    assert.equal(await wideBoard.locator("h3").count(), 5);

    const queued = wideBoard.locator('button[data-focus="board-queue-board-follow-up-0"]');
    await queued.click();
    assert.equal(await wide.evaluate(() => document.activeElement.id), "follow-up-board-follow-up-0");
    assert.equal(await queued.getAttribute("aria-current"), "true");
    assert.equal(snapshot.queue[0].status, "queued");
    await wide.getByRole("button", { name: "Back to board" }).click();
    assert.equal(await queued.evaluate((item) => item === document.activeElement), true);
    const moving = wideBoard.locator('[data-focus="board-board-run-0"]');
    await moving.click();
    assert.equal(await moving.getAttribute("aria-current"), "true");

    assert.equal(await compact.evaluate(() => document.documentElement.scrollWidth <= innerWidth), true);
    await narrowBoard.focus();
    const lastLane = narrowBoard.locator("#board-lane-done");
    const lastLaneRow = lastLane.locator(".row").first();
    const lastLaneKey = await lastLaneRow.getAttribute("data-focus");
    const controlCount = await narrowBoard.locator("button:not(:disabled)").count();
    for (let index = 0; index < controlCount; index++) {
      await compact.keyboard.press("Tab");
      if (await compact.evaluate(() => document.activeElement.dataset.focus) === lastLaneKey) break;
    }
    assert.equal(await lastLane.evaluate((lane) => lane.contains(document.activeElement)), true);
    assert.equal(await narrowBoard.evaluate((board) => board.scrollLeft > 0), true);
    assert.equal(await narrowBoard.evaluate((board) => {
      const active = document.activeElement.getBoundingClientRect();
      const viewport = board.getBoundingClientRect();
      return active.left >= viewport.left && active.right <= viewport.right;
    }), true);
    const selected = await compact.evaluate(() => document.activeElement.dataset.focus);
    await compact.keyboard.press("Enter");
    assert.equal(await compact.evaluate(() => document.activeElement.id), "timeline-run-" + selected.slice(6));
    await compact.getByRole("button", { name: "Back to board" }).click();
    const position = await narrowBoard.evaluate((board) => board.scrollLeft);
    snapshot = { ...snapshot, runs: snapshot.runs.map((run) =>
      run.id === "board-run-0" ? { ...run, status: "awaiting_input" } : run) };
    await narrowBoard.locator("#board-title-waiting .count").getByText("6", { exact: true }).waitFor();
    assert.equal(await narrowBoard.evaluate((board) => board.scrollLeft), position);
    assert.equal(await compact.evaluate(() => document.activeElement.dataset.focus), selected);
    assert.equal(await narrowBoard.locator("#board-lane-active").getByText("Starting", { exact: true }).count(), 4);
    await wideBoard.locator('#board-lane-waiting [data-focus="board-board-run-0"][aria-current="true"]').waitFor();
    const movingEngine = moving.locator("..").getByRole("button", { name: "Change engine for Demo conversation 0" });
    assert.equal(await movingEngine.isDisabled(), true);
    assert.equal(await wideBoard.locator('#board-lane-active .board-card-actions:visible').count(), 0);
    const eligibleRow = wideBoard.locator('[data-focus="board-board-run-7"]');
    const eligibleChange = wideBoard.locator('[data-focus="board-board-run-7-change-engine"]');
    assert.equal(await eligibleChange.isHidden(), true);
    await eligibleRow.hover();
    await eligibleChange.waitFor();
    await wide.mouse.move(0, 0);
    await eligibleRow.focus();
    await wide.keyboard.press("Tab");
    assert.equal(await eligibleChange.evaluate((item) => item === document.activeElement), true);
    const compactChange = narrowBoard.locator('[data-focus="board-board-run-7-change-engine"]');
    assert.equal(await compactChange.isHidden(), true);
    await narrowBoard.locator('[data-focus="board-board-run-7"]').tap();
    await compact.getByRole("button", { name: "Back to board" }).tap();
    await compactChange.tap();
    const compactDialog = compact.getByRole("dialog");
    await compactDialog.getByLabel("New engine", { exact: true }).selectOption("fixture-approval");
    assert.equal(await compactDialog.getByLabel("Task for the new engine").inputValue(), "Initial project goal");
    await compactDialog.getByLabel("Task for the new engine").fill("Summarize today's observations.");
    assert.equal(await compactDialog.getByRole("button", { name: "Continue" }).isEnabled(), true);
    assert.equal(await compact.evaluate(() => {
      const rect = document.getElementById("dialog").getBoundingClientRect();
      return rect.left >= 0 && rect.right <= innerWidth;
    }), true);
    await compactDialog.getByRole("button", { name: "Cancel" }).click();
    assert.equal(await compactChange.evaluate((item) => item === document.activeElement), true);
    connected = false;
    await wide.getByText("Updates paused · last known status", { exact: true }).waitFor();
    assert.equal(await eligibleChange.isDisabled(), true);
    assert.equal(await eligibleChange.isHidden(), true);
    assert.equal(await eligibleRow.evaluate((item) => item === document.activeElement), true);
    connected = true;
    await wide.getByText("Live updates", { exact: true }).waitFor();
    await eligibleChange.waitFor();
    assert.deepEqual(commands, []);
    if (process.env.WORKBENCH_SCREENSHOTS) {
      await wide.getByRole("button", { name: "Board", exact: true }).click();
      await wide.screenshot({ path: join(process.env.WORKBENCH_SCREENSHOTS, "board-wide.png") });
      await compact.evaluate(() => window.scrollTo(0, 0));
      await compact.screenshot({ path: join(process.env.WORKBENCH_SCREENSHOTS, "board-compact.png") });
    }
    snapshot = { ...emptyState, engines: [...emptyState.engines, { id: "codex", name: "Codex", available: true }] };
    await wide.getByRole("button", { name: "New task", exact: true }).click();
    await wide.locator('#engine option[value="codex"]').waitFor({ state: "attached" });
    assert.equal(await wide.locator("#engine").inputValue(), "codex");
    assert.equal(await wide.locator('#engine option[value^="fixture-"]').count(), 0);
  } finally {
    await wide.close();
    await compact.close();
  }
}

const host = launchHost();
async function verifyHerdrTasks(browser, url, demoSnapshot) {
  const page = await browser.newPage({ viewport: { width: 390, height: 844 }, isMobile: true, hasTouch: true });
  const project = { ...demoSnapshot.project, name: "Juniper project" };
  const engines = [
    { id: "herdr-codex", name: "Codex in Herdr", account: "Herdr", available: true },
    { id: "herdr-claude", name: "Claude Code in Herdr", account: "Herdr", available: true },
  ];
  const task = {
    run_id: "herdr-run", terminal: "t42", status: "awaiting_input", reported_status: "blocked",
    detail: "The agent is waiting in its terminal.", can_reply: true, can_read: true, can_attach: true, can_stop: true,
  };
  const conversation = { id: "herdr-conversation", title: "Check the Juniper labels", engine: engines[1].id };
  const run = { id: task.run_id, conversation_id: conversation.id, engine: conversation.engine, status: task.status };
  const queued = {
    id: "herdr-queued", conversation_id: conversation.id, status: "queued", position: 1, text: "Check the count next.",
  };
  let snapshot = {
    ...demoSnapshot, project, engines, runs: [], conversations: [], requests: [], receipts: [], events: [], queue: [],
    herdr_agent_tasks: [],
  };
  const commands = [];
  let rejectFollowUp = true;
  await page.route("**/api/state", (route) => route.fulfill({ json: snapshot }));
  await page.route("**/api/command", async (route) => {
    const body = route.request().postDataJSON();
    const { op_id, ...command } = body;
    assert.ok(op_id);
    commands.push(command);
    let result;
    switch (command.action) {
      case "start":
        snapshot = { ...snapshot, conversations: [conversation], runs: [run], queue: [queued], herdr_agent_tasks: [task] };
        result = { run_id: run.id, conversation_id: conversation.id };
        break;
      case "herdr_agent_reply":
        if (rejectFollowUp) {
          rejectFollowUp = false;
          return route.fulfill({ status: 409, json: { error: "The agent is busy. Try again when it is ready." } });
        }
        snapshot.events = [{ id: 1, run_id: run.id, kind: "user", text: command.text }];
        result = { status: "accepted" };
        break;
      case "herdr_agent_output":
      case "herdr_agent_attachment":
        assert.equal(await page.evaluate(() => Object.keys(sessionStorage)
          .some((key) => key.startsWith("interleave-pending-"))), false);
        result = command.action === "herdr_agent_output" ? { text: "<strong>Terminal response</strong>" }
          : { terminal: task.terminal, attach_command: "HC_SOCKET='/tmp/herdr.sock' hc attach t42" };
        break;
      default:
        throw new Error("Unexpected Herdr test command " + command.action);
    }
    return route.fulfill({ json: { result, state: snapshot } });
  });
  try {
    await page.goto(url);
    await page.getByText("Host online", { exact: true }).waitFor();
    await page.getByRole("button", { name: "New task", exact: true }).click();
    const engine = page.getByLabel("Engine", { exact: true });
    assert.deepEqual(await engine.locator("option").allTextContents(), [
      "Select engine", "Codex in Herdr", "Claude Code in Herdr",
    ]);
    await engine.selectOption("herdr-claude");
    await page.locator("#prompt").fill(conversation.title);
    await page.getByRole("button", { name: "Start task", exact: true }).click();
    const card = page.locator("#board-lane-waiting .row").filter({ hasText: conversation.title });
    await card.getByText(/Agent blocked/).waitFor();
    await card.click();
    const header = page.locator("#bench-header");
    await header.getByText(task.detail).waitFor();
    await page.locator("#show-queue").click();
    const dispatch = page.locator("#follow-up-herdr-queued").getByRole("button", { name: "Dispatch" });
    assert.equal(await dispatch.isDisabled(), true);
    const viewOutput = header.getByRole("button", { name: "View terminal output" });
    await viewOutput.click();
    const dialog = page.getByRole("dialog");
    await dialog.getByText("<strong>Terminal response</strong>", { exact: true }).waitFor();
    assert.equal(await dialog.locator("pre strong").count(), 0);
    await dialog.getByRole("button", { name: "Close" }).click();
    await viewOutput.and(page.locator(":focus")).waitFor();
    const attach = header.getByRole("button", { name: "Attach to terminal…" });
    await attach.click();
    await dialog.getByText("HC_SOCKET='/tmp/herdr.sock' hc attach t42", { exact: true }).waitFor();
    await dialog.getByRole("button", { name: "Close" }).click();
    await attach.and(page.locator(":focus")).waitFor();

    await header.getByRole("button", { name: "Send follow-up…" }).click();
    const reply = dialog.getByLabel("Follow-up for t42");
    assert.equal(await reply.evaluate((element) => element === document.activeElement), true);
    await reply.fill("Use the Juniper label.");
    assert.equal(commands.filter((command) => command.action === "herdr_agent_reply").length, 0);
    await dialog.getByRole("button", { name: "Send follow-up", exact: true }).click();
    await dialog.getByRole("alert").getByText("The agent is busy. Try again when it is ready.").waitFor();
    assert.equal(await reply.inputValue(), "Use the Juniper label.");
    await dialog.getByRole("button", { name: "Send follow-up", exact: true }).click();
    await page.locator("#timeline-content").getByText("Use the Juniper label.", { exact: true }).waitFor();

    snapshot = {
      ...snapshot, runs: [{ ...run, status: "ended" }],
      herdr_agent_tasks: [{ ...task, status: "ended", detail: "The Herdr terminal ended.",
        can_reply: false, can_read: true, can_attach: false, can_stop: false }],
    };
    await header.getByText("Session ended", { exact: true }).waitFor();
    assert.equal(await header.getByRole("button", { name: "Send follow-up…" }).count(), 0);
    assert.equal(await header.getByRole("button", { name: "Attach to terminal…" }).count(), 0);
    assert.equal(await dispatch.isEnabled(), true);
    await header.getByRole("button", { name: "View terminal output" }).click();
    await dialog.getByText("<strong>Terminal response</strong>", { exact: true }).waitFor();
    await dialog.getByRole("button", { name: "Close" }).click();
    await page.locator("#board-lane-done .row").filter({ hasText: conversation.title }).getByText("Session ended").waitFor();
    assert.equal(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth), true);
    assert.deepEqual(commands, [
      { action: "start", engine: engines[1].id, text: conversation.title, expected_account: "Herdr", expected_model: "" },
      { action: "herdr_agent_output", run_id: run.id },
      { action: "herdr_agent_attachment", run_id: run.id },
      { action: "herdr_agent_reply", run_id: run.id, text: "Use the Juniper label." },
      { action: "herdr_agent_reply", run_id: run.id, text: "Use the Juniper label." },
      { action: "herdr_agent_output", run_id: run.id },
    ]);
  } finally {
    await page.close();
  }
}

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
  const demoSnapshot = await queryState();
  await verifyBoard(browser, url, demoSnapshot);
  await verifyHerdrTasks(browser, url, demoSnapshot);
  assert.equal(new URL(desktop.url()).hash, "");
  await desktop.getByRole("link", { name: "Skip to content" }).focus();
  await desktop.keyboard.press("Enter");
  await desktop.reload();
  await desktop.getByText("Host online", { exact: true }).waitFor();
  assert.equal(new URL(desktop.url()).hash, "#main-content");
  const prompt = desktop.locator("#prompt");
  const engine = desktop.locator("#engine");

  await desktop.getByRole("button", { name: "New task", exact: true }).click();
  assert.equal(await engine.inputValue(), "fixture-question");
  await prompt.fill("Review Juniper observations");
  await prompt.press("Tab");
  await desktop.keyboard.press("Enter");
  const firstTaskCard = desktop.locator("#board-lane-waiting .row")
    .filter({ hasText: "Review Juniper observations" });
  await firstTaskCard.waitFor();
  assert.equal(await desktop.locator("#task-details").isHidden(), true);
  assert.equal(await firstTaskCard.evaluate((item) => item === document.activeElement), true);

  await desktop.getByRole("button", { name: "New task", exact: true }).click();
  await engine.selectOption("fixture-approval");
  await prompt.fill("Inspect the proposed station change");
  await desktop.getByRole("button", { name: "Start task", exact: true }).click();
  await desktop.getByRole("button", { name: /^Inbox/ }).click();
  const approval = desktop.getByRole("button", { name: /Change the station label to Juniper North/ });
  await approval.waitFor();

  await desktop.getByRole("button", { name: /Which label should/ }).click();
  assert.equal(await desktop.evaluate(() => document.activeElement.classList.contains("request")), true);
  await desktop.getByRole("button", { name: "Reply", exact: true }).click();
  await desktop.getByLabel("Your reply").fill("Juniper Central");
  await desktop.getByRole("button", { name: "Send reply" }).click();
  await desktop.getByText("Recorded the label: Juniper Central", { exact: true }).waitFor();
  const conversationTimeline = desktop.getByRole("region", { name: "Conversation transcript" });
  for (const colorScheme of ["light", "dark"]) {
    await desktop.emulateMedia({ colorScheme });
    const colors = await Promise.all(["user", "harness", "host"].map(async (role) => {
      const turn = conversationTimeline.locator(".timeline-entry.turn-" + role).first();
      const expected = { user: "You", harness: "Fixture · Questions", host: "Host" };
      assert.equal(await turn.locator("h4").textContent(), expected[role]);
      const { background, text } = await turn.evaluate((item) => ({
        background: getComputedStyle(item).backgroundColor,
        text: [...item.querySelectorAll("h4, pre, .muted")].map((child) => getComputedStyle(child).color),
      }));
      assert(text.every((color) => contrast(color, background) >= 4.5), colorScheme + " " + role + " contrast");
      return background;
    }));
    assert.equal(new Set(colors).size, 3);
    if (process.env.WORKBENCH_SCREENSHOTS) {
      await conversationTimeline.evaluate((item) => { item.scrollTop = 0; });
      await desktop.screenshot({ path: join(process.env.WORKBENCH_SCREENSHOTS, "turns-" + colorScheme + ".png") });
    }
  }
  await desktop.emulateMedia({ colorScheme: "light" });

  await approval.click();
  await desktop.getByRole("button", { name: "Review approval" }).click();
  const modal = desktop.getByRole("dialog");
  await modal.getByText("station.json", { exact: true }).waitFor();
  assert.match(await modal.getByText(/^[a-f0-9]{64}$/).textContent(), /^[a-f0-9]{64}$/);
  const otherClient = await browser.newPage({ viewport: { width: 1440, height: 1000 } });
  try {
    await otherClient.goto(url);
    await otherClient.getByRole("button", { name: /^Inbox/ }).click();
    await otherClient.getByRole("button", { name: /Change the station label to Juniper North/ }).click();
    await otherClient.getByRole("button", { name: "Review approval" }).click();
    await otherClient.getByRole("dialog").getByRole("button", { name: "Deny request" }).click();
    await otherClient.getByText(/Demo response: deny/).waitFor();
  } finally {
    await otherClient.close();
  }
  await modal.getByRole("button", { name: "Return to request" }).waitFor();
  assert.equal(await modal.getByRole("button", { name: "Deny request" }).isDisabled(), true);
  assert.equal(await modal.getByRole("button", { name: "Approve once" }).isDisabled(), true);
  await modal.getByRole("button", { name: "Return to request" }).click();
  await desktop.getByText(/Demo response: deny/).waitFor();
  const afterDecision = await queryState();
  const settled = afterDecision.requests.find((request) => request.kind === "approval");
  const settledCard = desktop.locator("#request-" + settled.id);
  assert.equal(await settledCard.evaluate((item) => item === document.activeElement), true);
  assert.equal(await settledCard.getByText("Decision receipts", { exact: true }).count(), 1);
  assert.equal(await settledCard.getByRole("listitem").count(),
    afterDecision.receipts.filter((receipt) => receipt.kind === "decision" && receipt.request_id === settled.id && receipt.run_id === settled.run_id).length);
  assert.equal(afterDecision.receipts.filter((receipt) => receipt.kind === "decision" && receipt.request_id === settled.id && receipt.status === "accepted").length, 1);
  await settledCard.getByRole("button", { name: "Open target in working copy" }).click();
  await desktop.getByRole("heading", { name: "station.json", exact: true }).waitFor();
  await desktop.getByText("Project working copy", { exact: true }).waitFor();
  await desktop.getByRole("button", { name: "Back to files" }).click();
  await desktop.getByRole("button", { name: "Delete conversation", exact: true }).click();
  await modal.getByText(/Project files, provider records, backups and exported archives remain/).waitFor();
  await modal.getByRole("button", { name: "Cancel" }).click();
  assert.equal(await readFile(join(project, "station.json"), "utf8"), '{"station":"Juniper","sample_count":7}\n');

  await desktop.getByRole("button", { name: /station\.diff/ }).click();
  const files = desktop.getByRole("complementary", { name: "Task details" });
  const diff = files.getByLabel("Unified diff");
  assert.match(await diff.textContent(), /\+.*Juniper North/);
  await files.getByRole("button", { name: "Back to files" }).click();
  await prompt.fill("Summarize the seven observations");
  await desktop.getByRole("button", { name: "Queue follow-up" }).click();
  await files.getByText("Summarize the seven observations", { exact: true }).waitFor();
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
  const original = desktop.locator("#board-lane-done .board-card")
    .filter({ hasText: "Inspect the proposed station change" });
  await original.locator(".row").click();
  assert.equal(await prompt.inputValue(), "Compare with the second engine");
  await desktop.getByRole("navigation", { name: "Conversation details" }).getByRole("button", { name: /^Queue/ }).click();
  await files.getByText("Summarize the seven observations", { exact: true }).waitFor();

  await original.getByRole("button", { name: "Change engine for Inspect the proposed station change" }).click();
  await modal.getByLabel("New engine", { exact: true }).selectOption("fixture-question");
  assert.equal(await modal.getByLabel("Task for the new engine").inputValue(), "Compare with the second engine");
  await modal.getByRole("button", { name: "Continue" }).click();
  await modal.getByLabel("station.json", { exact: true }).check();
  await modal.getByRole("button", { name: "Review engine change" }).click();
  await modal.getByText(/Artifact: station.json \(revision/).waitFor();
  await modal.getByText("Send to · Fixture · Questions · Offline", { exact: true }).waitFor();
  assert.equal((await queryState()).runs.length, priorRuns);
  let releaseHandoff;
  const handoffGate = new Promise((resolve) => { releaseHandoff = resolve; });
  const holdHandoff = async (route) => {
    if (route.request().postDataJSON().action === "handoff_commit") await handoffGate;
    return route.continue();
  };
  await desktop.route("**/api/command", holdHandoff);
  try {
    await modal.getByRole("button", { name: "Start on Fixture · Questions" }).click();
    await desktop.getByText("Updates delayed · last known status", { exact: true }).waitFor();
  } finally {
    releaseHandoff();
  }
  await desktop.getByText("Live updates", { exact: true }).waitFor();
  await desktop.unroute("**/api/command", holdHandoff);
  await desktop.getByRole("heading", { name: "Inspect the proposed station change", exact: true }).waitFor();
  await desktop.getByText("2 runs", { exact: true }).waitFor();
  await original.getByText(/Fixture · Approvals/).waitFor();
  await original.getByText("Next run · Fixture · Questions", { exact: true }).waitFor();
  const newRun = desktop.locator("#board-lane-waiting .board-card").filter({ hasText: "Inspect the proposed station change" });
  await newRun.getByText("Needs input", { exact: true }).waitFor();
  await newRun.getByText(/Fixture · Questions/).waitFor();

  await desktop.getByRole("button", { name: "Board", exact: true }).click();
  await desktop.getByLabel("Board engine").selectOption("fixture-question");
  await desktop.getByLabel("Board status").selectOption("waiting");
  await newRun.locator(".row").click();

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

  await desktop.getByRole("button", { name: "Import and export", exact: true }).click();
  await desktop.getByRole("button", { name: "Export archive" }).click();
  await modal.getByLabel("Review Juniper observations").check();
  await modal.getByLabel("station.json", { exact: true }).check();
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
  await desktop.getByRole("button", { name: "Board", exact: true }).click();
  await desktop.getByLabel("Board engine").selectOption("");
  await desktop.getByLabel("Board status").selectOption("done");
  await desktop.getByRole("button", { name: /^Revue Junipér/ }).click();
  await files.getByRole("heading", { name: "Imported conversation files" }).waitFor();
  await files.getByRole("button", { name: /Imported.*station\.json/ }).click();
  await files.getByText("Imported conversation file", { exact: true }).waitFor();
  assert.equal(await files.getByRole("button", { name: "Edit source" }).count(), 0);
  await files.getByRole("button", { name: "Back to files" }).click();
  await files.getByRole("button", { name: "station.json TEXT", exact: true }).click();
  await files.locator("#artifact-title").getByText("station.json", { exact: true }).waitFor();
  await files.getByText("Project working copy", { exact: true }).waitFor();
  assert.equal(await files.getByRole("button", { name: "Edit source" }).count(), 1);
  await files.getByRole("button", { name: "Back to files" }).click();

  const mobile = await browser.newPage({ viewport: { width: 390, height: 844 }, isMobile: true, hasTouch: true });
  mobile.on("pageerror", (error) => errors.push(error.message));
  await mobile.goto(url);
  await mobile.getByText("Host online", { exact: true }).waitFor();
  await mobile.getByRole("button", { name: /^Inbox/ }).click();
  await mobile.getByRole("button", { name: /Which label should/ }).click();
  await mobile.getByRole("button", { name: "Reply", exact: true }).click();
  assert.equal(await mobile.evaluate(() => document.documentElement.scrollWidth <= innerWidth), true);
  assert.equal(await mobile.getByRole("dialog").getByLabel("Your reply").evaluate((item) => item === document.activeElement), true);
  const pending = (await queryState()).requests.find((request) => request.status === "pending");
  const beforeExpiry = (await queryState()).receipts.length;
  await mobile.clock.setFixedTime(new Date((pending.expires + 1) * 1000));
  const mobileDialog = mobile.getByRole("dialog");
  await mobileDialog.getByText("Request status: Expired.", { exact: true }).waitFor();
  assert.equal(await mobileDialog.getByRole("button", { name: "Send reply" }).isDisabled(), true);
  await mobileDialog.getByRole("button", { name: "Return to request" }).click();
  const expired = mobile.locator("#request-" + pending.id);
  await expired.getByText("Expired", { exact: true }).waitFor();
  assert.equal(await expired.evaluate((item) => item === document.activeElement), true);
  assert.equal((await queryState()).receipts.length, beforeExpiry);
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
  await desktop.getByRole("button", { name: "New task", exact: true }).click();
  await engine.selectOption("fixture-question");
  await prompt.fill("Recover a committed run");
  await desktop.getByRole("button", { name: "Start task", exact: true }).click();
  await desktop.getByRole("heading", { name: "Check last action" }).waitFor();
  assert.equal(await desktop.getByRole("button", { name: "Start task", exact: true }).isDisabled(), true);
  await desktop.reload();
  await desktop.getByRole("button", { name: "Check delivery", exact: true }).click();
  await desktop.locator(".board-card .row").filter({ hasText: "Recover a committed run" }).waitFor();
  assert.equal(await desktop.locator("#task-details").isHidden(), true);
  assert.equal((await queryState()).conversations.filter((item) => item.title === "Recover a committed run").length, 1);
  assert.equal(intercepted.length, 1);

  drop = "before";
  await desktop.getByRole("button", { name: "New task", exact: true }).click();
  await engine.selectOption("fixture-question");
  await prompt.fill("Retry the exact recovered request");
  await desktop.getByRole("button", { name: "Start task", exact: true }).click();
  await desktop.getByRole("button", { name: "Check delivery", exact: true }).click();
  await desktop.getByRole("button", { name: "Retry same action", exact: true }).click();
  await desktop.locator(".board-card .row").filter({ hasText: "Retry the exact recovered request" }).waitFor();
  assert.equal(await desktop.locator("#task-details").isHidden(), true);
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
