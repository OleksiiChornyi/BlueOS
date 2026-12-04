#!/usr/bin/env python3
"""
Generate the low-poly tracked UGV shown by the dashboard Digital Twin.

The model follows the glTF axes: +Y up, the vehicle front faces +Z, so the attitude
from the autopilot maps the same way as for the stock BlueOS models.

Usage: python3 deploy/ugv/generate_ugv_model.py core/frontend/src/assets/3d/ugv.glb
"""

import json
import math
import struct
import sys
from typing import Dict, List, Tuple

import numpy as np

# Geometry helpers take every dimension explicitly, splitting them would only hide the shapes
# pylint: disable=too-many-arguments,too-many-locals

Color = Tuple[int, int, int]

OLIVE = (0x60, 0x6C, 0x54)
OLIVE_DARK = (0x54, 0x60, 0x48)
TRACK = (0x18, 0x18, 0x18)
WHEEL = (0x5A, 0x22, 0x22)
PANEL = (0xE8, 0xEA, 0xEA)
METAL = (0x50, 0x52, 0x50)


def srgb_to_linear(color: Color) -> List[float]:
    def channel(value: int) -> float:
        normalized = value / 255
        if normalized <= 0.04045:
            return normalized / 12.92
        return float(((normalized + 0.055) / 1.055) ** 2.4)

    return [channel(value) for value in color] + [1.0]


def rotation_x(angle: float) -> np.ndarray:
    cos, sin = math.cos(angle), math.sin(angle)
    return np.array([[1, 0, 0], [0, cos, -sin], [0, sin, cos]], dtype=np.float32)


class Builder:
    def __init__(self) -> None:
        self.parts: Dict[Color, List[Tuple[np.ndarray, np.ndarray, np.ndarray]]] = {}

    def add(
        self,
        color: Color,
        positions: np.ndarray,
        normals: np.ndarray,
        indices: np.ndarray,
        center: Tuple[float, float, float],
        rotation: np.ndarray,
    ) -> None:
        positions = positions @ rotation.T + np.array(center, dtype=np.float32)
        normals = normals @ rotation.T
        # Triangles must wind counter-clockwise seen from where their normals point
        triangles = indices.reshape(-1, 3).copy()
        corners = positions[triangles]
        geometric = np.cross(corners[:, 1] - corners[:, 0], corners[:, 2] - corners[:, 0])
        inverted = np.einsum("ij,ij->i", geometric, normals[triangles].sum(axis=1)) < 0
        triangles[inverted] = triangles[inverted][:, ::-1]
        self.parts.setdefault(color, []).append((positions, normals, triangles.reshape(-1)))

    def box(
        self,
        color: Color,
        center: Tuple[float, float, float],
        size: Tuple[float, float, float],
        rotation: np.ndarray = np.eye(3, dtype=np.float32),
    ) -> None:
        half = np.array(size, dtype=np.float32) / 2
        positions: List[np.ndarray] = []
        normals: List[np.ndarray] = []
        indices: List[int] = []
        for axis in range(3):
            for sign in (-1, 1):
                normal = np.zeros(3, dtype=np.float32)
                normal[axis] = sign
                u_axis, v_axis = [other for other in range(3) if other != axis]
                base = len(positions)
                corners = [(-1, -1), (1, -1), (1, 1), (-1, 1)]
                for u_sign, v_sign in corners:
                    vertex = np.zeros(3, dtype=np.float32)
                    vertex[axis] = sign * half[axis]
                    vertex[u_axis] = u_sign * half[u_axis]
                    vertex[v_axis] = v_sign * half[v_axis]
                    positions.append(vertex)
                    normals.append(normal)
                indices.extend([base, base + 1, base + 2, base, base + 2, base + 3])
        self.add(color, np.array(positions), np.array(normals), np.array(indices), center, rotation)

    def cylinder(
        self,
        color: Color,
        center: Tuple[float, float, float],
        radius: float,
        length: float,
        segments: int = 24,
    ) -> None:
        """Cylinder along the X axis."""
        positions = []
        normals = []
        indices = []
        half = length / 2
        for index in range(segments + 1):
            angle = 2 * math.pi * index / segments
            y, z = math.cos(angle) * radius, math.sin(angle) * radius
            for x in (-half, half):
                positions.append((x, y, z))
                normals.append((0, math.cos(angle), math.sin(angle)))
        for index in range(segments):
            a, b, c, d = 2 * index, 2 * index + 1, 2 * index + 2, 2 * index + 3
            indices.extend([a, c, b, b, c, d])
        for sign in (-1, 1):
            center_index = len(positions)
            positions.append((sign * half, 0, 0))
            normals.append((sign, 0, 0))
            for index in range(segments + 1):
                angle = 2 * math.pi * index / segments
                positions.append((sign * half, math.cos(angle) * radius, math.sin(angle) * radius))
                normals.append((sign, 0, 0))
            for index in range(segments):
                a, b = center_index + 1 + index, center_index + 2 + index
                indices.extend([center_index, a, b] if sign > 0 else [center_index, b, a])
        self.add(
            color,
            np.array(positions, dtype=np.float32),
            np.array(normals, dtype=np.float32),
            np.array(indices),
            center,
            np.eye(3, dtype=np.float32),
        )


