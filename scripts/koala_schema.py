"""Current Koala state schema version, read from the store's source of truth."""
import re
from pathlib import Path

_STORE = Path(__file__).resolve().parent.parent / "Sources/KoalaCore/StateStore.swift"


def current_schema_version():
    match = re.search(r"supportedSchemaVersion = (\d+)", _STORE.read_text())
    if not match:
        raise SystemExit("cannot determine supportedSchemaVersion")
    return int(match.group(1))
