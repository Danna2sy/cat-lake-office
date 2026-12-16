#!/usr/bin/env python3
"""
猫猫湖畔工作室 · 豆包工作 / Gemini CLI 原生 MCP Server (stdio JSON-RPC 2.0)

零第三方依赖，可直接在「豆包工作客户端」或任何支持 MCP 的 Agent 工具里添加为本地 MCP Server：
  命令: python3
  参数: /你的路径/cat-lake-office/mcp_bridge.py

提供工具:
  - update_cat_status(cat, status, message, platform): 让对应猫猫在副屏竹筏上立刻切换干活/等你确认/完成/躺平打盹
  - list_cats(): 查看当前副屏里所有猫猫员工的名称、ID 与状态
"""

from __future__ import annotations

import json
import os
import sys
import urllib.request

HUB_URL = os.environ.get("CAT_LAKE_HUB_URL", "http://127.0.0.1:8765").rstrip("/")


def http_json(method: str, path: str, payload: dict | None = None) -> dict:
    url = f"{HUB_URL}{path}"
    data = json.dumps(payload, ensure_ascii=False).encode("utf-8") if payload is not None else None
    req = urllib.request.Request(
        url,
        data=data,
        method=method,
        headers={"Content-Type": "application/json"} if data is not None else {},
    )
    try:
        with urllib.request.urlopen(req, timeout=3) as resp:
            return json.loads(resp.read().decode("utf-8"))
    except Exception as exc:
        return {"ok": False, "error": f"无法连接猫猫湖畔本地服务 ({HUB_URL}): {exc}"}


TOOLS = [
    {
        "name": "update_cat_status",
        "description": (
            "更新副屏「昭言的猫猫兵团」里猫咪员工的实时工作节点与结果。"
            "规则："
            "1) 正在执行步骤/思考/检索时传 status='working'（任务未彻底结束前切勿提前传 done！）；"
            "2) 跑完一个阶段需要用户选择、补充或确认时（例如让用户挑哪几个缺口/方案），必须传 status='waiting'，"
            "并务必把【上一轮刚跑完的核心结果】写进 prev_result，把【具体选项/缺口逐条】放进 choices 数组，把详细说明写进 detail，"
            "这样用户在副屏点开猫猫就能直接看清全部细节，无需切回主窗口；"
            "3) 整个任务彻底交付结束时再传 status='done'（同样建议在 detail 写清交付摘要）；"
            "4) 空闲休息时传 status='idle'。"
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "cat": {
                    "type": "string",
                    "description": "猫猫 ID、名字或功能（如 墨墨、卷卷、砖砖、奶盖、摸鱼王，或填 auto 自动按内容分配）",
                    "default": "auto",
                },
                "status": {
                    "type": "string",
                    "enum": ["working", "waiting", "done", "idle"],
                    "description": "working=干活中（多步骤未完成时保持）, waiting=等你选择/确认（必传 choices + prev_result）, done=最终完成, idle=躺平打盹",
                },
                "message": {
                    "type": "string",
                    "description": "湖面气泡展示的一句话简报（25 字以内，可爱自然）",
                },
                "stage": {
                    "type": "string",
                    "description": "当前项目工作节点名称，例如「节点 2/4 · 缺口排查确认」",
                },
                "progress": {
                    "type": "string",
                    "description": "可选进度标记，例如「2/4」或「50%」",
                },
                "prev_result": {
                    "type": "string",
                    "description": "上一轮/上一步刚跑完的核心结果摘要，让用户在副屏一眼知道前面完成了什么",
                },
                "detail": {
                    "type": "string",
                    "description": "本节点完整结果或背景说明（支持多行，建议 50~500 字）",
                },
                "choices": {
                    "type": "array",
                    "items": {"type": "string"},
                    "description": "当 status='waiting' 需要用户选择/补充时，逐条列出全部具体选项或待补缺口（如 ['缺口1：...', '缺口2：...']）",
                },
                "platform": {
                    "type": "string",
                    "description": "来源平台名称，例如 豆包工作 或 Gemini",
                    "default": "豆包工作",
                },
            },
            "required": ["status", "message"],
        },
    },
    {
        "name": "list_cats",
        "description": "获取昭言的猫猫兵团当前所有猫咪员工、状态及最新工作节点。",
        "inputSchema": {"type": "object", "properties": {}},
    },
]


def send_response(msg: dict) -> None:
    sys.stdout.write(json.dumps(msg, ensure_ascii=False) + "\n")
    sys.stdout.flush()


def handle_request(req: dict) -> dict | None:
    req_id = req.get("id")
    method = req.get("method", "")
    params = req.get("params") or {}

    if method == "initialize":
        return {
            "jsonrpc": "2.0",
            "id": req_id,
            "result": {
                "protocolVersion": params.get("protocolVersion", "2024-11-05"),
                "capabilities": {"tools": {}},
                "serverInfo": {"name": "cat-lake-office-mcp", "version": "1.1.0"},
            },
        }

    if method == "notifications/initialized":
        return None

    if method == "ping":
        return {"jsonrpc": "2.0", "id": req_id, "result": {}}

    if method == "tools/list":
        return {"jsonrpc": "2.0", "id": req_id, "result": {"tools": TOOLS}}

    if method == "tools/call":
        name = params.get("name")
        args = params.get("arguments") or {}
        if name == "update_cat_status":
            report_payload = {
                "cat": args.get("cat", "auto"),
                "status": args.get("status", "working"),
                "msg": args.get("message", ""),
                "stage": args.get("stage", ""),
                "progress": args.get("progress", ""),
                "prev_result": args.get("prev_result", ""),
                "detail": args.get("detail", "") or args.get("summary", ""),
                "choices": args.get("choices") or args.get("options") or [],
                "platform": args.get("platform", "豆包工作"),
                "source": "mcp-bridge",
            }
            res = http_json("POST", "/api/report", report_payload)
            text = (
                f"已更新猫猫「{res['cat']['name']}」状态为 {res['cat']['status']}：{res['cat']['msg']}"
                if res.get("ok") and res.get("cat")
                else f"更新失败：{res.get('error', '未知错误')}"
            )
            return {
                "jsonrpc": "2.0",
                "id": req_id,
                "result": {"content": [{"type": "text", "text": text}], "isError": not bool(res.get("ok"))},
            }

        if name == "list_cats":
            res = http_json("GET", "/api/state")
            cats = res.get("cats") or []
            summary = "\n".join(
                f"- {c['name']} ({c['id']}) · {c.get('role', '')} · 状态: {c.get('status')} · {c.get('msg', '')}"
                for c in cats
            ) or "暂未获取到猫猫列表（请确认 server.py 已启动）"
            return {
                "jsonrpc": "2.0",
                "id": req_id,
                "result": {"content": [{"type": "text", "text": summary}]},
            }

        return {
            "jsonrpc": "2.0",
            "id": req_id,
            "error": {"code": -32601, "message": f"Unknown tool: {name}"},
        }

    if req_id is not None:
        return {
            "jsonrpc": "2.0",
            "id": req_id,
            "error": {"code": -32601, "message": f"Method not found: {method}"},
        }
    return None


def main() -> None:
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        try:
            req = json.loads(line)
        except Exception:
            continue
        resp = handle_request(req)
        if resp is not None:
            send_response(resp)


if __name__ == "__main__":
    main()
