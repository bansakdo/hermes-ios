"""In-process fan-out of adapter events to subscribers (e.g. WebSocket clients)."""
import asyncio
from typing import Callable

_QUEUE_MAXSIZE = 256

# Put on a subscriber's queue when it fell behind and was dropped, so its consumer can
# disconnect the client (which then resyncs over REST) instead of waiting forever.
DROPPED = {"type": "_dropped", "data": {}}


class Hub:
    def __init__(self, maxsize: int = _QUEUE_MAXSIZE):
        self._maxsize = maxsize
        self._queues: set[asyncio.Queue] = set()
        # Optional screen every event passes first: (event) -> deliver?. The adapter's group runner uses it to keep
        # hidden group lanes off the wire and copy their rows into the group instead.
        self.screen: Callable[[dict], bool] | None = None

    def subscribe(self) -> asyncio.Queue:
        q: asyncio.Queue = asyncio.Queue(maxsize=self._maxsize)
        self._queues.add(q)
        return q

    def unsubscribe(self, q: asyncio.Queue) -> None:
        self._queues.discard(q)

    def has_subscribers(self) -> bool:
        """Whether any client (the app's event socket) is listening right now."""
        return bool(self._queues)

    def publish(self, event: dict) -> None:
        """Deliver ``{"type": ..., "data": {...}}`` to every subscriber; drop subscribers that fell behind (their queue is
        replaced by a single ``DROPPED`` sentinel). An event the ``screen`` turns down goes nowhere."""
        if self.screen is not None and not self.screen(event):
            return
        for q in list(self._queues):
            try:
                q.put_nowait(event)
            except asyncio.QueueFull:
                self._queues.discard(q)
                while not q.empty():
                    q.get_nowait()
                q.put_nowait(DROPPED)
