"""List bundled components without including paths from the developer's Mac."""
import json
from pathlib import Path
import subprocess

src = Path("target/transcribe.cpp")
print("""Steno pilot — third-party notices

Cohere Transcribe 2.0 Nano, quantized Q8_0 by Handy, Apache License 2.0
https://huggingface.co/handy-computer/cohere-transcribe-2.0-nano-gguf
Silero VAD 6.2, GGUF conversion by Handy, MIT
https://huggingface.co/handy-computer/silero-vad-v6.2-gguf
transcribe.cpp, ggml, Silero VAD and miniz
https://github.com/handy-computer/transcribe.cpp
""")
for name in ("scripts/lib/phonon-LICENSE-Apache-2.0.txt", "LICENSE", "THIRD-PARTY-LICENSES.md"):
    print((src / name).read_text())
meta = json.loads(subprocess.check_output([
    "cargo", "metadata", "--format-version", "1", "--locked", "--offline",
    "--filter-platform", "aarch64-apple-darwin"
]))
for package in meta["packages"]:
    if not package["source"]:
        continue
    root = Path(package["manifest_path"]).parent
    print("\n", package["name"], package["version"], package["license"])
    files = [f for f in root.iterdir() if f.is_file() and
             f.name.upper().startswith(("LICENSE", "LICENCE", "NOTICE", "COPYING"))]
    if package["name"] == "sqlcipher-src":
        files.extend((root / "sqlcipher").glob("LICENSE*"))
    if package["name"] == "openssl-src":
        files.append(root / "openssl/LICENSE.txt")
    if package["name"] == "sonora-aec3" and not files:
        # This subcrate omits its workspace's shared BSD license file.
        root_crate = next(p for p in meta["packages"] if p["name"] == "sonora"
                          and p["version"] == package["version"] and p["repository"] == package["repository"]
                          and p["license"] == package["license"])
        files.append(Path(root_crate["manifest_path"]).parent / "LICENSE")
    if not files:
        raise SystemExit("License file missing for " + package["name"])
    for path in sorted(files):
        print(path.read_text())
