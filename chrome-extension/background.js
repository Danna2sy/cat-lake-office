const DEFAULT_HUB = "http://127.0.0.1:8765";
const EXT_VERSION = "1.3.7";
const CHAT_ID_QUERY_KEYS = ["conversation_id", "chat_id", "thread_id", "bot_id", "conv_id", "id"];

function isNewEmptyChatUrl(url) {
  try {
    const u = new URL(String(url || ""));
    const host = u.host.toLowerCase();
    const path = (u.pathname || "").replace(/\/+$/, "");
    const hasIdParam = CHAT_ID_QUERY_KEYS.some((k) => Boolean(u.searchParams.get(k)));
    if (hasIdParam) return false;
    if (host === "gemini.google.com") {
      return path === "" || path === "/app" || /^\/u\/\d+\/app$/i.test(path);
    }
    if (host === "doubao.com" || host.endsWith(".doubao.com")) {
      return path === "" || path === "/chat" || path === "/work" || path === "/code/chat";
    }
    return false;
  } catch {
    return false;
  }
}

function isSupportedChatUrl(url) {
  const h = getHostOf(url);
  return h === "gemini.google.com" || h === "doubao.com" || h.endsWith(".doubao.com");
}

async function ensureContentScriptInjected(tabId) {
  try {
    await chrome.scripting.executeScript({
      target: { tabId },
      files: ["content.js"],
    });
    return true;
  } catch {
    return false;
  }
}

async function autoInjectAllOpenChatTabs() {
  try {
    const tabs = await chrome.tabs.query({});
    for (const t of tabs) {
      if (t.id != null && t.url && !t.discarded && isSupportedChatUrl(t.url)) {
        ensureContentScriptInjected(t.id).catch(() => {});
      }
    }
  } catch {}
}

chrome.runtime.onInstalled.addListener(() => {
  autoInjectAllOpenChatTabs().catch(() => {});
});
chrome.runtime.onStartup.addListener(() => {
  autoInjectAllOpenChatTabs().catch(() => {});
});

function normalizeChatKey(url) {
  const raw = String(url || "").trim();
  if (!raw) return "";
  try {
    const u = new URL(raw);
    const path = (u.pathname || "").replace(/\/+$/, "");
    const kept = [];
    for (const k of CHAT_ID_QUERY_KEYS) {
      const v = u.searchParams.get(k);
      if (v) kept.push(`${k}=${v}`);
    }
    const qs = kept.length ? `?${kept.join("&")}` : "";
    return `${u.protocol}//${u.host.toLowerCase()}${path}${qs}`;
  } catch {
    return raw.split("#")[0].replace(/\/+$/, "");
  }
}

function getHostOf(url) {
  try {
    return new URL(String(url || "")).host.toLowerCase();
  } catch {
    return "";
  }
}

async function getHubUrl() {
  const { hubUrl } = await chrome.storage.local.get({ hubUrl: DEFAULT_HUB });
  return (hubUrl || DEFAULT_HUB).replace(/\/+$/, "");
}

async function getAllBindings() {
  const { chat_bindings } = await chrome.storage.local.get({ chat_bindings: {} });
  return chat_bindings && typeof chat_bindings === "object" ? chat_bindings : {};
}

async function getAllTabBindings() {
  const { tab_bindings } = await chrome.storage.local.get({ tab_bindings: {} });
  return tab_bindings && typeof tab_bindings === "object" ? tab_bindings : {};
}

async function getBindingForUrl(url) {
  const key = normalizeChatKey(url);
  if (!key) return "unbound";
  const map = await getAllBindings();
  return map[key] || "unbound";
}

