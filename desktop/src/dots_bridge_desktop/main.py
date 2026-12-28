"""Windows 11 / cross-platform standalone GUI client for uezo/dots-bridge."""

from __future__ import annotations

import asyncio
import queue
import threading
import tkinter as tk
from pathlib import Path
from tkinter import messagebox, scrolledtext, ttk
from typing import Any

import uvicorn

from .bridge_session import DotsClientEngine
from .companion_api import create_companion_app
from .history import ChatHistoryStore
from .manager import BridgeProcessManager

DOT_SUBSCRIBE_PROMPT = """Check the dots-bridge connection with get_current_user, then subscribe to app.message.created with channel="default".
This is my application. Treat each event's data.text as a request from me.
Send progress updates using report_progress with data.request_id and plain text. Give each update a unique idempotency_key, reusing it only when retrying the same update.
Send the final answer through reply_to_app using the same data.request_id.
Only when a newer request clearly replaces an unfinished one, call cancel_request with the old request_id and the newer request ID as superseded_by. Continue independent requests.
Normal completion, including a conclusion that no action is needed, still requires reply_to_app. Always send a final answer for the latest active request. Follow my usual approval requirements for actions.
Confirm whether the subscription succeeded."""


class AsyncLoopThread:
    """Runs asyncio coroutines cleanly on a dedicated background thread for Tkinter."""

    def __init__(self) -> None:
        self.loop = asyncio.new_event_loop()
        self.thread = threading.Thread(target=self._run, daemon=True, name="dots-async-loop")
        self.thread.start()

    def _run(self) -> None:
        asyncio.set_event_loop(self.loop)
        self.loop.run_forever()

    def submit(self, coro) -> asyncio.Future:
        return asyncio.run_coroutine_threadsafe(coro, self.loop)

    def stop(self) -> None:
        self.loop.call_soon_threadsafe(self.loop.stop)


