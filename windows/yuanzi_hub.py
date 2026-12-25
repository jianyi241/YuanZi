"""
原字 · Windows 控制中心与多端同步服务（YuanZiHub）
适配小狼毫（Weasel）+ 雾凇拼音（rime_ice）+ Cloudflare R2 多端词库同步。
核心功能（HTTP 控制中心 / R2 SigV4 / 词库检索 / 配置编辑 / 备份导入导出 / 定时同步）
100% 仅依赖 Python 标准库；在 Windows 下若安装 pystray + Pillow 则自动启用系统托盘图标。

用法：
  python windows/yuanzi_hub.py
  python windows/yuanzi_hub.py --port 28460 --no-tray --no-browser
"""

from __future__ import annotations

import argparse
import datetime
import hashlib
import hmac
import io
import json
import os
import platform
import re
import shutil
import socket
import sqlite3
import struct
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.request
import webbrowser
import xml.etree.ElementTree as ET
import zipfile
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any
from urllib.parse import parse_qs, quote, unquote, urlparse

DEFAULT_PORT = 28460
YZA1_MAGIC = 0x31415A59  # "YZA1"
BACKUP_WHITELIST = [
    "custom_phrase.txt",
    "weasel.custom.yaml",
    "default.custom.yaml",
    "rime_ice.custom.yaml",
    "word-days.sqlite3",
    "rime_ice.userdb",
    "ice_preferences.userdb",
]
EDITABLE_CONFIGS = {
    "weasel.custom.yaml",
    "squirrel.custom.yaml",
    "default.custom.yaml",
    "rime_ice.custom.yaml",
}


def get_resource_root() -> Path:
    if getattr(sys, "frozen", False) and hasattr(sys, "_MEIPASS"):
        return Path(sys._MEIPASS)  # type: ignore[attr-defined]
    return Path(__file__).resolve().parents[1]


def default_rime_dir() -> Path:
    if platform.system() == "Windows":
        appdata = os.environ.get("APPDATA", str(Path.home() / "AppData" / "Roaming"))
        return Path(appdata) / "Rime"
    return Path.home() / "Library" / "Rime"


def sanitize_device_id(raw: str) -> str:
    cleaned = raw.strip().lower().replace(" ", "-")
    cleaned = "".join(c for c in cleaned if c.isascii() and (c.isalnum() or c in "-_."))
    return cleaned[:48] if cleaned else "win-pc"


def format_bytes(n: int) -> str:
    if n < 1024:
        return f"{n} B"
    if n < 1024 * 1024:
        return f"{n / 1024:.1f} KB"
    if n < 1024 * 1024 * 1024:
        return f"{n / (1024 * 1024):.1f} MB"
    return f"{n / (1024 * 1024 * 1024):.2f} GB"


def dir_stats(path: Path) -> tuple[int, int]:
    if not path.exists():
        return (0, 0)
    if path.is_file():
        return (path.stat().st_size, 1)
    total, count = 0, 0
    for root, _, files in os.walk(path):
        for fn in files:
            fp = Path(root) / fn
            try:
                if not fp.is_symlink():
                    total += fp.stat().st_size
                    count += 1
            except OSError:
                pass
    return (total, count)


def find_weasel_dir() -> Path | None:
    if platform.system() != "Windows":
        return None
    for env_key in ("ProgramFiles(x86)", "ProgramFiles"):
        base = os.environ.get(env_key, "")
        if not base:
            continue
        rime_root = Path(base) / "Rime"
        if not rime_root.exists():
            continue
        candidates = sorted(rime_root.glob("weasel-*"), reverse=True)
        for cand in candidates:
            if (cand / "WeaselDeployer.exe").exists():
                return cand
    return None


def deploy_weasel() -> bool:
    wdir = find_weasel_dir()
    if not wdir:
        return False
    deployer = wdir / "WeaselDeployer.exe"
    try:
        subprocess.Popen([str(deployer), "/deploy"], creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0))
        return True
    except Exception:
        return False


def reveal_in_file_manager(path: Path) -> bool:
    try:
        sys_name = platform.system()
        if sys_name == "Windows":
            if path.exists():
                subprocess.Popen(["explorer", "/select,", str(path)])
            else:
                subprocess.Popen(["explorer", str(path.parent)])
            return True
        if sys_name == "Darwin":
            if path.exists():
                subprocess.Popen(["open", "-R", str(path)])
            else:
                subprocess.Popen(["open", str(path.parent)])
            return True
    except Exception:
        pass
    return False


def copy_to_clipboard(text: str) -> bool:
    try:
        sys_name = platform.system()
        if sys_name == "Windows":
            p = subprocess.Popen(
                ["clip"],
                stdin=subprocess.PIPE,
                creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0),
            )
            p.communicate(text.encode("utf-16-le"))
            return p.returncode == 0
        if sys_name == "Darwin":
            p = subprocess.Popen(["pbcopy"], stdin=subprocess.PIPE)
            p.communicate(text.encode("utf-8"))
            return p.returncode == 0
    except Exception:
        pass
    return False


def get_startup_enabled() -> bool:
    if platform.system() != "Windows":
        return False
    try:
        import winreg

        with winreg.OpenKey(
            winreg.HKEY_CURRENT_USER,
            r"Software\Microsoft\Windows\CurrentVersion\Run",
            0,
            winreg.KEY_READ,
        ) as key:
            val, _ = winreg.QueryValueEx(key, "YuanZiHub")
            return bool(val)
    except Exception:
        return False


def set_startup_enabled(enabled: bool) -> bool:
    if platform.system() != "Windows":
        return False
    try:
        import winreg

        with winreg.OpenKey(
            winreg.HKEY_CURRENT_USER,
            r"Software\Microsoft\Windows\CurrentVersion\Run",
            0,
            winreg.KEY_SET_VALUE,
        ) as key:
            if enabled:
                if getattr(sys, "frozen", False):
                    cmd = f'"{sys.executable}" --no-browser'
                else:
                    cmd = f'"{sys.executable}" "{Path(__file__).resolve()}" --no-browser'
                winreg.SetValueEx(key, "YuanZiHub", 0, winreg.REG_SZ, cmd)
            else:
                try:
                    winreg.DeleteValue(key, "YuanZiHub")
                except FileNotFoundError:
                    pass
        return True
    except Exception:
        return False


def merge_custom_phrases(texts: list[str]) -> str:
    order: list[str] = []
    best: dict[str, tuple[str, str, int]] = {}
    for text in texts:
        for line in text.splitlines():
            trimmed = line.strip()
            if not trimmed or trimmed.startswith("#"):
                continue
            parts = line.split("\t")
            if len(parts) < 2:
                continue
            word = parts[0].strip()
            code = parts[1].strip()
            wt_str = parts[2].strip() if len(parts) >= 3 else "100"
            weight = int(wt_str) if wt_str.isdigit() else 100
            if not word or not code:
                continue
            key = f"{word}\t{code}"
            if key in best:
                if weight > best[key][2]:
                    best[key] = (word, code, weight)
            else:
                order.append(key)
                best[key] = (word, code, weight)
    lines = ["# Rime table - 原字多端合并自定义短语词库", "# 格式：字词<Tab>拼音<Tab>权重"]
    for key in order:
        w, c, wt = best[key]
        lines.append(f"{w}\t{c}\t{wt}")
    return "\n".join(lines) + "\n"