async function setBindingForUrl(url, catId, title, platform, tabId = null) {
  const key = normalizeChatKey(url);
  if (!key) return { ok: false, error: "无效对话地址" };
  const map = await getAllBindings();
  const tabMap = await getAllTabBindings();

  // Remove any previous chat URL bound to the same catId (1 cat <-> 1 conversation)
  const isUnbind = !catId || catId === "auto" || catId === "unbound";
  if (!isUnbind) {
    for (const [k, v] of Object.entries(map)) {
      if (v === catId && k !== key) delete map[k];
    }
    map[key] = catId;
    if (tabId != null) {
      tabMap[catId] = { tabId, url, chatKey: key, host: getHostOf(url), updatedAt: Date.now() };
    }
  } else {
    const prevCat = map[key];
    delete map[key];
    if (prevCat && tabMap[prevCat]) delete tabMap[prevCat];
  }

  await chrome.storage.local.set({ chat_bindings: map, tab_bindings: tabMap });
  const res = await postToHub("/api/bind", {
    cat: isUnbind ? "auto" : catId,
    url,
    chatKey: key,
    title: title || "",
    platform: platform || "",
    extVersion: EXT_VERSION,
  });
  return { ok: true, chatKey: key, catId: isUnbind ? "unbound" : catId, hub: res };
}

async function postToHub(path, payload) {
  const hub = await getHubUrl();
  try {
    const resp = await fetch(`${hub}${path}`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify(payload),
    });
    const data = await resp.json().catch(() => ({}));
    return { ok: resp.ok, data };
  } catch (err) {
    return { ok: false, error: String(err) };
  }
}

async function getHubJson(path) {
  const hub = await getHubUrl();
  try {
    const resp = await fetch(`${hub}${path}`, { cache: "no-store" });
    if (!resp.ok) return { ok: false };
    return { ok: true, data: await resp.json() };
  } catch (err) {
    return { ok: false, error: String(err) };
  }
}

// =========================================================================
// Two-way task dispatch: Lake UI "给它安排一件事 -> 开工" -> Bound Chrome Chat!
// =========================================================================
const inFlightJobIds = new Set();
const completedJobIds = new Set();

function rememberCompleted(jobId) {
  completedJobIds.add(jobId);
  if (completedJobIds.size > 80) {
    const first = completedJobIds.values().next().value;
    completedJobIds.delete(first);
  }
}

async function waitForTabComplete(tabId, maxMs = 9000) {
  await new Promise((resolve) => {
    let done = false;
    const finish = () => {
      if (done) return;
      done = true;
      chrome.tabs.onUpdated.removeListener(onUpd);
      resolve();
    };
    const onUpd = (id, info) => {
      if (id === tabId && info.status === "complete") {
        setTimeout(finish, 1200);
      }
    };
    chrome.tabs.onUpdated.addListener(onUpd);
    setTimeout(finish, maxMs);
  });
}

async function deliverPromptToTab(tabId, prompt) {
  let lastResult = { ok: false, filled: false, sent: false, error: "页面脚本未响应（请刷新豆包/Gemini 页面）" };
  let injectedOnce = false;

  try {
    const tab = await chrome.tabs.get(tabId);
    if (tab && tab.discarded) {
      await chrome.tabs.reload(tabId);
      await waitForTabComplete(tabId, 9000);
    }
  } catch {}

  for (let attempt = 0; attempt < 6; attempt++) {
    try {
      const res = await chrome.tabs.sendMessage(tabId, {
        type: "CAT_DISPATCH_PROMPT",
        prompt,
      });
      if (res && typeof res === "object") {
        lastResult = res;
        if (res.ok || res.filled) return res;
      }
    } catch (err) {
      const msg = String(err?.message || err);
      lastResult = { ok: false, filled: false, sent: false, error: `无法连接到对话框页面（请刷新该网页）：${msg}` };
      // Self-heal orphaned/uninjected tabs automatically via chrome.scripting!
      if (!injectedOnce) {
        injectedOnce = true;
        const okInject = await ensureContentScriptInjected(tabId);
        if (okInject) {
          await new Promise((r) => setTimeout(r, 450));
          continue;
        }
      }
    }
    await new Promise((r) => setTimeout(r, 650));
  }
  return lastResult;
}

