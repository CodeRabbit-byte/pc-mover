"""Open a PC Mover vault.bin without PC Mover (any system with Python 3 and openssl).

    python unlock_vault.py vault.bin out.zip

The password is asked for, or read from the VAULT_PASSWORD variable.
Layout: "PCMV1" | rounds (4, little-endian) | salt (16) | iv (16) | password check (32)
        | AES-256-CBC of a zip | HMAC-SHA256 of everything before it (32)
Keys: PBKDF2-HMAC-SHA256(password, salt, rounds), first 32 bytes AES, next 32 bytes HMAC.
"""
import getpass, hashlib, hmac, os, struct, subprocess, sys

HEAD = 73
CHUNK = 1 << 20


def main(src, dst):
    size = os.path.getsize(src)
    with open(src, "rb") as f:
        head = f.read(HEAD)
        if len(head) < HEAD or head[:5] != b"PCMV1":
            sys.exit("This is not a PC Mover vault.")
        rounds = struct.unpack("<i", head[5:9])[0]
        if not 1000 <= rounds <= 10_000_000:
            sys.exit("The vault file is damaged.")
        password = os.environ.get("VAULT_PASSWORD") or getpass.getpass("Backup password: ")
        keys = hashlib.pbkdf2_hmac("sha256", password.encode(), head[9:25], rounds, 64)
        aes, mac = keys[:32], keys[32:]
        if not hmac.compare_digest(hmac.new(mac, head[:41], "sha256").digest(), head[41:]):
            sys.exit("Wrong password.")

        check, left = hmac.new(mac, head, "sha256"), size - HEAD - 32
        while left > 0:
            block = f.read(min(CHUNK, left))
            if not block:
                break
            check.update(block)
            left -= len(block)
        if left or not hmac.compare_digest(check.digest(), f.read(32)):
            sys.exit("The vault file is damaged.")

        # The key goes to openssl on its command line, so use a computer only you are signed in to.
        f.seek(HEAD)
        p = subprocess.Popen(["openssl", "enc", "-d", "-aes-256-cbc", "-K", aes.hex(), "-iv", head[25:41].hex(), "-out", dst], stdin=subprocess.PIPE)
        left = size - HEAD - 32
        while left > 0:
            block = f.read(min(CHUNK, left))
            p.stdin.write(block)
            left -= len(block)
        p.stdin.close()
        if p.wait():
            sys.exit("openssl could not decrypt the file.")
    print("Unlocked to", dst)


if __name__ == "__main__":
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    main(sys.argv[1], sys.argv[2])
