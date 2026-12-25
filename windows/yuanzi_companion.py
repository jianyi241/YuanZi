"""
原字 · Windows 伴侣服务（Weasel 小狼毫 + Cloudflare R2 多端词库同步）
纯 Python 标准库实现（零第三方依赖），可在 Windows 10/11 直接运行，或用 PyInstaller 打包为单文件 .exe。

用法：
  python yuanzi_companion.py
  然后在浏览器打开 http://127.0.0.1:28460
"""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import urlparse, parse_qs, quote
import datetime, hashlib, hmac, json, os, socket, subprocess, threading, urllib.request, webbrowser, xml.etree.ElementTree as ET, zipfile, io

PORT = 28460
APPDATA = Path(os.environ.get("APPDATA", str(Path.home())))
RIME_DIR = APPDATA / "Rime"
CONFIG_FILE = RIME_DIR / "yuanzi_r2_win.json"
REPO_ROOT = Path(__file__).resolve().parents[1]
WEB_HUB_HTML = REPO_ROOT / "resources" / "web_hub.html"


def load_cfg():
    default_dev = "win-" + "".join(c for c in socket.gethostname().lower() if c.isalnum() or c == "-")
    cfg = {
        "endpoint": "",
        "bucket": "",
        "accessKey": "",
        "secretKey": "",
        "deviceId": default_dev or "win-pc",
        "autoSyncHours": 24,
        "lastSyncTime": "从未同步",
        "lastSyncStatus": "尚未同步",
    }
    if CONFIG_FILE.exists():
        try:
            cfg.update(json.loads(CONFIG_FILE.read_text("utf-8")))
        except Exception:
            pass
    return cfg


def save_cfg(cfg):
    RIME_DIR.mkdir(parents=True, exist_ok=True)
    CONFIG_FILE.write_text(json.dumps(cfg, ensure_ascii=False, indent=2), "utf-8")


