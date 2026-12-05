#!/usr/bin/env python3
"""
Safe Auto Color Correct
=======================
Automatic exposure and colour-balance correction for scanned film, with
limits so badly underexposed frames are not pushed until they fall apart.

Why the limits matter
---------------------
In an 8-bit scan, a very dark frame may hold almost all of its picture in
only 5-10 of the 256 brightness levels. Stretching those few levels to fill
the full range makes every level a big flat step (posterisation), and it
also reveals the square video-compression blocks hidden in the blacks.

What this script does differently
---------------------------------
1. GAIN CAP       Brightening is limited to --max-gain (default 6x). A
                  frame that would need 30x is lifted 6x and left looking
                  like a dark scene, instead of being destroyed.
2. COLOUR CAP     Each colour channel may differ from the overall gain by
                  at most --max-color-shift (default 25 %). Colour balance
                  also fades out on very dark frames, where the "colour"
                  of the darkest pixels is mostly noise.
3. SMOOTHING      Before the gain is applied, an edge-preserving filter
                  blends neighbouring pixels to soften compression blocks
                  and the steps between levels. It gets stronger as the
                  gain rises and is skipped when no real gain is applied.
4. SOFT HIGHLIGHTS  Bright points (lamps, TV screens) roll off smoothly
                  instead of clipping to flat white.
5. 16-BIT OUTPUT  Images are written as 16-bit TIFF/PNG so no new steps
                  are added on the way out.
6. NO FLICKER     In video, gains are smoothed from frame to frame.

Dependencies:
    pip install opencv-python-headless numpy

Usage:
    python3 safe_color_correct.py input.tif output.tif
    python3 safe_color_correct.py input.tif output.tif --max-gain 8
    python3 safe_color_correct.py input.mov output.mov --max-gain 4
"""

import argparse
import os
import sys
from pathlib import Path

import cv2
import numpy as np


# ---------------------------------------------------------------------------
# Loading / saving
# ---------------------------------------------------------------------------

def to_float(img: np.ndarray) -> np.ndarray:
    """Convert an 8- or 16-bit BGR(A) image to float32 BGR in 0..1."""
    if img.ndim == 2:
        img = cv2.cvtColor(img, cv2.COLOR_GRAY2BGR)
    if img.shape[2] == 4:
        img = img[:, :, :3]                  # drop alpha
    if img.dtype == np.uint16:
        return img.astype(np.float32) / 65535.0
    if img.dtype == np.uint8:
        return img.astype(np.float32) / 255.0
    return np.clip(img.astype(np.float32), 0.0, 1.0)


def source_step(img: np.ndarray) -> float:
    """Size of one brightness level in the source, in 0..1 units."""
    return 1.0 / 65535.0 if img.dtype == np.uint16 else 1.0 / 255.0


# ---------------------------------------------------------------------------
# Analysis
# ---------------------------------------------------------------------------

def active_area(img: np.ndarray, black_thresh: float = 0.004) -> tuple:
    """
    Find the picture area, ignoring pillarbox / letterbox bars so they do
    not pull the black point or colour statistics.
    Returns (y0, y1, x0, x1).
    """
    luma = img.mean(axis=2)
    h, w = luma.shape
    cols = np.where(luma.max(axis=0) > black_thresh)[0]
    rows = np.where(luma.max(axis=1) > black_thresh)[0]
    if len(cols) < w * 0.25 or len(rows) < h * 0.25:
        return 0, h, 0, w
    return rows[0], rows[-1] + 1, cols[0], cols[-1] + 1


