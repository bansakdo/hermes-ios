"""Model and reasoning-effort catalog for the app: what Hermes core offers, with no secrets."""
import asyncio
import logging
import time
from typing import Any, Callable, Optional

logger = logging.getLogger(__name__)

CACHE_SECONDS = 300
EFFORT_DEFAULT = "medium"  # what core uses when no reasoning effort is configured
_CODEX_APP_SERVER = "codex_app_server"


def _supports_reasoning(slug: str, model: str, cfg: dict, reasoning_catalog) -> tuple[bool, bool, Optional[bool]]:
    """(supports_reasoning, known, can_disable). Unknown counts as supported (core's pickers do the same)."""
    supports, known, can_disable = True, False, None
    try:
        from agent.models_dev import get_model_capabilities
        meta = get_model_capabilities(slug, model, config=cfg)
        if meta is not None and meta.supports_reasoning is not None:
            supports, known = bool(meta.supports_reasoning), True
    except Exception:
        pass
    if reasoning_catalog is not None:
        try:
            detail = reasoning_catalog(model)
        except Exception:
            detail = None
        if detail:  # an aggregator catalog beats models.dev for the routes it serves
            known = True
            supports = bool(detail.get("supports_reasoning"))
            if supports:
                can_disable = not detail.get("mandatory")
    return supports, known, can_disable


def _model_entry(slug: str, model: str, cfg: dict, api_mode: Optional[str], default_effort: str,
                 reasoning_catalog, is_user_defined: bool) -> dict:
    from agent.reasoning_effort import effort_display_label, route_supported_efforts
    supports, known, can_disable = _supports_reasoning(slug, model, cfg, reasoning_catalog)
    efforts: list[dict] = []
    if supports:
        levels = list(route_supported_efforts(slug, model, api_mode))
        if reasoning_catalog is not None:
            try:
                detail = reasoning_catalog(model)
            except Exception:
                detail = None
            # Core's own picker (hermes_cli/inventory.py _apply_capabilities) deliberately ignores the catalog's
            # supported_efforts because it under-reports levels that work. The app only offers a level that is
            # certain, so a published list narrows the route's levels (never widens them), and if the two do not
            # overlap at all the route's levels stand.
            listed = (detail or {}).get("supported_efforts")
            if listed:
                inter = [lv for lv in levels if lv in listed or lv == "none"]
                levels = inter or levels
        if can_disable is False:
            levels = [lv for lv in levels if lv != "none"]
        efforts = [{"value": lv, "label": effort_display_label(lv, slug, model, api_mode)} for lv in levels]
    values = [e["value"] for e in efforts]
    if default_effort not in values and values:  # a default the route cannot take (e.g. none) is not offered
        default_effort = EFFORT_DEFAULT if EFFORT_DEFAULT in values else values[0]
    return {"id": model, "supports_reasoning": supports, "reasoning_known": known and not is_user_defined,
            "efforts": efforts, "default_effort": default_effort if supports else None}


def load_core_catalog() -> dict:
    """The catalog payload from Hermes core (blocking: run it off the event loop). Never includes credentials,
    endpoints or any provider field other than slug and name."""
    from hermes_cli.config import load_config
    from hermes_cli.inventory import _reasoning_catalog_reader, load_picker_context
    from hermes_cli.model_switch_providers import list_authenticated_providers
    from hermes_constants import resolve_reasoning_config

    ctx = load_picker_context()
    cfg = load_config()
    model_cfg = cfg.get("model") if isinstance(cfg.get("model"), dict) else {}
    api_mode = None
    try:
        from hermes_cli.codex_runtime_switch import get_current_runtime
        if get_current_runtime({"model": model_cfg}) == _CODEX_APP_SERVER:
            api_mode = _CODEX_APP_SERVER
    except Exception:
        pass
    rows = list_authenticated_providers(
        ctx.current_provider, ctx.current_base_url, ctx.user_providers, ctx.custom_providers,
        current_model=ctx.current_model, for_picker=True, non_blocking_catalogs=True,
        excluded_providers=ctx.excluded_providers, probe_custom_providers=False)

    def default_effort_for(model: str) -> str:
        rc = resolve_reasoning_config(cfg, model)
        if rc is None:
            return EFFORT_DEFAULT
        return "none" if rc.get("enabled") is False else str(rc.get("effort") or EFFORT_DEFAULT)

    providers = []
    for row in rows:
        slug = str(row.get("slug") or "")
        if not slug:
            continue
        catalog = _reasoning_catalog_reader(slug.lower())
        route_mode = api_mode if slug == "openai-codex" else None
        models = []
        listed = [str(m) for m in row.get("models") or []]
        # Core's non-blocking picker read drops account-gated models (e.g. GPT-6.2) while its disk cache is
        # stale, so the model the gateway runs on can be missing from its own provider's row: list it first,
        # or the app cannot show or keep the current selection.
        if slug == ctx.current_provider and ctx.current_model and str(ctx.current_model) not in listed:
            listed.insert(0, str(ctx.current_model))
        for model in listed:
            try:
                models.append(_model_entry(slug, str(model), cfg, route_mode, default_effort_for(str(model)),
                                           catalog, bool(row.get("is_user_defined"))))
            except Exception:
                logger.warning("hermes-app: skipping model %s/%s: catalog entry failed", slug, model, exc_info=True)
        providers.append({"slug": slug, "name": str(row.get("name") or slug), "models": models})
    default_model = ctx.current_model
    return {
        "default": {"provider": ctx.current_provider, "model": default_model,
                    "reasoning": default_effort_for(default_model) if default_model else None},
        "providers": providers,
    }


class ModelCatalog:
    """Cached, off-loop view of Hermes' models; ``loader`` is swappable in tests."""

    def __init__(self, loader: Callable[[], dict] = load_core_catalog, ttl: float = CACHE_SECONDS,
                 clock: Callable[[], float] = time.monotonic):
        self._loader, self._ttl, self._clock = loader, ttl, clock
        self._cached: Optional[dict] = None
        self._at = 0.0
        self._lock: Optional[asyncio.Lock] = None

    async def get(self) -> dict:
        if self._cached is not None and self._clock() - self._at < self._ttl:
            return self._cached
        if self._lock is None:
            self._lock = asyncio.Lock()
        async with self._lock:
            if self._cached is None or self._clock() - self._at >= self._ttl:
                self._cached = await asyncio.to_thread(self._loader)
                self._at = self._clock()
            return self._cached

    async def find(self, provider: str, model: str) -> Optional[dict]:
        """The catalog entry of a listed (provider, model), or None."""
        for p in (await self.get())["providers"]:
            if p["slug"] == provider:
                return next((m for m in p["models"] if m["id"] == model), None)
        return None

    async def effective_model(self, provider: Optional[str], model: Optional[str]) -> Optional[dict]:
        """Entry of the chat's model, or of the default model when the chat has none."""
        if provider and model:
            return await self.find(provider, model)
        default = (await self.get())["default"]
        return await self.find(default["provider"], default["model"]) if default["model"] else None


def public_settings(conv: dict) -> dict[str, Any]:
    """A conversation's settings in API shape (null = Hermes default)."""
    return {"model": conv.get("model"), "reasoning": conv.get("reasoning")}
