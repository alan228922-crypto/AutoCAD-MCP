"""Geometry extraction; never expand blocks or infer unknown geometry."""

import math

from .errors import DrawingError
from .models import entity_identity


def _number(value) -> float:
    number = float(value)
    if not math.isfinite(number):
        raise ValueError("Non-finite geometry")
    return number


def _point(value) -> list[float]:
    result = [_number(component) for component in value]
    if len(result) != 3:
        raise ValueError("A 3D coordinate is required")
    return result


def parse_entity(entity) -> dict:
    result = entity_identity(entity)
    kind = result["type"]
    if kind not in {"LINE", "CIRCLE"}:
        result.update(geometry=None, geometry_error=DrawingError(
            "UNSUPPORTED_ENTITY_TYPE", "Geometry is not supported in V0.1.",
            {"type": kind}).to_dict())
        return result
    try:
        if kind == "LINE":
            geometry = {"coordinate_system": "WCS",
                        "start": _point(entity.dxf.start),
                        "end": _point(entity.dxf.end)}
        else:
            radius = _number(entity.dxf.radius)
            if radius <= 0:
                raise ValueError("Radius must be positive")
            extrusion = _point(entity.dxf.extrusion)
            if not any(extrusion):
                raise ValueError("Extrusion must not be zero")
            geometry = {"coordinate_system": "OCS",
                        "center": _point(entity.dxf.center),
                        "center_wcs": _point(entity.ocs().to_wcs(entity.dxf.center)),
                        "radius": radius, "extrusion": extrusion}
    except (AttributeError, TypeError, ValueError, OverflowError, ZeroDivisionError) as exc:
        raise DrawingError("INVALID_GEOMETRY", "Invalid LINE or CIRCLE geometry.",
                           {"handle": result["handle"], "type": kind}) from exc
    result.update(geometry=geometry, geometry_error=None)
    return result
