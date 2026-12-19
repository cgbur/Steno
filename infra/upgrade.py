"""Code-only upgrades of the existing Steno pilot, without changing its config."""
import argparse
import base64
import hashlib
import json
from pathlib import Path
import subprocess
import tempfile
import zipfile

RELAY = Path(__file__).resolve().parent / "relay"
PACKAGE = RELAY / "target/lambda/steno-workspace/bootstrap.zip"
BACKUPS = RELAY / "target/.pilot-rollback"
PROFILE = Path.home() / "Library/Application Support/Steno Pilot/Pilot.json"
FUNCTION = ("--function-name", "steno-pilot")


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def aws(*args):
    cmd = ["aws", "--region", "us-west-2", "--no-cli-pager", "--output", "json", *args]
    result = subprocess.run(cmd, stdout=subprocess.PIPE, check=True)
    return json.loads(result.stdout) if result.stdout else None


def checksum(path):
    return base64.b64encode(hashlib.sha256(path.read_bytes()).digest()).decode()


def current():
    return aws("lambda", "get-function-configuration", *FUNCTION)


def validate(config, profile, ttl):
    env = config["Environment"]["Variables"]
    require(config["Runtime"] == "provided.al2023" and config["Architectures"] == ["arm64"]
            and config["State"] == "Active" and config["LastUpdateStatus"] == "Successful",
            "Unexpected runtime, architecture or deployment state")
    require(env["STENO_API"] == profile["api"]
            and env["STENO_CLIENT"] == profile["installed"]["client_id"]
            and env["STENO_TABLE"] == "steno-pilot-mailbox", "Wrong workspace")
    require(ttl["TimeToLiveStatus"] == "ENABLED" and ttl["AttributeName"] == "expires",
            "Check mailbox TTL before upgrading")
    days = int(env.get("STENO_RETENTION_DAYS", "30"))
    require(1 <= days <= 365, "Invalid retention")
    return days


def install(package, previous, expected):
    require(checksum(package) == expected, "Package changed")
    result = aws("lambda", "update-function-code", *FUNCTION, "--revision-id",
                 previous["RevisionId"], "--zip-file", "fileb://" + str(package),
                 "--query", "CodeSha256")
    require(result == expected, "Unexpected upload digest")
    aws("lambda", "wait", "function-updated-v2", *FUNCTION)
    latest = current()
    require(latest["CodeSha256"] == expected, "Check concurrent Lambda update")
    return latest


def smoke(days):
    with tempfile.TemporaryDirectory() as folder:
        output = Path(folder) / "result"
        result = aws("lambda", "invoke", *FUNCTION,
                     "--payload", '{"check":"workspace"}',
                     "--cli-binary-format", "raw-in-base64-out", str(output))
        require(result["StatusCode"] == 200 and not result.get("FunctionError"),
                "Workspace probe failed")
        data = json.loads(output.read_bytes())
        require(data.get("healthy") is True and data["documents"] == 1
                and data.get("scopedSync") == 1 and data["retentionDays"] == days,
                "Unexpected workspace response")


def upgrade(apply):
    with zipfile.ZipFile(PACKAGE) as package:
        require(package.namelist() == ["bootstrap"] and package.getinfo("bootstrap").external_attr >> 16 & 0o111,
                "Expected an executable Lambda bootstrap")
        binary = package.read("bootstrap")
        require(binary.startswith(b"\x7fELF\x02\x01") and binary[18:20] == b"\xb7\x00", "Expected ARM64 ELF")
    digest = checksum(PACKAGE)
    profile = json.loads(PROFILE.read_text())
    original = current()
    ttl = aws("dynamodb", "describe-time-to-live", "--table-name",
              "steno-pilot-mailbox")["TimeToLiveDescription"]
    days = validate(original, profile, ttl)
    old = original["CodeSha256"]
    if old == digest:
        smoke(days)
        print("Already current. Workspace read passed.")
        return
    backup = BACKUPS / (base64.b64decode(old, validate=True).hex() + ".zip")
    require(backup.is_file() and checksum(backup) == old,
            "No exact rollback archive for the deployed code. Back it up first.")
    print("Workspace, TTL and previous package match. Candidate SHA-256", digest)
    if not apply:
        print("Preflight only. No deployment.")
        return
    # Keep this exact build available for the following deployment.
    candidate = BACKUPS / (base64.b64decode(digest).hex() + ".zip")
    if not candidate.exists():
        with candidate.open("xb") as output:
            output.write(PACKAGE.read_bytes())
    require(checksum(candidate) == digest, "Bad candidate archive")
    updated = install(candidate, original, digest)
    try:
        smoke(days)
    except Exception:
        # Don't overwrite another deployment if the revision changed after our update.
        install(backup, updated, old)
        print("Probe failed. Previous Lambda code restored.")
        raise
    print("Code updated. Workspace read, documents and scoped sync passed.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--apply", action="store_true")
    try:
        upgrade(parser.parse_args().apply)
    except (OSError, KeyError, ValueError, RuntimeError, subprocess.CalledProcessError) as error:
        raise SystemExit(str(error))
