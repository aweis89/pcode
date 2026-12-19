"""Whether the machine is short of memory, for pools deciding what idle processes to keep."""

import sys

# Less than this share of physical memory available counts as short.
LOW_MEMORY_FRACTION = 0.10
# Darwin `kern.memorystatus_vm_pressure_level`: 1 = normal, 2 = warn, 4 = critical.
MACOS_PRESSURE_WARN = 2
_MACOS_PRESSURE_SYSCTL = b"kern.memorystatus_vm_pressure_level"
# How often pools holding idle processes check.
CHECK_SECONDS = 60.0

_sysctlbyname = None


def _load_sysctlbyname():
    global _sysctlbyname
    if _sysctlbyname is None:
        import ctypes

        fn = ctypes.CDLL(None).sysctlbyname
        fn.argtypes = [
            ctypes.c_char_p,
            ctypes.c_void_p,
            ctypes.POINTER(ctypes.c_size_t),
            ctypes.c_void_p,
            ctypes.c_size_t,
        ]
        fn.restype = ctypes.c_int
        _sysctlbyname = fn
    return _sysctlbyname


def _macos_pressure_level() -> int | None:
    """Darwin VM pressure level (1 normal, 2 warn, 4 critical), or None off macOS/on error."""
    if sys.platform != "darwin":
        return None
    try:
        import ctypes

        fn = _load_sysctlbyname()
        level = ctypes.c_int(0)
        size = ctypes.c_size_t(ctypes.sizeof(level))
        if fn(_MACOS_PRESSURE_SYSCTL, ctypes.byref(level), ctypes.byref(size), None, 0) != 0:
            return None
        if size.value != ctypes.sizeof(level):
            return None
        return int(level.value)
    except Exception:
        return None


def memory_low() -> bool:
    """Whether the machine is short of memory, so no idle process is worth keeping."""
    level = _macos_pressure_level()
    if level is not None and level >= MACOS_PRESSURE_WARN:
        return True
    try:
        import psutil

        memory = psutil.virtual_memory()
    except Exception:
        return False
    return memory.available < memory.total * LOW_MEMORY_FRACTION
