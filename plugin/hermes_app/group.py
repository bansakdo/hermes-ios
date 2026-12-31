"""Group chats made before the hosted rooms replaced them: who may take part, and the checks behind editing one."""

MAX_MEMBERS = 5
TITLE_MAX = 80
PROFILES_UNAVAILABLE = "profiles unavailable"
REPLACED = "groups are replaced by rooms"  # the answer to every way of making a new group


def eligible(summary: dict | None) -> bool:
    """A profile summary (``ProfilesService.list`` row) may be in a group when it exists, chats in the app, runs on
    the default gateway (not standalone) and is not parked."""
    if not summary:
        return False
    return bool((summary.get("app_chat") or {}).get("enabled")) and not summary.get("standalone") \
        and not summary.get("parked")


def check_title(title) -> str | None:
    """The error for a bad title, else None."""
    if not isinstance(title, str):
        return "title must be a string"
    if not 1 <= len(title.strip()) <= TITLE_MAX:
        return f"title must be 1-{TITLE_MAX} characters"
    return None


def check_lineup(facilitator, members, summaries: dict[str, dict], *, skip: frozenset = frozenset()) -> str | None:
    """The error for a bad facilitator/member line-up, else None. ``summaries`` is {name: profile summary};
    names in ``skip`` (already in the group) are not re-checked for eligibility."""
    if not isinstance(facilitator, str) or not facilitator:
        return "facilitator must be a profile name"
    if not isinstance(members, list) or not all(isinstance(m, str) and m for m in members):
        return "members must be a list of profile names"
    if not 1 <= len(members) <= MAX_MEMBERS:
        return f"members must be 1-{MAX_MEMBERS} profiles"
    if len(set(members)) != len(members):
        return "duplicate member"
    if facilitator in members:
        return "facilitator must not be a member"
    for name in [facilitator, *members]:
        if name not in skip and not eligible(summaries.get(name)):
            return f"profile not eligible: {name}"
    return None


async def profile_summaries(adapter) -> dict[str, dict]:
    """{name: profile summary} of every profile but the secret one, which never joins a group (raises when the list
    cannot be read)."""
    rows = (await adapter.profiles.list())["profiles"]
    return {r["name"]: r for r in rows if r["name"] != getattr(adapter, "secret_profile", None)}
