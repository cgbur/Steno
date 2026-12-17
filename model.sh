#!/bin/bash
# Developer builds bundle both models. Shipping images fetch neither.
set -euo pipefail
vad=silero-vad-v6.2-F32.gguf
vad_sha=0d871a800c420fdd5d1b17a3aea4296d1c39608f0ff4a9295eb76457eb1c88e6
nano=cohere-transcribe-2.0-nano-Q8_0.gguf
nano_sha=2afb16bce03e75f2c25aefc3dbc0eaba8734a98a6ddb3bba50147d6b6fcbcd89
nano_rev=e964315c3683c5c767418452ccce0819f455ac11
vad_rev=a9b2d61c20ae4ddf3644edb34969e8185a485448

verify() {
  printf '%s  %s\n' "$2" "$1" | shasum -a 256 -c -
}

# Read-only check. Never fall back to the development cache or network here.
if [[ $# == 2 && $1 == --verify-slim ]]; then
  [[ -d "$2/Contents/Resources" ]] || { echo "Missing app resources in $2" >&2; exit 1; }
  assets=$(find "$2" -iname '*.gguf')
  if [[ -n "$assets" ]]; then
    printf 'Unexpected model in slim app:\n%s\n' "$assets" >&2
    exit 1
  fi
  echo "Verified slim app contains no GGUF models"
  exit 0
fi
if [[ $# != 0 ]]; then
  echo "Usage: ./model.sh [--verify-slim path/to/Steno.app]" >&2
  exit 1
fi

cd "$(dirname "$0")"
mkdir -p models
ensure_model() (
  local file=$1 repo=$2 revision=$3 sha=$4
  local dest="models/$file"
  local cache="$HOME/.cache/huggingface/hub/models--handy-computer--$repo/snapshots/$revision/$file"
  if [[ -f "$dest" ]]; then
    verify "$dest" "$sha"
    return
  fi
  local part
  part=$(mktemp "$dest.part.XXXXXXXX")
  trap 'rm -f "$part"' EXIT
  if [[ -f "$cache" ]]; then
    cp "$cache" "$part"
  else
    curl -fL --proto '=https' --retry 2 "https://huggingface.co/handy-computer/$repo/resolve/$revision/$file" -o "$part"
  fi
  verify "$part" "$sha"
  mv "$part" "$dest"
  trap - EXIT
)

ensure_model "$vad" silero-vad-v6.2-gguf "$vad_rev" "$vad_sha"
ensure_model "$nano" cohere-transcribe-2.0-nano-gguf "$nano_rev" "$nano_sha"
