"use strict";

const $ = (id) => document.getElementById(id);
const dataKeys = [
  "engines", "conversations", "runs", "events", "requests", "queue", "artifacts", "receipts", "herdr_agent_tasks",
];
const model = {
  state: Object.fromEntries(dataKeys.map((key) => [key, []])),
  view: "board", inspector: "files", conversation: "", selectedRun: "", detailOpen: false,
  inboxFilter: "pending", engineFilter: "", statusFilter: "", online: false, lastSnapshot: 0,
  boardScroll: new Map(), boardQueueItem: "", showHerdr: false,
  artifact: null, artifactVersion: 0, pendingCommand: null, pendingProject: "", delivery: "",
  revision: 0, activeCommand: false, refreshing: false, draftTimers: new Map(), drafts: new Map(),
};
const signatures = new Map();
const MAX_ARCHIVE_BYTES = 1_500_000;
const MAX_IMPORT_FILE_BYTES = 2_000_000;
const readActions = new Set([
  "artifact_read", "handoff_preview", "export", "operation_status", "herdr_attachment",
  "herdr_agent_attachment", "herdr_agent_output",
]);
const reviewDelivery = "Check delivery for the last action before trying another.";
const activeStatuses = ["starting", "running", "awaiting_input"];
const dispatchableRunStatuses = ["succeeded", "ended", "reconciled"];
const statusNames = {
  starting: "Starting", running: "Running", awaiting_input: "Needs input",
  succeeded: "Succeeded", ended: "Session ended", failed: "Failed", cancelled: "Cancelled",
  interrupted: "Interrupted", reconciled: "Reviewed", imported: "Imported",
  pending: "Needs input", submitted: "Submitted", claimed: "Sending", answered: "Answered",
  approved: "Approved", denied: "Denied", expired: "Expired", withdrawn: "Withdrawn",
  uncertain: "Needs review", queued: "Queued", dispatching: "Dispatching",
  sent: "Sent", accepted: "Accepted", rejected: "Rejected",
};
const hiddenText = "Open the link printed by Interleave to reconnect.";
let token = sessionStorage.getItem("interleave-token") || "";
if (/^#[A-Za-z0-9_-]{43}$/.test(location.hash)) {
  token = location.hash.slice(1);
  sessionStorage.setItem("interleave-token", token);
  history.replaceState(null, "", location.pathname + location.search);
}
model.conversation = sessionStorage.getItem("interleave-conversation") || "";

function node(tag, className, text) {
  const element = document.createElement(tag);
  if (className) element.className = className;
  if (text !== undefined) element.textContent = text;
  return element;
}

function button(text, handler, options = {}) {
  const element = node("button", options.className || "button", text);
  element.type = "button";
  element.disabled = Boolean(options.disabled);
  if (options.key) element.dataset.focus = options.key;
  element.addEventListener("click", handler);
  return element;
}

function statusBadge(status, label = statusNames[status] || status || "Unknown") {
  const badge = node("span", "badge", label);
  if (Object.hasOwn(statusNames, status)) badge.classList.add(status);
  return badge;
}

function empty(text) {
  return node("p", "empty", text);
}

function engine(id) {
  return model.state.engines.find((item) => item.id === id);
}

function workspaceEngines(conversation) {
  const routes = model.state.engines;
  const isDemo = routes.every((route) => route.id.startsWith("fixture-"));
  return isDemo ? routes : routes.filter((route) =>
    !route.id.startsWith("fixture-") || route.id === conversation?.engine);
}

function runFor(id) {
  return model.state.runs.find((item) => item.id === id);
}

function conversationFor(id) {
  return model.state.conversations.find((item) => item.id === id);
}

function latestRun(conversationId) {
  return model.state.runs.filter((item) => item.conversation_id === conversationId).at(-1);
}

function engineLabel(id) {
  return engine(id)?.name || id || "Unknown engine";
}

function dateFrom(value) {
  return new Date(typeof value === "number" && value < 1e12 ? value * 1000 : value);
}

function localTime(value) {
  if (value == null) return "";
  const date = dateFrom(value);
  return Number.isNaN(date.valueOf()) ? "" : date.toLocaleString([], {
    month: "short", day: "numeric", hour: "numeric", minute: "2-digit",
  });
}

function requestStatus(request) {
  const expires = dateFrom(request.expires).valueOf();
  if (request.status === "pending" && request.expires != null && expires <= Date.now()) return "expired";
  return request.status;
}

function field(labelText, id, element) {
  const label = node("label", "", labelText);
  label.htmlFor = id;
  element.id = id;
  const wrapper = node("div", "stack");
  wrapper.append(label, element);
  return wrapper;
}

function selectOptions(options, selected, label, onChange) {
  const select = node("select");
  select.setAttribute("aria-label", label);
  select.dataset.focus = label;
  for (const [value, name] of options) {
    const option = node("option", "", name);
    option.value = value;
    select.append(option);
  }
  select.value = selected;
  select.addEventListener("change", () => onChange(select.value));
  return select;
}

function notify(message) {
  $("notice").hidden = false;
  $("notice-message").textContent = message;
}

function setOnline(online, label) {
  model.online = online;
  $("connection").textContent = label;
  $("connection").className = "signal " + (online ? "online" : "offline");
}

function focusBoardAction(element) {
  if (!element?.matches(".board-engine-button")) return element;
  const card = element.closest(".board-card");
  const row = card.querySelector(".row");
  row.focus({ preventScroll: true });
  return element.disabled ? row : element;
}

function replaceRegion(id, signature, build) {
  const encoded = JSON.stringify(signature);
  if (signatures.get(id) === encoded) return;
  signatures.set(id, encoded);
  const container = $(id);
  const focused = document.activeElement;
  const key = container.contains(focused) ? focused.dataset.focus : "";
  const requestId = key && focused.closest(".request")?.id;
  const follow = id === "timeline-content" && container.scrollHeight - container.scrollTop - container.clientHeight < 25;
  const previousBoard = id === "view-content" ? container.querySelector(".board-viewport") : null;
  if (previousBoard) {
    model.boardScroll.set(previousBoard.dataset.filter, {
      left: previousBoard.scrollLeft,
      lanes: new Map([...previousBoard.querySelectorAll(".board-cards")].map((lane) => [lane.dataset.lane, lane.scrollTop])),
    });
  }
  container.replaceChildren(build());
  if (follow && !key) container.scrollTop = container.scrollHeight;
  const board = id === "view-content" ? container.querySelector(".board-viewport") : null;
  if (board) restoreBoardScroll(board);
  if (key) {
    const restored = [...container.querySelectorAll("[data-focus]")].find((entry) => entry.dataset.focus === key);
    const item = focusBoardAction(restored);
    if (item) {
      item.focus({ preventScroll: true });
      if (board?.contains(item) && focused.closest(".board-lane")?.id !== item.closest(".board-lane")?.id) {
        item.scrollIntoView({ block: "nearest", inline: "nearest" });
      }
    } else if (requestId) {
      $(requestId)?.focus({ preventScroll: true });
    }
  }
}

async function api(path, body, signal) {
  if (!token) throw new Error(hiddenText);
  const headers = { Authorization: "Bearer " + token };
  if (body) headers["Content-Type"] = "application/json";
  const response = await fetch(path, {
    method: body ? "POST" : "GET", headers,
    body: body ? JSON.stringify(body) : undefined,
    cache: "no-store", redirect: "error", signal,
  });
  if (response.status === 401 || response.status === 403) {
    setOnline(false, "Reconnect required");
    throw Object.assign(new Error(hiddenText), { status: response.status });
  }
  const value = await response.json();
  if (!response.ok) {
    const error = new Error(value.error || "The host rejected this action.");
    error.status = response.status;
    throw error;
  }
  return value;
}

function ingest(state) {
  if (!state) return;
  const prior = model.state.cursor;
  if (typeof prior === "number" && typeof state.cursor === "number" && state.cursor < prior) return;
  model.state = { ...state };
  for (const key of dataKeys) model.state[key] = Array.isArray(state[key]) ? state[key] : [];
  loadPending(state.project?.id);
  if (model.conversation && !conversationFor(model.conversation)) {
    selectConversation("", "", { focus: false, detailOpen: false });
  }
  if (model.selectedRun && !runFor(model.selectedRun)) model.selectedRun = "";
  model.lastSnapshot = performance.now();
  setOnline(true, "Host online");
  render();
}

async function refresh() {
  updateBoardLiveStatus();
  if (model.activeCommand || model.refreshing) return;
  model.refreshing = true;
  const revision = model.revision;
  try {
    const value = await api("/api/state", undefined, AbortSignal.timeout(4500));
    if (model.revision === revision) ingest(value.state || value);
  } catch (error) {
    if (model.revision !== revision) return;
    setOnline(false, error.message === hiddenText ? "Reconnect required" : "Host offline");
    render();
  } finally {
    model.refreshing = false;
  }
}

function pendingKey(projectId) {
  return "interleave-pending-" + projectId;
}

function loadPending(projectId) {
  if (!projectId || model.pendingProject === projectId) return;
  model.pendingProject = projectId;
  model.pendingCommand = null;
  model.delivery = "";
  try {
    const saved = JSON.parse(sessionStorage.getItem(pendingKey(projectId)));
    if (saved?.op_id && saved?.action && !readActions.has(saved.action)) model.pendingCommand = saved;
  } catch {
    sessionStorage.removeItem(pendingKey(projectId));
  }
}

function writePending(body) {
  const key = pendingKey(model.pendingProject);
  if (body) sessionStorage.setItem(key, JSON.stringify(body));
  else sessionStorage.removeItem(key);
  model.pendingCommand = body;
  model.delivery = "";
}