def analyse(img: np.ndarray,
            max_gain: float,
            max_color_shift: float,
            target_white: float) -> dict:
    """
    Work out black point, overall gain and per-channel gains for one frame,
    with the caps applied.
    """
    y0, y1, x0, x1 = active_area(img)
    area = img[y0:y1, x0:x1].reshape(-1, 3)

    # Black point per channel, never more than a tiny amount.
    black = np.percentile(area, 0.5, axis=0).astype(np.float32)
    black = np.minimum(black, 0.02)

    lifted = np.clip(area - black, 0.0, None)
    luma = lifted.mean(axis=1)
    white_luma = float(np.percentile(luma, 99.5))

    # --- overall gain (capped) ---
    wanted_gain = target_white / max(white_luma, 1e-6)
    gain = float(np.clip(wanted_gain, 1.0, max_gain))

    # --- colour balance (capped and faded on dark frames) ---
    # Grey-world on the brighter half of the picture: average R, G, B of
    # well-exposed pixels should be roughly equal.
    bright = luma > np.percentile(luma, 50)
    chan_means = lifted[bright].mean(axis=0) if bright.any() else lifted.mean(axis=0)
    chan_means = np.maximum(chan_means, 1e-6)
    balance = chan_means.mean() / chan_means            # >1 boosts a weak channel
    balance = np.clip(balance, 1.0 - max_color_shift, 1.0 + max_color_shift)

    # Confidence: how much real picture there is. With highlights under
    # ~4 % of full scale, colour readings are mostly noise, so we fade the
    # colour correction toward neutral.
    confidence = float(np.clip((white_luma - 0.04) / 0.16, 0.0, 1.0))
    balance = 1.0 + (balance - 1.0) * confidence

    return {
        'black': black,
        'gain': gain,
        'wanted_gain': wanted_gain,
        'balance': balance.astype(np.float32),
        'confidence': confidence,
        'white_luma': white_luma,
    }


# ---------------------------------------------------------------------------
# Correction
# ---------------------------------------------------------------------------

def pre_smooth(img: np.ndarray, gain: float, step: float) -> np.ndarray:
    """
    Edge-preserving smoothing before the gain is applied. It blends
    neighbouring pixels of similar brightness, which fills in the steps
    between source levels and softens compression blocks, while keeping
    real edges sharp. Strength grows with the gain.
    """
    if gain <= 1.5:
        return img
    # How many source levels count as "the same surface".
    levels = min(1.0 + gain / 2.0, 4.0)
    sigma_color = levels * step
    d = 5 if gain < 3 else 9
    out = cv2.bilateralFilter(img, d=d, sigmaColor=sigma_color, sigmaSpace=d)
    # Second, gentler pass for heavy lifts, where blocks are most visible.
    if gain >= 3:
        out = cv2.bilateralFilter(out, d=5, sigmaColor=sigma_color, sigmaSpace=5)
    return out


def soft_clip(x: np.ndarray, knee: float = 0.85) -> np.ndarray:
    """Linear up to `knee`, then a smooth roll-off that approaches 1.0."""
    over = x > knee
    if over.any():
        room = 1.0 - knee
        x = x.copy()
        x[over] = knee + room * (1.0 - np.exp(-(x[over] - knee) / room))
    return x


def correct(img: np.ndarray, stats: dict, step: float) -> np.ndarray:
    smoothed = pre_smooth(img, stats['gain'], step)
    out = (smoothed - stats['black']) * (stats['gain'] * stats['balance'])
    out = np.clip(out, 0.0, None)
    return np.clip(soft_clip(out), 0.0, 1.0)


# ---------------------------------------------------------------------------
# Image mode
# ---------------------------------------------------------------------------

def report(stats: dict) -> None:
    capped = stats['wanted_gain'] > stats['gain'] + 1e-3
    print(f"  brightest picture level : {stats['white_luma'] * 255:.1f} / 255")
    print(f"  gain wanted / applied   : {stats['wanted_gain']:.1f}x / "
          f"{stats['gain']:.1f}x{'  (capped)' if capped else ''}")
    b, g, r = stats['balance']
    print(f"  colour balance R/G/B    : {r:.2f} / {g:.2f} / {b:.2f}  "
          f"(confidence {stats['confidence']:.0%})")


def process_image(inp: str, out: str, args) -> bool:
    raw = cv2.imread(inp, cv2.IMREAD_UNCHANGED)
    if raw is None:
        print(f"ERROR: cannot read image: {inp}")
        return False
    img = to_float(raw)
    stats = analyse(img, args.max_gain, args.max_color_shift, args.target_white)
    print(f"Image  : {inp}")
    report(stats)
    result = correct(img, stats, source_step(raw))

    if Path(out).suffix.lower() in ('.jpg', '.jpeg'):
        cv2.imwrite(out, (result * 255.0 + 0.5).astype(np.uint8),
                    [cv2.IMWRITE_JPEG_QUALITY, 97])
    else:
        cv2.imwrite(out, (result * 65535.0 + 0.5).astype(np.uint16))
    print(f"Output : {out}")
    return True


