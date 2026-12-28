import json, os, re, shutil, subprocess, tempfile
from http.server import ThreadingHTTPServer, SimpleHTTPRequestHandler
from urllib.parse import urlparse, parse_qs, unquote

HERE = os.path.dirname(os.path.abspath(__file__))
ADB_CANDIDATES = [
    r"D:\QtScrcpy\adb.exe",
    r"C:\platform-tools\adb.exe",
    shutil.which("adb") or "",
]
ADB = next((p for p in ADB_CANDIDATES if p and os.path.exists(p)), "adb")
SCRCPY = r"D:\QtScrcpy\QtScrcpy.exe"


def adb(args, timeout=25, binary=False):
    cmd = [ADB] + args
    try:
        r = subprocess.run(cmd, capture_output=True, timeout=timeout,
                           creationflags=0x08000000)  # CREATE_NO_WINDOW
        if binary:
            return r.stdout
        out = r.stdout.decode("utf-8", "ignore")
        err = r.stderr.decode("utf-8", "ignore")
        return (out + err).strip()
    except Exception as e:
        return "ERR: " + str(e)


def devices():
    out = adb(["devices", "-l"])
    res = []
    for line in out.splitlines()[1:]:
        line = line.strip()
        if not line or line.startswith("*"):
            continue
        parts = line.split()
        if len(parts) < 2:
            continue
        res.append({"serial": parts[0], "state": parts[1]})
    return res


def pick(serial):
    if serial:
        return serial
    ds = [d for d in devices() if d["state"] == "device"]
    return ds[0]["serial"] if ds else ""


def sh(serial, cmd, timeout=20):
    if not serial:
        return "ERR: 没有已连接的设备"
    return adb(["-s", serial, "shell", cmd], timeout=timeout)


def info(serial):
    g = {}
    for key, prop in [("model", "ro.product.model"), ("brand", "ro.product.brand"),
                      ("android", "ro.build.version.release"), ("sdk", "ro.build.version.sdk"),
                      ("abi", "ro.product.cpu.abi"), ("serial", "ro.serialno")]:
        g[key] = sh(serial, "getprop " + prop).strip()
    g["size"] = sh(serial, "wm size").replace("Physical size:", "").strip()
    mem = sh(serial, "cat /proc/meminfo")
    m = re.search(r"MemTotal:\s+(\d+)", mem)
    g["ram"] = round(int(m.group(1)) / 1024 / 1024, 1) if m else ""
    df = sh(serial, "df -h /data")
    lines = [l for l in df.splitlines() if l.strip()]
    g["storage"] = lines[-1] if lines else ""
    g["ip"] = sh(serial, "ip route | grep -m1 'src'").strip()
    return g


def list_apps(serial, kind):
    flag = "-3" if kind == "third" else ("-s" if kind == "system" else "")
    out = sh(serial, ("pm list packages " + flag).strip(), timeout=40)
    pkgs = [l.replace("package:", "").strip() for l in out.splitlines() if l.startswith("package:")]
    return sorted(pkgs)


def app_action(serial, pkg, action):
    cmds = {
        "uninstall": "pm uninstall --user 0 " + pkg,
        "disable": "pm disable-user --user 0 " + pkg,
        "enable": "pm enable " + pkg,
        "stop": "am force-stop " + pkg,
        "clear": "pm clear " + pkg,
    }
    return sh(serial, cmds.get(action, "echo unknown-action"), timeout=40)


KEYS = {
    "up": "19", "down": "20", "left": "21", "right": "22", "center": "23",
    "back": "4", "home": "3", "menu": "82", "volup": "24", "voldown": "25",
    "power": "26", "play": "126", "pause": "127", "tab": "61", "del": "67",
}


