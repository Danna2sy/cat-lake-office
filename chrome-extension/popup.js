const HUB_URL = "http://127.0.0.1:8765";

async function init() {
  const connDot = document.getElementById("conn-dot");
  const connText = document.getElementById("conn-text");
  const siteBadge = document.getElementById("site-badge");
  const catSelect = document.getElementById("cat-select");

  const [tab] = await chrome.tabs.query({ active: true, currentWindow: true });
  const tabId = tab?.id;
  const url = tab?.url || "";
  const isGemini = url.includes("gemini.google.com");
  const isDoubao = url.includes("doubao.com");
  siteBadge.textContent = isGemini ? "Gemini 网页版" : isDoubao ? "豆包工作" : "其他网页";

  // Check local hub server
  const res = await chrome.runtime.sendMessage({ type: "HUB_GET_STATE" });
  if (res && res.ok && res.data) {
    connDot.className = "dot ok";
    const studioName = res.data.config?.studio_name;
    if (studioName) {
      const titleEl = document.getElementById("popup-studio-title");
      if (titleEl) titleEl.textContent = studioName;
    }
    const working = (res.data.cats || []).filter(c => c.status === "working").length;
    connText.textContent = `已连接本机湖畔服务 · 当前 ${working} 只猫正在干活`;

    (res.data.cats || []).forEach(c => {
      const opt = document.createElement("option");
      opt.value = c.id;
      opt.textContent = `🐱 固定交给「${c.name}」(${c.role || c.id})`;
      catSelect.appendChild(opt);
    });
  } else {
    connDot.className = "dot off";
    connText.textContent = "未检测到本机服务：请先双击运行 start-mac.command";
  }

  if (tabId != null) {
    const key = `tab_cat_${tabId}`;
    const saved = await chrome.storage.local.get({ [key]: "auto" });
    catSelect.value = saved[key] || "auto";
    catSelect.addEventListener("change", () => {
      chrome.storage.local.set({ [key]: catSelect.value });
    });
  }

  document.querySelectorAll("button[data-st]").forEach(btn => {
    btn.addEventListener("click", async () => {
      const st = btn.dataset.st;
      const msgMap = {
        working: "收到来自浏览器的实时测试任务，努力干活中...",
        waiting: "测试消息已回复，等你切回去看一眼！",
        idle: "测试结束，回竹筏上躺平打盹 Zzz",
      };
      await chrome.runtime.sendMessage({
        type: "HUB_MANUAL_REPORT",
        payload: {
          cat: catSelect.value || "auto",
          status: st,
          platform: isGemini ? "Gemini" : isDoubao ? "豆包工作" : "浏览器扩展",
          source: "chrome-popup",
          msg: msgMap[st],
        },
      });
      btn.textContent = "✓ 已发送";
      setTimeout(() => {
        btn.textContent = st === "working" ? "⚡ 干活中" : st === "waiting" ? "🙋 等确认" : "💤 躺平";
      }, 900);
    });
  });

  document.getElementById("btn-open-lake").addEventListener("click", () => {
    chrome.tabs.create({ url: HUB_URL });
  });
}

init();