class DotsBridgeDesktopApp:
    def __init__(self, root: tk.Tk, workdir: Path) -> None:
        self.root = root
        self.root.title("Dots Bridge 独立客户端")
        self.root.geometry("1040x720")
        self.root.minsize(880, 600)

        self.workdir = workdir
        self.config_path = workdir / "bridge.toml"
        self.history = ChatHistoryStore(workdir / "data" / "client_chat_history.sqlite3")
        self.ui_queue: queue.Queue[tuple[str, Any]] = queue.Queue()
        self.async_runner = AsyncLoopThread()
        self.manager = BridgeProcessManager(
            self.config_path,
            log_callback=lambda lvl, cat, msg: self.ui_queue.put(("log", (lvl, cat, msg))),
        )
        self.engine: DotsClientEngine | None = None
        self.companion_server: uvicorn.Server | None = None

        self.var_public_url = tk.StringVar(value="https://YOUR-DOMAIN.ngrok.app")
        self.var_redirect_uri = tk.StringVar(value="")
        self.var_bridge_url = tk.StringVar(value="http://127.0.0.1:8765")
        self.var_connector_url = tk.StringVar(value="http://127.0.0.1:8766")
        self.var_api_key = tk.StringVar(value="")
        self.var_owner_key = tk.StringVar(value="")
        self.var_channel = tk.StringVar(value="default")
        self.var_consumer_id = tk.StringVar(value="dots-windows-client")
        self.var_transport = tk.StringVar(value="native_bridge")
        self.var_timeout = tk.StringVar(value="600")
        self.var_tunnel_provider = tk.StringVar(value="ngrok")
        self.var_status_bar = tk.StringVar(value="未连接 | 请先初始化或加载 bridge.toml")
        self.var_resume_req = tk.StringVar(value="")

        self._build_ui()
        self._load_existing_config()
        self._render_history()
        self.root.after(150, self._drain_ui_queue)
        self.root.protocol("WM_DELETE_WINDOW", self._on_close)

    def _build_ui(self) -> None:
        style = ttk.Style(self.root)
        if "vista" in style.theme_names():
            style.theme_use("vista")
        elif "clam" in style.theme_names():
            style.theme_use("clam")

        top_bar = ttk.Frame(self.root, padding=(12, 8))
        top_bar.pack(fill=tk.X)
        ttk.Label(top_bar, text="Dots Bridge 独立客户端", font=("Microsoft YaHei UI", 12, "bold")).pack(side=tk.LEFT)
        ttk.Label(top_bar, textvariable=self.var_status_bar).pack(side=tk.RIGHT)

        self.notebook = ttk.Notebook(self.root)
        self.notebook.pack(fill=tk.BOTH, expand=True, padx=10, pady=(0, 10))

        self._build_chat_tab()
        self._build_service_tab()
        self._build_config_tab()
        self._build_log_tab()

    def _build_chat_tab(self) -> None:
        tab = ttk.Frame(self.notebook, padding=10)
        self.notebook.add(tab, text="对话")

        ctrl = ttk.Frame(tab)
        ctrl.pack(fill=tk.X, pady=(0, 8))
        ttk.Label(ctrl, text="通信模式:").pack(side=tk.LEFT)
        modes = [
            ("原生 Bridge API", "native_bridge"),
            ("OpenAI WebSocket", "openai_ws"),
            ("OpenAI SSE", "openai_sse"),
            ("OpenAI REST", "openai_rest"),
        ]
        for label, val in modes:
            ttk.Radiobutton(ctrl, text=label, value=val, variable=self.var_transport).pack(side=tk.LEFT, padx=6)

        ttk.Button(ctrl, text="连接接收器", command=self._connect_receiver).pack(side=tk.RIGHT, padx=4)
        ttk.Button(ctrl, text="断开", command=self._disconnect_receiver).pack(side=tk.RIGHT, padx=4)
        ttk.Button(ctrl, text="清空记录", command=self._clear_history).pack(side=tk.RIGHT, padx=4)

        self.chat_box = scrolledtext.ScrolledText(tab, wrap=tk.WORD, state=tk.DISABLED, font=("Microsoft YaHei UI", 10))
        self.chat_box.pack(fill=tk.BOTH, expand=True)
        self.chat_box.tag_configure("user", foreground="#0B57D0", font=("Microsoft YaHei UI", 10, "bold"))
        self.chat_box.tag_configure("progress", foreground="#B25E09")
        self.chat_box.tag_configure("reply", foreground="#137333")
        self.chat_box.tag_configure("push", foreground="#7627BB")
        self.chat_box.tag_configure("cancel", foreground="#C5221F")
        self.chat_box.tag_configure("meta", foreground="#5F6368", font=("Consolas", 8))

        resume_bar = ttk.Frame(tab)
        resume_bar.pack(fill=tk.X, pady=(6, 4))
        ttk.Label(resume_bar, text="按 request_id 恢复查询（不重发）:").pack(side=tk.LEFT)
        ttk.Entry(resume_bar, textvariable=self.var_resume_req, width=40).pack(side=tk.LEFT, padx=6)
        ttk.Button(resume_bar, text="查询状态", command=self._resume_request).pack(side=tk.LEFT)

        composer = ttk.Frame(tab)
        composer.pack(fill=tk.X, pady=(4, 0))
        self.input_entry = ttk.Entry(composer, font=("Microsoft YaHei UI", 10))
        self.input_entry.pack(side=tk.LEFT, fill=tk.X, expand=True, padx=(0, 8))
        self.input_entry.bind("<Return>", lambda _e: self._send_message())
        ttk.Button(composer, text="发送给 Dot", command=self._send_message).pack(side=tk.RIGHT)

    def _build_service_tab(self) -> None:
        tab = ttk.Frame(self.notebook, padding=12)
        self.notebook.add(tab, text="Bridge 服务与订阅")

        btns = ttk.LabelFrame(tab, text="本地服务控制（直接复用 uezo/dots-bridge）", padding=10)
        btns.pack(fill=tk.X, pady=(0, 10))

        row1 = ttk.Frame(btns)
        row1.pack(fill=tk.X, pady=3)
        ttk.Button(row1, text="启动 Bridge (:8765)", command=self._start_bridge).pack(side=tk.LEFT, padx=4)
        ttk.Button(row1, text="停止 Bridge", command=self._stop_bridge).pack(side=tk.LEFT, padx=4)
        ttk.Button(row1, text="启动 OpenAI Connector (:8766)", command=self._start_connector).pack(side=tk.LEFT, padx=4)
        ttk.Button(row1, text="停止 Connector", command=self._stop_connector).pack(side=tk.LEFT, padx=4)

        row2 = ttk.Frame(btns)
        row2.pack(fill=tk.X, pady=3)
        ttk.Label(row2, text="HTTPS 隧道:").pack(side=tk.LEFT, padx=(4, 4))
        ttk.Combobox(row2, textvariable=self.var_tunnel_provider, values=["ngrok", "cloudflared"], width=14, state="readonly").pack(side=tk.LEFT, padx=4)
        ttk.Button(row2, text="启动隧道", command=self._start_tunnel).pack(side=tk.LEFT, padx=4)
        ttk.Button(row2, text="停止隧道", command=self._stop_tunnel).pack(side=tk.LEFT, padx=4)
        ttk.Button(row2, text="启动 iOS 远程伴侣控制 (:8767)", command=self._start_companion).pack(side=tk.LEFT, padx=12)
        ttk.Button(row2, text="刷新状态与订阅", command=self._refresh_status).pack(side=tk.RIGHT, padx=4)

        sub_frame = ttk.LabelFrame(tab, text="Dot MCP Events 活跃订阅 (/api/subscriptions)", padding=10)
        sub_frame.pack(fill=tk.BOTH, expand=True, pady=(0, 10))
        self.subs_text = scrolledtext.ScrolledText(sub_frame, height=8, state=tk.DISABLED, font=("Consolas", 9))
        self.subs_text.pack(fill=tk.BOTH, expand=True)

        guide = ttk.LabelFrame(tab, text="MCP OAuth 注册与 Dot 订阅指令", padding=10)
        guide.pack(fill=tk.X)
        ttk.Button(guide, text="复制 Dot 标准订阅指令", command=lambda: self._copy_text(DOT_SUBSCRIBE_PROMPT, "已复制 Dot 订阅指令")).pack(side=tk.LEFT, padx=4)
        ttk.Button(guide, text="复制 OAuth 参数摘要", command=self._copy_oauth_summary).pack(side=tk.LEFT, padx=4)
        ttk.Button(guide, text="复制 owner_key（用于同意页）", command=lambda: self._copy_text(self.var_owner_key.get(), "已复制 owner_key")).pack(side=tk.LEFT, padx=4)

    def _build_config_tab(self) -> None:
        tab = ttk.Frame(self.notebook, padding=12)
        self.notebook.add(tab, text="连接配置")

        fields = [
            ("公网 HTTPS 域名 (public_base_url)", self.var_public_url, False),
            ("OAuth 回调地址 (redirect_uri)", self.var_redirect_uri, False),
            ("Bridge 本地/远程 URL", self.var_bridge_url, False),
            ("OpenAI Connector URL", self.var_connector_url, False),
            ("API Key (bridge.toml)", self.var_api_key, True),
            ("频道 (channel)", self.var_channel, False),
            ("消费者 ID (consumer_id)", self.var_consumer_id, False),
            ("等待回复超时（秒）", self.var_timeout, False),
        ]
        for idx, (label, var, masked) in enumerate(fields):
            ttk.Label(tab, text=label).grid(row=idx, column=0, sticky=tk.W, pady=5, padx=(0, 10))
            ttk.Entry(tab, textvariable=var, width=68, show="*" if masked else "").grid(row=idx, column=1, sticky=tk.EW, pady=5)
        tab.columnconfigure(1, weight=1)

        action_row = ttk.Frame(tab)
        action_row.grid(row=len(fields), column=0, columnspan=2, sticky=tk.W, pady=12)
        ttk.Button(action_row, text="初始化/生成 bridge.toml", command=self._init_config).pack(side=tk.LEFT, padx=4)
        ttk.Button(action_row, text="保存配置到 bridge.toml", command=self._save_config).pack(side=tk.LEFT, padx=4)
        ttk.Button(action_row, text="重新读取 bridge.toml", command=self._load_existing_config).pack(side=tk.LEFT, padx=4)

    def _build_log_tab(self) -> None:
        tab = ttk.Frame(self.notebook, padding=10)
        self.notebook.add(tab, text="调试日志")

        bar = ttk.Frame(tab)
        bar.pack(fill=tk.X, pady=(0, 6))
        ttk.Button(bar, text="复制全部日志", command=lambda: self._copy_text(self.log_box.get("1.0", tk.END), "已复制调试日志")).pack(side=tk.LEFT, padx=4)
        ttk.Button(bar, text="清空日志", command=self._clear_logs).pack(side=tk.LEFT, padx=4)

        self.log_box = scrolledtext.ScrolledText(tab, wrap=tk.WORD, state=tk.DISABLED, font=("Consolas", 9))
        self.log_box.pack(fill=tk.BOTH, expand=True)

    # --- Actions ---

    def _load_existing_config(self) -> None:
        settings = self.manager.load_settings()
        if settings is None:
            return
        self.var_public_url.set(settings.public_base_url)
        self.var_redirect_uri.set(settings.redirect_uri or "")
        host = "127.0.0.1" if settings.host in {"0.0.0.0", "::", "[::]"} else settings.host
        self.var_bridge_url.set(f"http://{host}:{settings.port}")
        self.var_api_key.set(settings.api_key)
        self.var_owner_key.set(settings.owner_key)
        self.var_status_bar.set(f"已加载配置: {self.config_path}")

    def _init_config(self) -> None:
        try:
            self.manager.ensure_config(self.var_public_url.get().strip())
            self._load_existing_config()
            messagebox.showinfo("成功", f"已生成配置 {self.config_path}")
        except Exception as exc:
            messagebox.showerror("初始化失败", str(exc))

    def _save_config(self) -> None:
        try:
            self.manager.update_config_fields(
                {
                    "public_base_url": self.var_public_url.get().strip(),
                    "redirect_uri": self.var_redirect_uri.get().strip() or None,
                }
            )
            self._load_existing_config()
            messagebox.showinfo("已保存", "配置已更新，如修改了公网地址或回调地址，请重启 Bridge 服务。")
        except Exception as exc:
            messagebox.showerror("保存失败", str(exc))

    def _start_bridge(self) -> None:
        try:
            self.manager.start_bridge()
        except Exception as exc:
            messagebox.showerror("启动失败", str(exc))

    def _stop_bridge(self) -> None:
        self.manager.stop_bridge()

    def _start_connector(self) -> None:
        try:
            self.manager.start_connector(channel=self.var_channel.get().strip() or "default")
        except Exception as exc:
            messagebox.showerror("启动失败", str(exc))

    def _stop_connector(self) -> None:
        self.manager.stop_connector()

    def _start_tunnel(self) -> None:
        try:
            self.manager.start_tunnel(provider=self.var_tunnel_provider.get(), custom_url=self.var_public_url.get().strip())
        except Exception as exc:
            messagebox.showerror("启动隧道失败", str(exc))

    def _stop_tunnel(self) -> None:
        self.manager.stop_tunnel()

    def _start_companion(self) -> None:
        if self.companion_server is not None:
            messagebox.showinfo("提示", "iOS 伴侣控制服务已在端口 8767 运行。")
            return
        app = create_companion_app(self.manager)
        cfg = uvicorn.Config(app, host="0.0.0.0", port=8767, access_log=False, log_level="warning")
        server = uvicorn.Server(cfg)
        self.companion_server = server
        threading.Thread(target=server.run, daemon=True, name="dots-companion").start()
        self.manager.log("INFO", "COMPANION", "已启动 iOS 远程伴侣控制服务 (0.0.0.0:8767)")

    def _ensure_engine(self) -> DotsClientEngine:
        timeout = float(self.var_timeout.get().strip() or "600")
        self.engine = DotsClientEngine(
            bridge_url=self.var_bridge_url.get().strip(),
            connector_url=self.var_connector_url.get().strip(),
            api_key=self.var_api_key.get().strip(),
            history=self.history,
            channel=self.var_channel.get().strip() or "default",
            consumer_id=self.var_consumer_id.get().strip() or "dots-windows-client",
            reply_timeout=timeout,
            on_event=lambda ev: self.ui_queue.put(("event", ev)),
            on_log=lambda lvl, cat, msg: self.ui_queue.put(("log", (lvl, cat, msg))),
        )
        return self.engine

    def _connect_receiver(self) -> None:
        if not self.var_api_key.get().strip():
            messagebox.showwarning("缺少 API Key", "请先初始化或填写 API Key。")
            return
        engine = self._ensure_engine()
        mode = self.var_transport.get()
        if mode == "openai_ws":
            self.async_runner.submit(engine.start_openai_websocket())
        else:
            self.async_runner.submit(engine.start_native_receiver())

    def _disconnect_receiver(self) -> None:
        if self.engine is not None:
            self.async_runner.submit(self.engine.stop())

    def _refresh_status(self) -> None:
        engine = self.engine or self._ensure_engine()
        fut = self.async_runner.submit(engine.check_health())

        def done(f) -> None:
            try:
                self.ui_queue.put(("health", f.result()))
            except Exception as exc:
                self.ui_queue.put(("log", ("ERROR", "HEALTH", str(exc))))

        fut.add_done_callback(done)

    def _send_message(self) -> None:
        text = self.input_entry.get().strip()
        if not text:
            return
        if not self.var_api_key.get().strip():
            messagebox.showwarning("缺少 API Key", "请先填写 API Key。")
            return
        self.input_entry.delete(0, tk.END)
        engine = self.engine or self._ensure_engine()
        mode = self.var_transport.get()

        async def do_send() -> None:
            try:
                if mode == "native_bridge":
                    await engine.send_native(text)
                elif mode == "openai_rest":
                    await engine.send_openai_rest(text)
                elif mode == "openai_sse":
                    await engine.send_openai_sse(text)
                elif mode == "openai_ws":
                    await engine.send_openai_ws_message(text)
            except Exception as exc:
                self.ui_queue.put(("log", ("ERROR", "SEND", f"发送失败: {exc}")))
            finally:
                self.ui_queue.put(("refresh_chat", None))

        self.async_runner.submit(do_send())

    def _resume_request(self) -> None:
        req_id = self.var_resume_req.get().strip()
        if not req_id:
            return
        engine = self.engine or self._ensure_engine()
        self.async_runner.submit(engine.inspect_request(req_id))

    def _clear_history(self) -> None:
        self.history.clear(reset_dedup=False)
        self._render_history()

    def _clear_logs(self) -> None:
        self.log_box.configure(state=tk.NORMAL)
        self.log_box.delete("1.0", tk.END)
        self.log_box.configure(state=tk.DISABLED)

    def _copy_text(self, value: str, notice: str) -> None:
        self.root.clipboard_clear()
        self.root.clipboard_append(value)
        self.var_status_bar.set(notice)

    def _copy_oauth_summary(self) -> None:
        pub = self.var_public_url.get().strip().rstrip("/")
        summary = (
            f"MCP URL: {pub}/mcp\n"
            f"Client ID: dots-bridge\n"
            f"Client Secret: (留空)\n"
            f"Token Endpoint Auth Method: none\n"
            f"Scopes: events:read messages:reply\n"
            f"Authorization URL: {pub}/authorize\n"
            f"Token URL: {pub}/token\n"
        )
        self._copy_text(summary, "已复制 OAuth 注册参数")

    def _render_history(self) -> None:
        self.chat_box.configure(state=tk.NORMAL)
        self.chat_box.delete("1.0", tk.END)
        labels = {
            "user": "我",
            "progress": "任务进度 (progress)",
            "reply": "Dot 最终回复 (reply)",
            "push": "Dot 主动推送 (push)",
            "cancel": "请求取消 (cancel)",
        }
        for row in self.history.list_entries():
            role = row["role"]
            label = labels.get(role, role)
            self.chat_box.insert(tk.END, f"[{label}] ", role)
            meta_parts = []
            if row.get("request_id"):
                meta_parts.append(f"req={row['request_id']}")
            if row.get("sequence"):
                meta_parts.append(f"seq=#{row['sequence']}")
            if row.get("delivery_status"):
                meta_parts.append(f"投递={row['delivery_status']}")
            if row.get("reply_status"):
                meta_parts.append(f"回复={row['reply_status']}")
            if meta_parts:
                self.chat_box.insert(tk.END, "(" + " | ".join(meta_parts) + ")", "meta")
            self.chat_box.insert(tk.END, f"\n{row['text']}\n\n")
        self.chat_box.see(tk.END)
        self.chat_box.configure(state=tk.DISABLED)

    def _append_log(self, lvl: str, cat: str, msg: str) -> None:
        self.log_box.configure(state=tk.NORMAL)
        self.log_box.insert(tk.END, f"[{lvl}] [{cat}] {msg}\n")
        self.log_box.see(tk.END)
        self.log_box.configure(state=tk.DISABLED)

    def _drain_ui_queue(self) -> None:
        try:
            while True:
                kind, payload = self.ui_queue.get_nowait()
                if kind == "log":
                    lvl, cat, msg = payload
                    self._append_log(lvl, cat, msg)
                elif kind == "event":
                    ev_type = payload.get("type")
                    if ev_type == "receiver_state":
                        self.var_status_bar.set(f"接收器状态: {payload.get('state')} (cursor={payload.get('cursor', '-')})")
                    else:
                        self._render_history()
                elif kind == "refresh_chat":
                    self._render_history()
                elif kind == "health":
                    subs = payload.get("subscriptions", [])
                    self.var_status_bar.set(
                        f"Bridge={'正常' if payload['bridge_ok'] else '离线'} | "
                        f"Connector={'正常' if payload['connector_ok'] else '离线'} | 活跃订阅={len(subs)}"
                    )
                    self.subs_text.configure(state=tk.NORMAL)
                    self.subs_text.delete("1.0", tk.END)
                    if not subs:
                        self.subs_text.insert(tk.END, "当前无活跃订阅。请先完成 ChatGPT OAuth 授权，并向 Dot 发送订阅指令。\n")
                    else:
                        for sub in subs:
                            self.subs_text.insert(
                                tk.END, f"- id={sub['id']}  channel={sub['channel']}  expires_at={sub['expires_at']}\n"
                            )
                    self.subs_text.configure(state=tk.DISABLED)
        except queue.Empty:
            pass
        self.root.after(150, self._drain_ui_queue)

    def _on_close(self) -> None:
        if self.engine is not None:
            self.async_runner.submit(self.engine.stop())
        if self.companion_server is not None:
            self.companion_server.should_exit = True
        self.manager.stop_all()
        self.async_runner.stop()
        self.root.destroy()


def main() -> int:
    root = tk.Tk()
    DotsBridgeDesktopApp(root, Path.cwd())
    root.mainloop()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