class H(SimpleHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *a):
        pass

    def _send(self, body, ctype="application/json; charset=utf-8", code=200):
        if isinstance(body, (dict, list)):
            body = json.dumps(body, ensure_ascii=False).encode("utf-8")
        elif isinstance(body, str):
            body = body.encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        u = urlparse(self.path)
        p, q = u.path, {k: v[0] for k, v in parse_qs(u.query).items()}
        if p in ("/", "/index.html"):
            fn = os.path.join(HERE, "ui.html")
            with open(fn, "rb") as f:
                return self._send(f.read(), "text/html; charset=utf-8")
        if p == "/api/devices":
            return self._send({"devices": devices(), "serial": pick(q.get("serial", ""))})
        if p == "/api/info":
            return self._send(info(pick(q.get("serial", ""))))
        if p == "/api/apps":
            return self._send({"apps": list_apps(pick(q.get("serial", "")), q.get("kind", "third"))})
        if p == "/api/screenshot":
            raw = adb(["-s", pick(q.get("serial", "")), "exec-out", "screencap", "-p"], binary=True, timeout=30)
            return self._send(raw, "image/png")
        if p == "/api/pull":
            path = q.get("path", "")
            raw = adb(["-s", pick(q.get("serial", "")), "exec-out", "cat", path], binary=True, timeout=120)
            name = os.path.basename(path) or "file.bin"
            self.send_response(200)
            self.send_header("Content-Type", "application/octet-stream")
            self.send_header("Content-Disposition", 'attachment; filename="%s"' % name)
            self.send_header("Content-Length", str(len(raw)))
            self.end_headers()
            self.wfile.write(raw)
            return
        if p == "/api/ls":
            out = sh(pick(q.get("serial", "")), "ls -l " + (q.get("path") or "/sdcard"))
            return self._send({"raw": out})
        return self._send({"error": "not found"}, code=404)

    def do_POST(self):
        u = urlparse(self.path)
        p, q = u.path, {k: v[0] for k, v in parse_qs(u.query).items()}
        n = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(n) if n else b""
        serial = pick(q.get("serial", ""))
        if p == "/api/connect":
            target = q.get("ip", "").strip()
            port = q.get("port", "5555").strip()
            if not target:
                return self._send({"result": "ERR: 缺少 IP"})
            out = adb(["connect", "%s:%s" % (target, port)], timeout=20)
            return self._send({"result": out, "devices": devices()})
        if p == "/api/disconnect":
            target = q.get("ip", "")
            return self._send({"result": adb(["disconnect", target]) if target else "ERR: 缺少 IP"})
        if p == "/api/key":
            code = KEYS.get(q.get("code", ""), q.get("code", ""))
            return self._send({"result": sh(serial, "input keyevent " + str(code))})
        if p == "/api/text":
            txt = q.get("text", "").replace(" ", "%s").replace("'", "")
            return self._send({"result": sh(serial, "input text '%s'" % txt)})
        if p == "/api/shell":
            cmd = q.get("cmd") or body.decode("utf-8", "ignore")
            return self._send({"result": sh(serial, cmd, timeout=60)})
        if p == "/api/app_action":
            return self._send({"result": app_action(serial, q.get("pkg", ""), q.get("action", ""))})
        if p == "/api/install":
            name = os.path.basename(unquote(q.get("name", "app.apk")))
            tmp = os.path.join(tempfile.gettempdir(), name)
            with open(tmp, "wb") as f:
                f.write(body)
            out = adb(["-s", serial, "install", "-r", "-d", tmp], timeout=300)
            try:
                os.remove(tmp)
            except Exception:
                pass
            return self._send({"result": out})
        if p == "/api/push":
            remote = q.get("path", "/sdcard/Download/")
            name = os.path.basename(unquote(q.get("name", "file.bin")))
            tmp = os.path.join(tempfile.gettempdir(), name)
            with open(tmp, "wb") as f:
                f.write(body)
            if not remote.endswith("/"):
                remote = remote.rstrip("/") + "/"
            out = adb(["-s", serial, "push", tmp, remote + name], timeout=300)
            return self._send({"result": out})
        if p == "/api/optimize":
            r = []
            r.append(sh(serial, "pm trim-caches 999G"))
            r.append(sh(serial, "am kill-all"))
            return self._send({"result": "\n".join(r)})
        if p == "/api/scrcpy":
            if os.path.exists(SCRCPY):
                args = [SCRCPY]
                if serial:
                    args += ["-s", serial]
                subprocess.Popen(args, creationflags=0x00000008)
                return self._send({"result": "已启动 QtScrcpy 投屏窗口"})
            return self._send({"result": "ERR: 没找到 " + SCRCPY})
        return self._send({"error": "not found"}, code=404)


if __name__ == "__main__":
    os.chdir(HERE)
    port = int(os.environ.get("TV_PORT", "8770"))
    print("老头电视助手 running: http://127.0.0.1:%d  (adb=%s)" % (port, ADB), flush=True)
    ThreadingHTTPServer(("127.0.0.1", port), H).serve_forever()
