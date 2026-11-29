"""Immutable source metadata and JSON-compatible entity identities."""

from dataclasses import asdict, dataclass


@dataclass(frozen=True)
class SourceInfo:
    path: str
    size_bytes: int
    mtime_ns: int
    sha256: str

    def to_dict(self) -> dict:
        return asdict(self)


def entity_identity(entity) -> dict:
    return {"handle": entity.dxf.handle.upper(), "type": entity.dxftype(),
            "layer": entity.dxf.layer}