function renderRecovery() {
  const pending = model.pendingCommand;
  $("recovery").hidden = !pending || model.delivery === "sending";
  if ($("recovery").hidden) return;
  $("recovery-detail").textContent = model.delivery === "unknown"
    ? "The host has no receipt for this action. Retrying uses the same operation ID."
    : "Delivery is unconfirmed. Check for a receipt before making another change.";
  $("check-delivery").disabled = !model.online || model.activeCommand;
  $("retry-delivery").disabled = !model.online || model.activeCommand;
  $("retry-delivery").hidden = model.delivery !== "unknown";
}

async function command(action, fields = {}, { showError = true } = {}) {
  if (model.activeCommand) throw new Error("Wait for the current action to finish.");
  const changesState = !readActions.has(action);
  if (changesState && model.pendingCommand) throw new Error(reviewDelivery);
  const body = { action, op_id: crypto.randomUUID(), ...fields };
  if (changesState) {
    writePending(body);
    model.delivery = "sending";
  }
  return sendCommand(body, { showError, changesState });
}

async function sendCommand(body, { showError = true, changesState = false } = {}) {
  model.activeCommand = true;
  model.revision++;
  updateComposer();
  renderRecovery();
  try {
    const value = await api("/api/command", body);
    if (changesState) writePending(null);
    ingest(value.state);
    return { result: value.result };
  } catch (error) {
    if (changesState && error.status >= 400 && error.status < 500 && ![401, 403, 408, 429].includes(error.status)) {
      writePending(null);
    }
    if (changesState && model.pendingCommand) model.delivery = "";
    const message = model.pendingCommand && changesState ? reviewDelivery : error.message;
    if (showError) notify(message || "The host could not complete this action.");
    throw Object.assign(new Error(message), { status: error.status });
  } finally {
    model.activeCommand = false;
    updateComposer();
    renderRecovery();
  }
}

function onRecovered(body, result) {
  if (["start", "enqueue", "handoff_commit"].includes(body.action)) {
    const conversationId = body.conversation_id || "";
    if (draftText(conversationId).trim() === body.text) clearDraft(conversationId);
    if (result?.conversation_id && conversationFor(result.conversation_id)) {
      if (body.action === "start" && !body.conversation_id) {
        showNewTaskCard(result.conversation_id, result.run_id);
      } else {
        selectConversation(result.conversation_id, result.run_id, { focus: false });
      }
    }
  }
  render();
  notify(result?.status === "uncertain" ? result.detail : "Interleave confirmed your last action.");
}

async function checkDelivery() {
  const body = model.pendingCommand;
  if (!body) return;
  const result = requireResult(await command("operation_status", { id: body.op_id }, { showError: false }));
  if (result?.status === "committed") {
    writePending(null);
    onRecovered(body, result.result);
  } else if (result?.status === "unknown") {
    model.delivery = "unknown";
    renderRecovery();
  } else {
    throw new Error("The host could not confirm this action.");
  }
}

async function retryDelivery() {
  const body = model.pendingCommand;
  if (!body || model.delivery !== "unknown" || model.activeCommand) return;
  const result = requireResult(await sendCommand(body, { changesState: true, showError: false }));
  onRecovered(body, result);
}

function selectConversation(id, runId = "", { focus = true, detailOpen = true } = {}) {
  model.detailOpen = detailOpen;
  if (model.conversation !== id) {
    model.conversation = id;
    sessionStorage.setItem("interleave-conversation", id);
    if (model.artifact?.conversation_id && model.artifact.conversation_id !== id) {
      model.artifact = null;
      model.artifactVersion++;
    }
    $("prompt").value = draftText(id);
    $("draft-state").textContent = "";
    const route = conversationFor(id)?.engine;
    if (route) $("engine").value = route;
  }
  model.selectedRun = runId;
  model.boardQueueItem = "";
  render();
  if (focus) ($("timeline-run-" + runId) || $("bench-title"))?.focus();
}

function switchView(view) {
  model.view = view;
  model.detailOpen = false;
  render();
}

function row(title, metadata, status, handler, key, selected, kind) {
  const item = button("", handler, { className: "row", key });
  if (selected) item.setAttribute("aria-current", "true");
  const line = node("span", "row-line");
  line.append(node("strong", "", title));
  if (status) line.append(statusBadge(status, kind));
  item.append(line, node("span", "row-meta", metadata));
  return item;
}

function renderInbox() {
  const fragment = document.createDocumentFragment();
  const filters = node("div", "filters");
  const label = node("label", "", "Requests");
  const select = selectOptions([
    ["pending", "Needs input"], ["completed", "Completed"], ["all", "All requests"],
  ], model.inboxFilter, "Request status", (value) => {
    model.inboxFilter = value;
    render();
  });
  label.append(select);
  filters.append(label);
  fragment.append(filters);
  const requests = model.state.requests.filter((request) => {
    const status = requestStatus(request);
    if (model.inboxFilter === "all") return true;
    if (model.inboxFilter === "completed") return status !== "pending";
    return status === "pending";
  }).slice().reverse();
  if (!requests.length) {
    const message = model.inboxFilter === "pending" ? "No pending requests." : "No matching requests.";
    fragment.append(empty(model.online ? message : "Interleave cannot reach the host."));
    return fragment;
  }
  const list = node("div", "lists");
  for (const request of requests) {
    const run = runFor(request.run_id);
    if (!run) continue;
    const conversation = conversationFor(run.conversation_id);
    const kind = request.kind === "question" ? "Question" : "Approval";
    const occurred = localTime(request.created_at || request.created);
    const metadata = [conversation?.title, engineLabel(run.engine), occurred].filter(Boolean).join(" · ");
    const item = row(request.text || kind, metadata, requestStatus(request), () => {
      selectConversation(run.conversation_id, run.id, { focus: false });
      document.getElementById("request-" + request.id)?.focus();
    }, "inbox-" + request.id, model.selectedRun === run.id, requestStatus(request) === "pending" ? kind : undefined);
    list.append(item);
  }
  fragment.append(list);
  return fragment;
}

const boardLanes = [
  { id: "active", title: "Running", statuses: ["starting", "running"] },
  { id: "waiting", title: "Needs input", statuses: ["awaiting_input"] },
  { id: "queued", title: "Queued", statuses: [], followUp: "queued" },
  { id: "other", title: "Review or recover", statuses: ["interrupted", "failed", "cancelled"], followUp: "uncertain" },
  { id: "done", title: "Finished", statuses: ["succeeded", "ended", "reconciled", "imported"] },
];

function restoreBoardScroll(board) {
  const saved = model.boardScroll.get(board.dataset.filter);
  if (!saved) return;
  board.scrollLeft = saved.left;
  for (const lane of board.querySelectorAll(".board-cards")) {
    lane.scrollTop = saved.lanes.get(lane.dataset.lane) ?? 0;
  }
}

function followUpEngine(item) {
  const linked = runFor(item.run_id);
  return linked?.conversation_id === item.conversation_id
    ? linked.engine : conversationFor(item.conversation_id)?.engine;
}

function openBoardFollowUp(item) {
  const linked = runFor(item.run_id);
  model.inspector = "queue";
  selectConversation(item.conversation_id, linked?.conversation_id === item.conversation_id ? linked.id : "", { focus: false });
  model.boardQueueItem = item.id;
  render();
  $("follow-up-" + item.id)?.focus();
}

function engineChangeBlock(conversation) {
  if (!conversation || conversation.imported) return "Imported conversation";
  if (!model.online) return "Reconnect to change engines.";
  if (!model.state.project?.available) return "Reopen the project to change engines.";
  if (model.pendingCommand) return "Check delivery for the last action first.";
  const status = latestRun(conversation.id)?.status;
  if (activeStatuses.includes(status)) return "You can change engines when the current run ends.";
  if (status === "interrupted") return "Review the interrupted run first.";
  if (!workspaceEngines(conversation).some((route) => route.available && route.id !== conversation.engine)) {
    return "Set up another engine first.";
  }
  return "";
}

function boardCard(item, conversation, displayedEngine, isRun, open) {
  const key = isRun ? "board-" + item.id : "board-queue-" + item.id;
  const title = isRun ? conversation?.title || "Untitled session" : item.text;
  const context = isRun ? localTime(item.created_at || item.created) : conversation?.title;
  const task = isRun && activeStatuses.includes(item.status) ? herdrTaskFor(item.id) : undefined;
  const metadata = [engineLabel(displayedEngine), herdrReportedStatus(task), context].filter(Boolean).join(" · ");
  const selected = isRun ? model.selectedRun === item.id && !model.boardQueueItem : model.boardQueueItem === item.id;
  const card = node("article", "board-card");
  const main = row(title, metadata, item.status, open, key, selected);
  card.append(main);
  if (conversation?.engine && displayedEngine !== conversation.engine) {
    main.append(node("span", "row-meta", "Next run · " + engineLabel(conversation.engine)));
  }
  if (conversation && !conversation.imported && item.status !== "imported") {
    const blocked = engineChangeBlock(conversation);
    const change = button("Change engine", () => {
      const current = conversationFor(conversation.id);
      const reason = engineChangeBlock(current);
      if (reason) return notify(reason);
      openBoardEngine(current, displayedEngine);
    }, { className: "button board-engine-button", key: key + "-change-engine", disabled: Boolean(blocked) });
    change.setAttribute("aria-label", "Change engine for " + title);
    const actions = node("div", blocked ? "board-card-actions blocked" : "board-card-actions");
    actions.append(change);
    if (blocked && model.online && !model.pendingCommand) {
      actions.append(node("p", "board-engine-reason muted", blocked));
    }
    card.append(actions);
  }
  return card;
}

