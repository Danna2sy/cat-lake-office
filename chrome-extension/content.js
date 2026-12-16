(() => {
  const host = location.hostname.toLowerCase();
  const isGemini = host.includes("gemini.google.com");
  const isDoubao = host.includes("doubao.com");
  if (!isGemini && !isDoubao) return;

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

  function hasStopButton() {
    const candidates = document.querySelectorAll(
      [
        'button',
        '[role="button"]',
        'mat-icon',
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

    // Check latest status chips / tool-call banners inside the conversation (Doubao deep thinking / multi-step projects)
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

  function readInputBoxText() {
    const active = document.activeElement;
    if (active && (active.tagName === "TEXTAREA" || active.isContentEditable)) {
      const v = active.tagName === "TEXTAREA" ? active.value : active.innerText;
      if (v && v.trim()) return v.trim();
    }
    const editors = document.querySelectorAll('textarea, [contenteditable="true"][role="textbox"], rich-textarea');
    for (const ed of editors) {
      const v = ed.tagName === "TEXTAREA" ? ed.value : ed.innerText;
      if (v && v.trim()) return v.trim();
    }
    return "";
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
        if (el.closest("nav, aside, header, footer, textarea, [contenteditable='true']")) return false;
        const t = (el.innerText || "").trim();
        return t.length >= 12;
      });
      if (els.length > 0) {
        // Deduplicate nested matches by keeping deepest/distinct texts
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
    const title = cleanTitle();
    const prompt = lastPrompt || title;
    try {
      chrome.runtime.sendMessage({
        type: "CAT_REPORT",
        payload: {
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

  // Track user typing so input box length changes don't look like AI streaming
  document.addEventListener(
    "input",
    () => {
      typingUntil = Date.now() + 2500;
    },
    true
  );

  // Instant trigger when user presses Enter to send a message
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

  // Periodic detector loop (every 1.2s)
  lastTextLen = getConversationTextLength();
  sendReport("idle", { heartbeatOnly: true });

  setInterval(() => {
    const now = Date.now();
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
      // Wait patiently: if output hasn't started yet (model thinking/searching), wait up to ~30s before relaxing to idle (NEVER fake done!)
      // If output already started, wait 5 quiet ticks (~6s) to avoid false done during multi-step pauses!
      const requiredQuietTicks = hasSeenOutputGrowth ? 5 : 25;
      stableTicks += 1;
      if (stableTicks >= requiredQuietTicks) {
        workingSince = 0;
        if (!hasSeenOutputGrowth) {
          // Never falsely report `done` when no reply actually appeared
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
          msg: rich.needsDecision && rich.choices.length
            ? `喵~ 跑完一轮啦，有 ${rich.choices.length} 项等你挑（点我看详情）🐾`
            : "",
        });
      }
    } else if (now - lastHeartbeatAt > 25000) {
      lastHeartbeatAt = now;
      // Also passively sync if a new completed reply appeared while tab was backgrounded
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
