#!/bin/sh
set -eu
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT"

echo "=== 1. Shell syntax checks ==="
for f in \
  firmware/etc/f50pro-local/apply.sh \
  firmware/etc/f50pro-local/apply-companion.sh \
  firmware/etc/f50pro-local/files/etc/init.d/f50pro-cell-guard \
  firmware/etc/f50pro-local/files/opt/mu300/bin/f50pro-oc-bypass-sync \
  firmware/etc/f50pro-local/files/opt/mu300/bin/f50pro-security-sync \
  firmware/etc/f50pro-local/files/opt/mu300/bin/mu300-sms \
  firmware/etc/f50pro-local/files/usr/libexec/f50pro-key-dispatch.sh \
  firmware/etc/f50pro-local/files/usr/sbin/u30pro-usb; do
  sh -n "$f"
done
for f in \
  companion/F50Pro/build.sh \
  companion/F50Pro/test.sh \
  companion/F50Pro/install-launch-agent.sh \
  companion/F50Pro/pair-device.sh; do
  bash -n "$f"
done
for f in $(find firmware/etc/f50pro-local/files -type f | sort); do
  rel="${f#firmware/etc/f50pro-local/files/}"
  first_two="$(head -c 2 "$f" 2>/dev/null || true)"
  case "$rel" in
    opt/mu300/bin/*|etc/init.d/*|etc/hotplug.d/iface/*|usr/libexec/rpcd/*|usr/sbin/*|usr/libexec/f50pro-key-dispatch.sh|usr/libexec/unisoc-modem/roaming)
      want_exec=1 ;;
    *)
      want_exec=0 ;;
  esac
  if [ "$first_two" = "#!" ]; then
    if [ "$want_exec" != 1 ]; then
      echo "ERROR: shebang script $rel missing from apply.sh 755 arm" >&2
      exit 1
    fi
    if [ ! -x "$f" ]; then
      echo "ERROR: shebang script $rel is not executable in repo" >&2
      exit 1
    fi
  else
    if [ -x "$f" ]; then
      echo "ERROR: non-script file $rel should not be executable in repo" >&2
      exit 1
    fi
  fi
done
KEEP_FILE="firmware/etc/f50pro-local/files/lib/upgrade/keep.d/f50pro-local"
test -f "$KEEP_FILE" || { echo "ERROR: missing $KEEP_FILE" >&2; exit 1; }
grep -q 'lib/upgrade/keep.d/f50pro-local' firmware/etc/f50pro-local/apply.sh || { echo "ERROR: apply.sh missing keep.d/f50pro-local" >&2; exit 1; }
grep -qx '/etc/f50pro-local' "$KEEP_FILE" || { echo "ERROR: keep.d missing /etc/f50pro-local" >&2; exit 1; }
grep -qx '/etc/f50app' "$KEEP_FILE" || { echo "ERROR: keep.d missing /etc/f50app" >&2; exit 1; }
echo "Shell syntax OK"

echo "=== 2. JS syntax checks ==="
for f in \
  firmware/etc/f50pro-local/files/www/luci-static/resources/view/mu300/simple.js \
  firmware/etc/f50pro-local/files/www/luci-static/resources/mu300/sim-core.js \
  firmware/etc/f50pro-local/files/www/luci-static/resources/view/mu300/locks.js \
  firmware/etc/f50pro-local/files/www/luci-static/f50app/mode-toggle.js; do
  node --check "$f"
done
echo "JS syntax OK"

echo "=== 3. Backend ucode-sim regression tests (R02/R03/R04/S04/S06) ==="
node firmware/tests/test-backend.js
node firmware/tests/test-plan-rollover.js

echo "=== 4. Simple UI regression tests (R01/R02/R03/R04/R05/S06) ==="
node firmware/tests/test-simple-ui.js

echo "=== 5. Python homecheck (21 cases) & camera frame (8 cases) ==="
python3 - <<'PY'
import runpy, concurrent.futures as ft, json, os, sys
os.chdir("firmware/etc/f50pro-local/files/opt/mu300/bin")

# homecheck 21 cases
ns = runpy.run_path("./f50pro-homecheck")
import tempfile, pathlib
g = ns["report"].__globals__
g.update(HOST="",PEER="",PORT=0,PAGES=[])
assert ns["report"]()["reason"] == "unconfigured"
with tempfile.TemporaryDirectory() as tmp:
    cfg=pathlib.Path(tmp)/"service.json"
    assert ns["settings"](cfg) is None
    data=dict(host="web.example.test", peer="100.64.0.9", port=8000, pages=["/","/a","/b","/check","/c","/d"])
    for bad in ({"port":0},{"host":"--bad"},{"peer":"127.0.0.1"},{"pages":["//bad"]},{"pages":[]}):
        cfg.write_text(json.dumps({**data,**bad}))
        assert ns["settings"](cfg) is None
    cfg.write_text(json.dumps(data))
    host,peer,port,pages=ns["settings"](cfg)
    g.update(HOST=host, PEER=peer, PORT=port, PAGES=pages)
case = "good"
def fake(args, *rest):
    if args[0] == "tailscale" and args[1] == "status":
        return 0, json.dumps(dict(BackendState="Stopped" if case == "off" else "Running")).encode()
    if args[0] == "ip":
        return 0, b"dev wan0" if case == "route" else b"dev tailscale0"
    if args[0] == "tailscale":
        return int(case in ("noping", "down")), b""
    assert args[0] == "nslookup"
    if (args[-1] == "127.0.0.1" and case == "nx") or (args[-1] == peer and case in ("peer", "down")):
        return 1, b""
    return 0, b"Name: web.example.test\nAddress: " + (b"198.18.0.1" if case == "wrong" else peer.encode()) + (b"\nAddress: 1.1.1.1" if case == "multi" else b"")
ns["tunnel"].__globals__["call"] = fake
with ft.ThreadPoolExecutor(4) as p:
    for case, reason in dict(off="tailscale", route="route", nx="dns", peer="dns", down="unreachable", wrong="dns_mismatch", multi="dns_mismatch", noping="ok", good="ok").items():
        x = ns["tunnel"](p)
        assert x["reason"] == reason and x["ok"] == (reason == "ok"), case
print("9 tunnel cases passed")
cases = {"ok": (0, "206", "text/html", "ok"), "forbidden": (0, "403", "text/html", "denied"),
         "redirect": (0, "302", "text/html", "http"), "missing": (0, "404", "text/html", "http"),
         "empty": (0, "200", "text/html", "html"), "bad": (0, "206", "text/html", "html"),
         "binary": (0, "206", "image/jpeg", "html"), "timeout": (28, "000", "", "unreachable"),
         "wrongip": (0, "206", "text/html", "dns_mismatch"), "otherpage": (0, "206", "text/html", "html"), "short": (18, "206", "text/html", "html")}
def site(args, *rest):
    if args[0] != "curl": return fake(args)
    assert args[-1].startswith("http://web.example.test:8000/")
    k = case if args[-1].endswith("/check") else "ok"
    rc, code, mime, _ = cases[k]
    ip = "1.2.3.4" if k == "wrongip" else peer
    body = b"" if k == "empty" else b"error" if k == "bad" else ("<!doctype html><html lang=\"zh\"><title>" + (" " if k == "otherpage" else "Example") + "</title>").encode()
    return rc, body + f"\n{code} {ip} {mime}; charset=utf-8".encode()
ns["page"].__globals__["call"] = site
for case, (_, _, _, reason) in cases.items():
    r = ns["report"](); s = r["services"]
    assert r["channel"]["ok"] and s["passed"] == (6 if case == "ok" else 5), case
    assert s["items"][3]["reason"] == reason and r["ok"] == (case == "ok"), case
case = "off"
assert ns["report"]()["services"]["reason"] == "skipped"
print("12 service cases passed")

# camera frame 8 cases
cam = runpy.run_path("./f50pro-camera")
frame = cam["frame"]
good = b"#codec_id 0: rawvideo\n#dimensions 0: 1920x1080\n0, 0, 0, 1, 3110400, 0x1234\n"
assert frame(good, 9000)["ok"] and frame(good, 9000)["text"] == "首帧 9.0 秒 · 1920×1080"
for bad in [
    b"",
    b"#dimensions 0: 1920x1080\n0, 0, 0, 1, 3110400, 0x1234\n",
    b"#codec_id 0: rawvideo\n#dimensions 0: 1920x1080\n0, 0, 0, 1, 100, 0x1234\n",
    b"#codec_id 0: rawvideo\n#dimensions 0: 0x1080\n0, 0, 0, 1, 0, 0x1234\n",
    b"#codec_id 0: rawvideo\n#dimensions 0: 1921x1080\n0, 0, 0, 1, 3112020, 0x1234\n",
    b"#codec_id 0: rawvideo\n#dimensions 0: 5000x1080\n0, 0, 0, 1, 8100000, 0x1234\n",
    good + good,
]:
    assert not frame(bad, 100)["ok"]
print("8 camera frame cases passed")
PY

echo "=== 6. OpenClash DNS/IPv6 bypass tests (15 cases) ==="
sh firmware/tests/test-dns.sh

echo "=== 7. wifi_first IPv6 split-brain guard tests (11 cases) ==="
sh firmware/tests/test-wififirst-ipv6.sh

echo "=== 7b. cell-guard 3G legacy-RAT & PDP-reject self-heal tests ==="
sh firmware/tests/test-cell-guard.sh

echo "=== 8. Security, logd & trusted-MAC whitelist tests (7 cases) ==="
sh firmware/tests/test-security-hardening.sh

echo "=== 9. Site-independent defaults ==="
python3 -B firmware/tests/test-site-defaults.py
echo "=== 10. Distribution notices, inventory and asset integrity ==="
python3 -B firmware/tests/test-notices.py
if [ "$(uname -s)" = "Darwin" ] && command -v swiftc >/dev/null 2>&1; then
  echo "=== 11. macOS companion offline tests & build ==="
  bash companion/F50Pro/test.sh
  BUILD_TMP="$(mktemp -d)"
  trap 'rm -rf "$BUILD_TMP"' EXIT
  bash companion/F50Pro/build.sh "$BUILD_TMP/F50 Pro.app"
fi
echo "ALL FIRMWARE CHECKS PASSED"