function renderBoardLane(lane, runs, followUps) {
  const section = node("section", "board-lane");
  section.id = "board-lane-" + lane.id;
  const heading = node("h3", "board-lane-heading", lane.title);
  heading.id = "board-title-" + lane.id;
  heading.append(node("span", "count", runs.length + followUps.length));
  section.setAttribute("aria-labelledby", heading.id);
  const cards = node("div", "board-cards");
  cards.dataset.lane = lane.id;
  for (const run of runs) {
    const conversation = conversationFor(run.conversation_id);
    cards.append(boardCard(run, conversation, run.engine, true, () => selectConversation(run.conversation_id, run.id)));
  }
  for (const item of followUps) {
    const conversation = conversationFor(item.conversation_id);
    cards.append(boardCard(item, conversation, followUpEngine(item), false, () => openBoardFollowUp(item)));
  }
  if (!cards.childElementCount) cards.append(node("p", "board-empty muted", lane.id === "queued" ? "No follow-ups" : "No runs"));
  section.append(heading, cards);
  return section;
}

function renderBoard() {
  const fragment = document.createDocumentFragment();
  const queued = model.state.queue.filter((item) => boardLanes.some((lane) => lane.followUp === item.status));
  if (model.state.runs.length || queued.length) {
    const filters = node("div", "filters board-filters");
    const engineLabelNode = node("label", "", "Engine");
    const statusLabel = node("label", "", "Status");
    const engines = [...new Map([
      ...model.state.engines.map((item) => [item.id, item.name]),
      ...model.state.runs.map((item) => [item.engine, engineLabel(item.engine)]),
      ...queued.map(followUpEngine).filter(Boolean).map((id) => [id, engineLabel(id)]),
    ]).entries()];
    engineLabelNode.append(selectOptions([["", "All engines"], ...engines], model.engineFilter, "Board engine", (value) => {
      model.engineFilter = value;
      render();
    }));
    statusLabel.append(selectOptions([["", "All statuses"], ...boardLanes.map(({ id, title }) => [id, title])], model.statusFilter, "Board status", (value) => {
      model.statusFilter = value;
      render();
    }));
    filters.append(engineLabelNode, statusLabel);
    fragment.append(filters);
  }

  const viewport = node("div", "board-viewport");
  viewport.tabIndex = 0;
  viewport.dataset.focus = "board-lanes";
  viewport.setAttribute("role", "region");
  viewport.setAttribute("aria-label", "Board columns");
  const columns = node("div", "board-columns");
  const statusFilter = model.statusFilter;
  viewport.dataset.filter = JSON.stringify([model.engineFilter, statusFilter]);
  const matchingLanes = statusFilter ? boardLanes.filter(({ id }) => id === statusFilter) : boardLanes;
  const runs = model.state.runs.filter((run) => !model.engineFilter || run.engine === model.engineFilter).slice().reverse();
  const queue = queued.filter((item) => !model.engineFilter || followUpEngine(item) === model.engineFilter);
  let hasCards = false;
  if (statusFilter) columns.classList.add("single-lane");
  for (const lane of matchingLanes) {
    const matches = runs.filter((item) => lane.statuses.includes(item.status));
    const followUps = lane.followUp ? queue.filter((item) => item.status === lane.followUp) : [];
    hasCards ||= Boolean(matches.length || followUps.length);
    columns.append(renderBoardLane(lane, matches, followUps));
  }
  viewport.append(columns);
  fragment.append(viewport);
  if (!hasCards && (model.engineFilter || statusFilter)) {
    const noMatches = node("div", "actions board-no-matches");
    noMatches.append(node("p", "muted", "No results match these filters."), button("Clear filters", () => {
      model.engineFilter = "";
      model.statusFilter = "";
      render();
      $("view-content").querySelector('select[aria-label="Board engine"]')?.focus();
    }));
    fragment.append(noMatches);
  }

  const observed = model.state.observed_terminal;
  const manager = model.state.herdr_sessions;
  if (manager || observed) {
    const disclosure = node("details", "board-herdr");
    disclosure.open = model.showHerdr;
    const summary = node("summary", "", "Herdr sessions");
    summary.dataset.focus = "board-herdr";
    disclosure.append(summary);
    if (manager) disclosure.append(renderHerdrSessions(manager));
    if (observed) disclosure.append(renderObservedTerminal(observed));
    disclosure.addEventListener("toggle", () => {
      if (disclosure.isConnected) model.showHerdr = disclosure.open;
    });
    fragment.append(disclosure);
  }
  return fragment;
}

function renderHerdrSessions(manager) {
  const group = node("section", "board-group");
  if (!model.online || !model.state.project?.available || manager.enabled === false) {
    group.append(node("p", "muted", "Open a project to connect its Herdr terminals."));
    return group;
  }
  if (manager.state !== "connected") {
    group.append(node("p", "muted", manager.detail || "Connect Herdr to list terminals for this project."),
      button("Connect Herdr…", () => {
        const content = node("div", "stack");
        const path = node("input");
        path.type = "text";
        path.placeholder = "Use the default socket";
        content.append(node("p", "", "Start Herdr Core with hc server start. Leave the socket path blank to use the default."),
          field("Custom socket path (optional)", "herdr-socket", path),
          dialogActions(confirmButton("Connect Herdr", async () => {
            requireResult(await command("herdr_connect", { socket: path.value.trim() }, { showError: false }));
            completeDialog();
          })));
        openDialog("Connect Herdr", content);
      }));
    if (manager.connection_id) group.append(confirmButton("Disconnect Herdr", async () => {
      requireResult(await command("herdr_disconnect", { connection_id: manager.connection_id }));
    }));
    return group;
  }
  const connection = { connection_id: manager.connection_id };
  group.append(node("p", "muted", manager.sessions.length
    ? "Attach from your terminal to work with the harness. Press Control–Backslash there to detach."
    : "No terminals in this project. Start a shell here, then attach and run your harness."));
  for (const session of manager.sessions) {
    const entry = node("div", "row");
    const title = session.name ? session.name + " (" + session.terminal + ")" : session.terminal;
    entry.append(node("strong", "", title),
      node("p", "row-meta", [session.state, session.reported_status, session.reported_block_reason].filter(Boolean).join(" · ")));
    if (session.state === "live") {
      const controls = node("div", "actions");
      const target = { ...connection, terminal: session.terminal, created_ms: session.created_ms };
      if (session.attach_command) controls.append(confirmButton("Attach…", async () => {
        const attachment = requireResult(await command("herdr_attachment", target));
        showTerminalAttachment(title, attachment.attach_command);
      }, "button"));
      controls.append(button("Stop terminal…", () => {
        const content = node("div", "stack");
        content.append(node("p", "", "End the program running in this terminal? To leave it running, detach in your terminal."),
          dialogActions(confirmButton("Stop terminal", async () => {
            const result = requireResult(await command("herdr_stop", target, { showError: false }));
            completeDialog(result.status === "uncertain" ? result.detail : "Terminal stopped.");
          })));
        openDialog("Stop " + title + "?", content);
      }));
      entry.append(controls);
    }
    group.append(entry);
  }
  const controls = node("div", "actions");
  controls.append(confirmButton("New terminal", async () => {
    const result = requireResult(await command("herdr_start", connection));
    notify(result.status === "uncertain" ? result.detail : "Terminal started. Choose Attach, then start your coding tool.");
  }), confirmButton("Disconnect Herdr", async () => {
    requireResult(await command("herdr_disconnect", connection));
    notify("Disconnected. Your terminals are still running.");
  }));
  group.append(controls);
  return group;
}

function showTerminalAttachment(terminal, attachCommand, trigger) {
  const content = node("div", "stack");
  const code = node("pre", "scrollbox", attachCommand);
  content.append(node("p", "", "Run this command in your terminal."), code,
    dialogActions(confirmButton("Copy command", async () => {
      await navigator.clipboard.writeText(attachCommand);
      completeDialog("Attach command copied.");
    })));
  openDialog("Attach to " + terminal, content, trigger);
}

function herdrTaskFor(runId) {
  return model.state.herdr_agent_tasks.find((task) => task.run_id === runId);
}

function herdrReportedStatus(task) {
  switch (task?.reported_status) {
    case "idle": return "Agent idle";
    case "working": return "Agent working";
    case "done": return "Turn finished";
    case "blocked": return "Agent blocked";
    case "error": return "Agent error";
    default: return "";
  }
}

function openHerdrFollowUp(runId, terminal) {
  const content = node("div", "stack");
  const reply = node("textarea");
  reply.rows = 4;
  reply.dataset.dialogFocus = "";
  const send = confirmButton("Send follow-up", async () => {
    const text = reply.value.trim();
    if (!text) throw new Error("Enter a follow-up.");
    if (!model.online || !herdrTaskFor(runId)?.can_reply) {
      throw new Error("This terminal can no longer receive follow-ups.");
    }
    const result = requireResult(await command("herdr_agent_reply", { run_id: runId, text }, { showError: false }));
    completeDialog(result.status === "uncertain" ? result.detail : "Follow-up sent.");
  });
  content.append(field("Follow-up for " + terminal, "herdr-follow-up", reply), dialogActions(send));
  openDialog("Send a follow-up", content);
}

function addHerdrTaskControls(controls, run, task) {
  const terminal = task.terminal || "Herdr terminal";
  const enabled = model.online && model.state.project?.available !== false;
  if (task.can_reply) {
    controls.append(button("Send follow-up…", () => openHerdrFollowUp(run.id, terminal), {
      key: "herdr-agent-reply", disabled: !enabled,
    }));
  }
  if (task.can_read) {
    const read = confirmButton("View terminal output", async () => {
      const result = requireResult(await command("herdr_agent_output", { run_id: run.id }, { showError: false }));
      const output = node("pre", "scrollbox", result.text || "No terminal output yet.");
      output.tabIndex = 0;
      output.dataset.dialogFocus = "";
      output.setAttribute("aria-label", "Terminal output");
      openDialog("Output from " + terminal, output, read);
    }, "button");
    read.dataset.focus = "herdr-agent-output";
    read.disabled = !enabled;
    controls.append(read);
  }
  if (task.can_attach) {
    const attach = confirmButton("Attach to terminal…", async () => {
      const result = requireResult(await command("herdr_agent_attachment", { run_id: run.id }, { showError: false }));
      showTerminalAttachment(result.terminal || terminal, result.attach_command, attach);
    }, "button");
    attach.dataset.focus = "herdr-agent-attachment";
    attach.disabled = !enabled;
    controls.append(attach);
  }
}