class YuanZiHubState:
    def __init__(self, rime_dir: Path, skins_dir: Path | None = None, port: int = DEFAULT_PORT):
        self.rime_dir = rime_dir
        self.rime_dir.mkdir(parents=True, exist_ok=True)
        self.resource_root = get_resource_root()
        self.skins_dir = skins_dir or self._detect_skins_dir()
        self.port = port
        self.config_file = self.rime_dir / "yuanzi_win_state.json"
        self.skin_file = self.rime_dir / "yuanzi_skin.json"
        self._lock = threading.RLock()
        self._stop_event = threading.Event()
        self._state = self._load_state()

    def _detect_skins_dir(self) -> Path:
        candidates = [
            self.rime_dir / "skins",
            self.resource_root / "data" / "skins",
            self.resource_root / "skins",
        ]
        for c in candidates:
            if c.exists() and c.is_dir():
                return c
        return self.rime_dir / "skins"

    def _load_state(self) -> dict[str, Any]:
        default_dev = sanitize_device_id("win-" + socket.gethostname())
        data: dict[str, Any] = {
            "r2": {
                "endpoint": "",
                "bucket": "",
                "accessKey": "",
                "secretKey": "",
                "deviceId": default_dev,
                "lastSyncTs": 0.0,
                "lastSyncTime": "从未同步",
                "lastSyncStatus": "尚未同步",
            },
            "sync": {
                "autoSyncHours": 24,
                "lastSyncTs": 0.0,
                "lastSyncTime": "从未同步",
                "lastSyncStatus": "尚未同步",
            },
            "skin": {
                "selectedSkinID": "columbina_01",
                "randomSkinEnabled": False,
                "interactiveMoodEnabled": True,
            },
        }
        # Migrate legacy yuanzi_r2_win.json if present
        legacy = self.rime_dir / "yuanzi_r2_win.json"
        if not self.config_file.exists() and legacy.exists():
            try:
                old = json.loads(legacy.read_text("utf-8"))
                for k in ("endpoint", "bucket", "accessKey", "secretKey", "deviceId", "lastSyncTime", "lastSyncStatus"):
                    if k in old:
                        data["r2"][k] = old[k]
                if "autoSyncHours" in old:
                    data["sync"]["autoSyncHours"] = int(old["autoSyncHours"])
            except Exception:
                pass
        if self.config_file.exists():
            try:
                loaded = json.loads(self.config_file.read_text("utf-8"))
                for section in ("r2", "sync", "skin"):
                    if isinstance(loaded.get(section), dict):
                        data[section].update(loaded[section])
            except Exception:
                pass
        data["r2"]["deviceId"] = sanitize_device_id(data["r2"].get("deviceId", default_dev))
        return data

    def save_state(self) -> None:
        with self._lock:
            self.rime_dir.mkdir(parents=True, exist_ok=True)
            self.config_file.write_text(json.dumps(self._state, ensure_ascii=False, indent=2), "utf-8")
            # Write clean skin selection file for Phase 2 Weasel Direct2D renderer
            self.skin_file.write_text(json.dumps(self._state["skin"], ensure_ascii=False, indent=2), "utf-8")

    # ---- Web Hub HTML ----
    def load_web_hub_html(self) -> bytes | None:
        candidates = [
            self.rime_dir / "web_hub.html",
            self.resource_root / "web_hub.html",
            self.resource_root / "resources" / "web_hub.html",
        ]
        for p in candidates:
            if p.exists():
                return p.read_bytes()
        return None

    # ---- Cloudflare R2 (S3 SigV4) ----
    def r2_is_configured(self) -> bool:
        r2 = self._state["r2"]
        return bool(r2.get("endpoint") and r2.get("bucket") and r2.get("accessKey") and r2.get("secretKey"))

    def r2_request(
        self,
        method: str,
        key: str = "",
        query: list[tuple[str, str]] | None = None,
        body: bytes = b"",
        content_type: str | None = None,
    ) -> tuple[int, bytes]:
        r2 = self._state["r2"]
        base = r2["endpoint"].strip().rstrip("/")
        parsed = urlparse(base)
        if not parsed.scheme or not parsed.netloc:
            raise ValueError("Endpoint URL 格式无效")
        host = parsed.netloc
        bucket = quote(r2["bucket"].strip().strip("/"), safe="")
        clean_key = ("/" + quote(key, safe="/")) if key else ""
        canonical_uri = f"/{bucket}{clean_key}"
        q_items = sorted((quote(k, safe=""), quote(v, safe="")) for k, v in (query or []))
        canonical_query = "&".join(f"{k}={v}" for k, v in q_items)
        url = base + canonical_uri + (f"?{canonical_query}" if canonical_query else "")

        now = datetime.datetime.now(datetime.timezone.utc)
        amz_date = now.strftime("%Y%m%dT%H%M%SZ")
        date_stamp = now.strftime("%Y%m%d")
        payload_hash = hashlib.sha256(body).hexdigest()

        headers: list[tuple[str, str]] = [
            ("host", host),
            ("x-amz-content-sha256", payload_hash),
            ("x-amz-date", amz_date),
        ]
        if content_type:
            headers.append(("content-type", content_type))
        headers.sort(key=lambda x: x[0])

        canonical_headers = "".join(f"{k}:{v}\n" for k, v in headers)
        signed_headers = ";".join(k for k, _ in headers)
        canonical_request = "\n".join([method, canonical_uri, canonical_query, canonical_headers, signed_headers, payload_hash])
        scope = f"{date_stamp}/auto/s3/aws4_request"
        string_to_sign = "\n".join(
            ["AWS4-HMAC-SHA256", amz_date, scope, hashlib.sha256(canonical_request.encode("utf-8")).hexdigest()]
        )

        def sign(k: bytes, msg: str) -> bytes:
            return hmac.new(k, msg.encode("utf-8"), hashlib.sha256).digest()

        k_date = sign(("AWS4" + r2["secretKey"]).encode("utf-8"), date_stamp)
        k_region = sign(k_date, "auto")
        k_service = sign(k_region, "s3")
        k_signing = sign(k_service, "aws4_request")
        sig = hmac.new(k_signing, string_to_sign.encode("utf-8"), hashlib.sha256).hexdigest()
        auth = f"AWS4-HMAC-SHA256 Credential={r2['accessKey']}/{scope}, SignedHeaders={signed_headers}, Signature={sig}"

        req = urllib.request.Request(url, data=body if body else None, method=method)
        req.add_header("Host", host)
        req.add_header("x-amz-content-sha256", payload_hash)
        req.add_header("x-amz-date", amz_date)
        req.add_header("Authorization", auth)
        if content_type:
            req.add_header("Content-Type", content_type)
        try:
            with urllib.request.urlopen(req, timeout=30) as resp:
                return resp.status, resp.read()
        except urllib.error.HTTPError as e:
            err_body = e.read().decode("utf-8", errors="ignore")[:180]
            raise RuntimeError(f"R2 HTTP {e.code}: {err_body}") from e

    def r2_list(self, prefix: str = "yuanzi/") -> list[dict[str, Any]]:
        _, xml_bytes = self.r2_request("GET", query=[("list-type", "2"), ("prefix", prefix)])
        root = ET.fromstring(xml_bytes)
        ns = {"s3": "http://s3.amazonaws.com/doc/2006-03-01/"}
        out = []
        nodes = root.findall(".//s3:Contents", ns) or root.findall(".//Contents")
        for c in nodes:
            k = (c.findtext("s3:Key", "", ns) or c.findtext("Key", "")).strip()
            sz = int(c.findtext("s3:Size", "0", ns) or c.findtext("Size", "0"))
            lm = (c.findtext("s3:LastModified", "", ns) or c.findtext("LastModified", "")).strip()
            if k:
                out.append({"key": k, "size": sz, "sizeText": format_bytes(sz), "lastModified": lm})
        return out

    def build_backup_zip_bytes(self) -> bytes:
        buf = io.BytesIO()
        with zipfile.ZipFile(buf, "w", zipfile.ZIP_DEFLATED) as zf:
            for name in BACKUP_WHITELIST:
                src = self.rime_dir / name
                if not src.exists():
                    continue
                if src.is_file():
                    zf.write(src, arcname=name)
                elif src.is_dir():
                    for root, _, files in os.walk(src):
                        for fn in files:
                            fp = Path(root) / fn
                            rel = fp.relative_to(self.rime_dir)
                            zf.write(fp, arcname=str(rel).replace("\\", "/"))
        return buf.getvalue()

    def restore_backup_zip_bytes(self, data: bytes, deploy_after: bool = True) -> int:
        restored = 0
        with zipfile.ZipFile(io.BytesIO(data), "r") as zf:
            names = zf.namelist()
            for allowed in BACKUP_WHITELIST:
                matched = [n for n in names if n == allowed or n.startswith(allowed + "/")]
                if not matched:
                    continue
                dst = self.rime_dir / allowed
                if dst.is_dir():
                    shutil.rmtree(dst, ignore_errors=True)
                for member in matched:
                    if member.endswith("/"):
                        continue
                    target = (self.rime_dir / member).resolve()
                    if not str(target).startswith(str(self.rime_dir.resolve())):
                        continue
                    target.parent.mkdir(parents=True, exist_ok=True)
                    with zf.open(member, "r") as src_f, open(target, "wb") as out_f:
                        shutil.copyfileobj(src_f, out_f)
                restored += 1
        if restored > 0 and deploy_after:
            deploy_weasel()
        return restored

    def perform_r2_push(self) -> dict[str, Any]:
        if not self.r2_is_configured():
            return {"ok": False, "error": "请先填写并保存 Cloudflare R2 配置"}
        try:
            dev_id = sanitize_device_id(self._state["r2"]["deviceId"])
            dev_prefix = f"yuanzi/devices/{dev_id}"
            zip_bytes = self.build_backup_zip_bytes()
            self.r2_request("PUT", f"{dev_prefix}/backup.zip", body=zip_bytes, content_type="application/zip")
            self.r2_request("PUT", "yuanzi/backup-windows.zip", body=zip_bytes, content_type="application/zip")

            phrase_path = self.rime_dir / "custom_phrase.txt"
            local_phrase = phrase_path.read_text("utf-8") if phrase_path.exists() else ""
            if local_phrase:
                self.r2_request(
                    "PUT",
                    f"{dev_prefix}/custom_phrase.txt",
                    body=local_phrase.encode("utf-8"),
                    content_type="text/plain; charset=utf-8",
                )

            texts = [local_phrase] if local_phrase else []
            try:
                _, remote_shared = self.r2_request("GET", "yuanzi/custom_phrase.txt")
                texts.append(remote_shared.decode("utf-8"))
            except Exception:
                pass
            for obj in self.r2_list("yuanzi/devices/"):
                if obj["key"].endswith("/custom_phrase.txt") and obj["key"] != f"{dev_prefix}/custom_phrase.txt":
                    try:
                        _, d = self.r2_request("GET", obj["key"])
                        texts.append(d.decode("utf-8"))
                    except Exception:
                        pass
            if texts:
                merged = merge_custom_phrases(texts)
                self.r2_request(
                    "PUT",
                    "yuanzi/custom_phrase.txt",
                    body=merged.encode("utf-8"),
                    content_type="text/plain; charset=utf-8",
                )
                if merged != local_phrase:
                    phrase_path.write_text(merged, "utf-8")
                    deploy_weasel()

            now = datetime.datetime.now()
            manifest = json.dumps(
                {
                    "app": "原字",
                    "platform": "Windows",
                    "deviceId": dev_id,
                    "updatedAt": now.astimezone(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
                    "backupZipBytes": len(zip_bytes),
                },
                ensure_ascii=False,
                indent=2,
            ).encode("utf-8")
            self.r2_request("PUT", f"{dev_prefix}/manifest.json", body=manifest, content_type="application/json")

            files = self.r2_list("yuanzi/")
            time_str = now.strftime("%Y-%m-%d %H:%M:%S")
            status = f"已多端同步至 R2（设备 {dev_id}，共 {len(files)} 个云端文件）"
            with self._lock:
                self._state["r2"]["lastSyncTs"] = time.time()
                self._state["r2"]["lastSyncTime"] = time_str
                self._state["r2"]["lastSyncStatus"] = status
                self.save_state()
            return {"ok": True, "status": status, "lastSyncTime": time_str, "files": files}
        except Exception as e:
            with self._lock:
                self._state["r2"]["lastSyncStatus"] = f"上传失败：{e}"
                self.save_state()
            return {"ok": False, "error": str(e)}

    def perform_r2_pull(self) -> dict[str, Any]:
        if not self.r2_is_configured():
            return {"ok": False, "error": "请先填写并保存 Cloudflare R2 配置"}
        try:
            dev_id = sanitize_device_id(self._state["r2"]["deviceId"])
            restored = 0
            for key in ("yuanzi/backup-windows.zip", f"yuanzi/devices/{dev_id}/backup.zip"):
                try:
                    _, zip_bytes = self.r2_request("GET", key)
                    restored = self.restore_backup_zip_bytes(zip_bytes, deploy_after=False)
                    break
                except Exception:
                    continue

            phrase_path = self.rime_dir / "custom_phrase.txt"
            try:
                _, remote_shared = self.r2_request("GET", "yuanzi/custom_phrase.txt")
                remote_str = remote_shared.decode("utf-8")
                if remote_str.strip():
                    local_str = phrase_path.read_text("utf-8") if phrase_path.exists() else ""
                    merged = merge_custom_phrases([local_str, remote_str])
                    phrase_path.write_text(merged, "utf-8")
                    restored = max(restored, 1)
            except Exception:
                pass

            if restored == 0:
                return {"ok": False, "error": "云端暂未找到 Windows 备份或共享短语文件"}

            deploy_weasel()
            time_str = datetime.datetime.now().strftime("%Y-%m-%d %H:%M:%S")
            status = f"已从 R2 拉取并恢复 {restored} 项数据（含多端短语合并）"
            with self._lock:
                self._state["r2"]["lastSyncTs"] = time.time()
                self._state["r2"]["lastSyncTime"] = time_str
                self._state["r2"]["lastSyncStatus"] = status
                self.save_state()
            return {"ok": True, "restored": restored, "status": status, "lastSyncTime": time_str}
        except Exception as e:
            return {"ok": False, "error": str(e)}

    # ---- OneDrive / Local Sync ----
    def local_sync_dir(self) -> tuple[Path, bool]:
        for env_k in ("OneDrive", "OneDriveConsumer", "OneDriveCommercial"):
            val = os.environ.get(env_k, "")
            if val and Path(val).exists():
                return (Path(val) / "YuanziSync", True)
        return (self.rime_dir / "sync" / "YuanziSync", False)

    def perform_local_sync(self) -> dict[str, Any]:
        target, is_cloud = self.local_sync_dir()
        try:
            target.mkdir(parents=True, exist_ok=True)
            copied = 0
            for name in BACKUP_WHITELIST:
                src = self.rime_dir / name
                if not src.exists():
                    continue
                dst = target / name
                if dst.is_dir():
                    shutil.rmtree(dst, ignore_errors=True)
                elif dst.exists():
                    dst.unlink()
                if src.is_dir():
                    shutil.copytree(src, dst)
                else:
                    shutil.copy2(src, dst)
                copied += 1
            time_str = datetime.datetime.now().strftime("%Y-%m-%d %H:%M:%S")
            status = f"已同步 {copied} 项数据至 {'OneDrive 云盘' if is_cloud else '本地同步目录'}"
            with self._lock:
                self._state["sync"]["lastSyncTs"] = time.time()
                self._state["sync"]["lastSyncTime"] = time_str
                self._state["sync"]["lastSyncStatus"] = status
                self.save_state()
            return {"ok": True, "status": status, "lastSyncTime": time_str, "syncDir": str(target)}
        except Exception as e:
            return {"ok": False, "error": str(e)}

    def restore_local_sync(self) -> dict[str, Any]:
        target, _ = self.local_sync_dir()
        if not target.exists():
            return {"ok": False, "error": "同步目录中尚未找到备份数据"}
        try:
            restored = 0
            for name in BACKUP_WHITELIST:
                src = target / name
                if not src.exists():
                    continue
                dst = self.rime_dir / name
                if dst.is_dir():
                    shutil.rmtree(dst, ignore_errors=True)
                elif dst.exists():
                    dst.unlink()
                if src.is_dir():
                    shutil.copytree(src, dst)
                else:
                    shutil.copy2(src, dst)
                restored += 1
            deploy_weasel()
            return {"ok": True, "restored": restored}
        except Exception as e:
            return {"ok": False, "error": str(e)}

    # ---- Background Auto-Sync Scheduler ----
    def start_auto_sync_thread(self) -> None:
        def loop() -> None:
            # Wait 60s after launch before first check
            if self._stop_event.wait(60):
                return
            while not self._stop_event.is_set():
                hours = int(self._state["sync"].get("autoSyncHours", 0) or 0)
                if hours > 0:
                    interval = hours * 3600
                    last_ts = float(self._state["sync"].get("lastSyncTs", 0.0) or 0.0)
                    if time.time() - last_ts >= interval * 0.9:
                        self.perform_local_sync()
                        if self.r2_is_configured():
                            self.perform_r2_push()
                if self._stop_event.wait(300):
                    break

        t = threading.Thread(target=loop, name="YuanZiAutoSync", daemon=True)
        t.start()

    def stop(self) -> None:
        self._stop_event.set()

    # ---- Skins (YZA1 Reader) ----
    @staticmethod
    def series_title(prefix: str) -> str:
        return {"columbina": "哥伦比娅", "firefly": "流萤", "qingxiao": "清宵", "furina": "芙宁娜"}.get(prefix, "其他皮肤")

    @staticmethod
    def series_accent(prefix: str) -> str:
        return {"firefly": "#386E5E", "qingxiao": "#214570", "furina": "#334282"}.get(prefix, "#654569")

    @staticmethod
    def read_yza_meta(path: Path) -> dict[str, int] | None:
        try:
            with open(path, "rb") as f:
                hdr = f.read(28)
            if len(hdr) != 28:
                return None
            magic, w, h, cols, count, delay_ms, poster_len = struct.unpack("<7I", hdr)
            if magic != YZA1_MAGIC or cols < 1 or count < 1:
                return None
            rows = max(1, (count + cols - 1) // cols)
            return {
                "frameW": w,
                "frameH": h,
                "cols": cols,
                "rows": rows,
                "count": count,
                "delayMs": max(16, delay_ms),
                "posterLen": poster_len,
            }
        except Exception:
            return None

    def list_skins(self) -> list[dict[str, Any]]:
        if not self.skins_dir.exists():
            return []
        items = []
        for d in sorted(self.skins_dir.iterdir(), key=lambda p: p.name):
            if not d.is_dir() or d.name == "firefly_00":
                continue
            mf = d / "skin.json"
            if not mf.exists():
                continue
            try:
                manifest = json.loads(mf.read_text("utf-8"))
            except Exception:
                continue
            prefix = d.name.split("_")[0]
            title = self.series_title(prefix)
            name = manifest.get("name", d.name)
            short = name[len(title) + 3 :] if name.startswith(title + " · ") else name
            entry: dict[str, Any] = {
                "id": d.name,
                "name": name,
                "shortName": short,
                "series": prefix,
                "seriesTitle": title,
                "accent": self.series_accent(prefix),
            }
            spec = manifest.get("horizontal") or manifest.get("vertical") or {}
            overlays = spec.get("overlays") or []
            actor_img = next((o["image"] for o in overlays if "actor" in o.get("image", "") or "character" in o.get("image", "")), None)
            if actor_img:
                stem = Path(actor_img).stem + "@2x.yza"
                yza = d / stem
                if yza.exists():
                    meta = self.read_yza_meta(yza)
                    if meta:
                        entry.update({k: meta[k] for k in ("frameW", "frameH", "cols", "rows", "count", "delayMs")})
            items.append(entry)
        return items

    def get_skin_binary(self, skin_id: str, poster_only: bool) -> tuple[str, bytes] | None:
        d = self.skins_dir / Path(skin_id).name
        mf = d / "skin.json"
        if not mf.exists():
            return None
        manifest = json.loads(mf.read_text("utf-8"))
        spec = manifest.get("horizontal") or manifest.get("vertical") or {}
        overlays = spec.get("overlays") or []
        actor_img = next((o["image"] for o in overlays if "actor" in o.get("image", "") or "character" in o.get("image", "")), None)
        if not actor_img:
            return None
        yza = d / (Path(actor_img).stem + "@2x.yza")
        if yza.exists():
            raw = yza.read_bytes()
            if len(raw) >= 28:
                magic, _, _, _, _, _, poster_len = struct.unpack("<7I", raw[:28])
                if magic == YZA1_MAGIC and 28 + poster_len <= len(raw):
                    return ("image/webp", raw[28 : 28 + poster_len] if poster_only else raw[28 + poster_len :])
        for cand in (d / (Path(actor_img).stem + "@2x" + Path(actor_img).suffix), d / actor_img):
            if cand.exists():
                return ("image/png", cand.read_bytes())
        return None

    def get_skin_asset(self, skin_id: str, filename: str) -> tuple[str, bytes] | None:
        d = self.skins_dir / Path(skin_id).name
        safe = Path(filename).name
        stem = Path(safe).stem
        ext = Path(safe).suffix
        yza = d / f"{stem}@2x.yza"
        if yza.exists():
            raw = yza.read_bytes()
            if len(raw) >= 28:
                magic, _, _, _, _, _, poster_len = struct.unpack("<7I", raw[:28])
                if magic == YZA1_MAGIC and 28 + poster_len < len(raw):
                    return ("image/webp", raw[28 + poster_len :])
        for cand in (d / f"{stem}@2x{ext}", d / safe):
            if cand.exists():
                return ("image/png", cand.read_bytes())
        return None

    def get_skin_layout(self, skin_id: str) -> dict[str, Any]:
        d = self.skins_dir / Path(skin_id).name
        mf = d / "skin.json"
        if not mf.exists():
            return {"ok": False}
        manifest = json.loads(mf.read_text("utf-8"))
        spec = manifest.get("horizontal") or manifest.get("vertical")
        if not spec:
            return {"ok": False}
        prefix = d.name.split("_")[0]
        pm = spec.get("pinyinMargin", {})
        cm = spec.get("candidateMargin", {})
        left_in = max(0.0, float(pm.get("left", 0)), float(cm.get("left", 0)))
        right_in = max(0.0, float(pm.get("right", 0)), float(cm.get("right", 0)))
        bottom_in = max(0.0, float(cm.get("bottom", 0)))
        if prefix == "firefly":
            top_in = 79.5
        elif prefix == "furina":
            top_in = 105.0
        else:
            top_in = max(0.0, float(pm.get("top", 0)) + 17.5)

        min_w = max(float(spec.get("stretchLeft", 0)) + float(spec.get("stretchRight", 0)) + 16, float(spec.get("imageWidth", 300)) * 0.55)
        min_h = max(float(spec.get("imageHeight", 100)), float(spec.get("stretchTop", 0)) + float(spec.get("stretchBottom", 0)) + 4)
        panel_w = max(min_w, 250.0 + left_in + right_in + 18.0)
        panel_h = max(min_h, 22.5 + top_in + bottom_in)

        b_top = top_in - 14.0
        b_bot = bottom_in
        b_left = max(8.0, left_in - 16.0)
        b_right = max(16.0, right_in - 110.0) if right_in > 120 else 21.5
        bx, by = b_left + 1.0, b_top + 1.0
        bw, bh = max(24.0, panel_w - b_left - b_right - 2.0), max(24.0, panel_h - b_top - b_bot - 2.0)
        br = min(22.0, min(bw, bh) * 0.36)

        overlays_out = []
        for o in spec.get("overlays", []):
            w, h = float(o["width"]), float(o["height"])
            la, ra = int(o.get("leftAnchor", 0)), int(o.get("rightAnchor", 0))
            ta, ba = int(o.get("topAnchor", 0)), int(o.get("bottomAnchor", 0))
            l, r, t, b = float(o.get("left", 0)), float(o.get("right", 0)), float(o.get("top", 0)), float(o.get("bottom", 0))
            x = (panel_w - r - w) if (ra == 2 or (la == 0 and ra > 0 and l == 0)) else (((panel_w - w) / 2 + l - r) if la == 3 else l)
            y = (panel_h - b - h) if (ba == 2 or (ta == 0 and ba > 0)) else (((panel_h - h) / 2 + t - b) if ta == 3 else t)
            if ta == 1 and "singing_notes" in o["image"]:
                y += 11.5
            if prefix == "firefly" and ta == 1:
                y += 17.0
            yza = d / (Path(o["image"]).stem + "@2x.yza")
            meta = self.read_yza_meta(yza) if yza.exists() else None
            overlays_out.append(
                {
                    "image": o["image"],
                    "x": x,
                    "y": y,
                    "w": w,
                    "h": h,
                    "isAtlas": bool(meta),
                    "frameW": meta["frameW"] if meta else int(w * 2),
                    "frameH": meta["frameH"] if meta else int(h * 2),
                    "cols": meta["cols"] if meta else 1,
                    "count": meta["count"] if meta else 1,
                    "delayMs": meta["delayMs"] if meta else 42,
                }
            )
        return {
            "ok": True,
            "id": d.name,
            "name": manifest.get("name", d.name),
            "accent": self.series_accent(prefix),
            "panelW": panel_w,
            "panelH": panel_h,
            "bubble": {"x": bx, "y": by, "w": bw, "h": bh, "r": br},
            "text": {"x": left_in, "y": top_in, "midY": top_in + 11.25},
            "overlays": overlays_out,
            "sideNotes": [],
        }

    # ---- Dicts ----
    def find_cn_dicts_dir(self) -> Path:
        candidates = [
            self.rime_dir / "cn_dicts",
            self.resource_root / "data" / "rime_ice" / "cn_dicts",
        ]
        wdir = find_weasel_dir()
        if wdir:
            candidates.append(wdir / "data" / "cn_dicts")
        for c in candidates:
            if c.exists() and c.is_dir():
                return c
        return self.rime_dir / "cn_dicts"

    # ---- Words & SQLite ----
    def read_words(self, days: int) -> dict[str, Any]:
        db_path = self.rime_dir / "word-days.sqlite3"
        daily_map: dict[int, int] = {}
        counts: dict[str, int] = {}
        today_ord = datetime.date.today().toordinal()
        if db_path.exists():
            try:
                conn = sqlite3.connect(str(db_path))
                cur = conn.cursor()
                cur.execute("SELECT day, word, n FROM daily WHERE day BETWEEN ? AND ?", (today_ord - days + 1, today_ord))
                for day, word, n in cur.fetchall():
                    daily_map[int(day)] = daily_map.get(int(day), 0) + int(n)
                    counts[str(word)] = counts.get(str(word), 0) + int(n)
                conn.close()
            except Exception:
                pass
        daily_series = []
        today = datetime.date.today()
        for offset in range(-(days - 1), 1):
            d = today + datetime.timedelta(days=offset)
            daily_series.append(
                {
                    "label": d.strftime("%m-%d"),
                    "date": d.strftime("%Y-%m-%d"),
                    "count": daily_map.get(d.toordinal(), 0),
                }
            )
        top_counts = sorted(counts.items(), key=lambda x: (-x[1], x[0]))[:150]
        return {
            "days": days,
            "recordingEnabled": not (self.rime_dir / ".disable-word-days").exists(),
            "totalCommits": sum(daily_map.values()),
            "uniqueWords": len(counts),
            "activeDays": sum(1 for v in daily_map.values() if v > 0),
            "totalWeightsCount": 0,
            "daily": daily_series,
            "topCounts": [{"word": w, "count": c} for w, c in top_counts],
            "weights": [],
            "weightBuckets": [
                {"label": lbl, "count": 0} for lbl in ("0–1", "1–2", "2–4", "4–6", "6–9", "9–12+")
            ],
            "tones": [],
            "warning": "Windows 伴侣模式：个人词库同步、短语编辑与配置管理已就绪（实时权重曲线将在 Phase 2 小狼毫内核接入）。",
        }


def make_handler(hub: YuanZiHubState):
    class HubHandler(BaseHTTPRequestHandler):
        def log_message(self, format: str, *args: Any) -> None:
            return

        def _send(self, code: int, ctype: str, data: bytes, cache: str = "no-store", extra_headers: dict[str, str] | None = None) -> None:
            self.send_response(code)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(data)))
            self.send_header("Cache-Control", cache)
            self.send_header("Access-Control-Allow-Origin", "*")
            self.send_header("Access-Control-Allow-Methods", "GET, POST, OPTIONS")
            self.send_header("Access-Control-Allow-Headers", "Content-Type")
            if extra_headers:
                for k, v in extra_headers.items():
                    self.send_header(k, v)
            self.end_headers()
            self.wfile.write(data)

        def _json(self, obj: Any) -> None:
            self._send(200, "application/json; charset=utf-8", json.dumps(obj, ensure_ascii=False).encode("utf-8"))

        def _read_body(self) -> bytes:
            length = max(0, int(self.headers.get("Content-Length", "0") or 0))
            if length > 25_000_000:
                return b""
            return self.rfile.read(length) if length > 0 else b""

        def do_OPTIONS(self) -> None:
            self._send(204, "text/plain", b"")

        def do_GET(self) -> None:
            parsed = urlparse(self.path)
            path = parsed.path
            qs = parse_qs(parsed.query)

            if path in ("/", "/index.html"):
                html = hub.load_web_hub_html()
                if html is not None:
                    self._send(200, "text/html; charset=utf-8", html)
                else:
                    self._send(500, "text/plain; charset=utf-8", b"web_hub.html missing")
                return

            if path == "/api/words":
                days = max(7, min(90, int((qs.get("days") or ["30"])[0])))
                self._json(hub.read_words(days))
                return

            if path == "/api/skins":
                skins = hub.list_skins()
                sk = hub._state["skin"]
                self._json(
                    {
                        "selectedSkinID": sk.get("selectedSkinID") or (skins[0]["id"] if skins else ""),
                        "randomSkinEnabled": bool(sk.get("randomSkinEnabled", False)),
                        "interactiveMoodEnabled": bool(sk.get("interactiveMoodEnabled", True)),
                        "skins": skins,
                    }
                )
                return

            if path.startswith("/api/skin/poster/"):
                sid = unquote(path[len("/api/skin/poster/") :])
                res = hub.get_skin_binary(sid, poster_only=True)
                if res:
                    self._send(200, res[0], res[1], cache="public, max-age=3600")
                else:
                    self._send(404, "text/plain", b"")
                return

            if path.startswith("/api/skin/atlas/"):
                sid = unquote(path[len("/api/skin/atlas/") :])
                res = hub.get_skin_binary(sid, poster_only=False)
                if res:
                    self._send(200, res[0], res[1], cache="public, max-age=3600")
                else:
                    self._send(404, "text/plain", b"")
                return

            if path.startswith("/api/skin/layout/"):
                sid = unquote(path[len("/api/skin/layout/") :])
                self._json(hub.get_skin_layout(sid))
                return

            if path.startswith("/api/skin/asset/"):
                rest = path[len("/api/skin/asset/") :]
                if "/" in rest:
                    sid, fn = rest.split("/", 1)
                    res = hub.get_skin_asset(unquote(sid), unquote(fn))
                    if res:
                        self._send(200, res[0], res[1], cache="public, max-age=3600")
                        return
                self._send(404, "text/plain", b"")
                return

            if path == "/api/storage":
                dicts_dir = hub.find_cn_dicts_dir()
                defs = [
                    ("用户词库与偏好", "个人权重与联想库", "记录常用拼音选词权重与上下文联想（LevelDB）。", hub.rime_dir / "ice_preferences.userdb"),
                    ("用户词库与偏好", "雾凇拼音用户词库", "Rime 引擎动态学习的个人词频与自造词库。", hub.rime_dir / "rime_ice.userdb"),
                    ("用户词库与偏好", "自定义短语表", "手写固定短语与快捷词条（多端 R2 自动无冲突合并）。", hub.rime_dir / "custom_phrase.txt"),
                    ("基础字库与模型", "雾凇基础字库与词库", "8105 常用字表、基础词库与扩展词典（cn_dicts）。", dicts_dir),
                    ("基础字库与模型", "八股文整句语言模型", "中文 N-gram 语言模型，决定整句流畅度与常用词排序。", hub.rime_dir / "zh-hans-t-essay-bgw.gram"),
                    ("外观与配置", "动态皮肤资源目录", "全部 68 套角色皮肤 YZA1 雪碧图资源。", hub.skins_dir),
                    ("外观与配置", "用户配置根目录", "weasel.custom.yaml、default.custom.yaml 等个人配置根目录。", hub.rime_dir),
                    ("外观与配置", "Rime 编译缓存目录", "小狼毫部署后生成的二进制词典索引。", hub.rime_dir / "build"),
                ]
                items = []
                for cat, title, desc, p in defs:
                    exists = p.exists()
                    sz, cnt = dir_stats(p) if exists else (0, 0)
                    items.append(
                        {
                            "category": cat,
                            "title": title,
                            "desc": desc,
                            "path": str(p),
                            "exists": exists,
                            "sizeBytes": sz,
                            "sizeText": format_bytes(sz) if exists else "尚未生成",
                            "fileCount": cnt,
                        }
                    )
                self._json({"items": items})
                return

            if path == "/api/phrases":
                fp = hub.rime_dir / "custom_phrase.txt"
                raw = fp.read_text("utf-8") if fp.exists() else "# Rime table - 原字自定义短语词库\n# 格式：字词<Tab>拼音<Tab>权重\n"
                entries = []
                for line in raw.splitlines():
                    t = line.strip()
                    if not t or t.startswith("#"):
                        continue
                    parts = line.split("\t")
                    if len(parts) >= 2:
                        entries.append({"word": parts[0], "code": parts[1], "weight": parts[2] if len(parts) >= 3 else "100"})
                self._json({"path": str(fp), "raw": raw, "entries": entries})
                return

            if path == "/api/dicts":
                dicts_dir = hub.find_cn_dicts_dir()
                titles = {
                    "8105.dict.yaml": "8105 通用规范汉字表",
                    "base.dict.yaml": "雾凇基础词库 (base)",
                    "ext.dict.yaml": "雾凇扩展词库 (ext)",
                    "others.dict.yaml": "其他补充词库 (others)",
                }
                items = []
                if dicts_dir.exists():
                    for f in sorted(dicts_dir.glob("*.dict.yaml")):
                        items.append(
                            {
                                "file": f.name,
                                "title": titles.get(f.name, f.name),
                                "sizeText": format_bytes(f.stat().st_size),
                                "path": str(f),
                            }
                        )
                self._json({"items": items})
                return

            if path == "/api/dict/search":
                fname = Path((qs.get("file") or ["8105.dict.yaml"])[0]).name
                q = ((qs.get("q") or [""])[0]).strip().lower()
                page = max(1, int((qs.get("page") or ["1"])[0]))
                limit = max(20, min(200, int((qs.get("limit") or ["80"])[0])))
                if not fname.endswith(".dict.yaml"):
                    self._json({"ok": False, "error": "invalid dict file"})
                    return
                fpath = hub.find_cn_dicts_dir() / fname
                if not fpath.exists():
                    self._json({"ok": False, "error": "cannot read dict"})
                    return
                skip = (page - 1) * limit
                matched = 0
                results = []
                in_body = False
                with open(fpath, "r", encoding="utf-8", errors="ignore") as f:
                    for raw_line in f:
                        line = raw_line.rstrip("\r\n")
                        if not in_body:
                            if line == "...":
                                in_body = True
                            continue
                        if not line or line.startswith("#"):
                            continue
                        if q and q not in line.lower():
                            continue
                        if matched >= skip and len(results) < limit:
                            parts = line.split("\t")
                            results.append(
                                {
                                    "word": parts[0] if len(parts) > 0 else line,
                                    "code": parts[1] if len(parts) > 1 else "",
                                    "weight": parts[2] if len(parts) > 2 else "",
                                }
                            )
                        matched += 1
                self._json({"ok": True, "file": fname, "query": q, "page": page, "limit": limit, "total": matched, "items": results})
                return

            if path == "/api/config":
                req_name = Path((qs.get("name") or ["weasel.custom.yaml"])[0]).name
                if req_name == "squirrel.custom.yaml":
                    req_name = "weasel.custom.yaml"
                if req_name not in EDITABLE_CONFIGS:
                    self._json({"ok": False, "error": "config not editable"})
                    return
                fp = hub.rime_dir / req_name
                content = fp.read_text("utf-8") if fp.exists() else ""
                self._json({"ok": True, "name": req_name, "path": str(fp), "content": content})
                return

            if path == "/api/prefs":
                wz = (hub.rime_dir / "weasel.custom.yaml").read_text("utf-8") if (hub.rime_dir / "weasel.custom.yaml").exists() else ""
                df = (hub.rime_dir / "default.custom.yaml").read_text("utf-8") if (hub.rime_dir / "default.custom.yaml").exists() else ""
                ice = (hub.rime_dir / "rime_ice.custom.yaml").read_text("utf-8") if (hub.rime_dir / "rime_ice.custom.yaml").exists() else ""
                page_size = 9 if ('"menu/page_size": 9' in df or "menu/page_size: 9" in df) else (7 if ('"menu/page_size": 7' in df or "menu/page_size: 7" in df) else 5)
                switch_key = "clear" if ('Caps_Lock": clear' in df or "Caps_Lock: clear" in df) else ("commit_text" if ('Caps_Lock": commit_text' in df or "Caps_Lock: commit_text" in df) else "commit_code")
                self._json(
                    {
                        "userDir": str(hub.rime_dir),
                        "inlinePreedit": "style/inline_preedit: false" not in wz,
                        "candidateLayout": "stacked" if "style/horizontal: false" in wz else "linear",
                        "devAppsChinese": "code.exe/ascii_mode: false" in wz or "WindowsTerminal.exe/ascii_mode: false" in wz,
                        "pageSize": page_size,
                        "switchKeyBehavior": switch_key,
                        "primarySchema": "rime_ice",
                        "iceRankEnabled": (not ice) or ("lua_filter@*ice_rank" in ice),
                        "emojiEnabled": (not ice) or ("simplifier@emoji" in ice),
                        "traditionalizeEnabled": (not ice) or ("simplifier@traditionalize" in ice),
                    }
                )
                return

            if path == "/api/diagnostics":
                temp_dir = Path(os.environ.get("TEMP", "/tmp"))
                issues = []
                status = "ok"
                for level, fname in (("error", "rime.weasel.ERROR"), ("warn", "rime.weasel.WARNING")):
                    lp = temp_dir / fname
                    if lp.exists():
                        lines = [l for l in lp.read_text("utf-8", errors="ignore").splitlines() if l.strip()][-10:]
                        for l in lines:
                            if level == "error":
                                status = "error"
                            elif status == "ok":
                                status = "warn"
                            issues.append({"level": level, "title": "小狼毫错误" if level == "error" else "小狼毫警告", "detail": l.split("] ")[-1]})
                wdir = find_weasel_dir()
                if platform.system() == "Windows" and not wdir:
                    status = "warn" if status == "ok" else status
                    issues.append({"level": "warn", "title": "未检测到小狼毫", "detail": "请先安装小狼毫（Weasel）输入法，然后运行一键安装脚本部署原字词库。"})
                summary = (
                    "检测到运行异常，请查看下方详情或点击重新部署。"
                    if status == "error"
                    else ("运行基本正常，有少量提示。" if status == "warn" else "原字 Windows 伴侣服务与小狼毫配置一切正常，无任何报错。")
                )
                self._json(
                    {
                        "status": status,
                        "summary": summary,
                        "memoryMB": 0,
                        "activeSkin": hub._state["skin"].get("selectedSkinID", "columbina_01"),
                        "logDir": str(temp_dir),
                        "logExists": temp_dir.exists(),
                        "issues": issues,
                    }
                )
                return

            if path == "/api/rime/query":
                code = re.sub(r"[^a-z]", "", ((qs.get("code") or [""])[0]).lower())[:32]
                self._json({"code": code, "preedit": code, "candidates": []})
                return

            if path == "/api/sync/status":
                target, is_cloud = hub.local_sync_dir()
                sc = hub._state["sync"]
                self._json(
                    {
                        "icloudAvailable": is_cloud,
                        "syncDir": str(target),
                        "hasRemoteBackup": target.exists(),
                        "autoSyncHours": int(sc.get("autoSyncHours", 24)),
                        "lastSyncTime": sc.get("lastSyncTime", "从未同步"),
                        "lastSyncStatus": sc.get("lastSyncStatus", "尚未同步"),
                    }
                )
                return

            if path == "/api/backup/export":
                data = hub.build_backup_zip_bytes()
                fname = f"yuanzi-win-backup-{datetime.date.today().strftime('%Y%m%d')}.zip"
                self._send(200, "application/zip", data, extra_headers={"Content-Disposition": f'attachment; filename="{fname}"'})
                return

            if path == "/api/r2/config":
                r2 = hub._state["r2"]
                self._json(
                    {
                        "endpoint": r2.get("endpoint", ""),
                        "bucket": r2.get("bucket", ""),
                        "accessKey": r2.get("accessKey", ""),
                        "hasSecretKey": bool(r2.get("secretKey")),
                        "deviceId": r2.get("deviceId", "win-pc"),
                        "isConfigured": hub.r2_is_configured(),
                        "lastSyncTime": r2.get("lastSyncTime", "从未同步"),
                        "lastSyncStatus": r2.get("lastSyncStatus", "尚未同步"),
                    }
                )
                return

            self._send(404, "text/plain; charset=utf-8", b"Not Found")

        def do_POST(self) -> None:
            parsed = urlparse(self.path)
            path = parsed.path
            raw_body = self._read_body()

            if path == "/api/backup/import":
                if not raw_body:
                    self._json({"ok": False, "error": "上传内容为空"})
                    return
                try:
                    restored = hub.restore_backup_zip_bytes(raw_body, deploy_after=True)
                    if restored == 0:
                        self._json({"ok": False, "error": "压缩包内未发现有效的原字词库或配置文件"})
                    else:
                        self._json({"ok": True, "restored": restored})
                except Exception as e:
                    self._json({"ok": False, "error": str(e)})
                return

            try:
                obj = json.loads(raw_body.decode("utf-8") or "{}")
            except Exception:
                obj = {}

            if path == "/api/words/toggle":
                enabled = bool(obj.get("enabled", True))
                flag = hub.rime_dir / ".disable-word-days"
                if enabled and flag.exists():
                    flag.unlink()
                elif not enabled:
                    flag.write_bytes(b"")
                self._json({"ok": True, "recordingEnabled": enabled})
                return

            if path == "/api/words/clear":
                db_path = hub.rime_dir / "word-days.sqlite3"
                if db_path.exists():
                    try:
                        conn = sqlite3.connect(str(db_path))
                        conn.execute("DELETE FROM daily")
                        conn.commit()
                        conn.close()
                    except Exception:
                        pass
                self._json({"ok": True})
                return

            if path == "/api/words/forget":
                self._json({"ok": True})
                return

            if path == "/api/skin/select":
                sid = str(obj.get("id", "")).strip()
                if sid and sid != "firefly_00":
                    with hub._lock:
                        hub._state["skin"]["selectedSkinID"] = sid
                        hub._state["skin"]["randomSkinEnabled"] = False
                        hub.save_state()
                self._json({"ok": True, "selectedSkinID": hub._state["skin"]["selectedSkinID"]})
                return

            if path == "/api/skin/random":
                import random

                skins = hub.list_skins()
                if skins:
                    chosen = random.choice(skins)["id"]
                    with hub._lock:
                        hub._state["skin"]["selectedSkinID"] = chosen
                        hub.save_state()
                self._json({"ok": True, "selectedSkinID": hub._state["skin"]["selectedSkinID"]})
                return

            if path == "/api/skin/options":
                with hub._lock:
                    if "randomSkinEnabled" in obj:
                        hub._state["skin"]["randomSkinEnabled"] = bool(obj["randomSkinEnabled"])
                    if "interactiveMoodEnabled" in obj:
                        hub._state["skin"]["interactiveMoodEnabled"] = bool(obj["interactiveMoodEnabled"])
                    hub.save_state()
                self._json({"ok": True, **hub._state["skin"]})
                return

            if path == "/api/phrases/save":
                fp = hub.rime_dir / "custom_phrase.txt"
                if "raw" in obj and isinstance(obj["raw"], str):
                    content = obj["raw"]
                else:
                    lines = ["# Rime table - 原字自定义短语词库", "# 格式：字词<Tab>拼音<Tab>权重"]
                    for e in obj.get("entries", []):
                        w = str(e.get("word", "")).strip()
                        c = str(e.get("code", "")).strip()
                        wt = str(e.get("weight", "100")).strip() or "100"
                        if w and c:
                            lines.append(f"{w}\t{c}\t{wt}")
                    content = "\n".join(lines) + "\n"
                fp.write_text(content, "utf-8")
                deployed = bool(obj.get("deploy")) and deploy_weasel()
                self._json({"ok": True, "deployed": deployed})
                return

            if path == "/api/config/save":
                name = Path(str(obj.get("name", ""))).name
                if name == "squirrel.custom.yaml":
                    name = "weasel.custom.yaml"
                if name not in EDITABLE_CONFIGS:
                    self._json({"ok": False, "error": "config not editable"})
                    return
                (hub.rime_dir / name).write_text(str(obj.get("content", "")), "utf-8")
                deployed = bool(obj.get("deploy")) and deploy_weasel()
                self._json({"ok": True, "deployed": deployed})
                return

            if path == "/api/prefs/save":
                inline_preedit = bool(obj.get("inlinePreedit", True))
                horizontal = str(obj.get("candidateLayout", "linear")) != "stacked"
                dev_cn = bool(obj.get("devAppsChinese", True))
                page_size = obj.get("pageSize", 5) if obj.get("pageSize") in (5, 7, 9) else 5
                switch_key = obj.get("switchKeyBehavior", "commit_code")
                if switch_key not in ("commit_code", "clear", "commit_text"):
                    switch_key = "commit_code"
                ice_rank = bool(obj.get("iceRankEnabled", True))
                emoji = bool(obj.get("emojiEnabled", True))
                trad = bool(obj.get("traditionalizeEnabled", True))

                dev_ascii = "false" if dev_cn else "true"
                wz_lines = [
                    "# 原字 Windows 小狼毫外观与软件适配配置",
                    "patch:",
                    "  style/color_scheme: yuanzi_light",
                    f"  style/horizontal: {'true' if horizontal else 'false'}",
                    f"  style/inline_preedit: {'true' if inline_preedit else 'false'}",
                    "  style/font_face: 'Microsoft YaHei UI'",
                    "  style/font_point: 13",
                    "  style/layout/corner_radius: 10",
                    "  style/layout/round_corner: 8",
                    "  style/layout/border_width: 2",
                    f"  app_options/code.exe/ascii_mode: {dev_ascii}",
                    f"  app_options/WindowsTerminal.exe/ascii_mode: {dev_ascii}",
                    f"  app_options/powershell.exe/ascii_mode: {dev_ascii}",
                    "  preset_color_schemes/yuanzi_light:",
                    "    name: 原字清新",
                    "    back_color: 0xFCF9FA",
                    "    border_color: 0x694565",
                    "    text_color: 0x403449",
                    "    hilited_text_color: 0x593796",
                    "    hilited_candidate_text_color: 0xFFFFFF",
                    "    hilited_candidate_back_color: 0x694565",
                    "    candidate_text_color: 0x403449",
                    "    comment_text_color: 0x8A7A8E",
                ]
                df_lines = [
                    "patch:",
                    "  schema_list:",
                    "    - schema: rime_ice",
                    "    - schema: luna_pinyin_simp",
                    f'  "menu/page_size": {page_size}',
                    f'  "ascii_composer/switch_key/Caps_Lock": {switch_key}',
                    f'  "ascii_composer/switch_key/Shift_L": {switch_key}',
                    f'  "ascii_composer/switch_key/Shift_R": {switch_key}',
                ]
                filters = []
                if ice_rank:
                    filters.append("    - lua_filter@*ice_rank")
                if emoji:
                    filters.append("    - simplifier@emoji")
                if trad:
                    filters.append("    - simplifier@traditionalize")
                filters.append("    - uniquifier")
                ice_lines = ["# 原字：雾凇拼音过滤器配置", "patch:", '  "engine/filters":'] + filters

                (hub.rime_dir / "weasel.custom.yaml").write_text("\n".join(wz_lines) + "\n", "utf-8")
                (hub.rime_dir / "default.custom.yaml").write_text("\n".join(df_lines) + "\n", "utf-8")
                (hub.rime_dir / "rime_ice.custom.yaml").write_text("\n".join(ice_lines) + "\n", "utf-8")
                deploy_weasel()
                self._json({"ok": True})
                return

            if path == "/api/action/deploy":
                self._json({"ok": True, "deployed": deploy_weasel()})
                return

            if path == "/api/action/logs":
                reveal_in_file_manager(Path(os.environ.get("TEMP", "/tmp")))
                self._json({"ok": True})
                return

            if path == "/api/sync/config":
                hours = max(0, min(168, int(obj.get("autoSyncHours", 0) or 0)))
                with hub._lock:
                    hub._state["sync"]["autoSyncHours"] = hours
                    hub.save_state()
                target, is_cloud = hub.local_sync_dir()
                sc = hub._state["sync"]
                self._json(
                    {
                        "icloudAvailable": is_cloud,
                        "syncDir": str(target),
                        "hasRemoteBackup": target.exists(),
                        "autoSyncHours": hours,
                        "lastSyncTime": sc.get("lastSyncTime", "从未同步"),
                        "lastSyncStatus": sc.get("lastSyncStatus", "尚未同步"),
                    }
                )
                return

            if path == "/api/sync/now":
                self._json(hub.perform_local_sync())
                return

            if path == "/api/sync/restore-icloud":
                self._json(hub.restore_local_sync())
                return

            if path == "/api/r2/config":
                with hub._lock:
                    r2 = hub._state["r2"]
                    for k in ("endpoint", "bucket", "accessKey"):
                        if k in obj and isinstance(obj[k], str):
                            r2[k] = obj[k].strip().rstrip("/") if k == "endpoint" else obj[k].strip()
                    if isinstance(obj.get("secretKey"), str) and obj["secretKey"].strip():
                        r2["secretKey"] = obj["secretKey"].strip()
                    if isinstance(obj.get("deviceId"), str) and obj["deviceId"].strip():
                        r2["deviceId"] = sanitize_device_id(obj["deviceId"])
                    hub.save_state()
                self._json({"ok": True, "isConfigured": hub.r2_is_configured()})
                return

            if path == "/api/r2/test":
                if not hub.r2_is_configured():
                    self._json({"ok": False, "error": "请先填写并保存 Endpoint、Bucket、Access Key 与 Secret Key"})
                    return
                try:
                    files = hub.r2_list("yuanzi/")
                    self._json({"ok": True, "count": len(files), "files": files})
                except Exception as e:
                    self._json({"ok": False, "error": str(e)})
                return

            if path == "/api/r2/push":
                self._json(hub.perform_r2_push())
                return

            if path == "/api/r2/pull":
                self._json(hub.perform_r2_pull())
                return

            if path == "/api/reveal":
                raw_path = str(obj.get("path", "")).strip()
                if raw_path:
                    reveal_in_file_manager(Path(raw_path))
                self._json({"ok": True})
                return

            if path == "/api/clipboard":
                copy_to_clipboard(str(obj.get("text", "")))
                self._json({"ok": True})
                return

            self._send(404, "text/plain; charset=utf-8", b"Not Found")

    return HubHandler


