"""HarnessStream — synchronous websocket stream client for the harness
service (sdk/CONTRACT.md §3), built on the sync `websocket.create_connection`
from `websocket-client`. No background thread: frames are absorbed while
:meth:`HarnessStream.wait_for` / :meth:`HarnessStream.ping` poll the socket
with a deadline."""

from __future__ import annotations

import json
import time
from typing import Any, Callable

import websocket

from .errors import HarnessError

#: A websocket frame: a JSON object discriminated by its `type` field.
Frame = dict[str, Any]
FrameSubscriber = Callable[[Frame], None]
FramePredicate = Callable[[Frame], bool]


class HarnessStream:
    """Frames are JSON objects (`dict`s) with a `type` discriminator; the
    client buffers a history so predicates can scan frames that already
    arrived. Malformed JSON frames are ignored, mirroring the host."""

    url: str

    def __init__(self, url: str, sock: websocket.WebSocket) -> None:
        self.url = url
        self._sock = sock
        self._frames: list[Frame] = []
        self._subscribers: list[FrameSubscriber] = []
        self._closed = False

    @property
    def frames(self) -> list[Frame]:
        """Frames received so far (live list — re-read after waits)."""
        return self._frames

    @property
    def is_open(self) -> bool:
        return not self._closed and bool(self._sock.connected)

    @classmethod
    def connect(cls, url: str, timeout_ms: int = 10_000) -> HarnessStream:
        """Open the websocket; the host sends a `hello` frame right after."""
        try:
            sock = websocket.create_connection(url, timeout=timeout_ms / 1000.0)
        except websocket.WebSocketTimeoutException as error:
            raise HarnessError("websocket connect timeout") from error
        except (OSError, websocket.WebSocketException, ValueError) as error:
            raise HarnessError(f"websocket connect failed: {error}") from error
        return cls(url, sock)

    # --- frame intake -----------------------------------------------------------

    def _absorb(self, text: str) -> Frame | None:
        """Parse, buffer and fan out one text frame. Malformed JSON frames
        (and JSON values that are not objects with a `type`) are ignored."""
        try:
            parsed = json.loads(text)
        except ValueError:
            return None
        if not isinstance(parsed, dict) or "type" not in parsed:
            return None
        self._frames.append(parsed)
        for subscriber in list(self._subscribers):
            subscriber(parsed)
        return parsed

    def on_frame(self, subscriber: FrameSubscriber) -> Callable[[], None]:
        """Subscribe to every frame (buffered history is NOT replayed);
        callbacks fire while frames are absorbed by :meth:`wait_for` /
        :meth:`ping`. Returns an unsubscribe function."""
        self._subscribers.append(subscriber)

        def unsubscribe() -> None:
            try:
                self._subscribers.remove(subscriber)
            except ValueError:
                pass

        return unsubscribe

    # --- waiting ------------------------------------------------------------------

    def wait_for(
        self,
        predicate: FramePredicate,
        timeout_ms: int = 10_000,
        from_index: int = 0,
    ) -> Frame:
        """Return the first frame (from `from_index`, default 0) matching the
        predicate: buffered frames are scanned first, then the socket is
        polled with a deadline. Raises HarnessError on timeout or when the
        socket closes."""
        for frame in self._frames[from_index:]:
            if predicate(frame):
                return frame
        deadline = time.monotonic() + timeout_ms / 1000.0
        while True:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise HarnessError(f"waitFor timeout after {timeout_ms}ms")
            try:
                self._sock.settimeout(remaining)
                text = self._sock.recv()
            except websocket.WebSocketTimeoutException:
                continue
            except (websocket.WebSocketConnectionClosedException, OSError) as error:
                raise HarnessError("websocket closed") from error
            if isinstance(text, bytes):
                text = text.decode("utf-8", errors="replace")
            frame = self._absorb(text)
            if frame is not None and predicate(frame):
                return frame

    def ping(self, timeout_ms: int = 10_000) -> None:
        """Send `{"type":"ping"}` and wait for the next pong (the history
        length is captured before sending so buffered pongs from earlier
        pings never satisfy this wait)."""
        from_index = len(self._frames)
        self._sock.send(json.dumps({"type": "ping"}))
        self.wait_for(lambda frame: frame.get("type") == "pong", timeout_ms, from_index)

    def close(self) -> None:
        self._closed = True
        try:
            self._sock.close()
        except OSError:
            pass
