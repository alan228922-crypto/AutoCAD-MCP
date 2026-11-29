"""Read-only Model Space queries, independent of the source file loader."""

from collections import Counter
import re

from .entities import parse_entity
from .errors import DrawingError
from .models import SourceInfo, entity_identity


_UNIT_NAMES = (
    "Unitless", "Inches", "Feet", "Miles", "Millimeters", "Centimeters",
    "Meters", "Kilometers", "Microinches", "Mils", "Yards", "Angstroms",
    "Nanometers", "Microns", "Decimeters", "Decameters", "Hectometers",
    "Gigameters", "Astronomical units", "Light years", "Parsecs",
    "US survey feet", "US survey inches", "US survey yards", "US survey miles",
)


def _handle(value) -> str:
    if (not isinstance(value, str) or
            re.fullmatch(r"[0-9A-Fa-f]{1,16}", value) is None or int(value, 16) == 0):
        raise DrawingError("INVALID_ARGUMENT", "Handle must be a nonzero DXF hex string.")
    return format(int(value, 16), "X")


class DrawingParser:
    """Instances loaded by load_drawing() represent one in-memory snapshot.

    The constructor also accepts an in-memory document for isolated testing.
    No filesystem path is accepted by any query.
    """

    def __init__(self, document, source: SourceInfo):
        self._document = document
        self._source = source
        self._entities = tuple(document.modelspace())
        self._by_handle = {}
        for entity in self._entities:
            try:
                handle = _handle(entity.dxf.handle)
            except (DrawingError, AttributeError) as exc:
                raise DrawingError("INVALID_DXF", "Missing or invalid Model Space handle.") from exc
            if handle in self._by_handle:
                raise DrawingError("INVALID_DXF", "Duplicate Model Space handle.",
                                   {"handle": handle})
            self._by_handle[handle] = entity

    def get_drawing_info(self) -> dict:
        units = self._document.header.get("$INSUNITS")
        name = "Unspecified" if units is None else "Unknown"
        if type(units) is int and 0 <= units < len(_UNIT_NAMES):
            name = _UNIT_NAMES[units]
        return {
            "dxf_version": self._document.dxfversion,
            "units": {"insunits": units, "name": name},
            "source": self._source.to_dict(),
            "model_space": {
                "entity_count": len(self._entities),
                "counts_by_type": dict(Counter(e.dxftype() for e in self._entities)),
            },
        }

    def list_layers(self) -> list[dict]:
        return [{
            "name": layer.dxf.name, "handle": layer.dxf.handle,
            "color_aci": abs(layer.dxf.color),
            "true_color": getattr(layer.dxf, "true_color", None),
            "linetype": layer.dxf.linetype,
            "lineweight": layer.dxf.lineweight,
            "is_off": bool(layer.is_off()),
            "is_frozen": bool(layer.is_frozen()),
            "is_locked": bool(layer.is_locked()),
        } for layer in self._document.layers]

    def list_entities(self, page: int = 1, page_size: int = 20) -> dict:
        if type(page) is not int or page < 1:
            raise DrawingError("INVALID_ARGUMENT", "page must be a positive integer.")
        if type(page_size) is not int or not 1 <= page_size <= 100:
            raise DrawingError("INVALID_ARGUMENT", "page_size must be an integer from 1 to 100.")
        total = len(self._entities)
        start = (page - 1) * page_size
        return {"space": "ModelSpace", "page": page, "page_size": page_size,
                "total": total, "total_pages": (total + page_size - 1) // page_size,
                "has_next": start + page_size < total,
                "entities": [entity_identity(e) for e in self._entities[start:start + page_size]]}

    def get_entity(self, handle: str) -> dict:
        key = _handle(handle)
        entity = self._by_handle.get(key)
        if entity is None:
            raise DrawingError("ENTITY_NOT_FOUND", "Handle not found in Model Space.",
                               {"handle": key, "space": "ModelSpace"})
        return parse_entity(entity)
