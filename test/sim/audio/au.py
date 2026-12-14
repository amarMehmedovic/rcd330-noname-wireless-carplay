#!/usr/bin/env python3
"""TEST ONLY. Turns an encoder's output into the simple packet file the translator's tests read:
`[u16 big-endian length][packet]...`, one raw codec packet each (what the iPhone puts in an RTP payload).

  au.py adts IN.aac OUT.au     AAC in ADTS frames (ffmpeg -f adts) -> raw AAC access units (headers dropped)
  au.py ogg  IN.opus OUT.au    Ogg Opus (ffmpeg -c:a libopus) -> raw Opus packets (OpusHead/OpusTags dropped)
"""
import struct, sys

def adts(b):
    i, out = 0, []
    while i + 7 <= len(b):
        if b[i] != 0xFF or b[i + 1] & 0xF6 != 0xF0: raise SystemExit(f'no ADTS sync at {i}')
        n = ((b[i + 3] & 3) << 11) | (b[i + 4] << 3) | (b[i + 5] >> 5)
        hl = 7 if b[i + 1] & 1 else 9
        out.append(b[i + hl:i + n]); i += n
    return out

def ogg(b):
    i, out, cur = 0, [], b''
    while i + 27 <= len(b):
        if b[i:i + 4] != b'OggS': raise SystemExit(f'no Ogg page at {i}')
        nseg = b[i + 26]; lace = b[i + 27:i + 27 + nseg]; j = i + 27 + nseg
        for l in lace:
            cur += b[j:j + l]; j += l
            if l < 255: out.append(cur); cur = b''
        i = j
    return out[2:]   # OpusHead, OpusTags

kind, src, dst = sys.argv[1:4]
pk = {'adts': adts, 'ogg': ogg}[kind](open(src, 'rb').read())
with open(dst, 'wb') as f:
    for p in pk: f.write(struct.pack('>H', len(p)) + p)
print(f'{dst}: {len(pk)} packets, {sum(map(len, pk))} bytes')
