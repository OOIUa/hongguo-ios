#!/usr/bin/env python3
"""Check shader arithmetic on CPU, using NumPy, a C++17 compiler and FFmpeg."""
# SPDX-License-Identifier: GPL-3.0-only
import os
from pathlib import Path
import re
import subprocess as sp
import tempfile
import numpy as np

ROOT = Path(__file__).resolve().parents[2]

def build(tmp):
    swift = (ROOT / "Sources/Media/ClarityKernels.swift").read_text()
    code = swift.split('#"""', 1)[1].split('"""#', 1)[0]
    code = code.replace('#include <metal_stdlib>', '').replace('using namespace metal;', '')
    code = re.sub(r'\[\[(texture\([01]\)|thread_position_in_grid)\]\]', '', code)
    code = code.replace("kernel void", "void").replace("access::", "PlaneAccess::")
    (tmp / 'ClarityKernels.inc').write_text(code)
    exe = tmp / "reference"
    sp.run([os.getenv("CXX", "c++"), "-std=c++17", "-O3", "-I", str(tmp),
            str(ROOT / "TV/Tests/ClarityReference.cpp"), "-o", str(exe)], check=True)
    return exe

def apply(exe, raw, w, h):
    data = sp.check_output([str(exe), str(w), str(h)], input=raw)
    assert len(data) == len(raw)
    return data

def planes(raw, w, h):
    a = np.frombuffer(raw, dtype=np.uint8).reshape(-1, h*3//2, w)
    return a[:, :h].astype(np.float32), a[:, h:].reshape(-1, h//2, w//2, 2).astype(np.float32)

def synthetic(exe):
    rng = np.random.default_rng(351)
    for w, h in [(178, 98), (98, 178), (2, 2)]:
        raw = bytes([110])*(w*h) + bytes([97, 167])*(w*h//4)
        assert apply(exe, raw, w, h) == raw
    w, h = 192, 112
    y, x = np.indices((h, w))
    c = np.indices((h//2, w//2))[1]
    def run(lum, u, v):
        return planes(apply(exe, lum.astype('u1').tobytes() +
                            np.stack([u, v], axis=2).astype('u1').tobytes(), w, h), w, h)
    edge = np.where(x < 96, 23, 216)
    u = np.where(c < 48, 72, 163)
    v = np.where(c < 48, 182, 94)
    hard, uv = run(edge, u, v)
    assert np.array_equal(hard[0], edge) and np.array_equal(uv[0], np.stack([u, v], axis=2))
    ramp = x + 20
    assert np.array_equal(run(ramp, u, v)[0][0], ramp)
    noisy = 112 + rng.integers(-4, 5, size=(h, w))
    quiet, _ = run(noisy, u, v)
    assert quiet.std() < noisy.std()*0.85
    blocks = 106 + 8*((x//8 + y//8)%2)
    uvBlocks = 98 + 8*((c//4)%2)
    soft, uv = run(blocks, uvBlocks, 256 - uvBlocks)
    def steps(plane, period):
        return np.abs(np.diff(plane.astype(float), axis=-1)[...,period-1::period]).mean()
    assert steps(soft,8)<5.0 and steps(uv[...,0],4)<5 and steps(uv[...,1],4)<5
    # A softened edge should become steeper, without overshooting either side.
    detail = np.where(x < 96, 96, 136)
    detail[:,95], detail[:,96] = 106,126
    restored, _ = run(detail, u, v)
    assert restored.min() >= 96 and restored.max() <= 136 and restored[0,50,96] - restored[0,50,95] > 20
    print(f"PASS synthetic  noise SD {noisy.std():.2f} -> {quiet.std():.2f}, "
          f"Y block step 8 -> {steps(soft,8):.2f}, Cb step 8 -> {steps(uv[...,0],4):.2f}")
    print("PASS constant planes, ramps, strong edges, detail, chroma parity and padded dispatch")

def clips(exe, tmp):
    def decode(path):
        return sp.check_output(['ffmpeg','-v','error','-threads','2','-i',str(path),'-frames:v','24',
                                '-pix_fmt','nv12','-f','rawvideo','-'])
    results = []
    for side, w, h in [('Tall', 720, 1280), ('Wide', 1280, 720)]:
        video = ROOT / f'TV/Resources/Bench{side}720.mp4'
        clean = planes(decode(video), w, h)
        for crf in [35, 42]:
            compressed = tmp / 'low.mp4'
            sp.run(['ffmpeg','-v','error','-y','-i',str(video),'-frames:v','24','-an',
                    '-c:v','libx264','-threads','2','-crf',str(crf),str(compressed)], check=True)
            raw = decode(compressed)
            before = planes(raw, w, h)
            after = planes(apply(exe, raw, w, h), w, h)
            def score(yuv):
                mse = [np.mean((out-ref)**2) for ref, out in zip(clean, yuv)]
                psnr = 10*np.log10(255**2 / ((2*mse[0]+mse[1])/3))
                # Compare the gradient to the original at 8px luma boundaries.
                # This penalizes loss of an actual edge as well as excess steps.
                error = yuv[0]-clean[0]
                boundary = np.mean([np.abs(a[...,8::8] - a[...,7:-1:8]).mean()
                                    for a in (error, error.swapaxes(1,2))])
                return float(psnr), float(boundary)
            a, b = score(before), score(after)
            results.append([*a, *b])
            assert np.isfinite([*a, *b]).all() and b[0] > a[0] - 0.25
            print(f'{side} CRF {crf}   YUV PSNR {a[0]:.3f} -> {b[0]:.3f} dB   '
                  f'boundary gradient MAE {a[1]:.3f} -> {b[1]:.3f}')
    mean = np.mean(results, axis=0)
    print(f'Avg boundary error change {(mean[3]/mean[1]-1)*100:+.1f}%, mean PSNR change {mean[2]-mean[0]:+.3f} dB')
    assert mean[3] < mean[1], "excess boundary error"

if __name__ == '__main__':
    with tempfile.TemporaryDirectory() as directory:
        tmp = Path(directory)
        exe = build(tmp)
        synthetic(exe)
        clips(exe, tmp)
