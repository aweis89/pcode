"""Recover prose after a drawing whose closing Markdown fence was forgotten.

Only on finished messages. A later line could still close the fence and make all of it
literal code. The apps use the same boundary in `Drawing.swift`.
"""

import re

from markdown_it import MarkdownIt
from markdown_it.token import Token

from pcode import drawing_block


def missing_before(lines: list[str], tokens: list[Token]) -> int | None:
    """The original line before which to supply a closer for display only, zero based."""
    if not tokens:
        return None
    last = tokens[-1]
    if last.type != "fence" or last.level or not last.map or last.info != "svg":
        return None
    start = last.map[0]
    if lines[start] != "```svg":
        return None
    # No closing fence, other example or second drawing. Check just one candidate, not
    # every nested </svg> (which would repeatedly parse a growing XML document).
    end = None
    for i in range(start + 1, len(lines)):
        line = lines[i].strip(" \t")
        if line.startswith(("```", "~~~")):
            return None
        if line.endswith("</svg>"):
            end = i + 1
    if end is None:
        return None
    prose = next((line for line in lines[end:] if line.strip()), "")
    if not prose or prose.startswith(("<", " ", "\t")):
        return None
    return end if drawing_block.parse("\n".join(lines[start + 1 : end])) else None


def final_tokens(parser: MarkdownIt, source: str) -> list[Token]:
    tokens = parser.parse(source)
    if "```svg" not in source or "</svg>" not in source:
        return tokens
    lines = re.split(r"\r\n?|\n", source)
    if (end := missing_before(lines, tokens)) is None:
        return tokens
    lines.insert(end, "```")
    parsed = parser.parse("\n".join(lines))
    # Snippet selection and quote copy index the original, not the extra line.
    for token in parsed:
        if token.map:
            token.map = [n - 1 if n > end else n for n in token.map]
    return parsed
