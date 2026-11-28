"""dodobit_harness_client — Python interface adapter for the dodobit harness
host service (sdk/CONTRACT.md)."""

from .client import HarnessClient
from .errors import HarnessError
from .stream import Frame, HarnessStream

__all__ = ["Frame", "HarnessClient", "HarnessError", "HarnessStream"]
__version__ = "0.1.0"
