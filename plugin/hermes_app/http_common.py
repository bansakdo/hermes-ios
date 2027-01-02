"""What every route module needs from a request. Imported at the top of each of them, never inside a handler: core may
load the plugin again while the server runs (``discover_plugins(force=True)``), and a late import would then find the
new copy of a module, whose app keys and exception types are not the ones the running app was built with."""
from aiohttp import web

ADAPTER = web.AppKey("adapter")


def adapter_of(request: web.Request):
    return request.app[ADAPTER]


async def json_body(request: web.Request) -> dict:
    try:
        body = await request.json()
    except Exception:
        raise web.HTTPBadRequest(text='{"error":"invalid json"}', content_type="application/json")
    if not isinstance(body, dict):
        raise web.HTTPBadRequest(text='{"error":"invalid json"}', content_type="application/json")
    return body
