"""In-memory ``gateway.profile_routes`` entries for conversations pinned to a profile.

Core runs a hermes-app turn under ``source.profile`` only when a profile route for the receiving adapter matches the
chat (gateway/session_ingress_context.py ``_binding``; otherwise ``profile_mismatch``). The plugin keeps one route per
pinned conversation in the live runner config: ``hermes-app:<chat_id>`` -> profile, for the default profile's bot.
Nothing is written to config.yaml. Routes with other names are never touched, and the list is kept
most-specific-first like ``parse_profile_routes``. Each change replaces the list object instead of mutating it,
because core reads it from other threads.

``bot_profile`` is spelled ``"default"``, not ``None``. Route matching normalizes both to the default bot
(gateway/profile_routing.py ``_bot_profile_key``), so the route admits exactly the same events. But core's
shared-bot satellite rule counts only ``bot_profile is None`` (gateway/authz_mixin.py ``_is_shared_bot_satellite``):
a ``None`` route would make the profile a satellite of the default bot, and ``_adapters_for_profile(profile)`` would
then hand that profile's turns the default profile's Discord/Slack/... adapters (send_message reactions and sends,
loop wakeups, plugin injections). With ``"default"`` the profile stays adapter-less and fails closed there.
The adapter re-checks this against core after every install (``satellite_from_other_routes``).
"""
from typing import Any

ROUTE_PREFIX = "hermes-app:"
PLATFORM = "hermes-app"
DEFAULT_BOT = "default"


def route_name(chat_id: str) -> str:
    return f"{ROUTE_PREFIX}{chat_id}"


def _ours(route: Any) -> bool:
    return str(getattr(route, "name", "") or "").startswith(ROUTE_PREFIX)


def _route(chat_id: str, profile: str):
    from gateway.profile_routing import ProfileRoute
    return ProfileRoute(name=route_name(chat_id), platform=PLATFORM, profile=profile, chat_id=chat_id,
                        bot_profile=DEFAULT_BOT)


def _install(config: Any, routes: list) -> None:
    routes.sort(key=lambda r: r.specificity, reverse=True)  # stable: equal-rank routes keep their order
    config.profile_routes = routes


def set_route(config: Any, chat_id: str, profile: str) -> None:
    """Make the chat's route point at ``profile`` (no change when it already does)."""
    wanted = _route(chat_id, profile)
    current = list(config.profile_routes or [])
    if wanted in current:
        return
    _install(config, [r for r in current if getattr(r, "name", None) != wanted.name] + [wanted])


def drop_route(config: Any, chat_id: str) -> None:
    name = route_name(chat_id)
    current = list(config.profile_routes or [])
    if any(getattr(r, "name", None) == name for r in current):
        _install(config, [r for r in current if getattr(r, "name", None) != name])


def drop_profile(config: Any, profile: str) -> None:
    """Remove every plugin-owned route to ``profile``."""
    current = list(config.profile_routes or [])
    kept = [r for r in current if not (_ours(r) and getattr(r, "profile", None) == profile)]
    if len(kept) != len(current):
        _install(config, kept)


def sync_routes(config: Any, wanted: dict[str, str]) -> None:
    """Replace every plugin-owned route with ``wanted`` ({chat_id: profile})."""
    others = [r for r in (config.profile_routes or []) if not _ours(r)]
    _install(config, others + [_route(chat_id, profile) for chat_id, profile in sorted(wanted.items())])


def satellite_from_other_routes(config: Any, profile: str) -> bool:
    """True when a route the plugin does not own already makes ``profile`` a shared-bot satellite (the user's own
    ``gateway.profile_routes``): then the satellite side effects exist with or without the app's routes."""
    return any(not _ours(r) and getattr(r, "enabled", True) and getattr(r, "profile", None) == profile
               and getattr(r, "bot_profile", None) is None for r in (config.profile_routes or []))