function renderObservedTerminal(observed) {
  const group = node("section", "board-group");
  group.append(node("h3", "", "Herdr observation"));
  const entry = node("div", "row");
  const header = node("div", "row-line");
  const phase = model.online ? observed.state : "unavailable";
  const phases = { live: "Terminal live", finished: "Terminal finished", unavailable: "Unavailable" };
  header.append(node("strong", "", observed.terminal), statusBadge(phase, phases[phase]));
  entry.append(header, node("p", "row-meta", "Read-only · This device"));
  if (!model.online || !model.state.project?.available) {
    entry.append(node("p", "muted", "Interleave could not verify this terminal’s status."));
  } else if (phase === "unavailable") {
    entry.append(node("p", "muted", observed.detail));
  } else if (phase === "live") {
    const reports = {
      idle: "Idle", working: "Working", done: "Turn done", blocked: "Blocked", error: "Error", unknown: "Unknown",
    };
    const reasons = { auth: "authentication", question: "question", permission: "permission" };
    const reason = reasons[observed.reported_block_reason];
    entry.append(node("p", "muted", "Program reports " + reports[observed.reported_status]
      + (reason ? " · " + reason : "")));
  }
  group.append(entry);
  return group;
}

function renderData() {
  const group = node("div", "data-view");
  group.append(
    button("Export archive", openExport, { key: "export", disabled: !model.online || !model.state.conversations.length }),
    button("Import archive", () => $("import-file").click(), { key: "import", disabled: !model.online }),
    node("p", "muted", "Imported conversations are read-only."),
  );
  return group;
}

function reviewedRoute(route) {
  return { expected_account: route?.account || "", expected_model: route?.model || "" };
}

function updateComposer() {
  const selected = engine($("engine").value);
  const conversation = conversationFor(model.conversation);
  const run = latestRun(model.conversation);
  const busy = activeStatuses.includes(run?.status);
  const imported = conversation?.imported || run?.status === "imported";
  const handoff = Boolean(conversation && selected && conversation.engine !== selected.id);
  const blocked = !model.online || model.activeCommand || model.pendingCommand || imported;
  $("engine-detail").textContent = selected?.detail || "";
  $("destination").textContent = [
    model.state.project?.name, model.state.project?.host, selected?.account, selected?.model,
  ].filter(Boolean).join(" · ");
  $("engine").disabled = imported || !model.state.engines.length;
  $("prompt").disabled = imported;
  $("prompt-label").textContent = handoff ? "Task for the new engine" : conversation ? "Follow-up" : "Task";
  $("queue-submit").hidden = !conversation || imported || handoff;
  $("queue-submit").disabled = blocked || !$("prompt").value.trim();
  $("run-submit").textContent = handoff ? "Review engine change" : conversation ? "Start run" : "Start task";
  $("run-submit").disabled = blocked || busy || run?.status === "interrupted" || !selected?.available || !$("prompt").value.trim();
}

function renderComposer() {
  const engines = workspaceEngines(conversationFor(model.conversation));
  const previous = $("engine").value;
  replaceRegion("engine", engines, () => {
    const options = document.createDocumentFragment();
    const placeholder = node("option", "", "Select engine");
    placeholder.value = "";
    options.append(placeholder);
    for (const item of engines) {
      const option = node("option", "", item.name + (item.available ? "" : " · Unavailable"));
      option.value = item.id;
      options.append(option);
    }
    return options;
  });
  const select = $("engine");
  if (!select.value) {
    const preferred = [conversationFor(model.conversation)?.engine, previous, sessionStorage.getItem("interleave-engine")]
      .find((id) => engines.some((item) => item.id === id && item.available)) ||
      engines.find((item) => item.available)?.id || engines[0]?.id;
    if (preferred) select.value = preferred;
  }
  $("composer").hidden = Boolean(conversationFor(model.conversation)?.imported);
  updateComposer();
}

function returnToBoard() {
  const key = model.boardQueueItem ? "board-queue-" + model.boardQueueItem : "board-" + model.selectedRun;
  const viewport = $("view-content").querySelector(".board-viewport");
  const selected = [...viewport.querySelectorAll("[data-focus]")].find((item) => item.dataset.focus === key);
  model.detailOpen = false;
  render();
  (selected || (model.conversation ? viewport : $("new-session"))).focus();
}

function showNewTaskCard(id, runId) {
  model.view = "board";
  if (model.engineFilter !== runFor(runId)?.engine) model.engineFilter = "";
  model.statusFilter = "";
  selectConversation(id, runId, { focus: false, detailOpen: false });
  returnToBoard();
}

function renderHeader(conversation, run) {
  const fragment = document.createDocumentFragment();
  const title = node("div");
  const heading = node("h2", "", conversation?.title || "New task");
  heading.id = "bench-title";
  heading.tabIndex = -1;
  title.append(heading);
  const task = run && herdrTaskFor(run.id);
  if (run) {
    title.append(node("p", "muted", [
      engineLabel(run.engine), run.account || engine(run.engine)?.account, task?.terminal, model.state.project?.host,
    ].filter(Boolean).join(" · ")));
    const reported = activeStatuses.includes(run.status) && herdrReportedStatus(task);
    if (reported) title.append(node("p", "muted", reported));
    if (task?.detail) title.append(node("p", "muted", task.detail));
  }
  fragment.append(title);
  const controls = node("div", "actions");
  if (run) controls.append(statusBadge(run.status));
  if (model.view === "board") {
    controls.append(button("Back to board", returnToBoard, { key: "return-board" }));
  }
  if (run) {
    if (task) addHerdrTaskControls(controls, run, task);
    if (activeStatuses.includes(run.status)) {
      controls.append(button("Stop run", () => openStop(run), {
        key: "stop-run", disabled: !model.online || Boolean(task && !task.can_stop),
      }));
    }
    if (["interrupted", "failed", "cancelled"].includes(run.status)) {
      controls.append(button("Review outcome", () => openReconcile(run), { key: "reconcile-run", disabled: !model.online }));
    }
    if (!activeStatuses.includes(run.status) && run.status !== "interrupted") {
      controls.append(button("Delete conversation", () => openDelete(conversation), { key: "delete-session", disabled: !model.online }));
    }
  }
  if (controls.childElementCount) fragment.append(controls);
  return fragment;
}

function renderRequest(request, run, receipts, { review = false } = {}) {
  const status = requestStatus(request);
  const article = node("article", "request " + (Object.hasOwn(statusNames, status) ? status : ""));
  if (!review) {
    article.id = "request-" + request.id;
    article.tabIndex = -1;
    article.dataset.focus = article.id;
  }
  const line = node("div", "section-heading");
  const isQuestion = request.kind === "question";
  line.append(node("h4", "", isQuestion ? "Question" : "Approval request"));
  if (!review) line.append(statusBadge(status));
  article.append(line, node("p", "", request.text));
  const properties = node("dl");
  for (const [title, value] of [["Target", request.target], ["Scope", request.scope], ["Expires", localTime(request.expires)], ["Digest", isQuestion ? "" : request.digest]]) {
    if (!value) continue;
    properties.append(node("dt", "", title), node("dd", "", typeof value === "object" ? JSON.stringify(value) : value));
  }
  article.append(properties);
  if (!isQuestion && !request.approvable) {
    article.append(node("p", "muted", "You can only deny this request."));
  }
  if (review) return article;
  const decisions = receipts.filter((receipt) => receipt.kind === "decision" &&
    receipt.request_id === request.id && receipt.run_id === run.id);
  if (decisions.length) {
    const entries = node("ul", "request-receipts");
    for (const receipt of decisions) {
      const entry = node("li");
      entry.append(statusBadge(receipt.status), node("span", "", receipt.text || "Host receipt"));
      const time = localTime(receipt.created_at || receipt.created);
      if (time) entry.append(node("span", "muted", time));
      entries.append(entry);
    }
    article.append(node("h4", "", "Decision receipts"), entries);
  }
  const controls = node("div", "actions");
  const projectTarget = model.state.artifacts.find((item) => !item.conversation_id && item.path === request.target);
  if (projectTarget) controls.append(button("Open target in working copy", () => {
    openArtifact(projectTarget.path, undefined, false, projectTarget);
  }, { key: "request-target-" + request.id, disabled: !model.online }));
  controls.append(button("Open project files", () => {
    model.inspector = "files";
    model.artifact = null;
    model.artifactVersion++;
    render();
    ($("project-file-heading") || $("show-files")).focus();
  }, { key: "request-files-" + request.id }));
  if (status === "pending") {
    if (isQuestion) {
      controls.append(button("Reply", () => openReply(request, run), { key: "reply-" + request.id, disabled: !model.online }));
    } else {
      controls.append(button("Review approval", () => openDecision(request, run), { key: "approve-" + request.id, disabled: !model.online }));
    }
  }
  article.append(controls);
  return article;
}

function appendEvents(fragment, events, harness) {
  let previous = null;
  for (const event of events) {
    if (!event.text) continue;
    const kind = event.kind;
    if (kind === "message" && previous?.kind === kind) {
      previous.body.textContent += event.text;
      continue;
    }
    const role = kind === "message" ? "harness" : kind === "user" || kind === "prompt" ? "user" : "host";
    const author = { user: "You", harness, host: "Host" }[role];
    const entry = node("article", "timeline-entry turn-" + role);
    const line = node("div", "section-heading");
    line.append(node("h4", "", author), node("span", "muted", localTime(event.created_at || event.created)));
    const body = node("pre", "", event.text);
    entry.append(line, body);
    fragment.append(entry);
    previous = { kind, body };
  }
}

