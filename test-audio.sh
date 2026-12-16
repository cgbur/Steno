#!/bin/bash
set -eu
cd "$(dirname "$0")"
mkdir -p target
say -v Samantha -o target/maya.aiff 'The quick brown fox jumps over the lazy dog.'
say -v 'Eddy (English (US))' -o target/leo.aiff 'The train leaves tomorrow morning.'
"${1:-target/Steno.app}/Contents/MacOS/Steno" --test-audio target/maya.aiff target/leo.aiff
for voice in maya leo; do
  afconvert -f WAVE -d LEI16@48000 -c 2 "target/$voice.aiff" "target/${voice}48.wav"
done
"${1:-target/Steno.app}/Contents/MacOS/Steno" --test-audio target/maya48.wav target/leo48.wav
for voice in maya leo; do
  afconvert -f WAVE -d LEI16@16000 -c 1 "target/$voice.aiff" "target/${voice}16.wav"
done
"${1:-target/Steno.app}/Contents/MacOS/Steno" --test-audio target/maya16.wav target/leo16.wav target/maya48.wav
say -v Samantha -o target/closing.aiff 'Thank you.'
"${1:-target/Steno.app}/Contents/MacOS/Steno" --test-closing-phrase target/closing.aiff
