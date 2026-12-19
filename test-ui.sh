#!/bin/bash
set -eu
cd "$(dirname "$0")"
(cd infra/relay && cargo build --locked --example rehearsal)
./native.sh
cargo build --locked
mkdir -p target/ui
# Compile the check extension in the same file as the private view actions.
cat mac/Steno.swift tests/SessionCheck.swift >target/ui/Steno.swift
flags=(-D STENO_UI_CHECK)
if [[ "${1:-}" == --studies ]]; then
  flags+=(-D STENO_STUDIES tests/StudyCheck.swift tests/AmbientStudy.swift tests/ReadingStudy.swift)
fi
if [[ "${STENO_RENDER_SAMPLE:-}" == 1 ]]; then
  flags+=(-D STENO_RENDER_SAMPLE)
  cat tests/StageMovie.swift >>target/ui/Steno.swift
fi
if [[ "${STENO_AMI:-}" == 1 ]]; then
  flags+=(-D STENO_AMI tests/MeetingCheck.swift)
  for model in cohere-transcribe-2.0-nano-Q8_0 silero-vad-v6.2-F32; do
    ln -sf "../../models/$model.gguf" "target/ui/$model.gguf"
  done
fi
sources=()
for file in mac/*.swift; do
  if [[ "$file" != mac/Steno.swift ]]; then sources+=("$file"); fi
done
/usr/bin/swiftc -j 4 "${flags[@]}" \
  -I target/transcribe.cpp/include target/asr/src/libtranscribe.a target/asr/ggml/src/*.a \
  -lc++ -framework Accelerate -swift-version 5 -parse-as-library \
  -module-cache-path target/modules -import-objc-header mac/Bridge.h \
  "${sources[@]}" tests/PilotCheck.swift tests/WireCheck.swift tests/DocumentCheck.swift tests/ReadingFixture.swift tests/OutlineStudy.swift tests/QuietTide.swift tests/QuietScore.swift target/ui/Steno.swift target/debug/libsteno_mac.a -o target/ui/check
target/ui/check "$@"