function buildTimeline(runs, events, requests, receipts, selectedRun) {
  if (!runs.length) return empty("Choose an engine and enter a task.");
  const fragment = document.createDocumentFragment();
  for (const run of runs) {
    const section = node("section", "run-entry");
    section.id = "timeline-run-" + run.id;
    section.tabIndex = -1;
    section.dataset.focus = section.id;
    if (selectedRun === run.id) section.classList.add("current");
    const heading = node("div", "section-heading");
    const harness = engineLabel(run.engine);
    heading.append(node("h4", "", harness), statusBadge(run.status));
    section.append(heading);
    const runEvents = events.filter((event) => event.run_id === run.id);
    if (run.prompt && !runEvents.some((event) => ["user", "prompt"].includes(event.kind))) {
      appendEvents(section, [{ kind: "prompt", text: run.prompt, created: run.created }], harness);
    }
    appendEvents(section, runEvents, harness);
    for (const request of requests.filter((item) => item.run_id === run.id)) {
      section.append(renderRequest(request, run, receipts));
    }
    fragment.append(section);
  }
  return fragment;
}

function renderFiles() {
  if (model.artifact) {
    const artifact = model.artifact;
    const detail = node("div", "stack");
    const title = node("h3", "artifact-title", artifact.path);
    title.id = "artifact-title";
    title.tabIndex = -1;
    const controls = node("div", "actions");
    controls.append(
      button("Back to files", () => {
        model.artifact = null;
        model.artifactVersion++;
        render();
        for (const item of $("inspector-content").querySelectorAll("[data-focus]")) {
          if (item.dataset.focus === (artifact.imported ? "imported-file-" : "project-file-") + artifact.path) item.focus();
        }
      }, { key: "file-back" }),
      button("Larger preview", () => openDialog(artifact.path, artifactContent(artifact, true)), { key: "file-expand" }),
    );
    const source = artifact.imported ? "Imported conversation file" : "Project working copy";
    detail.append(controls, title, node("p", "muted", source), artifactContent(artifact));
    return detail;
  }
  const files = model.state.artifacts.filter((item) => !item.conversation_id || item.conversation_id === model.conversation);
  if (!files.length) return empty("No files are available in this project.");
  const list = node("div", "stack");
  const projectFiles = files.filter((item) => !item.conversation_id);
  const importedFiles = files.filter((item) => item.conversation_id);
  for (const [label, artifacts] of [["Project working copy", projectFiles], ["Imported conversation files", importedFiles]]) {
    if (!artifacts.length) continue;
    const heading = node("h3", "", label);
    if (artifacts === projectFiles) {
      heading.id = "project-file-heading";
      heading.tabIndex = -1;
      heading.dataset.focus = heading.id;
    }
    list.append(heading);
    for (const artifact of artifacts) {
      const title = artifact.path;
      const kind = artifact.kind ? artifact.kind.toUpperCase() : "File";
      const key = artifact.imported ? "imported-file-" : "project-file-";
      list.append(row(title, kind, "", () => openArtifact(artifact.path, undefined, false, artifact), key + artifact.path, false));
    }
  }
  return list;
}

function renderQueue(queue) {
  if (!model.conversation) return empty("Open a conversation to see its follow-ups.");
  if (!queue.length) return empty("No follow-ups queued.");
  const content = node("div", "stack");
  const latest = latestRun(model.conversation);
  const pending = queue.filter((item) => item.status === "queued");
  const paused = Boolean(latest && !dispatchableRunStatuses.includes(latest.status));
  const uncertain = queue.some((item) => item.status === "uncertain");
  if (paused) content.append(node("p", "muted", "Wait for this run to finish, or review its outcome if it was interrupted."));
  for (const item of queue) {
    const card = node("article", "item");
    const header = node("div", "section-heading");
    header.append(node("h4", "", "Follow-up " + item.position), statusBadge(item.status));
    card.id = "follow-up-" + item.id;
    card.tabIndex = -1;
    card.dataset.focus = card.id;
    card.append(header, node("p", "", item.text));
    if (item.status === "queued") {
      const controls = node("div", "actions");
      const unavailable = !model.online;
      const index = pending.indexOf(item);
      controls.append(
        button("Edit", () => openQueueEdit(item), { key: "edit-" + item.id, disabled: unavailable }),
        button("Move up", () => queueAction("queue_move", { id: item.id, direction: "up" }), { key: "up-" + item.id, disabled: unavailable || index === 0 }),
        button("Move down", () => queueAction("queue_move", { id: item.id, direction: "down" }), { key: "down-" + item.id, disabled: unavailable || index === pending.length - 1 }),
        button("Remove", () => queueAction("queue_remove", { id: item.id }), { key: "remove-" + item.id, disabled: unavailable }),
        button("Dispatch", () => openDispatch(item), { key: "dispatch-" + item.id, disabled: unavailable || paused || uncertain || index !== 0 }),
      );
      card.append(controls);
    }
    content.append(card);
  }
  return content;
}

function renderReceipts(receipts) {
  if (!receipts.length) return empty("No delivery receipts for this session.");
  const list = node("div", "stack");
  for (const receipt of receipts.slice().reverse()) {
    const item = node("article", "item");
    item.append(statusBadge(receipt.status), node("p", "", receipt.text || receipt.action || "Host receipt"));
    const time = localTime(receipt.created_at || receipt.created);
    if (time) item.append(node("p", "muted", time));
    list.append(item);
  }
  return list;
}

function updateBoardLiveStatus() {
  const liveStatus = $("board-live-status");
  liveStatus.hidden = model.view !== "board" || (!model.online && !model.state.project);
  let status = "Live updates";
  if (!model.online) status = "Updates paused · last known status";
  else if (performance.now() - model.lastSnapshot > 5500) status = "Updates delayed · last known status";
  if (liveStatus.textContent !== status) liveStatus.textContent = status;
}

function render() {
  const state = model.state;
  const conversation = conversationFor(model.conversation);
  const runs = state.runs.filter((item) => item.conversation_id === model.conversation);
  const selected = runFor(model.selectedRun) || runs.at(-1);
  const runIds = new Set(runs.map((run) => run.id));
  const requests = state.requests.filter((item) => runIds.has(item.run_id));
  const events = state.events.filter((item) => runIds.has(item.run_id));
  const queue = state.queue.filter((item) => item.conversation_id === model.conversation)
    .sort((left, right) => left.position - right.position);
  const receipts = state.receipts.filter((item) => runIds.has(item.run_id));
  const pending = state.requests.filter((request) => requestStatus(request) === "pending").length;
  $("project-name").textContent = state.project?.name || (model.online ? "No project" : "Local project");
  $("host-name").textContent = state.project?.host || "";
  $("new-session").disabled = !model.online || state.project?.available === false;
  $("inbox-count").textContent = pending || "";
  $("queue-count").textContent = queue.filter((item) => item.status === "queued").length || "";
  $("timeline-meta").textContent = runs.length ? runs.length + (runs.length === 1 ? " run" : " runs") : "";
  $("overview-title").textContent = { inbox: "Inbox", board: "Board", data: "Import and export" }[model.view];
  $("main-content").classList.toggle("board-view", model.view === "board" || !model.detailOpen);
  $("task-details").hidden = !model.detailOpen;
  $("task-timeline").hidden = !conversation;
  $("task-inspector").hidden = !conversation;
  updateBoardLiveStatus();
  for (const view of ["inbox", "board", "data"]) $("view-" + view).setAttribute("aria-pressed", model.view === view);
  for (const view of ["files", "queue", "receipts"]) $("show-" + view).setAttribute("aria-pressed", model.inspector === view);
  const requestStates = (items) => items.map((request) => [request, requestStatus(request)]);
  replaceRegion("view-content", [
    model.view, model.inboxFilter, model.engineFilter, model.statusFilter, model.online,
    state.engines, state.conversations.map(({ id, title, engine, imported }) => [id, title, engine, imported]),
    state.runs, state.queue, model.selectedRun, model.boardQueueItem, requestStates(state.requests), state.observed_terminal,
    state.herdr_sessions, state.herdr_agent_tasks, state.project?.available, model.pendingCommand?.op_id,
  ], { inbox: renderInbox, board: renderBoard, data: renderData }[model.view]);
  replaceRegion("bench-header", [
    conversation?.id, conversation?.title, selected, herdrTaskFor(selected?.id),
    state.project?.available, model.online, model.view, model.selectedRun, model.boardQueueItem,
  ], () => renderHeader(conversation, selected));
  replaceRegion("timeline-content", [runs, events, requestStates(requests), receipts, state.artifacts, model.online, model.selectedRun],
    () => buildTimeline(runs, events, requests, receipts, model.selectedRun));
  const views = { files: [state.artifacts, renderFiles], queue: [queue, () => renderQueue(queue)], receipts: [receipts, () => renderReceipts(receipts)] };
  const [items, build] = views[model.inspector];
  const queueRun = model.inspector === "queue" ? latestRun(model.conversation) : null;
  replaceRegion("inspector-content", [model.inspector, model.conversation, items, queueRun, model.online, model.artifactVersion], build);
  renderComposer();
  renderRecovery();
  updateRequestReview();
}

let returnFocus;
let requestReview;
$("dialog").addEventListener("close", () => {
  requestReview = null;
  if (document.activeElement === document.body || $("dialog").contains(document.activeElement)) {
    const key = returnFocus?.dataset.focus;
    const replacement = key && [...document.querySelectorAll("[data-focus]")].find((item) => item.dataset.focus === key);
    const target = focusBoardAction(returnFocus?.isConnected ? returnFocus : replacement);
    if (target && !target.disabled) {
      target.focus({ preventScroll: true });
    } else if (returnFocus?.closest(".board-card")) {
      const fallback = target?.closest(".board-card")?.querySelector(".row") || document.querySelector(".board-viewport");
      fallback?.focus({ preventScroll: true });
    } else if (key?.startsWith("herdr-agent-")) {
      $("bench-title")?.focus({ preventScroll: true });
    }
  }
});