async function findBoundTabForJob(job) {
  const targetKey = normalizeChatKey(job.boundKey || job.boundUrl);
  const targetHost = getHostOf(job.boundUrl);
  const tabs = await chrome.tabs.query({});

  // 1. Exact chatKey match
  let matched = tabs.find((t) => t.url && normalizeChatKey(t.url) === targetKey);
  if (matched) return matched;

  // 2. Same bound tabId fallback ONLY when the bound URL was a brand-new empty /app or /chat URL
  // Never deliver a concrete conversation's task to a tab that navigated to a DIFFERENT conversation!
  if (isNewEmptyChatUrl(job.boundUrl)) {
    const tabMap = await getAllTabBindings();
    const saved = job.catId ? tabMap[job.catId] : null;
    if (saved && saved.tabId != null) {
      const byId = tabs.find((t) => t.id === saved.tabId && t.url && getHostOf(t.url) === targetHost);
      if (byId) return byId;
    }
  }

  // 3. Same host + path prefix match (if query params shifted slightly)
  try {
    const targetPath = new URL(job.boundUrl).pathname.replace(/\/+$/, "");
    if (targetPath && targetPath !== "/" && targetPath !== "/app" && targetPath !== "/chat") {
      matched = tabs.find((t) => {
        if (!t.url) return false;
        try {
          const u = new URL(t.url);
          return u.host.toLowerCase() === targetHost && u.pathname.replace(/\/+$/, "") === targetPath;
        } catch {
          return false;
        }
      });
      if (matched) return matched;
    }
  } catch {}

  return null;
}

async function executeDispatchJob(job) {
  if (!job || !job.id || !job.boundUrl || !job.prompt) return;
  if (inFlightJobIds.has(job.id) || completedJobIds.has(job.id)) return;
  inFlightJobIds.add(job.id);

  let delivery = { ok: false, filled: false, sent: false, error: "未知错误" };
  try {
    let matchedTab = await findBoundTabForJob(job);

    if (matchedTab && matchedTab.id != null) {
      try {
        await chrome.tabs.update(matchedTab.id, { active: true });
        if (matchedTab.windowId != null) {
          await chrome.windows.update(matchedTab.windowId, { focused: true }).catch(() => {});
        }
      } catch {}
      // Give Chrome ~350ms to wake up a background tab before injecting
      await new Promise((r) => setTimeout(r, 350));
      delivery = await deliverPromptToTab(matchedTab.id, job.prompt);
    } else {
      // Tab not open yet -> open exact bound conversation URL and wait for load
      const created = await chrome.tabs.create({ url: job.boundUrl, active: true });
      if (!created || created.id == null) {
        delivery = { ok: false, filled: false, sent: false, error: "无法在 Chrome 中打开绑定的对话标签页" };
      } else {
        const newTabId = created.id;
        if (created.windowId != null) {
          await chrome.windows.update(created.windowId, { focused: true }).catch(() => {});
        }
        await new Promise((resolve) => {
          let done = false;
          const finish = () => {
            if (done) return;
            done = true;
            chrome.tabs.onUpdated.removeListener(onUpd);
            resolve();
          };
          const onUpd = (id, info) => {
            if (id === newTabId && info.status === "complete") {
              setTimeout(finish, 1600);
            }
          };
          chrome.tabs.onUpdated.addListener(onUpd);
          setTimeout(finish, 10000);
        });
        delivery = await deliverPromptToTab(newTabId, job.prompt);
      }
    }
  } catch (err) {
    delivery = { ok: false, filled: false, sent: false, error: String(err?.message || err) };
  } finally {
    inFlightJobIds.delete(job.id);
    rememberCompleted(job.id);
    // Report REAL delivery status back to local hub so the Lake UI gives honest feedback!
    await postToHub("/api/dispatch/ack", {
      id: job.id,
      catId: job.catId || "",
      catName: job.catName || "",
      delivered: Boolean(delivery.ok || delivery.filled),
      filled: Boolean(delivery.filled),
      sent: Boolean(delivery.sent),
      method: delivery.method || "",
      error: delivery.error || "",
      extVersion: EXT_VERSION,
    });
  }
}

