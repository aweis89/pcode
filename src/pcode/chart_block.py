"""A fenced `chart` block in the terminal: its numbers as a table.

Pcode.app and the iPhone app draw the same block as a chart; `ChartSpec.swift` in
`app/shared/Figures` holds the full rules. Anything not in the format stays a code block.
"""

import csv
import math
from dataclasses import dataclass

from rich import box
from rich.table import Table
from rich.text import Text

BAR_WIDTH = 24


@dataclass(frozen=True)
class Chart:
    shape: str
    title: str
    unit: str
    header: list[str]
    rows: list[list[str]]

    def values(self) -> list[float | None]:
        """The first series, None where it has no number."""
        return [float(row[1]) if row[1] else None for row in self.rows]


def parse(text: str) -> Chart | None:
    """`bar | title | unit`, then CSV whose first row names the series."""
    lines = [line.strip() for line in text.splitlines() if line.strip()]
    if len(lines) < 3:
        return None
    shape, *rest = [part.strip() for part in lines[0].split("|")]
    if shape.lower() not in {"bar", "line"} or len(rest) > 2:
        return None
    title, unit = [*rest, "", ""][:2]
    try:
        header, *rows = [
            [cell.strip() for cell in row] for row in csv.reader(lines[1:], skipinitialspace=True)
        ]
    except csv.Error:
        return None
    if len(header) < 2 or any(len(row) != len(header) for row in rows):
        return None
    try:
        for row in rows:
            for cell in row[1:]:
                if not math.isfinite(float(cell or 0)):
                    return None
    except ValueError:
        return None
    return Chart(shape.lower(), title, unit, header, rows)


def render(chart: Chart) -> Table:
    heading = " · ".join(part for part in (chart.title, chart.unit) if part)
    table = Table(
        title=heading or None, title_justify="left", title_style="bold", box=box.SIMPLE_HEAD
    )
    table.add_column(chart.header[0])
    for name in chart.header[1:]:
        table.add_column(name, justify="right")
    # With one series a bar fits beside each number; more would only be noise.
    bars = chart.shape == "bar" and len(chart.header) == 2
    values = chart.values() if bars else []
    bars = bars and all(value is None or value >= 0 for value in values)
    top = max((value for value in values if value is not None), default=0) or 1
    if bars:
        table.add_column("")
    for index, row in enumerate(chart.rows):
        cells = [Text(cell) for cell in row]
        if bars:
            cells.append(Text("█" * round((values[index] or 0) / top * BAR_WIDTH), style="cyan"))
        table.add_row(*cells)
    return table
