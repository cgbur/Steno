#!/bin/bash
set -eu
cd "$(dirname "$0")"
file=cohere-transcribe-2.0-nano-Q8_0.gguf
repo=cohere-transcribe-2.0-nano-gguf
rev=e964315c3683c5c767418452ccce0819f455ac11
cache="$HOME/.cache/huggingface/hub/models--handy-computer--$repo/snapshots/$rev/$file"
mkdir -p models
if [ -f "$cache" ]; then
  cp "$cache" "models/$file.part"
else
  curl -fL --retry 2 "https://huggingface.co/handy-computer/$repo/resolve/$rev/$file" -o "models/$file.part"
fi
echo "2afb16bce03e75f2c25aefc3dbc0eaba8734a98a6ddb3bba50147d6b6fcbcd89  models/$file.part" | shasum -a 256 -c -
mv "models/$file.part" "models/$file"
vad=silero-vad-v6.2-F32.gguf
if [ ! -f "models/$vad" ]; then
  curl -fL --retry 2 "https://huggingface.co/handy-computer/silero-vad-v6.2-gguf/resolve/main/$vad" -o "models/$vad.part"
  echo "0d871a800c420fdd5d1b17a3aea4296d1c39608f0ff4a9295eb76457eb1c88e6  models/$vad.part" | shasum -a 256 -c -
  mv "models/$vad.part" "models/$vad"
fi