let pollingNow = false;
async function pollDispatchesOnce() {
  if (pollingNow) return;
  pollingNow = true;
  try {
    const res = await getHubJson(`/api/dispatch/poll?extVersion=${encodeURIComponent(EXT_VERSION)}`);
    if (res.ok && res.data && Array.isArray(res.data.jobs)) {
      for (const job of res.data.jobs) {
        executeDispatchJob(job).catch(() => {});
      }
    }
  } finally {
    pollingNow = false;
  }
}

// Live SSE push stream from local hub -> sub-100ms dispatch delivery!
let sseRunning = false;
async function ensureSseLoop() {
  if (sseRunning) return;
  sseRunning = true;
  try {
    const hub = await getHubUrl();
    const resp = await fetch(`${hub}/api/events`, { cache: "no-store" });
    if (!resp.ok || !resp.body) return;
    const reader = resp.body.getReader();
    const decoder = new TextDecoder();
    let buf = "";
    let curEvent = "";
    while (true) {
      const { value, done } = await reader.read();
      if (done) break;
      buf += decoder.decode(value, { stream: true });
      const lines = buf.split("\n");
      buf = lines.pop() || "";
      for (const rawLine of lines) {
        const line = rawLine.trim();
        if (line.startsWith("event:")) {
          curEvent = line.slice(6).trim();
        } else if (line.startsWith("data:") && curEvent === "dispatch") {
          try {
            const job = JSON.parse(line.slice(5).trim());
            executeDispatchJob(job).catch(() => {});
          } catch {}
        } else if (line === "") {
          curEvent = "";
        }
      }
    }
  } catch {
    // Local hub offline or restarted
  } finally {
    sseRunning = false;
  }
}

// Keep MV3 Service Worker awake via long-lived Ports from open Gemini/Doubao tabs + alarms fallback!
const activePorts = new Set();
chrome.runtime.onConnect.addListener((port) => {
  if (port.name !== "cat-lake-keepalive") return;
  activePorts.add(port);
  pollDispatchesOnce().catch(() => {});
  ensureSseLoop().catch(() => {});
  port.onMessage.addListener((m) => {
    if (m && m.type === "PING") {
      pollDispatchesOnce().catch(() => {});
      ensureSseLoop().catch(() => {});
    }
  });
  port.onDisconnect.addListener(() => {
    activePorts.delete(port);
  });
});

try {
  chrome.alarms.create("cat-lake-poll", { periodInMinutes: 0.5 });
  chrome.alarms.onAlarm.addListener((alarm) => {
    if (alarm.name === "cat-lake-poll") {
      pollDispatchesOnce().catch(() => {});
      ensureSseLoop().catch(() => {});
    }
  });
} catch {}

setInterval(() => {
  pollDispatchesOnce().catch(() => {});
}, 2000);

pollDispatchesOnce().catch(() => {});
ensureSseLoop().catch(() => {});

