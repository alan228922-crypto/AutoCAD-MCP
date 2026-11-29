"""Fixed-source loading and integrity verification. No write APIs."""

import hashlib
import importlib
import io
import os
from pathlib import Path
import re
import stat

from .errors import DrawingError
from .models import SourceInfo


_SOURCE_PATH = Path(__file__).resolve().parents[3] / "examples/Baseline.dxf"


def _read_source() -> tuple[bytes, SourceInfo]:
    """Open only the fixed regular file, rejecting final-component symlinks."""
    try:
        flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
        with os.fdopen(os.open(_SOURCE_PATH, flags), "rb") as stream:
            before = os.fstat(stream.fileno())
            if not stat.S_ISREG(before.st_mode):
                raise DrawingError("INVALID_SOURCE", "Snapshot must be a regular file.")
            data = stream.read()
            after = os.fstat(stream.fileno())
            if ((before.st_size, before.st_mtime_ns, before.st_ctime_ns) !=
                    (after.st_size, after.st_mtime_ns, after.st_ctime_ns) or
                    len(data) != after.st_size):
                raise DrawingError("SOURCE_CHANGED", "Snapshot changed while being read.")
    except FileNotFoundError as exc:
        raise DrawingError("FILE_NOT_FOUND", "Fixed DXF snapshot does not exist.") from exc
    except PermissionError as exc:
        raise DrawingError("FILE_ACCESS_DENIED", "Cannot read the fixed DXF snapshot.") from exc
    except OSError as exc:
        raise DrawingError("FILE_READ_ERROR", "Cannot read the fixed regular DXF snapshot.",
                           {"errno": exc.errno}) from exc
    return data, SourceInfo(str(_SOURCE_PATH), len(data), after.st_mtime_ns,
                            hashlib.sha256(data).hexdigest())


def verify_snapshot_integrity(expected_sha256: str) -> dict:
    """Compare fixed snapshot bytes with an independently recorded digest."""
    if (not isinstance(expected_sha256, str) or
            re.fullmatch(r"[0-9a-fA-F]{64}", expected_sha256) is None):
        raise DrawingError("INVALID_ARGUMENT", "Expected SHA-256 must contain 64 hex digits.")
    data, _ = _read_source()
    actual = hashlib.sha256(data).hexdigest()
    expected = expected_sha256.lower()
    return {"algorithm": "sha256", "expected_sha256": expected,
            "actual_sha256": actual, "matches": actual == expected}


def decode_dxf(data: bytes) -> str:
    """Decode text DXF without replacing undecodable bytes.

    R2007+ is UTF-8 regardless of $DWGCODEPAGE. Older text DXF uses
    ANSI_n / DOSn code pages, or the DXF default ANSI_1252 if absent.
    Binary DXF is explicitly outside V0.1; it is never guessed as text.
    """
    if data.startswith(b"AutoCAD Binary DXF"):
        raise DrawingError("UNSUPPORTED_DXF_FORMAT", "Binary DXF is outside V0.1.")
    # Latin-1 is used only to inspect ASCII header tags, not to decode labels.
    # Split bytes first: Latin-1 U+0085 may be a byte inside a valid UTF-8
    # character, and str.splitlines() would incorrectly treat it as a newline.
    lines = [line.decode("latin1") for line in data.splitlines()]
    header = {}
    in_header = False
    variable = None
    try:
        for index in range(0, len(lines) - 1, 2):
            code = int(lines[index].strip())
            value = lines[index + 1].strip()
            if code == 2 and value == "HEADER":
                in_header = True
            elif in_header and code == 0 and value == "ENDSEC":
                break
            elif in_header and code == 9:
                variable = value
            elif in_header and variable is not None:
                if variable in {"$ACADVER", "$DWGCODEPAGE"}:
                    header[variable] = value
                variable = None
        version = header.get("$ACADVER", "")
        if re.fullmatch(r"AC[0-9]{4}", version) is None:
            raise ValueError("Missing or invalid $ACADVER")
        if int(version[2:]) >= 1021:
            encoding = "utf-8"
        else:
            page = header.get("$DWGCODEPAGE", "ANSI_1252")
            match = re.fullmatch(r"(?:ANSI_|DOS_?)([0-9]+)", page)
            if match is None:
                raise DrawingError("UNSUPPORTED_DXF_FORMAT", "Unsupported legacy DXF code page.",
                                   {"codepage": page})
            encoding = "cp" + match.group(1)
        return data.decode(encoding)
    except LookupError as exc:
        raise DrawingError("UNSUPPORTED_DXF_FORMAT", "Legacy DXF codec is not available.",
                           {"encoding": encoding}) from exc
    except ValueError as exc:
        raise DrawingError("INVALID_DXF", "Invalid DXF header or text encoding.") from exc


def load_drawing():
    """Load exactly the fixed snapshot; no arbitrary-path API or recovery."""
    data, source = _read_source()
    text = decode_dxf(data)
    try:
        ezdxf = importlib.import_module("ezdxf")
    except ImportError as exc:
        raise DrawingError("DEPENDENCY_MISSING", "ezdxf is required; nothing was installed.") from exc
    from .parser import DrawingParser
    try:
        # An immutable byte snapshot backs this stream and the reported SHA-256.
        # Universal newlines remove CR before ezdxf's binary hex tag compiler.
        # Original bytes and their SHA-256 remain unchanged.
        document = ezdxf.read(io.StringIO(text, newline=None))
        return DrawingParser(document, source)
    except (ezdxf.DXFError, ValueError, TypeError, KeyError, IndexError) as exc:
        raise DrawingError("INVALID_DXF", "ezdxf could not parse the snapshot.") from exc
