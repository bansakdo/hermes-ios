"""The default profile's runtime scope (home override + credentials) for the plugin's own LLM calls.

The topic and profile routers, conversation summaries and profile descriptions call the model outside any turn.
A multiplexing gateway (``gateway.multiplex_profiles``) binds a profile scope per turn only, and core
``agent.secret_scope.get_secret`` raises ``UnscopedSecretError`` when none is bound, so these calls bind the
default profile's scope the way the gateway binds it for a default-profile turn. Context variables only: entered
in the task (or worker thread) that makes the call and reset on the way out, including on errors and
cancellation. A single-profile gateway binds nothing, as before: reads keep the process environment."""
import contextlib


def _multiplexing() -> bool:
    from agent.secret_scope import is_multiplex_active
    return is_multiplex_active()


def _default_home():
    from hermes_cli import profiles
    return profiles.get_profile_dir("default")


@contextlib.asynccontextmanager
async def default_profile_scope():
    """For calls on the event loop. Core's async turn scope (gateway/run.py ``_async_profile_runtime_scope``,
    also used by its cron and kanban notifiers): the secret files are read off the loop, then home, secrets and
    terminal policy are bound together in this task."""
    if not _multiplexing():
        yield
        return
    from gateway.run import _async_profile_runtime_scope
    async with _async_profile_runtime_scope(_default_home()):
        yield


@contextlib.contextmanager
def default_profile_scope_sync():
    """For blocking calls on a worker thread (it reads the secret files itself)."""
    if not _multiplexing():
        yield
        return
    from agent.runtime_scope import bind_profile_scope
    with bind_profile_scope(_default_home()):
        yield
