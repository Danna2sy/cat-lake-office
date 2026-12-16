const HUB_URL = "http://127.0.0.1:8765";

function cleanTabTitle(raw) {
  return String(raw || "")
    .replace(/\s*[-|–—]\s*(Google\s+Gemini|Gemini|豆包工作|豆包).*$/i, "")
    .replace(/^(Google\s+Gemini|Gemini|豆包工作|豆包)\s*$/i, "")
    .trim();
}

async function init() {
  const connDot = document.getElementById("conn-dot");
  const connText = document.getElementById("conn-text");
  const siteBadge = document.getElementById("site-badge");
  const catSelect = document.getElementById("cat-select");
  const urlHint = document.getElementById("chat-url-hint");
  const bindFeedback = document.getElementById("bind-feedback");
  const boundCard = document.getElementById("bound-overview-card");
  const boundList = document.getElementById("bound-list");

  const [tab] = await chrome.tabs.query({ active: true, currentWindow: true });
  const url = tab?.url || "";
  const title = cleanTabTitle(tab?.title || "");
  const isGemini = url.includes("gemini.google.com");
  const isDoubao = url.includes("doubao.com");
  const platform = isGemini ? "Gemini" : isDoubao ? "豆包工作" : "其他网页";
  siteBadge.textContent = isGemini ? "Gemini 网页版" : isDoubao ? "豆包工作" : "其他网页";

  if (isGemini || isDoubao) {
    urlHint.textContent = title ? `当前对话：${title}` : `当前地址：${url.replace(/^https?:\/\//, "").slice(0, 44)}`;
  } else {
    urlHint.textContent = "请先切到 Gemini 或 豆包 的某个具体对话框页面再绑定";
  }

  function renderBoundOverview(cats) {
    const bound = (cats || []).filter((c) => c.boundUrl);
    if (!bound.length) {
      boundCard.style.display = "none";
      return;
    }
    boundCard.style.display = "block";
    boundList.innerHTML = bound
      .map(
        (c) => `
      <div class="bound-item">
        <span>🐱 <b>${c.name}</b> ← ${c.boundTitle || c.boundPlatform || "已绑定对话"}</span>
        <button data-jump-url="${c.boundUrl}" style="padding:2px 6px; font-size:11px; flex-shrink:0;">打开</button>
      </div>
    `
      )
      .join("");
    boundList.querySelectorAll("button[data-jump-url]").forEach((btn) => {
      btn.addEventListener("click", () => {
        chrome.tabs.create({ url: btn.dataset.jumpUrl });
      });
    });
  }

  // Load binding & cats from background + hub
  const info = await chrome.runtime.sendMessage({ type: "GET_CHAT_BINDING", url });
  if (info && info.ok) {
    connDot.className = "dot ok";
    const titleEl = document.getElementById("popup-studio-title");
    if (titleEl && info.studioName) titleEl.textContent = info.studioName;
    const cats = info.cats || [];
    const working = cats.filter((c) => c.status === "working").length;
    connText.textContent = `已连接本机湖畔服务 · 当前 ${working} 只猫正在干活`;

    cats.forEach((c) => {
      const opt = document.createElement("option");
      opt.value = c.id;
      const boundTag = c.boundUrl && c.boundKey !== info.chatKey ? "（已绑其他对话，选中将改绑此处）" : "";
      opt.textContent = `🐱 绑定给「${c.name}」(${c.role || c.id})${boundTag}`;
      catSelect.appendChild(opt);
    });
    catSelect.value = info.catId || "auto";
    renderBoundOverview(cats);
  } else {
    connDot.className = "dot off";
    connText.textContent = "未检测到本机服务：请先打开「昭言的猫猫兵团」App";
  }

  catSelect.addEventListener("change", async () => {
    if (!isGemini && !isDoubao) {
      bindFeedback.style.display = "block";
      bindFeedback.textContent = "请先切到 Gemini 或豆包的对话页面再绑定哦~";
      return;
    }
    const chosen = catSelect.value;
    const res = await chrome.runtime.sendMessage({
      type: "HUB_BIND_CHAT",
      url,
      tabId: tab?.id ?? null,
      catId: chosen,
      title: title || platform,
      platform,
    });
    if (res && res.ok) {
      bindFeedback.style.display = "block";
      bindFeedback.textContent =
        chosen === "auto"
          ? "已取消固定绑定，恢复按关键词自动分配"
          : "✅ 绑定成功！本对话框已与该猫猫一对一绑定（支持副屏直接派活）";
      if (tab?.id != null) {
        chrome.tabs.sendMessage(tab.id, { type: "BINDING_UPDATED", catId: chosen }).catch(() => {});
      }
      const fresh = await chrome.runtime.sendMessage({ type: "HUB_GET_STATE" });
      if (fresh && fresh.ok && fresh.data) renderBoundOverview(fresh.data.cats || []);
    }
  });

  document.querySelectorAll("button[data-st]").forEach((btn) => {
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
          platform,
          source: "chrome-popup",
          url,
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
