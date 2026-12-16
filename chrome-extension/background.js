const DEFAULT_HUB = "http://127.0.0.1:8765";

async function getHubUrl() {
  const { hubUrl } = await chrome.storage.local.get({ hubUrl: DEFAULT_HUB });
  return (hubUrl || DEFAULT_HUB).replace(/\/+$/, "");
}

async function getTabBinding(tabId) {
  const key = `tab_cat_${tabId}`;
  const res = await chrome.storage.local.get({ [key]: "auto" });
  return res[key] || "auto";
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

async function getHubState() {
  const hub = await getHubUrl();
  try {
    const resp = await fetch(`${hub}/api/state`, { cache: "no-store" });
    if (!resp.ok) return { ok: false };
    return { ok: true, data: await resp.json() };
  } catch (err) {
    return { ok: false, error: String(err) };
  }
}

chrome.runtime.onMessage.addListener((msg, sender, sendResponse) => {
  if (!msg || !msg.type) return false;

  if (msg.type === "CAT_REPORT") {
    (async () => {
      const tabId = sender.tab?.id;
      let catHint = msg.payload?.cat;
      if (!catHint && tabId != null) {
        catHint = await getTabBinding(tabId);
      }
      const res = await postToHub("/api/report", {
        ...msg.payload,
        cat: catHint || "auto",
      });
      sendResponse(res);
    })();
    return true;
  }

  if (msg.type === "HUB_GET_STATE") {
    getHubState().then(sendResponse);
    return true;
  }

  if (msg.type === "HUB_MANUAL_REPORT") {
    postToHub("/api/report", msg.payload).then(sendResponse);
    return true;
  }

  return false;
});

chrome.tabs.onRemoved.addListener((tabId) => {
  chrome.storage.local.remove(`tab_cat_${tabId}`).catch(() => {});
});