chrome.runtime.onMessage.addListener((msg, sender, sendResponse) => {
  if (!msg || !msg.type) return false;

  if (msg.type === "POLL_DISPATCHES") {
    ensureSseLoop().catch(() => {});
    pollDispatchesOnce().then(() => sendResponse({ ok: true, extVersion: EXT_VERSION }));
    return true;
  }

  if (msg.type === "CAT_REPORT") {
    (async () => {
      const pageUrl = msg.payload?.url || sender.tab?.url || "";
      const chatKey = normalizeChatKey(pageUrl);
      let catHint = msg.payload?.cat;
      if (!catHint || catHint === "auto" || catHint === "unbound") {
        catHint = await getBindingForUrl(pageUrl);
      }
      // Unbound conversations stay completely silent except for heartbeat pings
      if (!msg.payload?.heartbeatOnly && (!catHint || catHint === "unbound")) {
        pollDispatchesOnce().catch(() => {});
        ensureSseLoop().catch(() => {});
        sendResponse({ ok: true, ignored: true, reason: "unbound_chat" });
        return;
      }
      const res = await postToHub("/api/report", {
        ...msg.payload,
        chatKey,
        cat: catHint || "unbound",
        extVersion: EXT_VERSION,
      });
      pollDispatchesOnce().catch(() => {});
      ensureSseLoop().catch(() => {});
      sendResponse(res);
    })();
    return true;
  }

  if (msg.type === "HUB_GET_STATE") {
    getHubJson("/api/state").then(sendResponse);
    return true;
  }

  if (msg.type === "GET_CHAT_BINDING") {
    (async () => {
      const pageUrl = msg.url || sender.tab?.url || "";
      const chatKey = normalizeChatKey(pageUrl);
      const tabId = sender.tab?.id ?? null;
      const localCat = await getBindingForUrl(pageUrl);
      const stateRes = await getHubJson("/api/state");
      let resolved = localCat;
      const cats = stateRes.ok && stateRes.data ? stateRes.data.cats || [] : [];
      if (chatKey && cats.length) {
        const serverBound = cats.find((c) => c.boundKey === chatKey);
        if (serverBound) {
          resolved = serverBound.id;
        } else if (resolved && resolved !== "unbound" && resolved !== "auto") {
          // If server says this cat is now bound to a DIFFERENT conversation, clear stale local cache!
          const localMatch = cats.find((c) => c.id === resolved);
          if (localMatch && localMatch.boundKey && localMatch.boundKey !== chatKey) {
            resolved = "unbound";
          }
        }
      }
      // ONLY migrate binding if the previous URL was literally a brand-new empty /app or /chat URL
      // AND the new URL just received a real conversation ID!
      // NEVER hijack a cat that was already bound to another concrete conversation!
      if (
        (!resolved || resolved === "unbound" || resolved === "auto") &&
        tabId != null &&
        msg.previousBoundCatId &&
        msg.previousBoundCatId !== "auto" &&
        msg.previousBoundCatId !== "unbound" &&
        !isNewEmptyChatUrl(pageUrl)
      ) {
        const prevCat = cats.find((c) => c.id === msg.previousBoundCatId);
        const prevUrl = msg.previousUrl || prevCat?.boundUrl || "";
        if (
          prevCat &&
          getHostOf(prevCat.boundUrl) === getHostOf(pageUrl) &&
          isNewEmptyChatUrl(prevCat.boundUrl) &&
          isNewEmptyChatUrl(prevUrl)
        ) {
          await setBindingForUrl(
            pageUrl,
            prevCat.id,
            msg.title || prevCat.boundTitle || "",
            msg.platform || prevCat.boundPlatform || "",
            tabId
          );
          resolved = prevCat.id;
        }
      }
      sendResponse({
        ok: Boolean(stateRes.ok),
        chatKey,
        catId: resolved || "unbound",
        cats,
        extVersion: EXT_VERSION,
        studioName: stateRes.data?.config?.studio_name || "昭言的猫猫兵团",
      });
    })();
    return true;
  }

  if (msg.type === "HUB_BIND_CHAT") {
    const pageUrl = msg.url || sender.tab?.url || "";
    const tabId = msg.tabId ?? sender.tab?.id ?? null;
    setBindingForUrl(pageUrl, msg.catId, msg.title, msg.platform, tabId).then((res) => {
      if (tabId != null) {
        chrome.tabs.sendMessage(tabId, { type: "BINDING_UPDATED", catId: res.catId }).catch(() => {});
      }
      sendResponse(res);
    });
    return true;
  }

  if (msg.type === "HUB_MANUAL_REPORT") {
    postToHub("/api/report", { ...msg.payload, extVersion: EXT_VERSION }).then(sendResponse);
    return true;
  }

  return false;
});