def create_tray_image():
    from PIL import Image, ImageDraw

    img = Image.new("RGBA", (64, 64), (0, 0, 0, 0))
    draw = ImageDraw.Draw(img)
    draw.rounded_rectangle([4, 4, 60, 60], radius=16, fill=(37, 99, 235, 255))
    draw.polygon([(32, 13), (51, 32), (32, 51), (13, 32)], outline=(255, 255, 255, 255), width=4)
    draw.polygon([(32, 23), (41, 32), (32, 41), (23, 32)], fill=(255, 255, 255, 255))
    return img


def run_with_tray(hub: YuanZiHubState, server: ThreadingHTTPServer, open_browser: bool) -> None:
    import pystray

    url = f"http://127.0.0.1:{hub.port}/#storage"

    def on_open(icon, item):
        webbrowser.open(url)

    def on_sync(icon, item):
        threading.Thread(target=hub.perform_r2_push, daemon=True).start()

    def on_deploy(icon, item):
        deploy_weasel()

    def on_toggle_startup(icon, item):
        set_startup_enabled(not get_startup_enabled())

    def on_quit(icon, item):
        hub.stop()
        server.shutdown()
        icon.stop()

    menu = pystray.Menu(
        pystray.MenuItem("打开原字控制中心", on_open, default=True),
        pystray.MenuItem("立即多端同步 (R2)", on_sync),
        pystray.MenuItem("重新部署小狼毫", on_deploy),
        pystray.Menu.SEPARATOR,
        pystray.MenuItem("开机自动启动", on_toggle_startup, checked=lambda item: get_startup_enabled()),
        pystray.MenuItem("退出原字助手", on_quit),
    )
    icon = pystray.Icon("YuanZiHub", create_tray_image(), "原字 · Windows 控制中心", menu)
    if open_browser:
        threading.Timer(0.6, lambda: webbrowser.open(url)).start()
    icon.run()


