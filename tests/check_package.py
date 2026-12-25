"""Runs in a small Linux container. Checks the pretend-PC backup with code that shares nothing with the app."""
import json, os, subprocess, sys, zipfile

pkg, bad = sys.argv[1], 0


def check(what, ok):
    global bad
    bad += not ok
    print("  ok   " if ok else "  FAIL ", what)


def unlock(password, src=pkg + "/vault.bin", out="/tmp/v.zip"):
    return subprocess.run([sys.executable, pkg + "/app/unlock_vault.py", src, out], env={**os.environ, "VAULT_PASSWORD": password}, capture_output=True, text=True)


m = json.load(open(pkg + "/manifest.json", encoding="utf-8"))
ids = {i["name"]: i["id"] for i in m["items"]}
check("manifest is plain UTF-8 JSON", m["format"] == 1 and "my project" in ids)
proj = f"{pkg}/data/{ids['my project']}"
check("normal files are readable as they are", open(proj + "/src/main.py").read() == "print(1)")
check("file name with accent and Chinese is right", "caf\u00e9 \u5bb6\u5ead.txt" in os.listdir(proj))
check("very long path is readable", os.path.exists(proj + ("/" + "d" * 60) * 5 + "/deep.txt"))

secret = []
for d, _, names in os.walk(pkg):
    for n in names:
        if n.endswith((".bin", ".py", ".ps1")): continue
        t = open(os.path.join(d, n), "rb").read()
        if any(s in t for s in (b"PRIVATE KEY", b"TOKEN=abc", b"SEED")): secret.append(n)
check(f"no secret text outside the vault {secret or ''}", not secret)

r = unlock("wrong password"); check("wrong password refused", r.returncode and "Wrong password" in r.stderr)
r = unlock("correct horse"); check("right password opens it", r.returncode == 0); print(r.stderr, end="")
z = zipfile.ZipFile("/tmp/v.zip")
check("zip inside passes its own checksums", z.testzip() is None)
get = lambda item, f: z.read(f"i/{ids[item]}/{f}").decode()
check("ssh key is intact", get(".ssh", "id_rsa") == "PRIVATE KEY")
check("wallet is intact", get("Exodus", "exodus.wallet/seed.seco") == "SEED")
check(".env is intact", get("my project", ".env") == "TOKEN=abc")
b = bytearray(open(pkg + "/vault.bin", "rb").read()); b[150] ^= 1; open("/tmp/b.bin", "wb").write(b)
r = unlock("correct horse", "/tmp/b.bin", "/tmp/b.zip"); check("one flipped bit is caught", "damaged" in r.stderr and not os.path.exists("/tmp/b.zip"))
sys.exit(bad)
