"""Unit tests for macOS VM pressure and psutil fallback in `pcode.memory_pressure`."""

import ctypes
import sys
from types import SimpleNamespace

import pytest

from pcode import memory_pressure


@pytest.fixture(autouse=True)
def plenty_of_memory():
    """Override conftest's stub so this module exercises the real `memory_low()`."""


def _fake_psutil(monkeypatch, *, available: int, total: int) -> None:
    fake = SimpleNamespace(virtual_memory=lambda: SimpleNamespace(available=available, total=total))
    monkeypatch.setitem(sys.modules, "psutil", fake)


def _fake_sysctl(monkeypatch, *, level: int = 1, rc: int = 0, out_size: int | None = None):
    calls: list[bytes] = []

    def sysctlbyname(name, oldp, oldlenp, newp, newlen):
        calls.append(name)
        if rc != 0:
            return rc
        ctypes.cast(oldp, ctypes.POINTER(ctypes.c_int)).contents.value = level
        ctypes.cast(oldlenp, ctypes.POINTER(ctypes.c_size_t)).contents.value = (
            ctypes.sizeof(ctypes.c_int) if out_size is None else out_size
        )
        return 0

    monkeypatch.setattr(memory_pressure, "_sysctlbyname", sysctlbyname)
    return calls


@pytest.mark.parametrize(("level", "expected"), [(1, False), (2, True), (4, True)])
def test_macos_vm_pressure_triggers_at_warn_and_critical(monkeypatch, level, expected):
    monkeypatch.setattr(sys, "platform", "darwin")
    calls = _fake_sysctl(monkeypatch, level=level)
    _fake_psutil(monkeypatch, available=50, total=100)
    assert memory_pressure.memory_low() is expected
    assert calls == [b"kern.memorystatus_vm_pressure_level"]


def test_macos_normal_pressure_still_honors_psutil_threshold(monkeypatch):
    monkeypatch.setattr(sys, "platform", "darwin")
    _fake_sysctl(monkeypatch, level=1)
    _fake_psutil(monkeypatch, available=5, total=100)
    assert memory_pressure.memory_low() is True


def test_non_macos_skips_sysctl_and_uses_psutil(monkeypatch):
    monkeypatch.setattr(sys, "platform", "linux")
    calls = _fake_sysctl(monkeypatch, level=4)
    _fake_psutil(monkeypatch, available=50, total=100)
    assert memory_pressure.memory_low() is False
    assert calls == []
    _fake_psutil(monkeypatch, available=5, total=100)
    assert memory_pressure.memory_low() is True


def test_sysctl_failure_and_bad_size_fall_back_to_psutil(monkeypatch):
    monkeypatch.setattr(sys, "platform", "darwin")
    _fake_psutil(monkeypatch, available=50, total=100)

    _fake_sysctl(monkeypatch, rc=-1)
    assert memory_pressure._macos_pressure_level() is None
    assert memory_pressure.memory_low() is False

    _fake_sysctl(monkeypatch, level=4, out_size=1)
    assert memory_pressure._macos_pressure_level() is None
    assert memory_pressure.memory_low() is False

    def boom(*_args):
        raise OSError("sysctl failed")

    monkeypatch.setattr(memory_pressure, "_sysctlbyname", boom)
    assert memory_pressure._macos_pressure_level() is None
    _fake_psutil(monkeypatch, available=5, total=100)
    assert memory_pressure.memory_low() is True


def test_psutil_failure_still_reports_macos_pressure_and_otherwise_false(monkeypatch):
    monkeypatch.setattr(sys, "platform", "darwin")

    def broken():
        raise RuntimeError("no psutil")

    monkeypatch.setitem(sys.modules, "psutil", SimpleNamespace(virtual_memory=broken))
    _fake_sysctl(monkeypatch, level=2)
    assert memory_pressure.memory_low() is True

    _fake_sysctl(monkeypatch, level=1)
    assert memory_pressure.memory_low() is False


@pytest.mark.skipif(sys.platform != "darwin", reason="macOS kernel sysctl smoke check")
def test_real_darwin_sysctl_reads_pressure_level(monkeypatch):
    monkeypatch.setattr(memory_pressure, "_sysctlbyname", None)
    level = memory_pressure._macos_pressure_level()
    assert isinstance(level, int) and level >= 1
