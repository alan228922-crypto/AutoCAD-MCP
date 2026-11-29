"""Prepare the fixed owner-only runtime and make the example copy once."""

import hashlib
import os
from pathlib import Path
import stat

ROOT = Path(__file__).resolve().parents[1]
DEPLOYMENT_ROOT = Path("/Users/user/Documents/AutoCAD_MCP")
TEMPLATE_SHA256 = "0293599a757f2c9e24f58cc0f7a0263e5f246ccb6da7d4ad439aa62e17c5b93e"


def private_dir(path):
    path.mkdir(mode=0o700, exist_ok=True)
    info = path.lstat()
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid() or stat.S_IMODE(info.st_mode) != 0o700:
        raise SystemExit(f"Expected an owner-only 0700 directory: {path}")


def create_once(path, payload):
    try:
        descriptor = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
    except FileExistsError:
        info = path.lstat()
        if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid()
                or info.st_nlink != 1 or stat.S_IMODE(info.st_mode) != 0o600):
            raise SystemExit(f"Expected a private, singly linked 0600 file: {path}")
        return False
    with os.fdopen(descriptor, "wb") as stream:
        stream.write(payload)
    return True


def main():
    if ROOT != DEPLOYMENT_ROOT:
        raise SystemExit(f"The supplied Bridge targets {DEPLOYMENT_ROOT}.")
    template = (ROOT / "examples/Line_Template.dwg").read_bytes()
    if not template.startswith(b"AC1032") or hashlib.sha256(template).hexdigest() != TEMPLATE_SHA256:
        raise SystemExit("The fixed DWG template does not match its approved digest.")
    runtime = ROOT / "runtime"
    endpoint = Path(f"/private/tmp/autocad-mcp-{os.getuid()}")
    private_dir(runtime)
    private_dir(endpoint)
    target = runtime / "Approved_Line.dwg"
    created = create_once(target, template)
    create_once(runtime / "qsave-diagnostics.jsonl", b"")
    print(f"{'Created' if created else 'Retained'} {target}")
    print(f"Socket directory: {endpoint}")


if __name__ == "__main__":
    main()
