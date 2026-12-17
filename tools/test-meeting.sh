#!/bin/bash
# AMI Meeting Corpus, AMI Consortium / University of Edinburgh, CC BY 4.0.
# https://groups.inf.ed.ac.uk/ami/download/ · https://creativecommons.org/licenses/by/4.0/
# Fetch only the start of EN2002b. No recordings or derived transcripts ship with Steno.
set -euo pipefail
cd "$(dirname "$0")/.."
# The developer-only AMI harness needs the full offline decoder.
./model.sh
mkdir -p target/ami
base=https://groups.inf.ed.ac.uk/ami/AMICorpusMirror/amicorpus/EN2002b/audio
while read -r channel checksum; do
  file="target/ami/EN2002b.$channel.wav"
  if ! echo "$checksum  $file" | shasum -a 256 -c -s - 2>/dev/null; then
    curl --fail --silent --show-error --location --proto '=https' --retry 2 --max-time 180 \
      --range 0-11520127 --max-filesize 11520128 "$base/EN2002b.$channel.wav" -o "$file.part"
    echo "$checksum  $file.part" | shasum -a 256 -c -
    mv "$file.part" "$file"
  fi
done <<'CHECKSUMS'
Headset-0 ff33872e8178842185afe73e1d2390ed8121d14985c4bdad490a9e73e76d3537
Headset-1 6675a637de55ae37deae5c3e42c36b5034a97dbc182019507cc2d30db543e120
Headset-2 3e671e333a904079670b7c9a3742009b14fef17f911f0cc88bdce52bd758ae9a
Headset-3 3a6ee7371ff394c0564aba23ba4ea1fab5eb3b3e4abedb826a9a1012ed162a59
Mix-Headset 3332b7c8e8d2f487a14f53165582e034c53e267323b608bdc48aa061882535be
CHECKSUMS
STENO_AMI=1 ./test-ui.sh
