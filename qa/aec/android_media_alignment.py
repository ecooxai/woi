#!/usr/bin/env python3
"""Offline stress matrix for the Android media-route canceller (woi_echo.c).

android_media_aec.py pins the ideal case (reference perfectly aligned). This
measures what the phone actually produces: a reference whose alignment is off
by the AudioTrack/AudioRecord timestamp error, and moves at every reply.

  A  ERLE against a constant reference misalignment
  B  ERLE in the first second of each reply when the alignment jumps per reply
  C  double talk: near-end speech gain / correlation
  D  mildly non-linear loudspeaker

Usage: android_media_alignment.py <libwoi_echo_test.so> [--json]
(build the library with android_media_aec.py). No microphone, no device.
"""
from __future__ import annotations
import ctypes
import json
import math
import sys
import numpy as np

RATE, FRAME = 24000, 480


def load(path):
    lib = ctypes.CDLL(path)
    ptr = ctypes.POINTER(ctypes.c_int16)
    lib.woi_echo_create.argtypes = [ctypes.c_int] * 3
    lib.woi_echo_create.restype = ctypes.c_void_p
    lib.woi_echo_process.argtypes = [ctypes.c_void_p, ptr, ptr, ptr, ctypes.c_int]
    lib.woi_echo_process.restype = ctypes.c_int
    lib.woi_echo_destroy.argtypes = [ctypes.c_void_p]
    return lib, ptr


def pcm(x):
    return np.clip(np.rint(x), -32767, 32767).astype(np.int16)


def power(x):
    return float(np.mean(np.square(np.asarray(x, dtype=float)))) + 1e-9


def erle(raw, cleaned):
    return 10 * math.log10(power(raw) / max(power(cleaned), .25))


def speechlike(n, seed):
    """Coloured noise with a syllabic envelope and real pauses."""
    r = np.random.default_rng(seed)
    x = np.convolve(r.standard_normal(n), [0.35, 0.25, 0.17, 0.12, 0.07], mode='same')
    t = np.arange(n) / RATE
    env = np.clip(np.sin(2 * np.pi * 1.7 * t + r.uniform(0, 6)) * 1.4, 0, 1)
    env *= 0.5 + 0.5 * np.sin(2 * np.pi * 0.31 * t) ** 2
    return x * env


def echo_of(far):
    e = np.zeros(len(far))
    for d, g in [(720, .55), (1488, .22), (2520, -.12)]:
        e[d:] += far[:-d].astype(float) * g
    return e


def shift(x, s):
    """Positive s: the reference reaches the canceller s samples late."""
    if s == 0:
        return x
    y = np.zeros_like(x)
    if s > 0:
        y[s:] = x[:-s]
    else:
        y[:s] = x[-s:]
    return y


def main():
    lib, ptr = load(sys.argv[1])
    epoch = getattr(lib, 'woi_echo_output_epoch', None)  # absent in older builds
    if epoch:
        epoch.argtypes = [ctypes.c_void_p]
        epoch.restype = None

    def create():
        return lib.woi_echo_create(RATE, FRAME, RATE // 5)

    def cancel(mic, ref, st):
        out = np.empty_like(mic)
        for o in range(0, len(mic), FRAME):
            a, b, c = mic[o:o + FRAME], ref[o:o + FRAME], out[o:o + FRAME]
            lib.woi_echo_process(st, a.ctypes.data_as(ptr), b.ctypes.data_as(ptr),
                                 c.ctypes.data_as(ptr), len(a))
        return out.astype(float)

    rng = np.random.default_rng(7)
    n = RATE * 20
    far = pcm(speechlike(n, 1) * 9000)
    noise = rng.standard_normal(n) * 8
    report = {'misalignment': {}, 'reply_jitter': {}}

    print('A: ERLE dB vs reference misalignment (+ = reference late): 0-2 s / 2-4 s / last 4 s')
    for ms in [-150, -100, -60, -30, 0, 20, 28, 40, 60, 100]:
        mic = pcm(echo_of(far) + noise)
        st = create()
        out = cancel(mic, shift(far, ms * RATE // 1000), st)
        lib.woi_echo_destroy(st)
        o, m = out[FRAME:], mic[:-FRAME]
        row = [erle(m[:2 * RATE], o[:2 * RATE]), erle(m[2 * RATE:4 * RATE], o[2 * RATE:4 * RATE]),
               erle(m[-4 * RATE:], o[-4 * RATE:])]
        report['misalignment'][ms] = [round(v, 1) for v in row]
        print(f'  {ms:5d} ms: ' + ' '.join(f'{v:6.1f}' for v in row))

    print('B: ERLE dB per reply (first second / rest), six 4 s replies; the reference leads by')
    print('   50 ms and each reply redraws that by the timestamp error, as the phone does')
    gap, length = RATE * 3 // 10, 4 * RATE
    for jit in [0, 5, 10, 20, 30]:
        r = np.random.default_rng(3)
        segs = [np.concatenate([np.zeros(gap), speechlike(length, 10 + k) * 9000]) for k in range(6)]
        stream = pcm(np.concatenate(segs))
        mic = pcm(echo_of(stream) + r.standard_normal(len(stream)) * 8)
        st = create()
        first, rest = [], []
        for k in range(6):
            lo, hi = k * (gap + length), (k + 1) * (gap + length)
            off = -50 + (0 if k == 0 else int(r.integers(-jit, jit + 1)))
            if epoch:
                epoch(st)  # what WoiMediaEchoCanceller.beginOutput() does
            out = cancel(mic[lo:hi], shift(stream[lo:hi], off * RATE // 1000), st)
            m = mic[lo:hi]
            first.append(erle(m[gap:gap + RATE - FRAME], out[gap + FRAME:gap + RATE]))
            rest.append(erle(m[gap + RATE:-FRAME], out[gap + RATE + FRAME:]))
        lib.woi_echo_destroy(st)
        report['reply_jitter'][jit] = {'first_second': [round(v, 1) for v in first],
                                       'rest': [round(v, 1) for v in rest]}
        print(f'  +-{jit:2d} ms first: ' + ' '.join(f'{v:6.1f}' for v in first))
        print(f'          rest:  ' + ' '.join(f'{v:6.1f}' for v in rest))

    st = create()
    mic = pcm(echo_of(far) + noise)
    cancel(mic[:10 * RATE], far[:10 * RATE], st)
    near = speechlike(10 * RATE, 99) * 3000
    out = cancel(pcm(echo_of(far)[10 * RATE:] + near), far[10 * RATE:], st)
    lib.woi_echo_destroy(st)
    e, a = near[:-FRAME], out[FRAME:]
    report['double_talk'] = {'correlation': round(float(np.corrcoef(e, a)[0, 1]), 3),
                             'gain': round(float(np.dot(e, a) / np.dot(e, e)), 3)}
    print('C: double talk near-end', report['double_talk'])

    clipped = np.tanh(far / 12000.) * 12000
    mic = pcm(echo_of(clipped) + noise)
    st = create()
    out = cancel(mic, far, st)
    lib.woi_echo_destroy(st)
    report['nonlinear_erle_db'] = round(erle(mic[-4 * RATE - FRAME:-FRAME], out[-4 * RATE:]), 1)
    print('D: soft-clipping loudspeaker ERLE dB', report['nonlinear_erle_db'])
    if '--json' in sys.argv:
        print(json.dumps(report))


if __name__ == '__main__':
    main()