# ---------------------------------------------------------------------------
# Video mode
# ---------------------------------------------------------------------------

def process_video(inp: str, out: str, args) -> bool:
    cap = cv2.VideoCapture(inp)
    if not cap.isOpened():
        print(f"ERROR: cannot open video: {inp}")
        return False
    fps = cap.get(cv2.CAP_PROP_FPS) or 24.0
    w = int(cap.get(cv2.CAP_PROP_FRAME_WIDTH))
    h = int(cap.get(cv2.CAP_PROP_FRAME_HEIGHT))
    total = int(cap.get(cv2.CAP_PROP_FRAME_COUNT))
    print(f"Video  : {inp}")
    print(f"Size   : {w}x{h}  FPS: {fps:.3f}  Frames: {total}")

    ext = Path(out).suffix.lower()
    fourcc = cv2.VideoWriter_fourcc(*('MJPG' if ext in ('.avi', '.mjpg') else 'mp4v'))
    writer = cv2.VideoWriter(out, fourcc, fps, (w, h))
    if not writer.isOpened():
        print(f"ERROR: cannot create output video: {out}")
        cap.release()
        return False

    smooth = None            # running average of the correction, stops flicker
    alpha = 0.15             # how fast the correction follows scene changes
    n = 0
    try:
        while True:
            ok, frame = cap.read()
            if not ok:
                break
            n += 1
            img = to_float(frame)
            s = analyse(img, args.max_gain, args.max_color_shift, args.target_white)
            if smooth is None:
                smooth = s
            else:
                for k in ('black', 'gain', 'balance'):
                    smooth[k] = (1 - alpha) * smooth[k] + alpha * s[k]
            result = correct(img, smooth, source_step(frame))
            writer.write((result * 255.0 + 0.5).astype(np.uint8))
            if n % 25 == 0 or n == total:
                pct = n / max(total, 1) * 100
                sys.stdout.write(f"\r  [{'#' * int(pct / 2):<50}] {n}/{total} ({pct:.1f}%)")
                sys.stdout.flush()
    finally:
        cap.release()
        writer.release()
    print(f"\nOutput : {out}")
    return True


# ---------------------------------------------------------------------------
# CLI
# ---------------------------------------------------------------------------

IMAGE_EXTS = {'.jpg', '.jpeg', '.png', '.tif', '.tiff', '.bmp'}


def main():
    p = argparse.ArgumentParser(
        description='Auto exposure / colour correction with limits for underexposed film.',
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog="""
MAX-GAIN GUIDE (how far a dark frame may be brightened)
  3    Gentle — dark frames stay dark.
  6    Default — clear improvement, smooth on 8-bit scans.
  8    Upper limit for 8-bit scans; still clean in tests.
  12+  Square compression blocks return on 8-bit files.
       Only use this on 10-bit or 16-bit scans.
""")
    p.add_argument('input')
    p.add_argument('output')
    p.add_argument('--max-gain', type=float, default=6.0,
                   help='Most a frame may be brightened, e.g. 6 = 6x (default 6).')
    p.add_argument('--max-color-shift', type=float, default=0.25,
                   help='Most any colour channel may be pushed, 0.25 = 25%% (default 0.25).')
    p.add_argument('--target-white', type=float, default=0.90,
                   help='Where the brightest picture detail should land, 0..1 (default 0.90).')
    args = p.parse_args()

    if not os.path.exists(args.input):
        print(f"ERROR: input file not found: {args.input}")
        sys.exit(1)

    if Path(args.input).suffix.lower() in IMAGE_EXTS:
        ok = process_image(args.input, args.output, args)
    else:
        ok = process_video(args.input, args.output, args)
    sys.exit(0 if ok else 1)


if __name__ == '__main__':
    main()