function openDialog(title, content, trigger = document.activeElement) {
  const dialog = $("dialog");
  $("dialog-title").textContent = title;
  $("dialog-content").replaceChildren(content);
  if (!dialog.open) {
    returnFocus = trigger;
    dialog.showModal();
  }
  const error = node("p", "dialog-error");
  error.setAttribute("role", "alert");
  error.hidden = true;
  $("dialog-content").append(error);
  const first = dialog.querySelector("[data-dialog-focus]") || $("close-dialog");
  first.focus();
}

function dialogActions(...controls) {
  const wrapper = node("div", "actions");
  wrapper.append(...controls, button("Cancel", () => $("dialog").close()));
  return wrapper;
}

function withAction(control, operation) {
  control.disabled = true;
  const feedback = control.closest("dialog")?.querySelector(".dialog-error");
  if (feedback) feedback.hidden = true;
  Promise.resolve().then(operation).catch((error) => {
    const message = error.message || "The host could not complete this action.";
    if (model.pendingCommand && control.closest("dialog")) {
      $("dialog").close();
      $("check-delivery").focus();
      notify(message);
    } else if (feedback?.isConnected) {
      feedback.textContent = message;
      feedback.hidden = false;
    } else {
      notify(message);
    }
  }).finally(() => {
    control.disabled = false;
    updateRequestReview();
  });
}

function confirmButton(title, operation, className = "button primary") {
  return button(title, (event) => withAction(event.currentTarget, operation), { className });
}

function requireResult(value) {
  if (!value) throw new Error("Wait for the current action to finish.");
  return value.result;
}

function completeDialog(message) {
  $("dialog").close();
  if (message) notify(message);
}

function updateRequestReview() {
  if (!requestReview || !$("dialog").open) return;
  const { request, run, feedback, actions, returnToRequest } = requestReview;
  const current = model.state.requests.find((item) => item.id === request.id &&
    item.run_id === run.id && item.conversation_id === run.conversation_id);
  const exact = current?.digest === request.digest && current?.kind === request.kind;
  const state = exact ? requestStatus(current) : "";
  const stale = state !== "pending";
  const message = stale
    ? (state ? "Request status: " + (statusNames[state] || state) + "." : "This request changed or is no longer available.")
    : (model.online ? "" : "Reconnect to the host before sending a response.");
  if (feedback.textContent !== message) feedback.textContent = message;
  feedback.hidden = !message;
  returnToRequest.hidden = !stale;
  for (const action of actions) action.disabled = stale || !model.online || model.activeCommand;
}

function openRequestDialog(title, content, request, run, actions) {
  const feedback = node("p", "dialog-error");
  feedback.setAttribute("role", "status");
  feedback.hidden = true;
  const returnToRequest = button("Return to request", () => {
    completeDialog();
    const target = $("request-" + request.id);
    (target || $("bench-title"))?.focus();
  });
  returnToRequest.hidden = true;
  content.append(feedback, returnToRequest);
  openDialog(title, content);
  requestReview = { request, run, feedback, actions, returnToRequest };
  updateRequestReview();
}

async function respondToRequest(action, request, run, response) {
  try {
    requireResult(await command(action, {
      id: request.id, run_id: run.id, conversation_id: run.conversation_id, digest: request.digest, ...response,
    }, { showError: false }));
    completeDialog(action === "answer" ? "Reply saved. Check the decision receipts for delivery." : "Decision saved. Check the decision receipts for delivery.");
    $("request-" + request.id)?.focus();
  } catch (error) {
    if (error.status === 409) await refresh();
    throw error;
  }
}

function openReply(request, run) {
  const content = node("div", "stack");
  const answer = node("textarea");
  answer.dataset.dialogFocus = "";
  answer.rows = 3;
  answer.required = true;
  const form = node("form", "stack");
  const submit = node("button", "button primary", "Send reply");
  submit.type = "submit";
  const options = Array.isArray(request.options) ? request.options.filter((option) => typeof option?.label === "string") : [];
  const custom = options.length && request.allow_other;
  let picked;
  if (options.length) {
    const choices = node("fieldset");
    choices.append(node("legend", "", "Choose a reply"));
    const choicesWithValues = options.map((option) => ({ ...option, value: option.label }));
    if (custom) choicesWithValues.push({ label: "Other", value: null });
    for (const [index, { label, description, value }] of choicesWithValues.entries()) {
      const control = node("input");
      control.type = "radio";
      control.required = true;
      control.name = "reply-choice";
      if (index === 0) control.dataset.dialogFocus = "";
      control.addEventListener("change", () => {
        picked = { value };
        answer.disabled = value !== null;
        if (value === null) answer.focus();
      });
      const wrapper = node("label", "check");
      const name = node("span", "", label);
      if (description) name.append(node("small", "choice-detail", description));
      wrapper.append(control, name);
      choices.append(wrapper);
    }
    form.append(choices);
    if (custom) {
      answer.disabled = true;
      delete answer.dataset.dialogFocus;
      form.append(field("Other reply", "reply-text", answer));
    }
  } else {
    form.append(field("Your reply", "reply-text", answer));
  }
  form.append(dialogActions(submit));
  form.addEventListener("submit", (event) => {
    event.preventDefault();
    withAction(submit, async () => {
      const value = (options.length && picked?.value != null ? picked.value : answer.value.trim());
      if (!value) throw new Error("Enter a reply.");
      await respondToRequest("answer", request, run, { text: value });
    });
  });
  content.append(
    node("p", "muted", [conversationFor(run.conversation_id)?.title, engineLabel(run.engine)].filter(Boolean).join(" · ")),
    node("p", "", request.text),
    form,
  );
  openRequestDialog("Reply to question", content, request, run, [submit]);
}

function openDecision(request, run) {
  const content = node("div", "stack");
  const context = [conversationFor(run.conversation_id)?.title, engineLabel(run.engine)].filter(Boolean).join(" · ");
  content.append(node("p", "muted", context), renderRequest(request, run, [], { review: true }));
  const decide = (decision) => () => respondToRequest("decide", request, run, { decision });
  const controls = [confirmButton("Deny request", decide("deny"), "button danger")];
  if (request.approvable === true || request.approvable === 1) controls.push(confirmButton("Approve once", decide("approve")));
  content.append(dialogActions(...controls));
  openRequestDialog("Review approval", content, request, run, controls);
}

function openStop(run) {
  showConfirmation("Stop this run?", "Interleave will ask the engine to stop this run.", "Stop run", "stop", { run_id: run.id });
}

function openReconcile(run) {
  showConfirmation("Have you checked how this run ended?", "Check the outcome with the provider first. Interleave will record your review. It won’t resend the task.", "Mark as reviewed", "reconcile", { run_id: run.id });
}

function openDelete(conversation) {
  if (!conversation) return;
  showConfirmation("Delete this conversation?", "This removes the local conversation, requests, receipts and queued follow-ups. Project files, provider records, backups and exported archives remain where they are.", "Delete conversation", "delete", { conversation_id: conversation.id }, "button danger");
}

function showConfirmation(title, text, label, action, fields, className) {
  const content = node("div", "stack");
  content.append(node("p", "", text), dialogActions(confirmButton(label, async () => {
    requireResult(await command(action, fields, { showError: false }));
    completeDialog();
  }, className)));
  openDialog(title, content);
}

function queueAction(action, fields) {
  void command(action, fields).catch(() => {});
}

function openQueueEdit(item) {
  const content = node("div", "stack");
  const entry = node("textarea");
  entry.value = item.text;
  entry.dataset.dialogFocus = "";
  content.append(field("Follow-up text", "queue-edit-text", entry), dialogActions(confirmButton("Save follow-up", async () => {
    const value = entry.value.trim();
    if (!value) throw new Error("Enter a follow-up.");
    requireResult(await command("queue_edit", { id: item.id, text: value, expected_text: item.text }, { showError: false }));
    completeDialog("Follow-up updated.");
  })));
  openDialog("Edit follow-up", content);
}

function openDispatch(item) {
  const conversation = conversationFor(item.conversation_id);
  const route = engine(conversation?.engine);
  if (!route?.available) {
    notify(route?.detail || "The selected engine is unavailable.");
    return;
  }
  const content = node("div", "stack");
  content.append(
    node("p", "muted", [model.state.project?.name, model.state.project?.host, route.name, route.account, route.model].filter(Boolean).join(" · ")),
    node("pre", "scrollbox", item.text),
    dialogActions(confirmButton("Dispatch", async () => {
      requireResult(await command("dispatch", {
        id: item.id, expected_text: item.text, expected_engine: route.id, ...reviewedRoute(route),
      }, { showError: false }));
      completeDialog("Follow-up dispatch recorded.");
    })),
  );
  openDialog("Dispatch follow-up", content);
}

function selectedPaths(container) {
  return [...container.querySelectorAll("input:checked")].map((item) => item.value);
}

function checklist(title, items) {
  const group = node("fieldset");
  group.append(node("legend", "", title));
  if (!items.length) group.append(node("p", "muted", "No items available."));
  for (const [value, name] of items) {
    const label = node("label", "check");
    const input = node("input");
    input.type = "checkbox";
    input.value = value;
    label.append(input, node("span", "", name));
    group.append(label);
  }
  return group;
}

