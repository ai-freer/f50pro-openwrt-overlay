"""Exercise both production shell installers in a synthetic, disposable tree."""
from pathlib import Path
import os
import re
import shutil
import subprocess
import sys
import tempfile

BASE = Path(__file__).resolve().parents[1] / "etc/f50pro-local"
FILES = BASE / "files"
KEY = "opt/mu300/bin/f50pro-key-action"
ADDON = "mnt/mu300-disk/addons"
STAMP = "etc/f50pro-local/.addon-sync.stamp"
PROFILE = "etc/f50app/devices.json"


def installer(name):
    text = (BASE / name).read_text()
    # Test private seed creation with a synthetic empty object.
    text = re.sub(r"(?s)(<<'EOF'\n).*?(\nEOF\n)", r"\1{}\2", text)
    pattern = r'(?<![\w$./\\])/(etc|usr|www|opt|run|mnt|tmp|lib|root|dev|\$rel)(?=/|\.|\s|"|$)'
    text = re.sub(pattern, r'./\1', text)
    assert not re.search(pattern, text)
    return text


def run(root):
    def put(rel, data="", mode=0o644):
        path = root / rel
        assert root in path.parents and ".." not in path.parts
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(data)
        path.chmod(mode)
        return path

    def script(rel, body):
        return put(rel, "#!/bin/sh\n" + body + "\n", 0o755)

    for folder in ("tools", "tmp", "etc/crontabs", "run", "dev"):
        (root / folder).mkdir(parents=True)
    # Restrict the command path. No real system service, ownership or network calls.
    for cmd in "mkdir cp cmp chmod dirname tr cat grep cut awk sh rm".split():
        (root / "tools" / cmd).symlink_to(shutil.which(cmd, path="/bin:/usr/bin"))
    script("tools/mv", """[ "$3" != "./$FAIL_MOVE" ] || exit 1
exec /bin/mv "$@" """)
    mode_command = "-f %Lp" if sys.platform == "darwin" else "-c %a"
    script("tools/stat", f"""[ -z "$FAIL_STAT" ] || exit 1
case "$2" in
  %u:%g) echo 0:0 ;;
  %a:%u:%g) mode=$(/usr/bin/stat {mode_command} "$3") || exit 1
             echo "$mode:0:0" ;;
  *) exit 1 ;;
esac""")
    put("tools/sha256sum", f"#!{sys.executable} -I\n" + """
from pathlib import Path
import hashlib, sys
for name in sys.argv[1:] or ['-']:
    b = sys.stdin.buffer.read() if name == '-' else Path(name).read_bytes()
    print(hashlib.sha256(b).hexdigest(), '', name)
""", 0o755)
    script("tools/chown", """test "$1" = "0:0" || exit 1
case "$2" in *"$FAIL_CHOWN"*) exit 1 ;; esac
exit 0""")
    script("tools/pgrep", "exit 0")
    script("tools/logger", "echo \"$*\" >>messages")
    script("tools/uci", """echo "username='f50app'" """)
    for svc in ("rpcd", "unisoc-traffic", "cron", "f50pro-leds"):
        script("etc/init.d/" + svc, f'''echo "{svc} $*" >>calls
[ "$FAIL_SERVICE" != "{svc} $*" ]''')
    script("etc/rc.local", "exit 0")
    put("etc/f50pro-rootfs-id", "fixture\n")
    put(ADDON + "/state/enabled.list", "one\n")
    manifest = put(ADDON + "/packs/test/manifest.json", "{}")
    script(ADDON + "/bin/f50pro-addon", """echo sync >>calls
test "$1 $2" = "sync --boot" || exit 2
test -z "$FAIL_SYNC" || exit 7
test -z "$CHANGE" || echo 2 >>mnt/mu300-disk/addons/packs/test/manifest.json
exit 0""")
    script("opt/mu300/bin/mobile-data", "exit 0")
    script("etc/f50pro-key-action-a1", "exit 0")
    for name in ("apply.sh", "apply-companion.sh"):
        put("etc/f50pro-local/" + name, installer(name), 0o755)
    expected = {}
    for f in FILES.rglob("*"):
        if not f.is_file() or f.name.startswith("."):
            continue
        rel = f.relative_to(FILES).as_posix()
        is_script = f.read_bytes().startswith(b"#!")
        expected[rel] = 0o755 if is_script else 0o644
        payload = '#!/bin/sh\nexit 0\n' if is_script else 'fixture ' + rel
        put("etc/f50pro-local/files/" + rel, payload, 0o600)

    def apply(*, boot=True, fail=False, **extra):
        args = ["./etc/f50pro-local/apply.sh"] + (["--rc-boot"] if boot else [])
        put("calls")
        env = dict(PATH="./tools", LC_ALL="C", HOME=".", TMPDIR="./tmp", FAIL_CHOWN="never-match")
        env.update(extra)
        p = subprocess.run(args, cwd=root, env=env, capture_output=True, timeout=30)
        assert bool(p.returncode) == fail, (p.returncode, p.stderr[:180])
        assert not list(root.rglob("*.tmp.*"))
        return (root / "calls").read_text().splitlines()

    def check():
        for rel, mode in expected.items():
            target = root / rel
            assert target.read_bytes() == (root / "etc/f50pro-local/files" / rel).read_bytes(), rel
            assert target.stat().st_mode & 0o777 == mode, rel
        assert (root / PROFILE).stat().st_mode & 0o777 == 0o600

    stamp = root / STAMP
    assert apply().count("sync") == 1
    check()
    assert stamp.read_text().startswith("v2:")
    assert not apply()
    for rel in expected:
        (root / rel).chmod(0o600)
    (root / KEY).chmod(0o644)
    put(PROFILE, '{"kept":1}', 0o644)
    apply()
    check()
    assert (root / PROFILE).read_text() == '{"kept":1}'
    assert (root / KEY).stat().st_mode & 0o777 == 0o755
    assert not apply()
    # No false receipt from hot apply or a failed attempt, even on a previously valid stamp.
    old = stamp.read_text()
    manifest.write_text("changed")
    assert 'sync' not in apply(boot=False)
    assert stamp.read_text() == old
    assert apply(fail=True, FAIL_SYNC="1").count("sync") == 1 and not stamp.exists()
    assert apply().count("sync") == 1 and not apply()
    intent = put(ADDON + "/state/rootfs/fixture/intents/pending")
    apply(fail=True, FAIL_SYNC="1")
    intent.unlink()
    assert not stamp.exists() and apply().count("sync") == 1
    stamp.write_text("legacy")
    apply(fail=True, CHANGE="1")
    assert not stamp.exists() and apply().count("sync") == 1
    assert not apply()
    apply(fail=True, FAIL_STAT="1")
    for rel in (KEY, "opt/mu300/bin/mu300-data-sim", "www/luci-static/f50app/manifest.json"):
        put(rel, "old")
        apply(fail=True, FAIL_CHOWN=rel)
        assert (root / rel).read_text() == "old"
        apply()
    check()
    assert not apply()
    for rel in ("opt/mu300/bin/mu300-data-sim", "www/luci-static/f50app/manifest.json"):
        src = root / "etc/f50pro-local/files" / rel
        data = src.read_text()
        src.unlink()
        stamp.write_text("old")
        apply(fail=True)
        assert not stamp.exists()
        src.write_text(data)
        target = root / rel
        target.unlink()
        target.mkdir()
        apply(fail=True)
        target.rmdir()
        target.symlink_to(root / PROFILE)
        apply(fail=True)
        target.unlink()
        apply(fail=True, FAIL_MOVE=rel)
        assert not target.exists()
        assert apply().count("sync") == 1
    for rel, action in (
        ("usr/share/ucode/mu300/dash.uc", "rpcd restart"),
        ("usr/share/rpcd/acl.d/f50app.json", "rpcd reload"),
        ("usr/libexec/unisoc-modem/traffic-core.uc", "unisoc-traffic restart"),
        ("usr/sbin/f50pro-leds", "f50pro-leds restart"),
    ):
        put(rel, "old")
        stamp.write_text("old")
        assert action in apply(fail=True, FAIL_SERVICE=action)
        assert not stamp.exists()
        check()
        assert action in apply() and not apply()
    mobile = root / "opt/mu300/bin/mobile-data"
    mobile.unlink()
    mobile.mkdir()
    assert "sync" in apply(fail=True) and not stamp.exists()
    mobile.rmdir()
    script("opt/mu300/bin/mobile-data", "exit 0")
    assert "sync" in apply()
    check()
    print("PASS: installer modes, profile, boot receipts, interrupted sync and failure propagation")


with tempfile.TemporaryDirectory() as tmp:
    run(Path(tmp))
