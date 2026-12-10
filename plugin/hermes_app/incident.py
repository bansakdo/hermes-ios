"""Specific inbox titles for incident-analysis reports (the analyst cron job names every item the same)."""
from __future__ import annotations

import re

INCIDENT_JOB = "Hermes 오류 원인 분석"  # the incident-analyst cron job; its reports are inbox kind "incident"
TITLE_LEN = 60
_SUFFIX = "오류 분석"
_RULE = re.compile(r"^\s*-{3,}\s*$", re.M)
_HEADING = re.compile(r"^#{1,6}\s+(.+)$")
_BOLD = re.compile(r"^\*\*(.+?)\*\*[\s:]*$")


def _title_line(section: str) -> str | None:
    """The cleaned title of a report section: its first non-empty line when that is a heading or a bold line."""
    line = next((ln.strip() for ln in section.splitlines() if ln.strip()), "")
    m = _HEADING.match(line) or _BOLD.match(line)
    if not m:
        return None
    text = m.group(1).replace("**", "").replace("[", "").replace("]", "")
    text = " ".join(text.split())
    while text and not text[0].isalnum():  # emoji, symbols, bullets
        text = text[1:].lstrip()
    text = text.rstrip(" :·-")
    return text or None


def _strip_suffix(title: str) -> str:
    return title[: -len(_SUFFIX)].rstrip() if title.endswith(_SUFFIX) else title


def incident_title(body: str) -> str | None:
    """`<작업 이름> 오류 분석` from the report's title line; `<첫 작업 이름> 외 N건 오류 분석` when several
    `---` separated incident sections each carry a title. None when the report has no usable title."""
    titles = [t for t in (_title_line(s) for s in _RULE.split(body or "")) if t]
    if not titles:
        return None
    first = titles[0]
    if re.search(r"\s외\s*\d+건(\s|$)", first):  # the analyst already counted: `# A 외 N건 오류 분석`
        title = first if first.endswith("분석") else f"{first} {_SUFFIX}"
    elif len(titles) > 1:
        title = f"{_strip_suffix(first)} 외 {len(titles) - 1}건 {_SUFFIX}"
    elif first.endswith("분석"):
        title = first
    else:
        title = f"{first} {_SUFFIX}"
    return title if len(title) <= TITLE_LEN else title[: TITLE_LEN - 1].rstrip() + "…"


def specific_title(title: str, body: str) -> str:
    """The title an incident item shows: the derived one while the stored title is still the generic job name."""
    return (incident_title(body) or title) if title == INCIDENT_JOB else title
