#!/bin/bash
# Run after test-ui.sh, using only synthetic audio and the disposable test database.
set -euo pipefail
cd "$(dirname "$0")/.."
dir=$(mktemp -d "$PWD/target/import.XXXXXXXX")
trap 'rm -rf "$dir"' EXIT
say -v Samantha -o "$dir/speech.aiff" 'The quick brown fox jumps over the lazy dog.'
afconvert -f WAVE -d LEI16@48000 -c 2 "$dir/speech.aiff" "$dir/stereo.wav"
afconvert -f m4af -d aac "$dir/speech.aiff" "$dir/speech.m4a"
afconvert -f mp4f -d aac "$dir/speech.aiff" "$dir/audio.mp4"
printf 'not media\n' > "$dir/invalid.mp4"
valid=("$dir/audio.mp4" "$dir/stereo.wav" "$dir/speech.aiff" "$dir/speech.m4a")
invalid=("$dir/invalid.mp4")
# Optional video and MP3 coverage with nix shell nixpkgs#ffmpeg -c bash tests/test-media-import.sh
if command -v ffmpeg >/dev/null; then
  ffmpeg -loglevel error -f lavfi -i color=size=160x90:rate=12:duration=5 -i "$dir/stereo.wav" -c:v mpeg4 -c:a aac "$dir/meeting.mp4"
  ffmpeg -loglevel error -i "$dir/meeting.mp4" -an -c:v copy "$dir/video-only.mp4"
  ffmpeg -loglevel error -i "$dir/stereo.wav" "$dir/speech.mp3"
  ffmpeg -loglevel error -f lavfi -i anullsrc -t 4 "$dir/silence.wav"
  valid+=("$dir/meeting.mp4" "$dir/speech.mp3")
  invalid+=("$dir/video-only.mp4" "$dir/silence.wav")
fi
export STENO_TEST_MODEL_PATH="$PWD/models/cohere-transcribe-2.0-nano-Q8_0.gguf"
export STENO_TEST_VAD_PATH="$PWD/models/silero-vad-v6.2-F32.gguf"
# A longer file exercises the preview, mid-file cancellation and batch reset.
for i in {1..18}; do
  printf 'On the harbor walk, we found a small sign pointing to the ferry landing. Can we make that easier to see? [[slnc 750]] '
done > "$dir/meeting.txt"
say -v Samantha -f "$dir/meeting.txt" -o "$dir/Harbor walk and ferry landing review.aiff"
target/ui/check --test-audio --import "${valid[@]}" --reject "${invalid[@]}" --long "$dir/Harbor walk and ferry landing review.aiff"