function openBoardEngine(conversation, displayedEngine) {
  const content = node("div", "stack");
  const routes = workspaceEngines(conversation).filter((route) => route.available && route.id !== conversation.engine);
  const route = selectOptions([["", "Choose engine"], ...routes.map((item) => [item.id, item.name])],
    "", "New engine", updateReview);
  route.dataset.dialogFocus = "";
  const goal = node("textarea");
  goal.rows = 4;
  const draft = draftText(conversation.id);
  const firstRun = model.state.runs.find((run) => run.conversation_id === conversation.id);
  const firstPrompt = model.state.events.find((event) => event.run_id === firstRun?.id && event.kind === "user");
  goal.value = draft.trim() ? draft : firstPrompt?.text || "";
  goal.addEventListener("input", updateReview);
  const review = confirmButton("Continue", () => {
    const current = conversationFor(conversation.id);
    const blocked = engineChangeBlock(current);
    if (blocked) throw new Error(blocked);
    if (current.engine !== conversation.engine) {
      throw new Error("The task’s engine changed. Close this window and choose Change engine again.");
    }
    openHandoff(conversation.id, route.value, goal.value.trim(), true);
  });
  review.disabled = true;
  function updateReview() {
    review.disabled = !route.value || !goal.value.trim();
  }
  content.append(
    node("p", "muted", conversation.title),
    node("p", "", "Run engine · " + engineLabel(displayedEngine)),
  );
  if (displayedEngine !== conversation.engine) {
    content.append(node("p", "", "Next run · " + engineLabel(conversation.engine)));
  }
  content.append(node("p", "muted", "Switching engines starts a new run in this task."),
    field("New engine", "board-handoff-engine", route),
    field("Task for the new engine", "board-handoff-goal", goal), dialogActions(review));
  openDialog("Change engine", content);
}

function openHandoff(conversationId, destination, goal, fromBoard = false) {
  const conversation = conversationFor(conversationId);
  const files = model.state.artifacts.filter((item) => !item.conversation_id && !item.imported && ["text", "markdown", "html", "diff"].includes(item.kind));
  const pathsField = checklist("Include file excerpts", files.map((file) => [file.path, file.path]));
  const content = node("div", "stack");
  const route = engine(destination);
  content.append(
    node("p", "", engineLabel(conversation.engine) + " → " + engineLabel(destination)),
    node("p", "muted", [model.state.project?.name, model.state.project?.host, route?.account, route?.model].filter(Boolean).join(" · ")),
    node("pre", "scrollbox", goal),
    pathsField,
    dialogActions(confirmButton("Review engine change", async () => {
      const fields = {
        conversation_id: conversationId, engine: destination, text: goal, paths: selectedPaths(pathsField),
        ...reviewedRoute(route),
      };
      const result = requireResult(await command("handoff_preview", fields, { showError: false }));
      if (content.isConnected && $("dialog").open) showHandoffPreview(fields, result, fromBoard);
    })),
  );
  openDialog("Choose what to send", content);
}

function showHandoffPreview(fields, result, fromBoard) {
  const content = node("div", "stack");
  const destination = [engineLabel(result.engine), result.account, result.model].filter(Boolean).join(" · ");
  content.append(node("p", "muted", "Send to · " + destination), node("pre", "scrollbox", result.text));
  if (result.exclusions?.length) {
    content.append(node("h3", "", "Excluded from this run"));
    const list = node("ul");
    const exclusions = Array.isArray(result.exclusions) ? result.exclusions : [result.exclusions];
    for (const item of exclusions) list.append(node("li", "", item));
    content.append(list);
  }
  content.append(dialogActions(confirmButton("Start on " + engineLabel(fields.engine), async () => {
    requireResult(await command("handoff_commit", { ...fields, digest: result.digest }, { showError: false }));
    clearDraft(fields.conversation_id);
    if (fromBoard && model.conversation === fields.conversation_id) {
      $("engine").value = fields.engine;
      updateComposer();
    }
    completeDialog("Run started on " + engineLabel(fields.engine) + ".");
  })));
  openDialog("Review engine change", content);
}

async function openArtifact(path, page, expanded = false, listing) {
  try {
    const artifact = requireResult(await command("artifact_read", { path, page }));
    listing ??= model.state.artifacts.find((item) => item.path === path);
    if (listing && (listing.conversation_id || "") !== (artifact.conversation_id || "")) {
      throw new Error("The file source changed. Select the file again.");
    }
    const result = { ...artifact, imported: Boolean(artifact.conversation_id || artifact.imported) };
    inspectArtifact(result, !expanded);
    if (expanded) openDialog(result.path, artifactContent(result, true));
  } catch (error) {
    notify(error.message);
  }
}

function download(name, body, mime) {
  const url = URL.createObjectURL(new Blob([body], { type: mime }));
  const link = node("a");
  link.href = url;
  link.download = name;
  document.body.append(link);
  link.click();
  link.remove();
  setTimeout(() => URL.revokeObjectURL(url), 30000);
}

function showDiff(diff) {
  const result = node("pre", "scrollbox");
  result.setAttribute("aria-label", "Unified diff");
  for (const line of diff.split("\n")) {
    const element = node("span", "diff-line", line || " ");
    if (line.startsWith("+") && !line.startsWith("+++")) element.classList.add("added");
    if (line.startsWith("-") && !line.startsWith("---")) element.classList.add("removed");
    result.append(element);
  }
  return result;
}

