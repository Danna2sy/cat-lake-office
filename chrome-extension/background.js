const DEFAULT_HUB = "http://127.0.0.1:8765";

function normalizeChatKey(url) {
  const raw = String(url || "").trim();
  if (!raw) return "";
  try {
    const u = new URL(raw);
    const path = (u.pathname || "").replace(/\/+$/, "");
    return `${u.protocol}//${u.host.toLowerCase()}${path}`;
  } catch {
    return raw.split("?")[0].split("#")[0].replace(/\/+$/, "");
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

async function getBindingForUrl(url) {
  const key = normalizeChatKey(url);
  if (!key) return "auto";
  const map = await getAllBindings();
  return map[key] || "auto";
}

async function setBindingForUrl(url, catId, title, platform) {
  const key = normalizeChatKey(url);
  if (!key) return { ok: false, error: "无效对话地址" };
  const map = await getAllBindings();
  if (!catId || catId === "auto") {
    delete map[key];
  } else {
    map[key] = catId;
  }
  await chrome.storage.local.set({ chat_bindings: map });
  const res = await postToHub("/api/bind", {
    cat: catId || "auto",
    url,
    chatKey: key,
    title: title || "",
    platform: platform || "",
  });
  return { ok: true, chatKey: key, catId: catId || "auto", hub: res };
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
const claimedJobIds = new Set();

async function deliverPromptToTab(tabId, prompt) {
  for (let attempt = 0; attempt < 6; attempt++) {
    try {
      const res = await chrome.tabs.sendMessage(tabId, {
        type: "CAT_DISPATCH_PROMPT",
        prompt,
      });
      if (res && res.ok) return true;
    } catch {
      // Content script still hydrating
    }
    await new Promise((r) => setTimeout(r, 700));
  }
  return false;
}

async function executeDispatchJob(job) {
  if (!job || !job.id || !job.boundUrl || !job.prompt) return;
  if (claimedJobIds.has(job.id)) return;
  claimedJobIds.add(job.id);
  if (claimedJobIds.size > 60) {
    const first = claimedJobIds.values().next().value;
    claimedJobIds.delete(first);
  }

  // Acknowledge immediately so it's never delivered twice
  await postToHub("/api/dispatch/ack", { id: job.id });

  const targetKey = normalizeChatKey(job.boundKey || job.boundUrl);
  const tabs = await chrome.tabs.query({});
  let matchedTab = tabs.find((t) => t.url && normalizeChatKey(t.url) === targetKey);

  if (matchedTab && matchedTab.id != null) {
    try {
      await chrome.tabs.update(matchedTab.id, { active: true });
      if (matchedTab.windowId != null) {
        await chrome.windows.update(matchedTab.windowId, { focused: true }).catch(() => {});
      }
    } catch {}
    await deliverPromptToTab(matchedTab.id, job.prompt);
    return;
  }

  // Tab not open yet -> open the exact bound conversation URL and wait for load
  const created = await chrome.tabs.create({ url: job.boundUrl, active: true });
  if (!created || created.id == null) return;
  const newTabId = created.id;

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
        setTimeout(finish, 1400);
      }
    };
    chrome.tabs.onUpdated.addListener(onUpd);
    setTimeout(finish, 9000);
  });

  await deliverPromptToTab(newTabId, job.prompt);
}

let pollingNow = false;
async function pollDispatchesOnce() {
  if (pollingNow) return;
  pollingNow = true;
  try {
    const res = await getHubJson("/api/dispatch/poll");
    if (res.ok && res.data && Array.isArray(res.data.jobs)) {
      for (const job of res.data.jobs) {
        executeDispatchJob(job).catch(() => {});
      }
    }
  } finally {
    pollingNow = false;
  }
}

setInterval(() => {
  pollDispatchesOnce().catch(() => {});
}, 1800);

chrome.runtime.onMessage.addListener((msg, sender, sendResponse) => {
  if (!msg || !msg.type) return false;

  if (msg.type === "CAT_REPORT") {
    (async () => {
      const pageUrl = msg.payload?.url || sender.tab?.url || "";
      const chatKey = normalizeChatKey(pageUrl);
      let catHint = msg.payload?.cat;
      if (!catHint || catHint === "auto") {
        catHint = await getBindingForUrl(pageUrl);
      }
      const res = await postToHub("/api/report", {
        ...msg.payload,
        chatKey,
        cat: catHint || "auto",
      });
      // Piggyback a quick dispatch check whenever any chat page reports or heartbeats!
      pollDispatchesOnce().catch(() => {});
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
      const localCat = await getBindingForUrl(pageUrl);
      const stateRes = await getHubJson("/api/state");
      let resolved = localCat;
      const cats = stateRes.ok && stateRes.data ? stateRes.data.cats || [] : [];
      if (chatKey && cats.length) {
        const serverBound = cats.find((c) => c.boundKey === chatKey);
        if (serverBound) resolved = serverBound.id;
      }
      sendResponse({
        ok: Boolean(stateRes.ok),
        chatKey,
        catId: resolved || "auto",
        cats,
        studioName: stateRes.data?.config?.studio_name || "昭言的猫猫兵团",
      });
    })();
    return true;
  }

  if (msg.type === "HUB_BIND_CHAT") {
    const pageUrl = msg.url || sender.tab?.url || "";
    setBindingForUrl(pageUrl, msg.catId, msg.title, msg.platform).then((res) => {
      // Notify the active tab's floating pill to refresh immediately
      if (sender.tab?.id != null) {
        chrome.tabs.sendMessage(sender.tab.id, { type: "BINDING_UPDATED", catId: res.catId }).catch(() => {});
      }
      sendResponse(res);
    });
    return true;
  }

  if (msg.type === "HUB_MANUAL_REPORT") {
    postToHub("/api/report", msg.payload).then(sendResponse);
    return true;
  }

  return false;
});