def build() -> Builder:
    builder = Builder()
    track_x = 0.37
    track_length = 1.08
    track_height = 0.22
    track_width = 0.15
    end_radius = track_height / 2

    for side in (-1, 1):
        x = side * track_x
        # Track belt: straight run plus rounded ends
        builder.box(TRACK, (x, end_radius, 0), (track_width, track_height, track_length - track_height))
        for z in (-(track_length / 2 - end_radius), track_length / 2 - end_radius):
            builder.cylinder(TRACK, (x, end_radius, z), end_radius, track_width)
        # Road wheels on the outer face, the end ones raised like idler and sprocket
        wheel_x = x + side * (track_width / 2 + 0.012)
        for index in range(7):
            z = -0.45 + index * 0.15
            raised = index in (0, 6)
            builder.cylinder(WHEEL, (wheel_x, 0.115 if raised else 0.095, z), 0.08 if raised else 0.088, 0.026)

    # Hull between the tracks
    builder.box(OLIVE_DARK, (0, 0.16, 0), (0.58, 0.18, 0.94))

    # Cargo crate made of planks
    crate_bottom = 0.25
    crate_length = 1.0
    crate_width = 0.88
    plank = 0.075
    gap = 0.02
    builder.box(OLIVE_DARK, (0, crate_bottom + 0.015, 0), (crate_width, 0.03, crate_length))
    for row in range(3):
        y = crate_bottom + 0.03 + plank / 2 + row * (plank + gap)
        color = OLIVE if row % 2 == 0 else OLIVE_DARK
        for side in (-1, 1):
            builder.box(color, (side * (crate_width / 2 - 0.0125), y, 0), (0.025, plank, crate_length))
            builder.box(color, (0, y, side * (crate_length / 2 - 0.0125)), (crate_width, plank, 0.025))
    crate_top = crate_bottom + 0.03 + 3 * plank + 2 * gap
    for side_x in (-1, 1):
        for side_z in (-1, 1):
            builder.box(
                OLIVE_DARK,
                (side_x * (crate_width / 2 - 0.02), (crate_bottom + crate_top) / 2, side_z * (crate_length / 2 - 0.02)),
                (0.04, crate_top - crate_bottom, 0.04),
            )

    # Front arch carrying the antenna panel
    arch_z = crate_length / 2 - 0.08
    arch_top = crate_top + 0.26
    for side in (-1, 1):
        builder.box(OLIVE, (side * 0.17, (crate_top + arch_top) / 2, arch_z), (0.045, arch_top - crate_top, 0.045))
    builder.box(OLIVE, (0, arch_top, arch_z), (0.385, 0.045, 0.045))
    builder.box(METAL, (0, arch_top + 0.05, arch_z), (0.03, 0.08, 0.03))
    builder.box(PANEL, (0, arch_top + 0.1, arch_z + 0.02), (0.4, 0.035, 0.26), rotation_x(math.radians(30)))
    return builder


def write_glb(builder: Builder, path: str) -> None:
    binary = bytearray()
    buffer_views = []
    accessors = []
    materials = []
    primitives = []

    def add_view(data: bytes, target: int) -> int:
        while len(binary) % 4:
            binary.append(0)
        buffer_views.append({"buffer": 0, "byteOffset": len(binary), "byteLength": len(data), "target": target})
        binary.extend(data)
        return len(buffer_views) - 1

    for color, parts in builder.parts.items():
        positions = []
        normals = []
        indices = []
        offset = 0
        for part_positions, part_normals, part_indices in parts:
            positions.append(part_positions)
            normals.append(part_normals / np.linalg.norm(part_normals, axis=1, keepdims=True))
            indices.append(part_indices + offset)
            offset += len(part_positions)
        position_array = np.concatenate(positions).astype(np.float32)
        normal_array = np.concatenate(normals).astype(np.float32)
        index_array = np.concatenate(indices).astype(np.uint32)

        position_view = add_view(position_array.tobytes(), 34962)
        accessors.append(
            {
                "bufferView": position_view,
                "componentType": 5126,
                "count": len(position_array),
                "type": "VEC3",
                "min": position_array.min(axis=0).tolist(),
                "max": position_array.max(axis=0).tolist(),
            }
        )
        normal_view = add_view(normal_array.tobytes(), 34962)
        accessors.append({"bufferView": normal_view, "componentType": 5126, "count": len(normal_array), "type": "VEC3"})
        index_view = add_view(index_array.tobytes(), 34963)
        accessors.append({"bufferView": index_view, "componentType": 5125, "count": len(index_array), "type": "SCALAR"})

        materials.append(
            {
                "name": f"ugv_{color[0]:02x}{color[1]:02x}{color[2]:02x}",
                "pbrMetallicRoughness": {
                    "baseColorFactor": srgb_to_linear(color),
                    "metallicFactor": 0.0,
                    "roughnessFactor": 0.85,
                },
            }
        )
        primitives.append(
            {
                "attributes": {"POSITION": len(accessors) - 3, "NORMAL": len(accessors) - 2},
                "indices": len(accessors) - 1,
                "material": len(materials) - 1,
            }
        )

    gltf = {
        "asset": {"version": "2.0", "generator": "UGV Control generate_ugv_model.py"},
        "scene": 0,
        "scenes": [{"nodes": [0]}],
        "nodes": [{"name": "UGV", "mesh": 0}],
        "meshes": [{"name": "UGV", "primitives": primitives}],
        "materials": materials,
        "accessors": accessors,
        "bufferViews": buffer_views,
        "buffers": [{"byteLength": len(binary)}],
    }
    json_chunk = json.dumps(gltf, separators=(",", ":")).encode()
    json_chunk += b" " * (-len(json_chunk) % 4)
    binary.extend(b"\0" * (-len(binary) % 4))
    total = 12 + 8 + len(json_chunk) + 8 + len(binary)
    with open(path, "wb") as output:
        output.write(struct.pack("<III", 0x46546C67, 2, total))
        output.write(struct.pack("<II", len(json_chunk), 0x4E4F534A))
        output.write(json_chunk)
        output.write(struct.pack("<II", len(binary), 0x004E4942))
        output.write(bytes(binary))


if __name__ == "__main__":
    write_glb(build(), sys.argv[1] if len(sys.argv) > 1 else "ugv.glb")