def main(argv: list[str] | None = None) -> None:
    parser = argparse.ArgumentParser(description="原字 Windows 控制中心与 R2 多端同步服务")
    parser.add_argument("--port", type=int, default=DEFAULT_PORT)
    parser.add_argument("--rime-dir", type=str, default="")
    parser.add_argument("--skins-dir", type=str, default="")
    parser.add_argument("--no-tray", action="store_true")
    parser.add_argument("--no-browser", action="store_true")
    args = parser.parse_args(argv)

    rime_dir = Path(args.rime_dir) if args.rime_dir else default_rime_dir()
    skins_dir = Path(args.skins_dir) if args.skins_dir else None
    hub = YuanZiHubState(rime_dir=rime_dir, skins_dir=skins_dir, port=args.port)
    hub.start_auto_sync_thread()

    try:
        server = ThreadingHTTPServer(("127.0.0.1", args.port), make_handler(hub))
    except OSError:
        server = ThreadingHTTPServer(("127.0.0.1", 0), make_handler(hub))
        hub.port = server.server_address[1]

    url = f"http://127.0.0.1:{hub.port}/#storage"
    print(f"原字控制中心已启动：{url}", flush=True)

    use_tray = (not args.no_tray) and platform.system() == "Windows"
    if use_tray:
        try:
            import pystray  # noqa: F401
            import PIL  # noqa: F401
        except ImportError:
            use_tray = False

    if use_tray:
        srv_thread = threading.Thread(target=server.serve_forever, daemon=True)
        srv_thread.start()
        run_with_tray(hub, server, open_browser=not args.no_browser)
    else:
        if not args.no_browser:
            threading.Timer(0.6, lambda: webbrowser.open(url)).start()
        try:
            server.serve_forever()
        except KeyboardInterrupt:
            pass
        finally:
            hub.stop()
            server.server_close()


if __name__ == "__main__":
    main()
