"""Manage local dots-bridge server, OpenAI connector, HTTPS tunnel, and bridge.toml."""

from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
import sys
import threading
import time
import tomllib
from collections import deque
from collections.abc import Callable
from dataclasses import dataclass
from pathlib import Path
from typing import Any

from dots_bridge.config import Settings, write_config

URL_PATTERN = re.compile(r"https://[A-Za-z0-9.-]+\.(?:ngrok-free\.app|ngrok\.app|ngrok\.io|trycloudflare\.com)")


def redact_secrets(text: str, secrets_list: list[str]) -> str:
    result = text
    for secret in secrets_list:
        if secret and len(secret) >= 6:
            result = result.replace(secret, "***REDACTED***")
    result = re.sub(r"(?i)Bearer\s+[A-Za-z0-9._~+/=-]{8,}", "Bearer ***REDACTED***", result)
    return result


@dataclass
class ManagedProcess:
    name: str
    proc: subprocess.Popen[str]
    started_at: float


class BridgeProcessManager:
    """Supervises dots-bridge serve, connector openai, and ngrok/cloudflared tunnel."""

    def __init__(
        self,
        config_path: Path,
        *,
        log_callback: Callable[[str, str, str], None] | None = None,
    ) -> None:
        self.config_path = Path(config_path).expanduser().resolve()
        self._log_callback = log_callback
        self._lock = threading.RLock()
        self._bridge: ManagedProcess | None = None
        self._connector: ManagedProcess | None = None
        self._tunnel: ManagedProcess | None = None
        self._tunnel_provider: str | None = None
        self._detected_public_url: str | None = None
        self._logs: deque[dict[str, Any]] = deque(maxlen=1000)

    def _secrets(self) -> list[str]:
        if not self.config_path.exists():
            return []
        try:
            s = Settings.from_file(self.config_path)
            return [s.api_key, s.owner_key, s.storage_key]
        except Exception:
            return []

    def log(self, level: str, category: str, message: str) -> None:
        safe = redact_secrets(message, self._secrets())
        entry = {
            "timestamp": time.strftime("%H:%M:%S"),
            "level": level,
            "category": category,
            "message": safe,
        }
        with self._lock:
            self._logs.append(entry)
        if self._log_callback is not None:
            self._log_callback(level, category, safe)

    def get_logs(self) -> list[dict[str, Any]]:
        with self._lock:
            return list(self._logs)

    def ensure_config(self, public_base_url: str) -> Settings:
        if not self.config_path.exists():
            self.config_path.parent.mkdir(parents=True, exist_ok=True)
            write_config(self.config_path, public_base_url)
            self.log("INFO", "CONFIG", f"已生成私有配置文件 {self.config_path}")
        return Settings.from_file(self.config_path)

    def load_settings(self) -> Settings | None:
        if not self.config_path.exists():
            return None
        return Settings.from_file(self.config_path)

    def update_config_fields(self, updates: dict[str, Any]) -> Settings:
        if not self.config_path.exists():
            raise FileNotFoundError(f"配置文件不存在: {self.config_path}")
        with self.config_path.open("rb") as f:
            values = tomllib.load(f)
        values.update(updates)
        # Validate via upstream Settings before writing!
        validated = Settings.model_validate(values)
        dump = validated.model_dump(mode="json")
        if dump.get("redirect_uri") is None:
            dump["redirect_uri"] = ""
        # Preserve relative db_path if originally relative
        if "db_path" in values and isinstance(values["db_path"], str):
            dump["db_path"] = values["db_path"]
        content = (
            "# Keep this file private. Restart the server after changing settings.\n"
            "# Set redirect_uri to the exact callback shown by your plugin registration.\n\n"
            + "\n".join(f"{k} = {json.dumps(v, ensure_ascii=False)}" for k, v in dump.items())
            + "\n"
        )
        self.config_path.write_text(content, encoding="utf-8")
        try:
            os.chmod(self.config_path, 0o600)
        except OSError:
            pass
        self.log("INFO", "CONFIG", f"已更新配置项：{', '.join(updates.keys())}")
        return Settings.from_file(self.config_path)

    def _is_running(self, mp: ManagedProcess | None) -> bool:
        return mp is not None and mp.proc.poll() is None

    def _spawn(self, name: str, cmd: list[str], *, parse_tunnel_url: bool = False) -> ManagedProcess:
        creationflags = getattr(subprocess, "CREATE_NO_WINDOW", 0)
        proc = subprocess.Popen(
            cmd,
            cwd=str(self.config_path.parent),
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            bufsize=1,
            creationflags=creationflags,
        )
        mp = ManagedProcess(name=name, proc=proc, started_at=time.time())

        def reader() -> None:
            assert proc.stdout is not None
            for line in proc.stdout:
                text = line.strip()
                if not text:
                    continue
                if parse_tunnel_url:
                    match = URL_PATTERN.search(text)
                    if match:
                        self._detected_public_url = match.group(0)
                        self.log("INFO", "TUNNEL", f"检测到公网 HTTPS 地址: {self._detected_public_url}")
                self.log("INFO", name.upper(), text)

        threading.Thread(target=reader, daemon=True, name=f"log-{name}").start()
        return mp

    def _terminate(self, mp: ManagedProcess | None) -> None:
        if mp is None:
            return
        if mp.proc.poll() is None:
            mp.proc.terminate()
            try:
                mp.proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                mp.proc.kill()
                mp.proc.wait(timeout=3)

    def start_bridge(self) -> None:
        with self._lock:
            if self._is_running(self._bridge):
                self.log("INFO", "BRIDGE", "dots-bridge 已在运行")
                return
            if not self.config_path.exists():
                raise FileNotFoundError("请先初始化 bridge.toml 配置")
            cmd = [sys.executable, "-m", "dots_bridge", "serve", "--config", str(self.config_path)]
            self._bridge = self._spawn("bridge", cmd)
            self.log("INFO", "BRIDGE", "已启动 dots-bridge 服务")

    def stop_bridge(self) -> None:
        with self._lock:
            self._terminate(self._bridge)
            self._bridge = None
            self.log("INFO", "BRIDGE", "已停止 dots-bridge 服务")

    def start_connector(
        self,
        *,
        host: str = "127.0.0.1",
        port: int = 8766,
        channel: str = "default",
        reply_timeout: float = 600.0,
    ) -> None:
        with self._lock:
            if self._is_running(self._connector):
                self.log("INFO", "CONNECTOR", "OpenAI Connector 已在运行")
                return
            if not self.config_path.exists():
                raise FileNotFoundError("请先初始化 bridge.toml 配置")
            cmd = [
                sys.executable,
                "-m",
                "dots_bridge",
                "connector",
                "openai",
                "--config",
                str(self.config_path),
                "--host",
                host,
                "--port",
                str(port),
                "--channel",
                channel,
                "--reply-timeout",
                str(reply_timeout),
            ]
            self._connector = self._spawn("connector", cmd)
            self.log("INFO", "CONNECTOR", f"已启动 OpenAI Connector ({host}:{port})")

    def stop_connector(self) -> None:
        with self._lock:
            self._terminate(self._connector)
            self._connector = None
            self.log("INFO", "CONNECTOR", "已停止 OpenAI Connector")

    def start_tunnel(self, provider: str = "ngrok", custom_url: str | None = None) -> None:
        with self._lock:
            if self._is_running(self._tunnel):
                self.log("INFO", "TUNNEL", f"隧道 ({self._tunnel_provider}) 已在运行")
                return
            settings = self.load_settings()
            port = settings.port if settings else 8765
            target_url = custom_url or (settings.public_base_url if settings else "")

            if provider == "ngrok":
                binary = shutil.which("ngrok")
                if not binary:
                    raise FileNotFoundError("未找到 ngrok 可执行文件，请先安装 ngrok 并加入 PATH。")
                cmd = [binary, "http", str(port)]
                if target_url.startswith("https://"):
                    cmd.extend(["--url", target_url])
            elif provider == "cloudflared":
                binary = shutil.which("cloudflared")
                if not binary:
                    raise FileNotFoundError("未找到 cloudflared 可执行文件，请先安装 cloudflared。")
                cmd = [binary, "tunnel", "--url", f"http://127.0.0.1:{port}"]
            else:
                raise ValueError(f"不支持的隧道类型: {provider}")

            self._tunnel_provider = provider
            self._tunnel = self._spawn("tunnel", cmd, parse_tunnel_url=True)
            self.log("INFO", "TUNNEL", f"已启动 {provider} HTTPS 隧道 -> 本地端口 {port}")

    def stop_tunnel(self) -> None:
        with self._lock:
            self._terminate(self._tunnel)
            self._tunnel = None
            self._tunnel_provider = None
            self.log("INFO", "TUNNEL", "已停止 HTTPS 隧道")

    def stop_all(self) -> None:
        self.stop_tunnel()
        self.stop_connector()
        self.stop_bridge()

    def status_dict(self) -> dict[str, Any]:
        with self._lock:
            settings = None
            try:
                settings = self.load_settings()
            except Exception:
                pass
            bridge_host = settings.host if settings else "127.0.0.1"
            if bridge_host in {"0.0.0.0", "::", "[::]"}:
                bridge_host = "127.0.0.1"
            bridge_port = settings.port if settings else 8765
            return {
                "bridge_running": self._is_running(self._bridge),
                "bridge_url": f"http://{bridge_host}:{bridge_port}",
                "connector_running": self._is_running(self._connector),
                "connector_url": "http://127.0.0.1:8766",
                "tunnel_running": self._is_running(self._tunnel),
                "tunnel_provider": self._tunnel_provider,
                "public_base_url": self._detected_public_url
                or (settings.public_base_url if settings else ""),
                "redirect_uri": (settings.redirect_uri or "") if settings else "",
                "client_id": settings.client_id if settings else "dots-bridge",
                "config_path": str(self.config_path),
            }