function basicMarkdown(text) {
  const documentView = node("div", "rendered scrollbox");
  let code;
  let paragraph = [];
  function flush() {
    if (paragraph.length) documentView.append(node("p", "", paragraph.join("\n")));
    paragraph = [];
  }
  for (const line of text.split("\n")) {
    if (line.startsWith("\x60\x60\x60")) {
      flush();
      if (code) {
        documentView.append(node("pre", "", code.join("\n")));
        code = undefined;
      } else {
        code = [];
      }
      continue;
    }
    if (code) {
      code.push(line);
      continue;
    }
    const heading = line.match(/^#{1,6}\s+(.+)$/);
    if (heading) {
      flush();
      documentView.append(node("h4", "", heading[1]));
    } else if (line.trim()) {
      paragraph.push(line);
    } else {
      flush();
    }
  }
  flush();
  if (code) documentView.append(node("pre", "", code.join("\n")));
  return documentView;
}

function inertMarkup(source) {
  const template = node("template");
  // Template contents have no browsing context. Only copy passive elements and text.
  template.innerHTML = source;
  const preview = node("div", "rendered scrollbox");
  const allowed = new Set([
    "H1", "H2", "H3", "H4", "H5", "H6", "P", "DIV", "SPAN", "UL", "OL", "LI", "BR",
    "STRONG", "EM", "B", "I", "PRE", "CODE", "BLOCKQUOTE", "HR",
  ]);
  const queue = [[preview, template.content.firstChild, 0]];
  while (queue.length) {
    const [parent, child, depth] = queue.pop();
    if (!child) continue;
    if (child.nextSibling) queue.push([parent, child.nextSibling, depth]);
    if (child.nodeType === Node.TEXT_NODE) {
      parent.append(document.createTextNode(child.textContent));
    } else if (allowed.has(child.tagName) && depth < 32) {
      const copy = node(child.tagName.toLowerCase());
      parent.append(copy);
      queue.push([copy, child.firstChild, depth + 1]);
    }
  }
  if (!preview.hasChildNodes()) preview.append(node("p", "muted", "No text to preview."));
  return preview;
}

function inspectArtifact(artifact, focus = true) {
  model.artifact = artifact;
  model.artifactVersion++;
  model.inspector = "files";
  render();
  if (focus) $("artifact-title")?.focus();
}

function artifactContent(artifact, expanded = false) {
  const content = node("div", "stack");
  if (artifact.revision) content.append(node("p", "muted", "Revision " + artifact.revision.slice(0, 12)));
  const isRaster = ["image/png", "image/jpeg", "image/gif", "image/webp"].includes(artifact.mime);
  if (artifact.kind === "image" && isRaster && artifact.data) {
    const figure = node("div", "rendered");
    const image = node("img");
    image.src = "data:" + artifact.mime + ";base64," + artifact.data;
    image.alt = artifact.path;
    figure.append(image);
    content.append(figure);
  } else if (artifact.kind === "pdf" && artifact.data) {
    if (artifact.preview && artifact.preview_mime === "image/png") {
      const figure = node("figure", "rendered pdf-page");
      const image = node("img");
      const page = artifact.preview_page || 1;
      const pages = artifact.preview_pages || 1;
      const caption = node("figcaption", "muted", pages > 1 ? "Page " + page + " of " + pages : "Page " + page);
      image.alt = "Page " + page + " of " + artifact.path.split("/").at(-1);
      image.src = "data:image/png;base64," + artifact.preview;
      image.addEventListener("error", () => {
        image.remove();
        caption.textContent = "Page preview could not be displayed.";
      });
      figure.append(image, caption);
      content.append(figure);
      if (pages > 1) {
        const controls = node("div", "actions");
        controls.append(
          button("Previous page", () => openArtifact(artifact.path, page - 1, expanded), { disabled: page <= 1 }),
          button("Next page", () => openArtifact(artifact.path, page + 1, expanded), { disabled: page >= pages }),
        );
        content.append(controls);
      }
    }
    content.append(
      node("p", "muted", artifact.preview_detail || "Download the PDF to read it."),
      button("Download PDF", () => {
        const bytes = Uint8Array.from(atob(artifact.data), (char) => char.charCodeAt(0));
        download(artifact.path.split("/").at(-1), bytes, "application/pdf");
      }),
    );
  } else if (artifact.kind === "diff") {
    content.append(showDiff(artifact.text || ""));
  } else if (artifact.kind === "markdown") {
    content.append(basicMarkdown(artifact.text || ""));
  } else if (artifact.kind === "html") {
    content.append(inertMarkup(artifact.text || ""));
  } else {
    content.append(node("pre", "scrollbox", artifact.text || "Preview unavailable."));
  }
  if (artifact.diff && artifact.kind !== "diff") {
    content.append(node("h3", "", "Working-tree diff"), showDiff(artifact.diff));
  }
  const editable = ["text", "markdown", "html"].includes(artifact.kind) && artifact.revision && !artifact.read_only && !artifact.imported;
  if (editable) content.append(button("Edit source", () => editArtifact(artifact)));
  return content;
}

function editArtifact(artifact, proposed = artifact.text, current = null) {
  const content = node("div", "stack");
  if (current) {
    content.append(node("p", "", "This file changed since you opened it. Compare the on-disk version with your edits before saving."),
      node("h3", "", "Current source"), node("pre", "scrollbox", current.text));
  }
  const entry = node("textarea");
  entry.rows = 10;
  entry.value = proposed || "";
  entry.dataset.dialogFocus = "";
  content.append(field("Source", "artifact-editor", entry), dialogActions(confirmButton("Save source", async () => {
    try {
      requireResult(await command("artifact_save", {
        path: artifact.path, text: entry.value, revision: current?.revision || artifact.revision,
      }, { showError: false }));
      const saved = requireResult(await command("artifact_read", { path: artifact.path }, { showError: false }));
      completeDialog("Source saved.");
      inspectArtifact(saved);
    } catch (error) {
      if (error.status !== 409) throw error;
      const latest = requireResult(await command("artifact_read", { path: artifact.path }, { showError: false }));
      editArtifact(artifact, entry.value, latest);
    }
  })));
  openDialog("Edit " + artifact.path, content);
}

function openExport() {
  const content = node("div", "stack");
  const sessions = checklist("Conversations", model.state.conversations.map((item) => [item.id, item.title]));
  const files = checklist("Files", model.state.artifacts.map((item) => [item.path, item.path]));
  const updateFileChoices = () => {
    const chosen = new Set(selectedPaths(sessions));
    const live = model.state.conversations.some((conversation) => chosen.has(conversation.id) && !conversation.imported);
    const byPath = new Map(model.state.artifacts.map((item) => [item.path, item]));
    for (const control of files.querySelectorAll("input")) {
      const artifact = byPath.get(control.value);
      control.disabled = artifact.conversation_id ? !chosen.has(artifact.conversation_id) : !live;
      if (control.disabled) control.checked = false;
    }
  };
  sessions.addEventListener("change", updateFileChoices);
  updateFileChoices();
  content.append(
    node("p", "", "Choose the conversations and files to include. Review the archive for private text before saving it."),
    sessions, files,
    dialogActions(confirmButton("Review archive", async () => {
      const ids = selectedPaths(sessions);
      if (!ids.length) throw new Error("Select at least one conversation.");
      const archive = requireResult(await command("export", { ids, paths: selectedPaths(files) }, { showError: false }));
      const preview = node("div", "stack");
      const editor = node("textarea");
      editor.rows = 12;
      editor.value = JSON.stringify(archive, null, 2);
      preview.append(field("Archive JSON", "export-preview", editor));
      preview.append(dialogActions(confirmButton("Download archive", () => {
        const archive = JSON.stringify(JSON.parse(editor.value)).replace(/[^\x20-\x7e]/g, (character) => (
          "\\u" + character.charCodeAt(0).toString(16).padStart(4, "0")
        ));
        if (archive.length > MAX_ARCHIVE_BYTES) throw new Error("The archive is larger than 1.5 MB.");
        download("interleave-export.json", archive, "application/json");
        completeDialog("Archive downloaded.");
      })));
      openDialog("Review and redact archive", preview);
    })),
  );
  openDialog("Export archive", content);
}

$("import-file").addEventListener("change", async (event) => {
  const file = event.target.files?.[0];
  event.target.value = "";
  if (!file) return;
  try {
    if (file.size > MAX_IMPORT_FILE_BYTES) throw new Error("The archive is larger than 2 MB.");
    const archive = JSON.parse(await file.text());
    const content = node("div", "stack");
    content.append(node("p", "", "Import " + file.name + " as read-only history."), dialogActions(confirmButton("Import archive", async () => {
      requireResult(await command("import", { archive }, { showError: false }));
      completeDialog("Archive imported. Open the Board to see its conversations.");
    })));
    openDialog("Confirm import", content);
  } catch (error) {
    notify(error.message);
  }
});

function draftKey(id) {
  return "interleave-draft-" + (model.state.project?.id || "local") + "-" + id;
}

function draftText(id) {
  return model.drafts.get(id)?.text ?? sessionStorage.getItem(draftKey(id)) ?? conversationFor(id)?.draft ?? "";
}

function clearDraft(id) {
  cancelDraftTimer(id);
  model.drafts.delete(id);
  sessionStorage.removeItem(draftKey(id));
  if (id === model.conversation) {
    $("prompt").value = "";
    $("draft-state").textContent = "";
  }
  updateComposer();
}

function scheduleDraft() {
  const conversationId = model.conversation;
  const text = $("prompt").value;
  const conversation = conversationFor(conversationId);
  model.drafts.set(conversationId, { text, revision: conversation?.draft_rev });
  sessionStorage.setItem(draftKey(conversationId), text);
  updateComposer();
  if (conversationId) {
    $("draft-state").textContent = "Saving draft…";
    queueDraftSave(conversationId);
  }
}

function queueDraftSave(conversationId) {
  cancelDraftTimer(conversationId);
  const timer = window.setTimeout(() => {
    model.draftTimers.delete(conversationId);
    void persistDraft(conversationId);
  }, 550);
  model.draftTimers.set(conversationId, timer);
}

async function persistDraft(conversationId) {
  const entry = model.drafts.get(conversationId);
  if (!entry) return;
  if (model.pendingCommand) {
    if (model.conversation === conversationId) $("draft-state").textContent = "Draft kept in this tab";
    return;
  }
  if (model.activeCommand) {
    queueDraftSave(conversationId);
    return;
  }
  try {
    const result = requireResult(await command("draft", {
      conversation_id: conversationId, text: entry.text, expected_rev: entry.revision,
    }, { showError: false }));
    const latest = model.drafts.get(conversationId);
    if (latest === entry) {
      model.drafts.delete(conversationId);
      sessionStorage.removeItem(draftKey(conversationId));
      if (model.conversation === conversationId) $("draft-state").textContent = "Draft saved";
    } else if (latest?.revision === entry.revision) {
      latest.revision = result.draft_rev;
    }
  } catch (error) {
    if (model.conversation === conversationId) $("draft-state").textContent = "Draft kept in this tab";
    notify(error.message);
  }
}

function cancelDraftTimer(id = model.conversation) {
  window.clearTimeout(model.draftTimers.get(id));
  model.draftTimers.delete(id);
}

$("engine").addEventListener("change", () => {
  sessionStorage.setItem("interleave-engine", $("engine").value);
  updateComposer();
});
$("prompt").addEventListener("input", scheduleDraft);
$("composer").addEventListener("submit", async (event) => {
  event.preventDefault();
  const text = $("prompt").value.trim();
  const selected = $("engine").value;
  const conversationId = model.conversation;
  const conversation = conversationFor(conversationId);
  const route = engine(selected);
  if (!text || !route?.available) return;
  cancelDraftTimer();
  if (conversation && conversation.engine !== selected) {
    openHandoff(conversationId, selected, text);
    return;
  }
  try {
    const result = requireResult(await command("start", {
      engine: selected, text, conversation_id: conversationId || undefined, expected_rev: conversation?.draft_rev,
      ...reviewedRoute(route),
    }));
    clearDraft(conversationId);
    const runId = result?.run_id || result?.id;
    const nextId = result?.conversation_id || runFor(runId)?.conversation_id || model.state.conversations.at(-1)?.id;
    if (nextId && !conversationId) {
      showNewTaskCard(nextId, runFor(runId)?.id);
    } else if (nextId) {
      selectConversation(nextId, runFor(runId)?.id, { focus: false });
      $("bench-title")?.focus();
    }
  } catch (error) {
    notify(error.message);
  }
});
$("queue-submit").addEventListener("click", async () => {
  const text = $("prompt").value.trim();
  const conversationId = model.conversation;
  if (!text || !conversationId) return;
  cancelDraftTimer();
  try {
    requireResult(await command("enqueue", {
      conversation_id: conversationId, text, expected_rev: conversationFor(conversationId)?.draft_rev,
    }));
    clearDraft(conversationId);
    model.inspector = "queue";
    render();
    notify("Follow-up queued.");
  } catch (error) {
    notify(error.message);
  }
});
$("new-session").addEventListener("click", () => {
  model.view = "board";
  selectConversation("", "", { focus: false });
  const routes = workspaceEngines().filter((route) => route.available);
  const latest = model.state.runs.findLast((run) => run.status !== "imported" && routes.some((route) => route.id === run.engine));
  const route = latest?.engine || routes[0]?.id;
  if (route) {
    $("engine").value = route;
    updateComposer();
  }
  $("prompt").focus();
});
for (const view of ["inbox", "board", "data"]) $("view-" + view).addEventListener("click", () => switchView(view));
for (const view of ["files", "queue", "receipts"]) {
  $("show-" + view).addEventListener("click", () => {
    model.inspector = view;
    render();
  });
}
$("check-delivery").addEventListener("click", (event) => withAction(event.currentTarget, checkDelivery));
$("retry-delivery").addEventListener("click", (event) => withAction(event.currentTarget, retryDelivery));
$("dismiss-notice").addEventListener("click", () => {
  $("notice").hidden = true;
});
$("close-dialog").addEventListener("click", () => $("dialog").close());

async function start() {
  if (token) {
    await refresh();
    $("prompt").value = draftText(model.conversation);
  } else {
    setOnline(false, "Reconnect required");
    notify(hiddenText);
  }
  render();
  window.setInterval(refresh, 1100);
}

void start();
