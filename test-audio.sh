#!/bin/bash
set -eu
cd "$(dirname "$0")"
app="${1:-target/Steno.app}"
nano=cohere-transcribe-2.0-nano-Q8_0.gguf
vad=silero-vad-v6.2-F32.gguf
unset STENO_TEST_MODEL_PATH STENO_TEST_VAD_PATH
if [[ ! -f "$app/Contents/Resources/$nano" || ! -f "$app/Contents/Resources/$vad" ]]; then
  if [[ ! -f "models/$nano" || ! -f "models/$vad" ]]; then
    echo "Slim app tests need local weights. Run ./model.sh first." >&2
    exit 1
  fi
  export STENO_TEST_MODEL_PATH="$PWD/models/$nano"
  export STENO_TEST_VAD_PATH="$PWD/models/$vad"
fi
mkdir -p target
say -v Samantha -o target/maya.aiff 'The quick brown fox jumps over the lazy dog.'
say -v 'Eddy (English (US))' -o target/leo.aiff 'The train leaves tomorrow morning.'
"$app/Contents/MacOS/Steno" --test-audio target/maya.aiff target/leo.aiff
for voice in maya leo; do
  afconvert -f WAVE -d LEI16@48000 -c 2 "target/$voice.aiff" "target/${voice}48.wav"
done
"$app/Contents/MacOS/Steno" --test-audio target/maya48.wav target/leo48.wav
for voice in maya leo; do
  afconvert -f WAVE -d LEI16@16000 -c 1 "target/$voice.aiff" "target/${voice}16.wav"
done
"$app/Contents/MacOS/Steno" --test-audio target/maya16.wav target/leo16.wav target/maya48.wav
say -v Samantha -o target/closing.aiff 'Thank you.'
"$app/Contents/MacOS/Steno" --test-closing-phrase target/closing.aiff
