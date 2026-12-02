"""Read and validate the operator's fixed, private DWG registry."""
from contextlib import contextmanager
import ctypes
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import sys
from typing import NamedTuple


REGISTRY_NAME = "approved-drawings.json"
DRAWINGS_NAME = "drawings"
ID_PATTERN = r"[a-z0-9][a-z0-9-]{0,47}"
MAX_REGISTRY = 16384
MAX_DRAWING = 32 * 1024 * 1024


class RegistryError(Exception):
    def __init__(self, code, message):
        super().__init__(message)
        self.code = code


class Registry(NamedTuple):
    generation: str
    entries: dict


class Drawing(NamedTuple):
    path: Path
    sha256: str
    identity: tuple


def valid_id(value):
    return isinstance(value, str) and re.fullmatch(ID_PATTERN, value) is not None and value != "legacy"


def fail(code, message):
    raise RegistryError(code, message)


# Darwin's 64-bit-inode struct statfs from <sys/mount.h>.
class DarwinStatFS(ctypes.Structure):
    _fields_ = [
        ("block_size", ctypes.c_uint32), ("io_size", ctypes.c_int32),
        ("counts", ctypes.c_uint64 * 5), ("fsid", ctypes.c_int32 * 2),
        ("owner", ctypes.c_uint32), ("type", ctypes.c_uint32), ("flags", ctypes.c_uint32),
        ("subtype", ctypes.c_uint32), ("type_name", ctypes.c_char * 16),
        ("mountpoint", ctypes.c_char * 1024), ("mount_source", ctypes.c_char * 1024),
        ("reserved", ctypes.c_uint32 * 8),
    ]


def local_filesystem(fd):
    if sys.platform != "darwin":
        return False
    get_fs = getattr(ctypes.CDLL(None, use_errno=True), "fstatfs$INODE64")
    get_fs.argtypes = (ctypes.c_int, ctypes.POINTER(DarwinStatFS))
    get_fs.restype = ctypes.c_int
    info = DarwinStatFS()
    return get_fs(fd, ctypes.byref(info)) == 0 and bool(info.flags & 0x1000)  # MNT_LOCAL


def file_identity(info):
    return info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns


def private(info, mode):
    return info.st_uid == os.getuid() and stat.S_IMODE(info.st_mode) == mode


@contextmanager
def private_root(runtime):
    """Anchor every path component without following symlinks."""
    runtime = Path(runtime)
    if not runtime.is_absolute() or ".." in runtime.parts:
        fail("UNSAFE_DRAWING_FILE", "The private runtime path must be absolute.")
    flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
    fd = os.open("/", flags)
    try:
        for name in runtime.parts[1:]:
            child = os.open(name, flags, dir_fd=fd)
            os.close(fd)
            fd = child
        if not private(os.fstat(fd), 0o700) or not local_filesystem(fd):
            fail("UNSAFE_DRAWING_FILE", "A local owner-only runtime directory is required.")
        yield fd
    finally:
        os.close(fd)


@contextmanager
def drawing_directory(runtime):
    with private_root(runtime) as root:
        fd = os.open(DRAWINGS_NAME, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=root)
        try:
            if not private(os.fstat(fd), 0o700):
                fail("UNSAFE_DRAWING_FILE", "An owner-only drawings directory is required.")
            yield fd
        finally:
            os.close(fd)


def read_at(directory, name, limit, code):
    fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=directory)
    with os.fdopen(fd, "rb") as stream:
        info = os.fstat(fd)
        if (not stat.S_ISREG(info.st_mode) or not private(info, 0o600)
                or info.st_nlink != 1 or not 0 < info.st_size <= limit or not local_filesystem(fd)):
            fail(code, "Expected a bounded, local, private file with one hard link.")
        payload = stream.read(limit + 1)
        identity = file_identity(info)
        present = os.stat(name, dir_fd=directory, follow_symlinks=False)
        if len(payload) != info.st_size or identity != file_identity(os.fstat(fd)) or identity != file_identity(present):
            fail(code, "The file changed during verification.")
        return payload, identity


def canonical(entries):
    return (json.dumps({"version": 1, "drawings": sorted(entries, key=lambda e: e["drawing_id"])},
                       sort_keys=True, separators=(",", ":")) + "\n").encode("ascii")


def decimal(value):
    return (isinstance(value, str) and len(value) <= 20 and re.fullmatch(r"0|[1-9][0-9]*", value)
            and int(value) < 2**64)


def snapshot(runtime):
    try:
        with private_root(runtime) as root:
            raw, identity = read_at(root, REGISTRY_NAME, MAX_REGISTRY, "INVALID_REGISTRY")
    except FileNotFoundError as exc:
        raise RegistryError("REGISTRY_UNAVAILABLE", "The operator has not installed a drawing registry.") from exc
    except OSError as exc:
        raise RegistryError("INVALID_REGISTRY", "The private drawing registry cannot be read.") from exc
    try:
        data = json.loads(raw.decode("ascii"))
        rows = data["drawings"]
        if (type(data["version"]) is not int or data["version"] != 1
                or type(rows) is not list or len(rows) > 64):
            raise ValueError
        entries = {}
        identities = set()
        for row in rows:
            key = row["drawing_id"]
            file_id = (row["device"], row["inode"])
            if (not valid_id(key) or key in entries or type(row["writes_allowed"]) is not bool
                    or not isinstance(row["sha256"], str) or not re.fullmatch(r"[0-9a-f]{64}", row["sha256"])
                    or not all(decimal(v) for v in file_id) or file_id in identities or file_id[1] == "0"
                    or set(row) != {"drawing_id", "sha256", "device", "inode", "writes_allowed"}):
                raise ValueError
            entries[key] = row
            identities.add(file_id)
        if canonical(entries.values()) != raw:
            raise ValueError
    except (TypeError, KeyError, ValueError, RecursionError) as exc:
        raise RegistryError("INVALID_REGISTRY", "The registry is not in the operator tool's canonical format.") from exc
    stamp = (":" + ":".join(map(str, identity))).encode("ascii")
    return Registry(hashlib.sha256(raw + stamp).hexdigest()[:32], entries)


def inspect_copy(runtime, drawing_id):
    if not valid_id(drawing_id):
        fail("DRAWING_NOT_APPROVED", "Unknown approved drawing ID.")
    name = drawing_id + ".dwg"
    try:
        with drawing_directory(runtime) as directory:
            raw, identity = read_at(directory, name, MAX_DRAWING, "UNSAFE_DRAWING_FILE")
    except OSError as exc:
        raise RegistryError("UNSAFE_DRAWING_FILE", "The private drawing copy cannot be read.") from exc
    if not raw.startswith(b"AC1032"):
        fail("UNSAFE_DRAWING_FILE", "The drawing copy has an unsupported DWG header.")
    return Drawing(Path(runtime) / DRAWINGS_NAME / name, hashlib.sha256(raw).hexdigest(), identity)


def verify(runtime, catalogue, drawing_id):
    entry = catalogue.entries.get(drawing_id)
    if entry is None:
        fail("DRAWING_NOT_APPROVED", "Unknown approved drawing ID.")
    drawing = inspect_copy(runtime, drawing_id)
    if (str(drawing.identity[0]), str(drawing.identity[1]), drawing.sha256) != (
            entry["device"], entry["inode"], entry["sha256"]):
        fail("DRAWING_IDENTITY_CHANGED", "The drawing no longer matches its approved identity.")
    return drawing
