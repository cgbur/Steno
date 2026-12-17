"""Prepare the public installed-app fields for a single private pilot build."""
import json
import re
import sys
from pathlib import Path


def sanitized(config):
    client = config["installed"]
    if set(config) != {"api", "installed"} or set(client) != {"client_id", "client_secret"}:
        raise ValueError("Unexpected fields in desktop configuration")
    api, identifier, secret = config["api"], client["client_id"], client["client_secret"]
    if not (re.fullmatch(r"[a-z0-9]{10}", api)
            and re.fullmatch(r"[0-9]+-[a-z0-9]+\.apps\.googleusercontent\.com", identifier)
            and re.fullmatch(r"GOCSPX-[A-Za-z0-9_-]{20,48}", secret)):
        raise ValueError("Invalid Google Desktop client or workspace")
    return {"api": api, "installed": {"client_id": identifier, "client_secret": secret}}


if __name__ == "__main__":
    source, destination = map(Path, sys.argv[1:])
    fields = sanitized(json.loads(source.read_text()))
    with destination.open("x") as output:
        json.dump(fields, output)
