"""Fixture-only mount policy v1. No discovery, disk access, plugin or VM loading."""
from dataclasses import dataclass
from enum import IntEnum
import re
from threading import current_thread
from types import MappingProxyType
from typing import Mapping

from world import inspect_47


class Mode(IntEnum):
    CLASSIC = 1
    FREE = 2
    LIVE = 3


@dataclass(frozen=True)
class Layer:
    mode: Mode
    version: str
    priority: int
    bsp: int
    verified: bool
    entries: tuple[tuple[str, bytes], ...]
    approved_live_version: str | None = None


@dataclass(frozen=True)
class Handle:
    session: object
    key: str


def canonical(path: str) -> str:
    if not isinstance(path, str) or not re.fullmatch(r"[a-zA-Z0-9_./-]+", path):
        raise ValueError("invalid virtual path")
    path = path.lower()
    if any(part in ("", ".", "..") or part.endswith(".") for part in path.split("/")):
        raise ValueError("unsafe component")
    # Positive list for the synthetic reader only.
    if not path.endswith((".bsp", ".md3", ".wav", ".tga", ".shader", ".aas")):
        raise ValueError("unsupported resource")
    return path


class Mount:
    """One per owner thread. Replacing a mount revokes its handles even on failure."""

    def __init__(self) -> None:
        self._owner = current_thread()
        self._clear()

    def _check(self) -> None:
        if current_thread() is not self._owner:
            raise RuntimeError("wrong thread")

    def _clear(self) -> None:
        self._session = object()
        self._resources: Mapping[str, bytes] = MappingProxyType({})
        self._cache: dict[str, bytes] = {}
        self.namespace: tuple[Mode, str] | None = None

    def select(self, mode: Mode, version: str, available: Mapping[Mode, tuple[Layer, ...]]) -> None:
        self._check()
        self._clear()
        if type(mode) is not Mode:
            raise ValueError("explicit mode required")
        if not isinstance(version, str) or not re.fullmatch("[a-z0-9_-]{1,48}", version):
            raise ValueError("invalid version")
        layers = available.get(mode)
        if not layers:
            raise ValueError("missing installation")
        required = 9 if mode is Mode.CLASSIC else 1
        if len(layers) != required:
            raise ValueError("incomplete or unexpected layer set")
        if any(type(layer.priority) is not int for layer in layers) or (
                {layer.priority for layer in layers} != set(range(required))):
            raise ValueError("ambiguous precedence")
        resources: dict[str, bytes] = {}
        for layer in sorted(layers, key=lambda x: x.priority, reverse=True):
            if layer.mode is not mode or layer.version != version:
                raise ValueError("foreign layer")
            if mode is Mode.LIVE and (type(layer.approved_live_version) is not str or
                                      layer.approved_live_version != version):
                raise ValueError("unapproved Live fixture")
            expected = 47 if mode is Mode.LIVE else 46
            if layer.verified is not True or not layer.entries or layer.bsp != expected:
                raise ValueError("unverified or unsupported layer")
            seen = set()
            for path, data in layer.entries:
                key = canonical(path)
                if key in seen or type(data) is not bytes or not data:
                    raise ValueError("ambiguous or corrupt entry")
                if mode is Mode.LIVE and key.endswith(".bsp") and not key.startswith("maps/"):
                    raise ValueError("unexpected Live map path")
                seen.add(key)
                resources.setdefault(key, data)
        if mode is Mode.LIVE:
            maps = [data for key, data in resources.items()
                    if key.startswith("maps/") and key.endswith(".bsp")]
            if not maps:
                raise ValueError("missing Live fixture map")
            for data in maps:
                inspect_47(data)
        self._resources = MappingProxyType(resources)
        self.namespace = mode, version

    def open(self, path: str) -> Handle:
        self._check()
        key = canonical(path)
        if key not in self._resources:
            raise KeyError("resource unavailable")
        return Handle(self._session, key)

    def read(self, handle: Handle) -> bytes:
        self._check()
        if handle.session is not self._session:
            raise ValueError("stale handle")
        if handle.key not in self._cache:
            self._cache[handle.key] = self._resources[handle.key]
        return self._cache[handle.key]


def preset(request: str, enhanced: bool, rt: bool) -> str:
    """Flags mean qualified for this mode, device and runtime."""
    if request == "enhanced" and enhanced or request == "rt" and rt and enhanced:
        return request
    return "faithful"
