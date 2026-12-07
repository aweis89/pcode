"""Whether the machine is short of memory, for pools deciding what idle processes to keep."""

# Less than this share of physical memory available counts as short.
LOW_MEMORY_FRACTION = 0.10
# How often pools holding idle processes check.
CHECK_SECONDS = 60.0


def memory_low() -> bool:
    """Whether the machine is short of memory, so no idle process is worth keeping."""
    try:
        import psutil

        memory = psutil.virtual_memory()
    except Exception:
        return False
    return memory.available < memory.total * LOW_MEMORY_FRACTION
