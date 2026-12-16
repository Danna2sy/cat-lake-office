(() => {
  const host = location.hostname.toLowerCase();
  const isGemini = host.includes("gemini.google.com");
  const isDoubao = host.includes("doubao.com");
  if (!isGemini && !isDoubao) return;

  const EXT_VERSION = "1.3.7";
  if (window.__catLakeBridgeVersion === EXT_VERSION) return;
  window.__catLakeBridgeVersion = EXT_VERSION;
  if (window.__catLakeBridgeInterval) {
    try { clearInterval(window.__catLakeBridgeInterval); } catch {}
  }
  const stalePill = document.getElementById("cat-lake-binder-host");
  if (stalePill) stalePill.remove();

  const platform = isGemini ? "Gemini" : "豆包工作";
  const source = isGemini ? "chrome-gemini" : "chrome-doubao";

  let lastPrompt = "";
  let currentState = "idle"; // idle | working | waiting | done
  let lastTextLen = 0;
  let baselineTextLen = 0;
  let hasSeenOutputGrowth = false;
  let stableTicks = 0;
  let workingSince = 0;
  let lastHeartbeatAt = 0;
  let typingUntil = 0;
  let lastReportedReplySig = "";
  let lastObservedUrl = location.href;

  // Strict per-conversation binding state (1 concrete conversation URL = 1 cat, unbound stays silent!)
  let currentBoundCatId = "unbound";
  let hubCats = [];
  let pickerOpen = false;

  function cleanTitle() {
    const raw = (document.title || "").trim();
    return raw
      .replace(/\s*[-|–—]\s*(Google\s+Gemini|Gemini|豆包工作|豆包).*$/i, "")
      .replace(/^(Google\s+Gemini|Gemini|豆包工作|豆包)\s*$/i, "")
      .trim();
  }

  function isVisible(el) {
    if (!el) return false;
    const rect = el.getBoundingClientRect();
    if (rect.width <= 0 || rect.height <= 0) return false;
    const style = window.getComputedStyle(el);
    return style.display !== "none" && style.visibility !== "hidden" && Number(style.opacity) > 0.05;
  }

  function isButtonEnabled(el) {
    if (!el || !isVisible(el)) return false;
    if (el.disabled) return false;
    if (el.getAttribute("aria-disabled") === "true") return false;
    if (el.getAttribute("data-disabled") === "true") return false;
    const cls = typeof el.className === "string" ? el.className : "";
    if (/\b(disabled|is-disabled)\b/i.test(cls)) return false;
    const style = window.getComputedStyle(el);
    if (style.pointerEvents === "none") return false;
    return true;
  }

  function hasStopButton() {
    const candidates = document.querySelectorAll(
      [
        "button",
        '[role="button"]',
        "mat-icon",
        '[data-testid*="stop"]',
        '[data-testid*="break"]',
        '[data-testid*="abort"]',
        '[data-testid*="cancel"]',
        '[aria-label*="Stop"]',
        '[aria-label*="停止"]',
        '[aria-label*="暂停"]',
        '[aria-label*="中断"]',
      ].join(", ")
    );
    for (const el of candidates) {
      if (!isVisible(el)) continue;
      const cls = typeof el.className === "string" ? el.className : "";
      const testid = el.getAttribute("data-testid") || "";
      const label = [
        el.getAttribute("aria-label") || "",
        el.getAttribute("title") || "",
        testid,
        el.textContent || "",
      ]
        .join(" ")
        .trim();

      if (/(chat_input_local_break_button|stop_button|stop-btn|break_btn|abort_btn)/i.test(`${testid} ${cls}`)) {
        return true;
      }
      if (!label || label.length > 48) continue;
      if (/(stop\s*(generating|response|streaming)?|停止生成|停止回答|暂停生成|中止生成|停止输出|中断生成)/i.test(label)) {
        return true;
      }
      if (isGemini && label.toLowerCase() === "stop") {
        return true;
      }
    }
    return false;
  }

  function hasActiveThinkingOrLoading() {
    const busy = document.querySelectorAll(
      [
        'main [aria-busy="true"]',
        '[role="log"] [aria-busy="true"]',
        '[data-testid*="loading"]',
        '[data-testid*="thinking"]',
        '[class*="loading-dot"]',
        '[class*="typing-cursor"]',
        '[class*="stream-cursor"]',
      ].join(", ")
    );
    for (const el of busy) {
      if (isVisible(el)) return true;
    }

    const root = document.querySelector("main") || document.body;
    if (!root) return false;
    const statusNodes = root.querySelectorAll('[class*="think"], [class*="status"], [class*="step"], [class*="tool"], [class*="search"]');
    const tail = Array.from(statusNodes).slice(-12);
    for (const el of tail) {
      if (!isVisible(el)) continue;
      const txt = (el.textContent || "").trim();
      if (txt.length > 0 && txt.length <= 40) {
        if (/^(正在思考|思考中|深度思考中|正在搜索|搜索中|正在分析|分析中|正在执行|执行中|工具调用中|正在整理|生成中|正在规划|Thinking|Searching|Planning)(\.{0,3}|…)?$/i.test(txt)) {
          return true;
        }
      }
    }
    return false;
  }

  function getConversationTextLength() {
    const root = document.querySelector("main") || document.body;
    if (!root) return 0;
    return (root.innerText || "").length;
  }

  function findComposerElement() {
    const selectors = isGemini
      ? [
          'rich-textarea div.ql-editor[contenteditable="true"]',
          'rich-textarea [contenteditable="true"]',
          'input-area-v2 [contenteditable="true"]',
          'div.ql-editor[contenteditable="true"]',
          '[contenteditable="true"][role="textbox"]',
          "textarea",
        ]
      : [
          'textarea[data-testid="chat_input_input"]',
          '[data-testid="chat_input_input"][contenteditable="true"]',
          'textarea[data-testid*="chat_input"]',
          '[data-testid*="chat_input"] [contenteditable="true"]',
          '[contenteditable="true"][role="textbox"]',
          'textarea[placeholder*="问"]',
          'textarea[placeholder*="输入"]',
          'textarea[placeholder*="豆包"]',
          'textarea[placeholder*="任务"]',
          'textarea[placeholder*="消息"]',
          "textarea",
          '[contenteditable="true"]',
        ];

    for (const sel of selectors) {
      const els = document.querySelectorAll(sel);
      for (const el of els) {
        if (!isVisible(el) || el.closest("#cat-lake-binder-host")) continue;
        const rect = el.getBoundingClientRect();
        // Skip tiny utility inputs or hidden helper textareas
        if (rect.width < 120 || rect.height < 18) continue;
        return el;
      }
    }
    return null;
  }

  function readComposerValue(ed) {
    if (!ed) return "";
    if (ed.tagName === "TEXTAREA" || ed.tagName === "INPUT") {
      return String(ed.value || "").trim();
    }
    return String(ed.innerText || ed.textContent || "").trim();
  }

  function readInputBoxText() {
    const active = document.activeElement;
    if (active && !active.closest?.("#cat-lake-binder-host") && (active.tagName === "TEXTAREA" || active.isContentEditable)) {
      const v = readComposerValue(active);
      if (v) return v;
    }
    const ed = findComposerElement();
    return ed ? readComposerValue(ed) : "";
  }

  function findSendButton(composerEl) {
    const selectors = isGemini
      ? [
          "button.send-button",
          'button[aria-label*="Send"]',
          'button[aria-label*="发送"]',
          'button[aria-label*="提交"]',
          'button[mattooltip*="Send"]',
          'button[mattooltip*="发送"]',
          'button[mattooltip*="提交"]',
          'button[data-testid*="send"]',
        ]
      : [
          "#flow-end-msg-send",
          '[data-testid="chat_input_send_button"]',
          'button[data-testid*="send"]',
          '[role="button"][data-testid*="send"]',
          '[data-testid*="send_button"]',
          'button[aria-label*="发送"]',
          '[role="button"][aria-label*="发送"]',
          'button[title*="发送"]',
          'button[aria-label*="Send"]',
          'button[type="submit"]',
        ];

    for (const sel of selectors) {
      const els = document.querySelectorAll(sel);
      for (const el of els) {
        if (!el.closest("#cat-lake-binder-host") && isButtonEnabled(el)) {
          return el;
        }
      }
    }

    // Gemini icon fallback: button wrapping mat-icon[fonticon="send"]
    if (isGemini) {
      const sendIcons = document.querySelectorAll('mat-icon[fonticon="send"], mat-icon[data-mat-icon-name="send"]');
      for (const ic of sendIcons) {
        const btn = ic.closest('button, [role="button"]');
        if (btn && !btn.closest("#cat-lake-binder-host") && isButtonEnabled(btn)) {
          return btn;
        }
      }
    }

    // Structural fallback: look for an enabled icon button in the composer's action bar on the right
    if (composerEl) {
      const edRect = composerEl.getBoundingClientRect();
      let container = composerEl.parentElement;
      for (let depth = 0; depth < 6 && container; depth++) {
        const cRect = container.getBoundingClientRect();
        if (cRect.width >= edRect.width && cRect.height <= 260) {
          const btns = Array.from(container.querySelectorAll('button, [role="button"]')).filter((b) => {
            if (b.closest("#cat-lake-binder-host") || !isButtonEnabled(b)) return false;
            const r = b.getBoundingClientRect();
            return r.right >= edRect.right - 90 && r.width >= 20 && r.width <= 72 && r.height >= 20 && r.height <= 72;
          });
          if (btns.length) {
            const byLabel = btns.find((b) => /(send|submit|发送|提交)/i.test(`${b.getAttribute("aria-label") || ""} ${b.getAttribute("title") || ""} ${b.getAttribute("data-testid") || ""} ${b.id || ""}`));
            if (byLabel) return byLabel;
          }
        }
        container = container.parentElement;
      }
    }

    return null;
  }

  function clickElementRealistically(el) {
    try {
      el.dispatchEvent(new PointerEvent("pointerdown", { bubbles: true, cancelable: true, pointerType: "mouse" }));
      el.dispatchEvent(new MouseEvent("mousedown", { bubbles: true, cancelable: true }));
      el.dispatchEvent(new PointerEvent("pointerup", { bubbles: true, cancelable: true, pointerType: "mouse" }));
      el.dispatchEvent(new MouseEvent("mouseup", { bubbles: true, cancelable: true }));
    } catch {}
    el.click();
  }

  function setComposerText(ed, promptText) {
    ed.click();
    ed.focus();

    if (ed.tagName === "TEXTAREA" || ed.tagName === "INPUT") {
      // Reset React's internal _valueTracker so React 16/17/18 controlled inputs ALWAYS trigger onChange!
      try {
        const tracker = ed._valueTracker;
        if (tracker && typeof tracker.setValue === "function") {
          tracker.setValue("__cat_lake_prev__");
        }
      } catch {}

      const proto = ed.tagName === "TEXTAREA" ? HTMLTextAreaElement.prototype : HTMLInputElement.prototype;
      const setter = Object.getOwnPropertyDescriptor(proto, "value")?.set;
      if (setter) setter.call(ed, promptText);
      else ed.value = promptText;

      try {
        ed.dispatchEvent(new InputEvent("beforeinput", { bubbles: true, cancelable: true, inputType: "insertText", data: promptText }));
      } catch {}
      try {
        ed.dispatchEvent(new InputEvent("input", { bubbles: true, inputType: "insertText", data: promptText }));
      } catch {
        ed.dispatchEvent(new Event("input", { bubbles: true }));
      }
      ed.dispatchEvent(new Event("change", { bubbles: true }));
      return readComposerValue(ed).length > 0;
    }

    // ContentEditable (Gemini Angular Quill / Doubao ProseMirror / Slate)
    try {
      const range = document.createRange();
      range.selectNodeContents(ed);
      const sel = window.getSelection();
      sel.removeAllRanges();
      sel.addRange(range);
      document.execCommand("selectAll", false, null);
      document.execCommand("insertText", false, promptText);
    } catch {}

    // Verify if execCommand worked; if not, try synthetic paste event (works on Slate/Lexical/ProseMirror!)
    if (!readComposerValue(ed).includes(promptText.slice(0, Math.min(12, promptText.length)))) {
      try {
        const dt = new DataTransfer();
        dt.setData("text/plain", promptText);
        const pasteEv = new ClipboardEvent("paste", {
          bubbles: true,
          cancelable: true,
          clipboardData: dt,
        });
        ed.dispatchEvent(pasteEv);
      } catch {}
    }

    // Final DOM fallback for Gemini Quill / generic contenteditable
    if (!readComposerValue(ed).includes(promptText.slice(0, Math.min(12, promptText.length)))) {
      const esc = promptText
        .replace(/&/g, "&amp;")
        .replace(/</g, "&lt;")
        .replace(/>/g, "&gt;");
      if (ed.classList.contains("ql-editor")) {
        ed.innerHTML = `<p>${esc.replace(/\n/g, "</p><p>")}</p>`;
        ed.classList.remove("ql-blank");
      } else {
        ed.textContent = promptText;
      }
    }

    try {
      ed.dispatchEvent(new InputEvent("input", { bubbles: true, inputType: "insertText", data: promptText }));
    } catch {
      ed.dispatchEvent(new Event("input", { bubbles: true }));
    }
    return readComposerValue(ed).length > 0;
  }

  function showInPageToast(text, isWarn = false) {
    ensureBinderUI();
    if (!shadowRoot) return;
    const toast = shadowRoot.getElementById("dispatch-toast");
    if (!toast) return;
    toast.textContent = text;
    toast.classList.toggle("warn", Boolean(isWarn));
    toast.classList.add("show");
    clearTimeout(toast._timer);
    toast._timer = setTimeout(() => toast.classList.remove("show"), 3600);
  }

  async function injectAndSendPromptAsync(promptText) {
    // 1. Wait up to 4.5s for composer to mount & become visible
    let ed = null;
    for (let i = 0; i < 18; i++) {
      ed = findComposerElement();
      if (ed) break;
      await new Promise((r) => setTimeout(r, 250));
    }
    if (!ed) {
      showInPageToast("⚠️ 未找到对话框输入框，请确认页面已登录", true);
      return { ok: false, filled: false, sent: false, error: "未找到对话框输入框（请确认该对话页已登录加载完成）" };
    }

    // 2. Inject text into composer
    const filled = setComposerText(ed, promptText);
    if (!filled) {
      showInPageToast("⚠️ 无法向输入框写入任务内容", true);
      return { ok: false, filled: false, sent: false, error: "未能成功写入对话框输入框" };
    }

    lastPrompt = promptText.slice(0, 80);
    typingUntil = Date.now() + 2000;

    // 3. Poll up to 2.5s for Send button to become enabled after React/Angular state updates
    let sendBtn = null;
    for (let i = 0; i < 14; i++) {
      await new Promise((r) => setTimeout(r, 180));
      sendBtn = findSendButton(ed);
      if (sendBtn) break;
    }

    let method = "";
    if (sendBtn) {
      clickElementRealistically(sendBtn);
      method = "send-button";
    } else {
      // Fallback: dispatch realistic Enter key sequence on composer
      ed.focus();
      for (const evType of ["keydown", "keypress", "keyup"]) {
        ed.dispatchEvent(
          new KeyboardEvent(evType, {
            key: "Enter",
            code: "Enter",
            keyCode: 13,
            which: 13,
            bubbles: true,
            cancelable: true,
          })
        );
      }
      method = "enter-key";
    }

    // 4. Verify within 700ms whether composer cleared or streaming started
    await new Promise((r) => setTimeout(r, 550));
    const remaining = readComposerValue(ed);
    const sent = remaining.length === 0 || hasStopButton() || hasActiveThinkingOrLoading();

    if (sent) {
      lastTextLen = getConversationTextLength();
      triggerWorking(lastPrompt);
      showInPageToast("🚀 副屏任务已送达并发送！");
      return { ok: true, filled: true, sent: true, method };
    }

    // One more click retry if button appeared slightly later
    const retryBtn = findSendButton(ed);
    if (retryBtn) {
      clickElementRealistically(retryBtn);
      await new Promise((r) => setTimeout(r, 450));
      const rem2 = readComposerValue(ed);
      if (rem2.length === 0 || hasStopButton()) {
        lastTextLen = getConversationTextLength();
        triggerWorking(lastPrompt);
        showInPageToast("🚀 副屏任务已送达并发送！");
        return { ok: true, filled: true, sent: true, method: "send-button-retry" };
      }
    }

    showInPageToast("📝 任务已填入输入框，点一下发送即可开始");
    return { ok: true, filled: true, sent: false, method };
  }

  function cleanAssistantText(raw) {
    if (!raw) return "";
    const noiseLines = new Set(["复制", "重新生成", "点赞", "点踩", "分享", "朗读", "更多", "Copy", "Share", "Good response", "Bad response"]);
    const lines = raw
      .replace(/\r\n/g, "\n")
      .split("\n")
      .map((l) => l.trimEnd())
      .filter((l) => {
        const t = l.trim();
        if (!t) return true;
        return !noiseLines.has(t);
      });
    return lines.join("\n").replace(/\n{3,}/g, "\n\n").trim();
  }

  function extractAssistantMessages() {
    const selectorSets = isGemini
      ? [
          "model-response .markdown",
          "model-response message-content",
          "model-response",
          '[data-test-id="model-response"]',
        ]
      : [
          '[data-testid="receive_message"] [data-testid="message_text_content"]',
          '[data-testid="receive_message"] [class*="markdown"]',
          '[data-testid*="receive_message"]',
          '[class*="receive-message"] [class*="markdown"]',
          'main [class*="markdown-body"]',
          'main [class*="flow-markdown"]',
          'main [class*="assistant"]',
        ];

    for (const sel of selectorSets) {
      const els = Array.from(document.querySelectorAll(sel)).filter((el) => {
        if (!isVisible(el)) return false;
        if (el.closest("nav, aside, header, footer, textarea, [contenteditable='true'], #cat-lake-binder-host")) return false;
        const t = (el.innerText || "").trim();
        return t.length >= 12;
      });
      if (els.length > 0) {
        const texts = [];
        for (const el of els) {
          const t = cleanAssistantText(el.innerText || "");
          if (t.length >= 12 && texts[texts.length - 1] !== t) {
            texts.push(t);
          }
        }
        if (texts.length > 0) return texts;
      }
    }
    return [];
  }

  function extractChoices(text) {
    if (!text) return [];
    const lines = text.split("\n").map((l) => l.trim()).filter(Boolean);
    const re = /^(?:(?:\d{1,2}[\.、\)）])|(?:[①②③④⑤⑥⑦⑧⑨⑩])|(?:[一二三四五六七八九十]+[、\.])|(?:[-•·▪▫*]\s+)|(?:(?:缺口|选项|方案|方向|建议|步骤)\s*[\d一二三四五六七八九十]+[:：\.、]))\s*(.+)$/;
    const items = [];
    for (const ln of lines) {
      if (re.test(ln) && ln.length >= 4 && ln.length <= 140) {
        const clean = ln.replace(/\s+/g, " ").trim();
        if (!items.includes(clean)) items.push(clean);
      }
    }
    return items.length >= 2 && items.length <= 10 ? items.slice(0, 8) : [];
  }

  function detectNeedsDecision(text, choices) {
    if (!text) return false;
    const tail = text.slice(-360);
    const hasAsk = /(请选择|请确认|请你选择|需要你|哪几个|哪几项|哪些缺口|补充哪|你更倾向|是否需要|回复数字|先做哪|选哪|确认一下|告诉我你的选择|Which\s+option|Please\s+(choose|confirm|select))/i.test(tail);
    const endsQuestion = /[？?]\s*$/.test(tail);
    return hasAsk || (choices.length >= 2 && endsQuestion);
  }

  function extractStageName(latestText, title) {
    if (latestText) {
      const firstLine = latestText
        .split("\n")
        .map((l) => l.replace(/^[#*\s]+/, "").trim())
        .find((l) => l.length >= 4 && l.length <= 42);
      if (firstLine) return firstLine;
    }
    return title || lastPrompt.slice(0, 36) || "";
  }

  function buildRichSnapshot() {
    const msgs = extractAssistantMessages();
    const latest = msgs.length ? msgs[msgs.length - 1] : "";
    const prev = msgs.length >= 2 ? msgs[msgs.length - 2] : "";
    const choices = extractChoices(latest);
    const needsDecision = detectNeedsDecision(latest, choices);
    const title = cleanTitle();
    const stage = extractStageName(latest, title);
    return {
      stage,
      detail: latest.slice(0, 2200),
      prev_result: prev ? prev.slice(0, 600) : "",
      choices,
      needsDecision,
      sig: `${latest.length}:${latest.slice(-40)}`,
    };
  }

  function sendReport(status, extra = {}) {
    // Strictly ignore unbound chats for status/reply reporting so browsing other chats never pollutes any cat!
    if (!extra.heartbeatOnly && (!currentBoundCatId || currentBoundCatId === "unbound")) {
      return;
    }
    const title = cleanTitle();
    const prompt = lastPrompt || title;
    try {
      chrome.runtime.sendMessage({
        type: "CAT_REPORT",
        payload: {
          cat: currentBoundCatId || "unbound",
          status,
          platform,
          source,
          title,
          prompt: prompt.slice(0, 80),
          url: location.href,
          ...extra,
        },
      });
    } catch {
      // Extension reloaded
    }
  }

  function triggerWorking(promptText) {
    if (promptText) lastPrompt = promptText.slice(0, 80);
    const now = Date.now();
    const shouldReport = currentState !== "working" || now - lastHeartbeatAt > 12000;
    if (currentState !== "working") {
      baselineTextLen = getConversationTextLength();
      hasSeenOutputGrowth = false;
      workingSince = now;
    }
    currentState = "working";
    stableTicks = 0;
    if (shouldReport) {
      lastHeartbeatAt = now;
      sendReport("working", { stage: cleanTitle() || lastPrompt.slice(0, 36) });
    }
  }

  // =========================================================================
  // Persistent Keepalive Port so MV3 Service Worker NEVER sleeps & misses dispatches!
  // =========================================================================
  let keepalivePort = null;
  function connectKeepalivePort() {
    if (keepalivePort) return;
    try {
      const p = chrome.runtime.connect({ name: "cat-lake-keepalive" });
      keepalivePort = p;
      p.onDisconnect.addListener(() => {
        keepalivePort = null;
      });
    } catch {
      keepalivePort = null;
    }
  }

  // =========================================================================
  // Sleek Floating In-Page Cat Binder Pill (Shadow DOM, 1 Conversation = 1 Cat!)
  // =========================================================================
  let shadowRoot = null;

  function ensureBinderUI() {
    if (document.getElementById("cat-lake-binder-host")) return;
    const hostEl = document.createElement("div");
    hostEl.id = "cat-lake-binder-host";
    hostEl.style.cssText = "position:fixed; right:18px; top:14px; z-index:2147483640; font-family:-apple-system,BlinkMacSystemFont,'PingFang SC',sans-serif;";
    shadowRoot = hostEl.attachShadow({ mode: "open" });
    shadowRoot.innerHTML = `
      <style>
        .wrap { position: relative; display: flex; flex-direction: column; align-items: flex-end; gap: 6px; }
        .pill {
          display: inline-flex; align-items: center; gap: 6px;
          padding: 5px 10px; border-radius: 999px;
          background: rgba(18, 30, 48, 0.86); color: #f3f7fb;
          border: 1px solid rgba(243, 200, 139, 0.45);
          box-shadow: 0 4px 14px rgba(0, 0, 0, 0.28);
          backdrop-filter: blur(10px); -webkit-backdrop-filter: blur(10px);
          font-size: 12px; font-weight: 500; cursor: pointer; user-select: none;
          transition: transform 0.15s ease, background 0.15s ease;
        }
        .pill:hover { transform: translateY(-1px); background: rgba(24, 40, 64, 0.94); }
        .pill.bound { border-color: rgba(52, 211, 153, 0.65); }
        .dot { width: 7px; height: 7px; border-radius: 50%; background: #f3c88b; flex-shrink: 0; }
        .pill.bound .dot { background: #34d399; box-shadow: 0 0 6px rgba(52, 211, 153, 0.8); }
        .toast {
          display: none; padding: 6px 11px; border-radius: 11px; font-size: 11.5px;
          background: rgba(14, 34, 42, 0.94); color: #a7f3d0;
          border: 1px solid rgba(52, 211, 153, 0.45);
          box-shadow: 0 6px 18px rgba(0,0,0,0.32); white-space: nowrap;
        }
        .toast.warn { background: rgba(48, 28, 16, 0.95); color: #fde68a; border-color: rgba(251, 191, 36, 0.55); }
        .toast.show { display: block; }
        .menu {
          position: absolute; top: 34px; right: 0; width: 230px;
          background: rgba(16, 26, 44, 0.96); color: #eef5fc;
          border: 1px solid rgba(186, 212, 240, 0.25);
          border-radius: 14px; padding: 6px;
          box-shadow: 0 10px 28px rgba(0, 0, 0, 0.42);
          backdrop-filter: blur(14px);
          display: none; flex-direction: column; gap: 3px;
        }
        .menu.open { display: flex; }
        .menu-hdr { font-size: 11px; color: #9cb2c9; padding: 4px 8px 6px; border-bottom: 1px solid rgba(255,255,255,0.08); margin-bottom: 2px; }
        .opt {
          display: flex; align-items: center; justify-content: space-between; gap: 6px;
          width: 100%; border: none; background: transparent; color: #eef5fc;
          padding: 6px 8px; border-radius: 9px; font-size: 12px; cursor: pointer; text-align: left;
        }
        .opt:hover { background: rgba(255, 255, 255, 0.11); }
        .opt.active { background: rgba(243, 200, 139, 0.22); color: #fde6b8; font-weight: 600; }
        .sub { font-size: 10.5px; color: #9cb2c9; }
      </style>
      <div class="wrap">
        <button id="pill-btn" class="pill" title="猫猫状态桥 v${EXT_VERSION} · 将当前对话框一对一绑定给一只猫猫（副屏派活将直达此对话）">
          <span class="dot"></span>
          <span id="pill-text">🐾 绑定猫猫</span>
        </button>
        <div id="dispatch-toast" class="toast"></div>
        <div id="menu" class="menu"></div>
      </div>
    `;
    document.documentElement.appendChild(hostEl);

    const pillBtn = shadowRoot.getElementById("pill-btn");
    pillBtn.addEventListener("click", (e) => {
      e.stopPropagation();
      pickerOpen = !pickerOpen;
      if (pickerOpen) refreshChatBinding(true);
      renderBinderUI();
    });

    document.addEventListener("click", () => {
      if (pickerOpen) {
        pickerOpen = false;
        renderBinderUI();
      }
    });
  }

  function renderBinderUI() {
    ensureBinderUI();
    if (!shadowRoot) return;
    const pillBtn = shadowRoot.getElementById("pill-btn");
    const pillText = shadowRoot.getElementById("pill-text");
    const menuEl = shadowRoot.getElementById("menu");

    const boundCat = hubCats.find((c) => c.id === currentBoundCatId);
    if (boundCat) {
      pillBtn.classList.add("bound");
      pillText.textContent = `🐱 本对话：${boundCat.name} ▾`;
    } else {
      pillBtn.classList.remove("bound");
      pillText.textContent = "🐾 未绑定（不联动）▾";
    }

    menuEl.classList.toggle("open", pickerOpen);
    if (!pickerOpen) return;

    const isUnbound = !boundCat;
    const rows = [
      `<div class="menu-hdr">🔗 对话一对一绑定小猫 · v${EXT_VERSION}</div>`,
      `<button class="opt ${isUnbound ? "active" : ""}" data-cat="unbound"><span>🚫 不绑定（本对话不联动）</span><span class="sub">${isUnbound ? "当前" : ""}</span></button>`,
      ...hubCats.map((c) => {
        const isMe = c.id === currentBoundCatId;
        const otherBound = c.boundUrl && !isMe ? "改绑此处" : c.role || "";
        return `<button class="opt ${isMe ? "active" : ""}" data-cat="${c.id}"><span>🐱 ${c.name}</span><span class="sub">${isMe ? "✓ 已绑定" : otherBound}</span></button>`;
      }),
    ];
    menuEl.innerHTML = rows.join("");
    menuEl.querySelectorAll(".opt").forEach((btn) => {
      btn.addEventListener("click", (e) => {
        e.stopPropagation();
        const chosen = btn.dataset.cat;
        pickerOpen = false;
        currentBoundCatId = chosen;
        renderBinderUI();
        try {
          chrome.runtime.sendMessage(
            {
              type: "HUB_BIND_CHAT",
              url: location.href,
              catId: chosen,
              title: cleanTitle() || platform,
              platform,
            },
            () => {
              refreshChatBinding(false);
              const target = hubCats.find((c) => c.id === chosen);
              if (target) {
                showInPageToast(`✅ 已一对一绑定给「${target.name}」，切去其他对话不会误改！`);
              } else {
                showInPageToast("🚫 本对话已解除绑定（不再联动任何猫猫）");
              }
            }
          );
        } catch {}
      });
    });
  }

  function refreshChatBinding(forceRender = false, previousBoundCatId = "", previousUrl = "") {
    try {
      chrome.runtime.sendMessage(
        {
          type: "GET_CHAT_BINDING",
          url: location.href,
          previousBoundCatId,
          previousUrl,
          title: cleanTitle() || platform,
          platform,
        },
        (res) => {
          if (chrome.runtime.lastError || !res) return;
          hubCats = res.cats || [];
          currentBoundCatId = res.catId || "unbound";
          if (forceRender || shadowRoot) renderBinderUI();
        }
      );
    } catch {}
  }

  // Listen for binding updates or real dispatched tasks from Lake UI!
  chrome.runtime.onMessage.addListener((msg, _sender, sendResponse) => {
    if (!msg || !msg.type) return false;
    if (msg.type === "BINDING_UPDATED") {
      currentBoundCatId = msg.catId || "unbound";
      refreshChatBinding(true);
      sendResponse({ ok: true });
      return false;
    }
    if (msg.type === "CAT_DISPATCH_PROMPT" && msg.prompt) {
      injectAndSendPromptAsync(msg.prompt)
        .then((res) => sendResponse(res))
        .catch((err) => sendResponse({ ok: false, filled: false, sent: false, error: String(err?.message || err) }));
      return true; // Keep message channel open for async response!
    }
    return false;
  });

  // Track user typing so input box length changes don't look like AI streaming
  document.addEventListener("input", () => { typingUntil = Date.now() + 2500; }, true);

  // Instant trigger when user presses Enter
  document.addEventListener(
    "keydown",
    (e) => {
      if (e.key === "Enter" && !e.shiftKey && !e.isComposing) {
        const txt = readInputBoxText();
        if (txt && txt.length >= 1) {
          lastPrompt = txt.slice(0, 80);
          typingUntil = Date.now() + 1800;
          setTimeout(() => {
            lastTextLen = getConversationTextLength();
            triggerWorking(lastPrompt);
          }, 220);
        }
      }
    },
    true
  );

  // Instant trigger when user clicks Send button
  document.addEventListener(
    "click",
    (e) => {
      if (e.target?.closest?.("#cat-lake-binder-host")) return;
      const btn = e.target?.closest?.('button, [role="button"]');
      if (!btn) return;
      const label = `${btn.getAttribute("aria-label") || ""} ${btn.getAttribute("title") || ""} ${btn.textContent || ""}`;
      if (/(send|submit|发送|提交)/i.test(label)) {
        const txt = readInputBoxText();
        if (txt) {
          lastPrompt = txt.slice(0, 80);
          typingUntil = Date.now() + 1800;
          setTimeout(() => {
            lastTextLen = getConversationTextLength();
            triggerWorking(lastPrompt);
          }, 220);
        }
      }
    },
    true
  );

  // Init binder pill, persistent keepalive port, and periodic detector loop
  connectKeepalivePort();
  setTimeout(() => {
    ensureBinderUI();
    refreshChatBinding(true);
  }, 700);

  lastTextLen = getConversationTextLength();
  sendReport("idle", { heartbeatOnly: true });

  let lastDispatchPingAt = 0;
  window.__catLakeBridgeInterval = setInterval(() => {
    const now = Date.now();

    // Keep MV3 Service Worker awake & poll dispatches every ~1.8s!
    if (!keepalivePort) connectKeepalivePort();
    if (now - lastDispatchPingAt > 1800) {
      lastDispatchPingAt = now;
      try {
        if (keepalivePort) {
          keepalivePort.postMessage({ type: "PING" });
        } else {
          chrome.runtime.sendMessage({ type: "POLL_DISPATCHES", url: location.href, extVersion: EXT_VERSION });
        }
      } catch {
        keepalivePort = null;
      }
    }

    // Detect SPA conversation switch (clicking another chat OR new chat getting its real ID URL!)
    if (location.href !== lastObservedUrl) {
      const prevUrl = lastObservedUrl;
      const prevCat = currentBoundCatId;
      // Immediately detach before async lookup so zero stray events leak into the previous cat!
      currentBoundCatId = "unbound";
      lastObservedUrl = location.href;
      lastReportedReplySig = "";
      currentState = "idle";
      hasSeenOutputGrowth = false;
      stableTicks = 0;
      lastPrompt = "";
      lastTextLen = getConversationTextLength();
      renderBinderUI();
      refreshChatBinding(true, prevCat, prevUrl);
    }

    const curLen = getConversationTextLength();
    const delta = curLen - lastTextLen;
    lastTextLen = curLen;

    const streamingText = delta > 8 && now > typingUntil;
    if (currentState === "working" && (streamingText || curLen > baselineTextLen + 24)) {
      hasSeenOutputGrowth = true;
    }

    const activeStop = hasStopButton();
    const activeThink = hasActiveThinkingOrLoading();
    const isGenerating = activeStop || activeThink || streamingText;

    if (isGenerating) {
      triggerWorking(lastPrompt);
    } else if (currentState === "working") {
      const requiredQuietTicks = hasSeenOutputGrowth ? 5 : 25;
      stableTicks += 1;
      if (stableTicks >= requiredQuietTicks) {
        workingSince = 0;
        if (!hasSeenOutputGrowth) {
          currentState = "idle";
          sendReport("idle", { heartbeatOnly: true });
          return;
        }
        const rich = buildRichSnapshot();
        lastReportedReplySig = rich.sig;
        const nextStatus = rich.needsDecision || document.hidden ? "waiting" : "done";
        currentState = nextStatus;
        sendReport(nextStatus, {
          stage: rich.stage,
          detail: rich.detail,
          prev_result: rich.prev_result,
          choices: rich.choices,
          msg:
            rich.needsDecision && rich.choices.length
              ? `喵~ 跑完一轮啦，有 ${rich.choices.length} 项等你挑（点我看详情）🐾`
              : "",
        });
      }
    } else if (now - lastHeartbeatAt > 25000) {
      lastHeartbeatAt = now;
      const rich = buildRichSnapshot();
      if (rich.detail && rich.sig !== lastReportedReplySig && currentState !== "idle") {
        lastReportedReplySig = rich.sig;
        sendReport(rich.needsDecision ? "waiting" : currentState, {
          stage: rich.stage,
          detail: rich.detail,
          prev_result: rich.prev_result,
          choices: rich.choices,
        });
      } else {
        sendReport(currentState, { heartbeatOnly: true });
      }
    }
  }, 1200);
})();
