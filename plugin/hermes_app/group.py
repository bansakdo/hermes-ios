"""Group chats: who may take part, and the checks behind creating and editing one."""
import logging
import uuid

MAX_MEMBERS = 5
TITLE_MAX = 80
PROFILES_UNAVAILABLE = "profiles unavailable"

logger = logging.getLogger(__name__)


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


def eligible_profiles(summaries: dict[str, dict]) -> list[dict]:
    """The profiles that may be in a group, as ``{name, display_name, description}``."""
    return [{"name": s["name"], "display_name": s.get("display_name"), "description": s.get("description")}
            for s in summaries.values() if eligible(s)]


async def check_new(adapter, title, facilitator, members, plan_confirm) -> tuple[dict | None, str | None]:
    """(profile summaries, the error for a bad new group or None). The summaries are None when the check stopped
    before reading them; the error is PROFILES_UNAVAILABLE when they cannot be read."""
    error = check_title(title)
    if error is None and not isinstance(plan_confirm, bool):
        error = "plan_confirm must be a boolean"
    if error is not None:
        return None, error
    try:
        summaries = await profile_summaries(adapter)
    except Exception as exc:
        logger.error("hermes-app: profile list failed (%s)", type(exc).__name__)  # type only: no paths
        return None, PROFILES_UNAVAILABLE
    return summaries, check_lineup(facilitator, members, summaries)


async def create_group(adapter, title, facilitator, members, plan_confirm) -> tuple[dict | None, str | None]:
    """Check and create a group with its lane routes: (the group conversation, None) or (None, the reason)."""
    _, error = await check_new(adapter, title, facilitator, members, plan_confirm)
    if error is not None:
        return None, error
    conv = adapter.store.create_group(f"c_{uuid.uuid4().hex}", title.strip(), facilitator, members, plan_confirm)
    await adapter.sync_group_routes()
    return conv, None