def r2_request(cfg, method, key="", query=None, body=b"", content_type=None):
    base = cfg["endpoint"].strip().rstrip("/")
    parsed = urlparse(base)
    host = parsed.netloc
    bucket = quote(cfg["bucket"].strip().strip("/"), safe="")
    clean_key = ("/" + quote(key, safe="/")) if key else ""
    canonical_uri = f"/{bucket}{clean_key}"
    q_items = sorted((quote(k, safe=""), quote(v, safe="")) for k, v in (query or []))
    canonical_query = "&".join(f"{k}={v}" for k, v in q_items)
    url = base + canonical_uri + (f"?{canonical_query}" if canonical_query else "")

    now = datetime.datetime.now(datetime.timezone.utc)
    amz_date = now.strftime("%Y%m%dT%H%M%SZ")
    date_stamp = now.strftime("%Y%m%d")
    payload_hash = hashlib.sha256(body).hexdigest()

    headers = [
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
    string_to_sign = "\n".join(["AWS4-HMAC-SHA256", amz_date, scope, hashlib.sha256(canonical_request.encode()).hexdigest()])

    def sign(k, msg):
        return hmac.new(k, msg.encode("utf-8"), hashlib.sha256).digest()

    k_date = sign(("AWS4" + cfg["secretKey"]).encode("utf-8"), date_stamp)
    k_region = sign(k_date, "auto")
    k_service = sign(k_region, "s3")
    k_signing = sign(k_service, "aws4_request")
    sig = hmac.new(k_signing, string_to_sign.encode("utf-8"), hashlib.sha256).hexdigest()
    auth = f"AWS4-HMAC-SHA256 Credential={cfg['accessKey']}/{scope}, SignedHeaders={signed_headers}, Signature={sig}"

    req = urllib.request.Request(url, data=body if body else None, method=method)
    req.add_header("Host", host)
    req.add_header("x-amz-content-sha256", payload_hash)
    req.add_header("x-amz-date", amz_date)
    req.add_header("Authorization", auth)
    if content_type:
        req.add_header("Content-Type", content_type)
    with urllib.request.urlopen(req, timeout=30) as resp:
        return resp.status, resp.read()


def r2_list(cfg, prefix="yuanzi/"):
    _, xml_bytes = r2_request(cfg, "GET", query=[("list-type", "2"), ("prefix", prefix)])
    root = ET.fromstring(xml_bytes)
    ns = {"s3": "http://s3.amazonaws.com/doc/2006-03-01/"}
    out = []
    for c in root.findall(".//s3:Contents", ns) or root.findall(".//Contents"):
        k = (c.findtext("s3:Key", "", ns) or c.findtext("Key", "")).strip()
        sz = int(c.findtext("s3:Size", "0", ns) or c.findtext("Size", "0"))
        lm = (c.findtext("s3:LastModified", "", ns) or c.findtext("LastModified", "")).strip()
        if k:
            out.append({"key": k, "size": sz, "sizeText": f"{sz/1024:.1f} KB" if sz >= 1024 else f"{sz} B", "lastModified": lm})
    return out


def merge_phrases(texts):
    order, best = [], {}
    for t in texts:
        for line in t.splitlines():
            s = line.strip()
            if not s or s.startswith("#"):
                continue
            parts = line.split("\t")
            if len(parts) < 2:
                continue
            w, c = parts[0].strip(), parts[1].strip()
            wt = int(parts[2].strip()) if len(parts) >= 3 and parts[2].strip().isdigit() else 100
            if not w or not c:
                continue
            key = f"{w}\t{c}"
            if key in best:
                if wt > best[key][2]:
                    best[key] = (w, c, wt)
            else:
                order.append(key)
                best[key] = (w, c, wt)
    lines = ["# Rime table - 原字多端合并自定义短语词库", "# 格式：字词<Tab>拼音<Tab>权重"]
    for k in order:
        w, c, wt = best[k]
        lines.append(f"{w}\t{c}\t{wt}")
    return "\n".join(lines) + "\n"


def deploy_weasel():
    for pf in [os.environ.get("ProgramFiles(x86)", ""), os.environ.get("ProgramFiles", "")]:
        if not pf:
            continue
        for candidate in Path(pf).glob("Rime/weasel-*/WeaselDeployer.exe"):
            subprocess.Popen([str(candidate), "/deploy"])
            return True
    return False


def r2_sync_bidirectional():
    cfg = load_cfg()
    if not (cfg["endpoint"] and cfg["bucket"] and cfg["accessKey"] and cfg["secretKey"]):
        return {"ok": False, "error": "请先填写并保存 Cloudflare R2 配置"}
    try:
        RIME_DIR.mkdir(parents=True, exist_ok=True)
        dev_prefix = f"yuanzi/devices/{cfg['deviceId']}"
        phrase_path = RIME_DIR / "custom_phrase.txt"
        local_phrase = phrase_path.read_text("utf-8") if phrase_path.exists() else ""

        if local_phrase:
            r2_request(cfg, "PUT", f"{dev_prefix}/custom_phrase.txt", body=local_phrase.encode("utf-8"), content_type="text/plain; charset=utf-8")

        texts = [local_phrase] if local_phrase else []
        try:
            _, shared = r2_request(cfg, "GET", "yuanzi/custom_phrase.txt")
            texts.append(shared.decode("utf-8"))
        except Exception:
            pass

        for obj in r2_list(cfg, "yuanzi/devices/"):
            if obj["key"].endswith("/custom_phrase.txt") and obj["key"] != f"{dev_prefix}/custom_phrase.txt":
                try:
                    _, data = r2_request(cfg, "GET", obj["key"])
                    texts.append(data.decode("utf-8"))
                except Exception:
                    pass

        if texts:
            merged = merge_phrases(texts)
            r2_request(cfg, "PUT", "yuanzi/custom_phrase.txt", body=merged.encode("utf-8"), content_type="text/plain; charset=utf-8")
            if merged != local_phrase:
                phrase_path.write_text(merged, "utf-8")
                deploy_weasel()

        # Backup Windows Rime personal files into per-device zip
        buf = io.BytesIO()
        with zipfile.ZipFile(buf, "w", zipfile.ZIP_DEFLATED) as zf:
            for name in ["custom_phrase.txt", "default.custom.yaml", "rime_ice.custom.yaml", "weasel.custom.yaml"]:
                p = RIME_DIR / name
                if p.exists():
                    zf.write(p, arcname=name)
        r2_request(cfg, "PUT", f"{dev_prefix}/backup.zip", body=buf.getvalue(), content_type="application/zip")

        now_str = datetime.datetime.now().strftime("%Y-%m-%d %H:%M:%S")
        manifest = json.dumps({"app": "原字", "platform": "Windows", "deviceId": cfg["deviceId"], "updatedAt": now_str}, ensure_ascii=False, indent=2)
        r2_request(cfg, "PUT", f"{dev_prefix}/manifest.json", body=manifest.encode("utf-8"), content_type="application/json")

        files = r2_list(cfg, "yuanzi/")
        cfg["lastSyncTime"] = now_str
        cfg["lastSyncStatus"] = f"已双向合并同步（设备 {cfg['deviceId']}，共 {len(files)} 个云端文件）"
        save_cfg(cfg)
        return {"ok": True, "status": cfg["lastSyncStatus"], "lastSyncTime": now_str, "files": files}
    except Exception as e:
        return {"ok": False, "error": str(e)}


class Handler(BaseHTTPRequestHandler):
    def log_message(self, format, *args):
        pass

    def _send(self, code, ctype, data):
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(data)

    def _json(self, obj):
        self._send(200, "application/json; charset=utf-8", json.dumps(obj, ensure_ascii=False).encode("utf-8"))

    def do_GET(self):
        p = urlparse(self.path).path
        if p in ("/", "/index.html"):
            if WEB_HUB_HTML.exists():
                self._send(200, "text/html; charset=utf-8", WEB_HUB_HTML.read_bytes())
            else:
                self._send(404, "text/plain; charset=utf-8", b"web_hub.html not found")
            return
        if p == "/api/r2/config":
            c = load_cfg()
            self._json({
                "endpoint": c["endpoint"], "bucket": c["bucket"], "accessKey": c["accessKey"],
                "hasSecretKey": bool(c["secretKey"]), "deviceId": c["deviceId"],
                "isConfigured": bool(c["endpoint"] and c["bucket"] and c["accessKey"] and c["secretKey"]),
                "lastSyncTime": c["lastSyncTime"], "lastSyncStatus": c["lastSyncStatus"],
            })
            return
        if p == "/api/phrases":
            fp = RIME_DIR / "custom_phrase.txt"
            raw = fp.read_text("utf-8") if fp.exists() else "# Rime table\n"
            entries = []
            for line in raw.splitlines():
                if not line.strip() or line.strip().startswith("#"):
                    continue
                parts = line.split("\t")
                if len(parts) >= 2:
                    entries.append({"word": parts[0], "code": parts[1], "weight": parts[2] if len(parts) >= 3 else "100"})
            self._json({"path": str(fp), "raw": raw, "entries": entries})
            return
        self._json({"ok": True})

    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(length) if length > 0 else b"{}"
        obj = json.loads(body.decode("utf-8") or "{}")
        p = urlparse(self.path).path
        if p == "/api/r2/config":
            c = load_cfg()
            for k in ("endpoint", "bucket", "accessKey", "deviceId"):
                if k in obj and obj[k]:
                    c[k] = obj[k].strip()
            if obj.get("secretKey", "").strip():
                c["secretKey"] = obj["secretKey"].strip()
            save_cfg(c)
            self._json({"ok": True})
            return
        if p == "/api/r2/test":
            try:
                files = r2_list(load_cfg())
                self._json({"ok": True, "count": len(files), "files": files})
            except Exception as e:
                self._json({"ok": False, "error": str(e)})
            return
        if p in ("/api/r2/push", "/api/r2/pull"):
            self._json(r2_sync_bidirectional())
            return
        if p == "/api/phrases/save":
            fp = RIME_DIR / "custom_phrase.txt"
            RIME_DIR.mkdir(parents=True, exist_ok=True)
            if "raw" in obj:
                fp.write_text(obj["raw"], "utf-8")
            else:
                lines = ["# Rime table - 原字自定义短语词库", "# 格式：字词<Tab>拼音<Tab>权重"]
                for e in obj.get("entries", []):
                    if e.get("word") and e.get("code"):
                        lines.append(f"{e['word']}\t{e['code']}\t{e.get('weight','100')}")
                fp.write_text("\n".join(lines) + "\n", "utf-8")
            if obj.get("deploy"):
                deploy_weasel()
            self._json({"ok": True})
            return
        self._json({"ok": True})


if __name__ == "__main__":
    srv = ThreadingHTTPServer(("127.0.0.1", PORT), Handler)
    print(f"原字 Windows 伴侣服务已启动：http://127.0.0.1:{PORT}/#storage")
    threading.Timer(0.6, lambda: webbrowser.open(f"http://127.0.0.1:{PORT}/#storage")).start()
    srv.serve_forever()
