#!/bin/sh
# TEST ONLY. Makes the audio test clips in this folder with the distribution's ffmpeg (Ubuntu package, inside the
# rcd330-build container; apt-get install ffmpeg). Synthetic tones only, no recorded audio.
#   docker run --rm -v "$PWD":/work -w /work rcd330-build sh -c 'apt-get update -q && apt-get install -yq ffmpeg && test/sim/audio/make.sh'
# Each clip: <name>.au = the encoded packets ([u16 BE length][packet]..., au.py) and, for the unit tests,
# <name>.ref.s16le = ffmpeg's own decode of the same file (the reference, signed 16-bit little-endian, interleaved).
set -e
cd "$(dirname "$0")"
T=$(mktemp -d)
F="ffmpeg -v error -y"
# media: AAC-LC 48 kHz stereo (what the iPhone sends on stream 102), 1 s, 440 Hz left / 1 kHz right
$F -f lavfi -i "sine=frequency=440:sample_rate=48000:duration=1" -f lavfi -i "sine=frequency=1000:sample_rate=48000:duration=1" \
   -filter_complex "[0][1]join=inputs=2:channel_layout=stereo,volume=2" -c:a aac -profile:a aac_low -b:a 128k -f adts "$T/m.aac"
python3 -I au.py adts "$T/m.aac" tone-aaclc-48k-stereo.au
$F -i "$T/m.aac" -f s16le -ac 2 -ar 48000 tone-aaclc-48k-stereo.ref.s16le
# voice: Opus 16 kHz mono, 20 ms frames (stream 100 speech), 1 s, a 300 Hz + 1.2 kHz mixture
$F -f lavfi -i "aevalsrc=0.25*sin(2*PI*300*t)+0.2*sin(2*PI*1200*t):s=16000:d=1" -c:a libopus -application voip -frame_duration 20 -b:a 24k "$T/v.opus"
python3 -I au.py ogg "$T/v.opus" voice-opus-16k-mono.au
$F -i "$T/v.opus" -f s16le -ac 1 -ar 16000 voice-opus-16k-mono.ref.s16le
# alert: Opus 48 kHz mono, 20 ms frames (stream 101 / 100 alert), 0.5 s, 880 Hz (no reference: e2e only)
$F -f lavfi -i "sine=frequency=880:sample_rate=48000:duration=0.5" -af volume=2 -c:a libopus -application audio -frame_duration 20 -b:a 48k "$T/a.opus"
python3 -I au.py ogg "$T/a.opus" alert-opus-48k-mono.au
# W008, e2e only (no reference): media AAC-LC 44.1 kHz stereo (440 Hz left / 1 kHz right, 1 s) and voice Opus 24 kHz mono
# (300 Hz + 1.2 kHz, 20 ms frames, 1 s), the other rates the translator's opus preset offers
$F -f lavfi -i "sine=frequency=440:sample_rate=44100:duration=1" -f lavfi -i "sine=frequency=1000:sample_rate=44100:duration=1" \
   -filter_complex "[0][1]join=inputs=2:channel_layout=stereo,volume=2" -c:a aac -profile:a aac_low -b:a 128k -f adts "$T/m44.aac"
python3 -I au.py adts "$T/m44.aac" tone-aaclc-44k-stereo.au
$F -f lavfi -i "aevalsrc=0.25*sin(2*PI*300*t)+0.2*sin(2*PI*1200*t):s=24000:d=1" -c:a libopus -application voip -frame_duration 20 -b:a 32k "$T/v24.opus"
python3 -I au.py ogg "$T/v24.opus" voice-opus-24k-mono.au
rm -rf "$T"
ls -l
