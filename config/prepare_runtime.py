"""Prepare the private runtime, or enroll and revoke private DWG copies."""

import argparse
import fcntl
import hashlib
import os
import runpy
import secrets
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


def edit_registry(runtime, register, revoke, writes_allowed=False):
    rules = runpy.run_path(str(ROOT / "src/mcp/drawing_registry.py"))
    error_type = rules["RegistryError"]
    drawing_id = register[0] if register else revoke
    if not rules["valid_id"](drawing_id):
        raise SystemExit("Use an approved ID of 1–48 lowercase ASCII letters, digits or hyphens.")
    try:
        with rules["private_root"](runtime) as directory:
            fcntl.flock(directory, fcntl.LOCK_EX)
            try:
                entries = rules["snapshot"](runtime).entries
            except error_type as exc:
                if exc.code != "REGISTRY_UNAVAILABLE":
                    raise
                entries = {}
            if register:
                copy = rules["inspect_copy"](runtime, drawing_id)
                if register[1] != copy.sha256:
                    raise SystemExit("The copy does not match the operator-supplied lowercase SHA-256.")
                device, inode, *_ = copy.identity
                if any((row["device"], row["inode"]) == (str(device), str(inode))
                       for key, row in entries.items() if key != drawing_id):
                    raise SystemExit("Another ID already uses this file identity.")
                entries[drawing_id] = {"drawing_id": drawing_id, "device": str(device), "inode": str(inode),
                                       "sha256": copy.sha256, "writes_allowed": writes_allowed}
                if len(entries) > 64:
                    raise SystemExit("The drawing registry is limited to 64 copies.")
            elif entries.pop(drawing_id, None) is None:
                raise SystemExit("The drawing ID is not registered.")
            stage = ".drawing-registry-" + secrets.token_hex(16)
            fd = os.open(stage, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600, dir_fd=directory)
            try:
                with os.fdopen(fd, "wb") as stream:
                    stream.write(rules["canonical"](entries.values()))
                    stream.flush()
                    os.fsync(stream.fileno())
                if register and copy != rules["inspect_copy"](runtime, drawing_id):
                    raise SystemExit("The copy changed during registration.")
                os.replace(stage, rules["REGISTRY_NAME"], src_dir_fd=directory, dst_dir_fd=directory)
            finally:
                try:
                    os.unlink(stage, dir_fd=directory)
                except FileNotFoundError:
                    pass
    except (error_type, OSError) as exc:
        raise SystemExit(f"Registry unchanged: {exc}") from exc
    action = "Registered for approved writes" if writes_allowed else "Registered read-only"
    print(f"{action if register else 'Revoked'}: {drawing_id}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    changes = parser.add_mutually_exclusive_group()
    changes.add_argument("--register", nargs=2, metavar=("DRAWING_ID", "SHA256"))
    changes.add_argument("--register-write", nargs=2, metavar=("DRAWING_ID", "SHA256"))
    changes.add_argument("--revoke", metavar="DRAWING_ID")
    args = parser.parse_args()

    if ROOT != DEPLOYMENT_ROOT:
        raise SystemExit(f"The supplied Bridge targets {DEPLOYMENT_ROOT}.")
    runtime = ROOT / "runtime"
    private_dir(runtime)
    if args.register or args.register_write or args.revoke:
        edit_registry(runtime, args.register or args.register_write, args.revoke, bool(args.register_write))
        return
    private_dir(runtime / "drawings")
    private_dir(runtime / "approvals")
    template = (ROOT / "examples/Line_Template.dwg").read_bytes()
    if not template.startswith(b"AC1032") or hashlib.sha256(template).hexdigest() != TEMPLATE_SHA256:
        raise SystemExit("The fixed DWG template does not match its approved digest.")
    endpoint = Path(f"/private/tmp/autocad-mcp-{os.getuid()}")
    private_dir(endpoint)
    target = runtime / "Approved_Line.dwg"
    created = create_once(target, template)
    create_once(runtime / "qsave-diagnostics.jsonl", b"")
    print(f"{'Created' if created else 'Retained'} {target}")
    print(f"Socket directory: {endpoint}")


if __name__ == "__main__":
    main()
