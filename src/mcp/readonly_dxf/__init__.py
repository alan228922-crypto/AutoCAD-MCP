"""Fixed-source DXF queries. Importing this package performs no file I/O."""

from .errors import DrawingError
from .loader import load_drawing, verify_snapshot_integrity

__all__ = ["DrawingError", "load_drawing", "verify_snapshot_integrity"]
