"""A minimal multiplexing gateway runner for profile-route tests: a live config, a route resolver and core's own
adapter-resolution rules.

``_profile_name_for_source`` mirrors core ``GatewayRunner._profile_name_for_source`` (gateway/run.py): core's own
``match_profile_route`` (bot_profile, chat_id, user_id), then the served check against
``config._runtime_profile_homes``, raising ``ProfileRouteRejected`` for an unserved target. ``gateway.run`` itself is
not imported: importing it changes core plugin-registration logging for the rest of the test process.

The satellite rule and the adapter resolution built on it are core's real methods
(gateway/authz_mixin.py ``GatewayAuthorizationMixin``), borrowed rather than copied, so a test sees exactly which
adapters core would hand a profile's turn (send_message, loop wakeups, plugin injections). Their one reference to
``gateway.run`` (``_multiplex_profile_homes``) is reached only for a route that could make a satellite; tests that
need it stub that one function (``core_run_stub``).
"""
import sys
from contextlib import contextmanager
from pathlib import Path
from types import SimpleNamespace

from gateway.authz_mixin import GatewayAuthorizationMixin
from gateway.profile_routing import ProfileRouteRejected, match_profile_route


class FakeRunner:
    _is_shared_bot_satellite = GatewayAuthorizationMixin._is_shared_bot_satellite
    _adapters_for_profile = GatewayAuthorizationMixin._adapters_for_profile
    _authorization_adapter = GatewayAuthorizationMixin._authorization_adapter
    _primary_adapters = GatewayAuthorizationMixin._primary_adapters
    _profile_adapters_map = GatewayAuthorizationMixin._profile_adapters_map

    def __init__(self, served=("default", "support"), routes=()):
        self.config = SimpleNamespace(
            multiplex_profiles=True, profile_routes=list(routes),
            _runtime_profile_homes=[(name, Path("/hermes") / name) for name in served])
        self.adapters = {}  # the default profile's live adapters
        # Served named profiles start with core's empty placeholder map (gateway/run_adapters.py).
        self._profile_adapters = {name: {} for name in served if name != "default"}
        self._profile_failed_platforms = {}
        self._primary_profile_name = "default"

    def _profile_name_for_source(self, source, adapter_profile=None):
        if not self.config.profile_routes:
            return None
        matched = match_profile_route(
            self.config.profile_routes, platform=source.platform.value, guild_id=source.guild_id,
            chat_id=source.chat_id, thread_id=source.thread_id, parent_chat_id=source.parent_chat_id,
            adapter_profile=adapter_profile, user_id=source.user_id)
        if matched is None:
            return None
        if matched.profile not in {name for name, _home in self.config._runtime_profile_homes}:
            raise ProfileRouteRejected(matched.name)
        return matched.profile


@contextmanager
def core_run_stub():
    """``gateway.run._multiplex_profile_homes`` for core's satellite rule, without importing ``gateway.run``. Only
    that one ``sys.modules`` entry is swapped and put back (restoring the whole dict would also drop modules
    imported meanwhile, and their re-import would duplicate core registries)."""
    stub = SimpleNamespace(_multiplex_profile_homes=lambda config: list(config._runtime_profile_homes))
    saved = sys.modules.get("gateway.run")
    sys.modules["gateway.run"] = stub
    try:
        yield
    finally:
        if saved is None:
            sys.modules.pop("gateway.run", None)
        else:
            sys.modules["gateway.run"] = saved
