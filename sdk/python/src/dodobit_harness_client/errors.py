"""Adapter error type (sdk/CONTRACT.md §1)."""

from __future__ import annotations


class HarnessError(Exception):
    """Any adapter-level failure: transport errors, HTTP failures, and
    service-level refusals (`ok:false`)."""

    def __init__(
        self,
        message: str,
        status: int | None = None,
        code: str | None = None,
    ) -> None:
        super().__init__(message)
        self.message = message
        #: HTTP status when the failure came from a completed response.
        self.status = status
        #: The envelope `error` code when the service answered with one.
        self.code = code
