#!/bin/bash
# =============================================================================
#  Film Correct — Mac installer
# -----------------------------------------------------------------------------
#  Run it once in Terminal:
#      bash install_film_correct_mac.sh
#  (type "bash ", drag this file into the Terminal window, press Enter)
#
#  What it does:
#    1. Saves the Film Transfer Color Correction program in  ~/Film Correct
#    2. Finds a Python on this Mac that can open program windows
#    3. Installs Pillow, numpy and OpenCV for that Python if they are missing
#    4. Creates an app called "Film Correct" in Applications and opens it
#
#  Running it again is safe: it simply refreshes everything.
# =============================================================================

set -u

APP_NAME="Film Correct"
INSTALL_DIR="$HOME/Film Correct"
SCRIPT="$INSTALL_DIR/film_correct_gui.py"
LAUNCHER="$INSTALL_DIR/launch.sh"
LOG="$INSTALL_DIR/last_run_log.txt"

step() { printf '\n▶ %s\n' "$*"; }
ok()   { printf '  ✓ %s\n' "$*"; }
warn() { printf '  ⚠ %s\n' "$*"; }
fail() { printf '\n✗ %s\n\n' "$*"; exit 1; }

[ "$(uname)" = "Darwin" ] || fail "This installer is for a Mac."

# Homebrew and python.org tools live here; apps do not see them by default.
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"

# -----------------------------------------------------------------------------
step "Saving the program"
mkdir -p "$INSTALL_DIR" || fail "Could not create the folder: $INSTALL_DIR"
cat > "$SCRIPT" <<'FILM_CORRECT_GUI_EOF'
#!/usr/bin/env python3
"""
Film Transfer Color Correction — GUI
--------------------------------------
Point-and-click launcher for the film color correction pipeline.
Drag folders, set settings, press Run.

Requirements:
    pip install Pillow numpy
    pip install opencv-python-headless   (recommended: smooths very dark frames)
    brew install ffmpeg

Limits for underexposed film
----------------------------
Very dark frames hold the whole picture in only a few brightness levels.
Stretching them without limit turns those levels into flat, blocky patches
and colour speckle. Three safeguards stop that:

  * Max boost   No brightness step in the source may be stretched more
                than this many times (default 8x). Normal frames are
                hardly affected; very dark frames are lifted by at most
                this much and stay looking like dark scenes.
  * Max color   Gray-world colour balance may push any colour channel by
                at most this factor (default 1.5x), so warm room light is
                not turned blue.
  * Pillarbox   Black bars at the sides (or top and bottom) are found
                automatically, left out of all measurements, and kept
                pure black in the output.

Very dark frames are also smoothed slightly before being brightened (if
OpenCV is installed), which hides compression blocks in the blacks.
"""

import os
import re
import sys
import shutil
import subprocess
import threading
import time
import tkinter as tk
from tkinter import ttk, filedialog, messagebox
import numpy as np
from PIL import Image

try:
    import cv2                    # optional: smoothing for very dark frames
except ImportError:
    cv2 = None

# ─── Configuration defaults ───────────────────────────────────────────────────

GAMMA_DEFAULT            = 1.8
CLIP_DEFAULT             = 0.1
FPS_DEFAULT              = 17.0
MAX_BOOST_DEFAULT        = 8.0
MAX_COLOR_DEFAULT        = 1.5
SAMPLE_FRAME_COUNT       = 7
PRORES_PROFILES          = {"Proxy (0)": 0, "LT (1)": 1, "422 (2)": 2, "HQ (3)": 3}
PRORES_DEFAULT           = "422 (2)"

BAR_THRESHOLD            = 1       # columns/rows never brighter than this are bars
SMOOTH_FROM_BOOST        = 3.0     # smooth frames that need at least this much lift
CURVE_X                  = np.linspace(0.0, 255.0, 2041)   # 1/8-level steps

# ─── Helpers ──────────────────────────────────────────────────────────────────

def disk_free_str(path):
    """Return a human-readable free-space string for the drive containing path."""
    try:
        if not path or not os.path.exists(path):
            return "—"
        stat = shutil.disk_usage(path)
        free_gb = stat.free / (1024 ** 3)
        total_gb = stat.total / (1024 ** 3)
        return f"{free_gb:.1f} GB free of {total_gb:.1f} GB"
    except Exception:
        return "—"


def get_tif_frames(job_folder):
    frames = [
        f for f in os.listdir(job_folder)
        if f.lower().endswith('.tif') and not f.startswith('.')
    ]
    def frame_number(fname):
        m = re.search(r'(\d+)\.tif$', fname, re.IGNORECASE)
        return int(m.group(1)) if m else 0
    frames.sort(key=frame_number)
    return frames


class FrameReadError(Exception):
    """A frame file could not be opened: damaged, only partly written,
    or the network drive did not deliver it."""


def read_frame(path, dtype=np.float32, attempts=3):
    """Open a frame as an RGB array, trying again briefly if it fails
    (network drives sometimes hiccup)."""
    for n in range(attempts):
        try:
            with Image.open(path) as img:
                return np.array(img.convert('RGB'), dtype=dtype)
        except Exception as e:
            problem = e
            if n < attempts - 1:
                time.sleep(1)
    reason = str(problem).replace(f"'{path}'", "").replace(path, "").strip() or "unreadable"
    raise FrameReadError(reason)


def find_picture_area(sample_arrays):
    """
    Find the picture inside pillarbox / letterbox bars.

    Bars are columns (or rows) at the edges of the frame that are never
    brighter than BAR_THRESHOLD in ANY of the sample frames. The picture
    runs from the first to the last column that is brighter. Scanner bars
    are pure black (0), while even very dark picture has grain above 1, and
    using several frames from across the reel makes this more certain.
    Returns (top, bottom, left, right) as slice bounds.
    All sample_arrays must be the same size.
    """
    brightest = sample_arrays[0].max(axis=2)
    for a in sample_arrays[1:]:
        brightest = np.maximum(brightest, a.max(axis=2))
    h, w = brightest.shape
    cols = np.where(brightest.max(axis=0) > BAR_THRESHOLD)[0]
    rows = np.where(brightest.max(axis=1) > BAR_THRESHOLD)[0]
    if len(cols) == 0 or len(rows) == 0:
        return 0, h, 0, w
    top, bottom, left, right = int(rows[0]), int(rows[-1]) + 1, int(cols[0]), int(cols[-1]) + 1
    if right - left < w * 0.5 or bottom - top < h * 0.5:
        return 0, h, 0, w          # nothing sensible found: use whole frame
    return top, bottom, left, right


def gray_world_correction(frame_files, job_folder, max_color, log):
    total = len(frame_files)
    sample_count = min(SAMPLE_FRAME_COUNT, total)
    indices = (
        [int(round(i * (total - 1) / (sample_count - 1))) for i in range(sample_count)]
        if sample_count > 1 else [total // 2]
    )
    # Read the sample frames one at a time, reporting each, and skip any
    # frame that cannot be read instead of stopping the whole job.
    samples = []
    for n, i in enumerate(indices, start=1):
        fname = frame_files[i]
        log(f"    Reading sample {n}/{sample_count}: {fname}")
        try:
            samples.append(read_frame(os.path.join(job_folder, fname), dtype=np.uint8))
        except FrameReadError as e:
            log(f"    ⚠  Could not read {fname} ({e}) — skipping it")
    if not samples:
        raise RuntimeError("none of the sample frames could be read")

    # Use only frames of the usual size (a stray file of another size in the
    # reel folder must not throw off the measurements).
    sizes = [s.shape[:2] for s in samples]
    usual = max(set(sizes), key=sizes.count)
    odd = len(samples) - sizes.count(usual)
    if odd:
        log(f"    ⚠  {odd} sample frame(s) are not {usual[1]}x{usual[0]} — ignoring them")
    samples = [s for s in samples if s.shape[:2] == usual]

    # Picture area (ignores pillarbox / letterbox bars)
    area = find_picture_area(samples)
    y0, y1, x0, x1 = area
    h, w = usual
    if (y0, y1, x0, x1) == (0, h, 0, w):
        log(f"    No pillarbox/letterbox found — using the whole frame")
    else:
        log(f"    Picture area   → {x1 - x0}x{y1 - y0}  "
            f"(bars: {x0}px left, {w - x1}px right, {y0}px top, {h - y1}px bottom)")

    means = np.array([s[y0:y1, x0:x1].reshape(-1, 3).mean(axis=0, dtype=np.float64)
                      for s in samples]).mean(axis=0)
    r_mean, g_mean, b_mean = means
    gray = means.mean()
    wanted = np.where(means > 0, gray / np.maximum(means, 1e-6), 1.0)
    scales = np.clip(wanted, 1.0 / max_color, max_color)

    log(f"    Sampled {len(samples)} frames")
    log(f"    Channel means  → R:{r_mean:.1f}  G:{g_mean:.1f}  B:{b_mean:.1f}")
    log(f"    Scale factors  → R:{scales[0]:.3f}  G:{scales[1]:.3f}  B:{scales[2]:.3f}")
    if not np.allclose(scales, wanted):
        log(f"    (gray world wanted R:{wanted[0]:.2f} G:{wanted[1]:.2f} B:{wanted[2]:.2f} "
            f"— limited to {max_color}x)")
    return scales.astype(np.float32), area, usual


def apply_gamma(arr, gamma):
    normalized = arr / 255.0
    lifted = np.power(np.clip(normalized, 0, 1), 1.0 / gamma)
    return lifted * 255.0


def build_curve(scale, gamma, lo, hi, max_boost):
    """
    Tone curve for one channel, from source level (0-255) to output level.

    It is the same gray world → gamma → auto levels math as before, turned
    into a curve. Then, working up from black, no part of the curve may
    rise faster than max_boost × the channel's colour scale. The gamma
    lift's own steep start just above black is always allowed, so normal
    frames look the same as before; on very dark frames the limit stops the
    few levels that exist from being stretched into big flat steps.

    Returns (limited_curve, original_curve).
    """
    gamma_only = apply_gamma(np.clip(CURVE_X * scale, 0, 255), gamma)
    y = gamma_only
    if hi > lo:
        y = np.clip((gamma_only - lo) / (hi - lo) * 255.0, 0, 255)
    max_step = np.maximum(max_boost * scale * (CURVE_X[1] - CURVE_X[0]),
                          np.diff(gamma_only))
    steps = np.minimum(np.diff(y), max_step)
    limited = np.concatenate([[y[0]], y[0] + np.cumsum(steps)])
    return limited, y


def smooth_dark(pic, boost):
    """
    Edge-preserving smoothing for dark frames, done before brightening.
    Blends neighbouring pixels of similar brightness so the gaps between
    source levels and the compression blocks in the blacks are filled in,
    while real edges stay sharp.
    """
    levels = min(1.0 + boost / 2.0, 4.0)          # how many levels count as "same"
    pic = cv2.bilateralFilter(pic, 9, levels, 9)
    return cv2.bilateralFilter(pic, 5, levels, 5)


def process_frame(input_path, output_path, scales, area, gamma, clip, max_boost):
    """
    Correct one frame. Returns True if the frame was dark enough that the
    max-boost limit held it noticeably below what it would otherwise get.
    """
    arr = read_frame(input_path)          # raises FrameReadError if damaged
    y0, y1, x0, x1 = area
    if y1 > arr.shape[0] or x1 > arr.shape[1]:
        y0, y1, x0, x1 = 0, arr.shape[0], 0, arr.shape[1]   # odd-sized frame
    pic = arr[y0:y1, x0:x1]

    # How much lift does this frame need? (99.9 % brightest picture level)
    src_hi = float(np.quantile(pic.mean(axis=2), 0.999))
    boost = min(max_boost, 255.0 / max(src_hi, 1.0))
    if boost >= SMOOTH_FROM_BOOST and cv2 is not None:
        pic = smooth_dark(np.ascontiguousarray(pic), boost)

    # Auto-levels measurements, on the picture only.
    # Black point: when the frame has pillarbox bars, the old program's
    # black point always landed on the bars (0), so it never changed the
    # picture. That is kept as is, so reels look the same as before — and
    # on dark frames a per-colour black point would only be measuring noise.
    lifted = apply_gamma(np.clip(pic * scales, 0, 255), gamma)
    clip_low, clip_high = clip / 100.0, 1.0 - clip / 100.0
    has_bars = (y0, y1, x0, x1) != (0, arr.shape[0], 0, arr.shape[1])

    out = np.zeros_like(arr)              # bars stay pure black
    was_limited = False
    for ch in range(3):
        lo = 0.0 if has_bars else np.quantile(lifted[:, :, ch], clip_low)
        hi = np.quantile(lifted[:, :, ch], clip_high)
        curve, original = build_curve(scales[ch], gamma, lo, hi, max_boost)
        out[y0:y1, x0:x1, ch] = np.interp(pic[:, :, ch], CURVE_X, curve)
        if np.interp(src_hi, CURVE_X, curve) < 0.9 * np.interp(src_hi, CURVE_X, original):
            was_limited = True

    out = np.clip(out + 0.5, 0, 255).astype(np.uint8)
    Image.fromarray(out).save(output_path, format='TIFF')
    return was_limited


def assemble_mov(corrected_folder, job_name, fps, output_folder, prores_profile, log):
    input_pattern = os.path.join(corrected_folder, "frame_%05d.tif")
    output_path   = os.path.join(output_folder, f"{job_name}.mov")
    cmd = [
        "ffmpeg", "-y",
        "-framerate", str(fps),
        "-i", input_pattern,
        "-c:v", "prores_ks",
        "-profile:v", str(prores_profile),
        "-pix_fmt", "yuv422p10le",
        output_path
    ]
    log(f"    Assembling {job_name}.mov ...")
    result = subprocess.run(cmd, capture_output=True, text=True)
    if result.returncode != 0:
        log(f"    ✗ FFmpeg error:\n{result.stderr[-800:]}")
        return False
    log(f"    ✓ Saved: {output_path}")
    return True


def cleanup_temp(corrected_folder, log):
    """Delete the temp corrected frames folder after a successful .mov assembly."""
    try:
        shutil.rmtree(corrected_folder)
        log(f"    ✓ Temp frames deleted: {corrected_folder}")
    except Exception as e:
        log(f"    ⚠  Could not delete temp folder: {e}")


# ─── GUI ──────────────────────────────────────────────────────────────────────

class App(tk.Tk):
    def __init__(self):
        super().__init__()
        self.title("Film Transfer Color Correction")
        self.resizable(False, False)
        self._stop_flag = threading.Event()
        self._build_ui()

    # ── UI construction ──────────────────────────────────────────────────────

    def _build_ui(self):
        PAD = 12

        # ── Header ───────────────────────────────────────────────────────────
        header = tk.Frame(self, bg="#1c1c1e")
        header.grid(row=0, column=0, sticky="ew", pady=(0, 0))
        tk.Label(
            header,
            text="🎞  Film Transfer Color Correction",
            font=("SF Pro Display", 16, "bold"),
            bg="#1c1c1e", fg="white",
            pady=14, padx=PAD
        ).pack(side="left")

        # ── Main body ─────────────────────────────────────────────────────────
        body = tk.Frame(self, padx=PAD, pady=PAD, bg="#f2f2f7")
        body.grid(row=1, column=0, sticky="nsew")

        # ── Folders section ──────────────────────────────────────────────────
        self._section_label(body, "Folders", row=0)

        # Watch Folder
        self.watch_var = tk.StringVar()
        self.watch_disk_var = tk.StringVar(value="—")
        self._folder_row(body, "Watch folder", self.watch_var, self.watch_disk_var,
                         row=1, tooltip="Folder containing one subfolder per reel")

        # Temp Frames Folder
        self.temp_var = tk.StringVar()
        self.temp_disk_var = tk.StringVar(value="—")
        self._folder_row(body, "Temp frames", self.temp_var, self.temp_disk_var,
                         row=2, tooltip="Where corrected frames are written during processing")

        # Output .mov Folder
        self.output_var = tk.StringVar(value="/Volumes/Current Film Projects/AUTO COLOR CORRECT")
        self.output_disk_var = tk.StringVar(value="—")
        self._folder_row(body, "Output .mov", self.output_var, self.output_disk_var,
                         row=3, tooltip="Where finished ProRes .mov files are saved")

        sep1 = ttk.Separator(body, orient="horizontal")
        sep1.grid(row=4, column=0, columnspan=4, sticky="ew", pady=(10, 6))

        # ── Settings section ─────────────────────────────────────────────────
        self._section_label(body, "Settings", row=6)

        settings_frame = tk.Frame(body, bg="#f2f2f7")
        settings_frame.grid(row=7, column=0, columnspan=4, sticky="w", pady=(4, 0))

        # Frame rate
        tk.Label(settings_frame, text="Frame rate (fps)", bg="#f2f2f7",
                 font=("SF Pro Text", 11)).grid(row=0, column=0, sticky="w", padx=(0, 8), pady=4)
        self.fps_var = tk.StringVar(value=str(FPS_DEFAULT))
        fps_entry = tk.Entry(settings_frame, textvariable=self.fps_var, width=8,
                             font=("SF Pro Text", 11))
        fps_entry.grid(row=0, column=1, sticky="w", padx=(0, 24))

        # Gamma
        tk.Label(settings_frame, text="Gamma", bg="#f2f2f7",
                 font=("SF Pro Text", 11)).grid(row=0, column=2, sticky="w", padx=(0, 8))
        self.gamma_var = tk.StringVar(value=str(GAMMA_DEFAULT))
        gamma_entry = tk.Entry(settings_frame, textvariable=self.gamma_var, width=8,
                               font=("SF Pro Text", 11))
        gamma_entry.grid(row=0, column=3, sticky="w", padx=(0, 24))

        # Auto levels clip %
        tk.Label(settings_frame, text="Auto levels clip %", bg="#f2f2f7",
                 font=("SF Pro Text", 11)).grid(row=0, column=4, sticky="w", padx=(0, 8))
        self.clip_var = tk.StringVar(value=str(CLIP_DEFAULT))
        clip_entry = tk.Entry(settings_frame, textvariable=self.clip_var, width=8,
                              font=("SF Pro Text", 11))
        clip_entry.grid(row=0, column=5, sticky="w", padx=(0, 24))

        # ProRes profile
        tk.Label(settings_frame, text="ProRes profile", bg="#f2f2f7",
                 font=("SF Pro Text", 11)).grid(row=0, column=6, sticky="w", padx=(0, 8))
        self.prores_var = tk.StringVar(value=PRORES_DEFAULT)
        prores_menu = ttk.Combobox(settings_frame, textvariable=self.prores_var,
                                   values=list(PRORES_PROFILES.keys()),
                                   state="readonly", width=10,
                                   font=("SF Pro Text", 11))
        prores_menu.grid(row=0, column=7, sticky="w")

        # Max boost (limit for underexposed frames)
        tk.Label(settings_frame, text="Max boost (x)", bg="#f2f2f7",
                 font=("SF Pro Text", 11)).grid(row=1, column=0, sticky="w", padx=(0, 8), pady=4)
        self.boost_var = tk.StringVar(value=str(MAX_BOOST_DEFAULT))
        tk.Entry(settings_frame, textvariable=self.boost_var, width=8,
                 font=("SF Pro Text", 11)).grid(row=1, column=1, sticky="w", padx=(0, 24))

        # Max color push (limit for gray world)
        tk.Label(settings_frame, text="Max color (x)", bg="#f2f2f7",
                 font=("SF Pro Text", 11)).grid(row=1, column=2, sticky="w", padx=(0, 8))
        self.color_var = tk.StringVar(value=str(MAX_COLOR_DEFAULT))
        tk.Entry(settings_frame, textvariable=self.color_var, width=8,
                 font=("SF Pro Text", 11)).grid(row=1, column=3, sticky="w", padx=(0, 24))

        tk.Label(settings_frame, text="Lower these if dark scenes look blocky or tinted",
                 bg="#f2f2f7", fg="#888",
                 font=("SF Pro Text", 10)).grid(row=1, column=4, columnspan=4, sticky="w")

        sep2 = ttk.Separator(body, orient="horizontal")
        sep2.grid(row=8, column=0, columnspan=4, sticky="ew", pady=(10, 6))

        # ── Progress + Log ───────────────────────────────────────────────────
        self._section_label(body, "Progress", row=9)

        self.progress_var = tk.DoubleVar(value=0.0)
        self.progress_bar = ttk.Progressbar(body, variable=self.progress_var,
                                            maximum=100, length=560)
        self.progress_bar.grid(row=10, column=0, columnspan=4, sticky="ew", pady=(4, 6))

        self.progress_label = tk.Label(body, text="Ready.", bg="#f2f2f7",
                                       font=("SF Pro Text", 10), fg="#555")
        self.progress_label.grid(row=11, column=0, columnspan=4, sticky="w")

        # Log
        self.log_text = tk.Text(body, height=14, width=78, state="disabled",
                                font=("Menlo", 10), bg="#1c1c1e", fg="#d4d4d4",
                                relief="flat", bd=0, padx=8, pady=6)
        self.log_text.grid(row=12, column=0, columnspan=4, sticky="ew", pady=(6, 0))

        scrollbar = ttk.Scrollbar(body, command=self.log_text.yview)
        scrollbar.grid(row=12, column=4, sticky="ns", pady=(6, 0))
        self.log_text.config(yscrollcommand=scrollbar.set)

        sep3 = ttk.Separator(body, orient="horizontal")
        sep3.grid(row=13, column=0, columnspan=4, sticky="ew", pady=(10, 6))

        # ── Buttons ──────────────────────────────────────────────────────────
        btn_frame = tk.Frame(body, bg="#f2f2f7")
        btn_frame.grid(row=14, column=0, columnspan=4, sticky="e")

        self.stop_btn = tk.Button(btn_frame, text="Stop", width=10,
                                  command=self._stop,
                                  font=("SF Pro Text", 12),
                                  bg="#e5e5ea", fg="#1c1c1e",
                                  relief="flat", bd=0, padx=12, pady=6,
                                  state="disabled")
        self.stop_btn.pack(side="right", padx=(8, 0))

        self.run_btn = tk.Button(btn_frame, text="▶  Run",
                                 command=self._start_processing,
                                 font=("SF Pro Text", 12, "bold"),
                                 bg="#007aff", fg="white",
                                 relief="flat", bd=0, padx=16, pady=6,
                                 activebackground="#0051a8", activeforeground="white",
                                 cursor="hand2")
        self.run_btn.pack(side="right")

        # ── Refresh disk space on any folder change ───────────────────────────
        for var in (self.watch_var, self.temp_var, self.output_var):
            var.trace_add("write", lambda *_: self._refresh_disk_space())

        self._refresh_disk_space()

    # ── Widget helpers ───────────────────────────────────────────────────────

    def _section_label(self, parent, text, row):
        tk.Label(parent, text=text.upper(),
                 font=("SF Pro Text", 9, "bold"),
                 bg="#f2f2f7", fg="#888",
                 anchor="w").grid(row=row, column=0, columnspan=4, sticky="w",
                                  pady=(8, 2))

    def _folder_row(self, parent, label, string_var, disk_var, row, tooltip=""):
        tk.Label(parent, text=label, bg="#f2f2f7",
                 font=("SF Pro Text", 11), width=14, anchor="e"
                 ).grid(row=row, column=0, sticky="e", padx=(0, 6), pady=3)

        entry = tk.Entry(parent, textvariable=string_var, width=42,
                         font=("SF Pro Text", 11))
        entry.grid(row=row, column=1, sticky="ew", pady=3)

        browse_btn = tk.Button(
            parent, text="Browse…",
            command=lambda v=string_var: self._browse_folder(v),
            font=("SF Pro Text", 10),
            bg="#e5e5ea", fg="#1c1c1e",
            relief="flat", bd=0, padx=8, pady=3,
            cursor="hand2"
        )
        browse_btn.grid(row=row, column=2, padx=(6, 0), pady=3)

        disk_label = tk.Label(parent, textvariable=disk_var, bg="#f2f2f7",
                              font=("SF Pro Text", 9), fg="#888", width=22, anchor="w")
        disk_label.grid(row=row, column=3, sticky="w", padx=(10, 0))

    def _browse_folder(self, string_var):
        chosen = filedialog.askdirectory(title="Select folder")
        if chosen:
            string_var.set(chosen)

    def _refresh_disk_space(self):
        pairs = [
            (self.watch_var,  self.watch_disk_var),
            (self.temp_var,   self.temp_disk_var),
            (self.output_var, self.output_disk_var),
        ]
        for path_var, disk_var in pairs:
            disk_var.set(disk_free_str(path_var.get()))

    # ── Logging ──────────────────────────────────────────────────────────────

    def _log(self, msg):
        self.log_text.config(state="normal")
        self.log_text.insert("end", msg + "\n")
        self.log_text.see("end")
        self.log_text.config(state="disabled")

    def _set_progress(self, pct, label=""):
        self.progress_var.set(pct)
        if label:
            self.progress_label.config(text=label)

    # ── Run / Stop ───────────────────────────────────────────────────────────

    def _start_processing(self):
        # Validate inputs
        watch  = self.watch_var.get().strip()
        temp   = self.temp_var.get().strip()
        output = self.output_var.get().strip()

        if not watch or not os.path.isdir(watch):
            messagebox.showerror("Missing folder", "Please choose a valid Watch folder.")
            return
        if not temp:
            messagebox.showerror("Missing folder", "Please choose a Temp frames folder.")
            return
        if not output:
            messagebox.showerror("Missing folder", "Please choose an Output .mov folder.")
            return

        try:
            fps       = float(self.fps_var.get())
            gamma     = float(self.gamma_var.get())
            clip      = float(self.clip_var.get())
            max_boost = float(self.boost_var.get())
            max_color = float(self.color_var.get())
        except ValueError:
            messagebox.showerror("Invalid settings",
                                 "Frame rate, Gamma, Clip %, Max boost and Max color "
                                 "must be numbers.")
            return
        if max_boost < 1 or max_color < 1:
            messagebox.showerror("Invalid settings",
                                 "Max boost and Max color must be 1 or higher.")
            return

        prores_profile = PRORES_PROFILES[self.prores_var.get()]

        os.makedirs(output, exist_ok=True)

        self._stop_flag.clear()
        self.run_btn.config(state="disabled")
        self.stop_btn.config(state="normal")
        self.log_text.config(state="normal")
        self.log_text.delete("1.0", "end")
        self.log_text.config(state="disabled")

        t = threading.Thread(
            target=self._run_pipeline,
            args=(watch, temp, output, fps, gamma, clip, max_boost, max_color, prores_profile),
            daemon=True
        )
        t.start()

    def _stop(self):
        self._stop_flag.set()
        self._log("\n⚠  Stop requested — finishing current frame then halting.")
        self.stop_btn.config(state="disabled")

    def _on_done(self, success=True):
        self.run_btn.config(state="normal")
        self.stop_btn.config(state="disabled")
        self._refresh_disk_space()
        if success:
            self._set_progress(100, "All done!")
        else:
            self._set_progress(0, "Stopped / error — see log above.")

    # ── Pipeline (runs in background thread) ─────────────────────────────────

    def _run_pipeline(self, *args):
        """Run the job; if anything goes wrong, say so instead of freezing."""
        try:
            self._run_pipeline_steps(*args)
        except Exception as e:
            import traceback
            details = traceback.format_exc()
            print(details, file=sys.stderr, flush=True)
            self._log(f"\n✗ The run stopped because of an error:\n    {e}")
            self._log("\n  Technical details (send these if you need help):")
            self._log(details)
            self.after(0, lambda: self._on_done(False))

    def _run_pipeline_steps(self, watch, temp, output, fps, gamma, clip,
                            max_boost, max_color, prores_profile):
        log = self._log

        log("=" * 54)
        log("  Film Transfer Color Correction")
        log("  Gray World → Gamma → Auto Levels → ProRes")
        log("=" * 54)
        log(f"  Watch  : {watch}")
        log(f"  Temp   : {temp}")
        log(f"  Output : {output}")
        log(f"  FPS={fps}  Gamma={gamma}  Clip={clip}%  ProRes={prores_profile}")
        log(f"  Limits: max boost {max_boost}x, max color {max_color}x")
        if cv2 is None:
            log("  Tip: run  pip install opencv-python-headless  for smoother dark frames")

        # Find jobs
        jobs = []
        for name in sorted(os.listdir(watch)):
            if name.startswith('.') or name.startswith('_'):
                continue
            full_path = os.path.join(watch, name)
            if os.path.isdir(full_path):
                jobs.append((name, full_path))

        if not jobs:
            log("\n  No job subfolders found in watch folder.")
            self.after(0, lambda: self._on_done(False))
            return

        log(f"\n  Found {len(jobs)} job(s):")
        for job_name, _ in jobs:
            log(f"    • {job_name}")

        total_jobs = len(jobs)
        for job_idx, (job_name, job_folder) in enumerate(jobs):
            if self._stop_flag.is_set():
                log("\n  Stopped by user.")
                break

            log(f"\n{'─'*54}")
            log(f"  Job  : {job_name}  ({job_idx+1}/{total_jobs})")
            log(f"  Gamma: {gamma}   Clip: {clip}%")

            frame_files = get_tif_frames(job_folder)
            if not frame_files:
                log(f"  ✗ No .tif frames found — skipping.")
                continue

            log(f"  Frames: {len(frame_files)} @ {fps}fps")

            corrected_folder = os.path.join(temp, f"_corrected_{job_name}")
            os.makedirs(corrected_folder, exist_ok=True)

            # Step 1: Color analysis
            log(f"\n  Step 1: Gray world color balance")
            scales, area, frame_size = gray_world_correction(
                frame_files, job_folder, max_color, log)

            # Steps 2 & 3: Process frames
            log(f"\n  Step 2 & 3: Gamma lift + Auto levels → processing frames...")
            total_frames = len(frame_files)
            dark_frames = 0
            bad_frames = []          # frames that could not be read
            bad_in_a_row = 0
            last_good_output = None

            for i, fname in enumerate(frame_files):
                if self._stop_flag.is_set():
                    log("\n  Stopped by user mid-job.")
                    self.after(0, lambda: self._on_done(False))
                    return

                input_path  = os.path.join(job_folder, fname)
                output_path = os.path.join(corrected_folder, f"frame_{i+1:05d}.tif")
                try:
                    if process_frame(input_path, output_path, scales, area,
                                     gamma, clip, max_boost):
                        dark_frames += 1
                    last_good_output = output_path
                    bad_in_a_row = 0
                except FrameReadError as e:
                    # Keep the timing intact: put the previous frame in the gap
                    # (or a black frame if nothing has been done yet).
                    bad_frames.append(fname)
                    bad_in_a_row += 1
                    if bad_in_a_row >= 10:
                        raise RuntimeError(
                            f"{bad_in_a_row} frames in a row could not be read "
                            f"(last one: {fname}). The drive may have disconnected, "
                            f"or this reel may still be copying.")
                    if last_good_output:
                        shutil.copyfile(last_good_output, output_path)
                        filler = "the frame before it"
                    else:
                        h, w = frame_size
                        Image.new('RGB', (w, h)).save(output_path, format='TIFF')
                        filler = "a black frame"
                    log(f"    ⚠  {fname} is damaged and could not be read ({e}) "
                        f"— replaced with {filler}")

                # Update progress bar
                overall_pct = (
                    (job_idx / total_jobs) +
                    ((i + 1) / total_frames / total_jobs)
                ) * 100
                frame_label = f"Job {job_idx+1}/{total_jobs}: frame {i+1}/{total_frames}"
                self.after(0, lambda p=overall_pct, l=frame_label: self._set_progress(p, l))

                if (i + 1) % 50 == 0 or (i + 1) == total_frames:
                    log(f"    {i+1}/{total_frames} frames processed")

            if dark_frames:
                log(f"    {dark_frames} very dark frame(s) were held to the "
                    f"{max_boost}x max boost")
            if bad_frames:
                log(f"    ⚠  {len(bad_frames)} damaged frame(s) were replaced with the "
                    f"frame before them. Re-export these from the scanner if you can:")
                for name in bad_frames[:30]:
                    log(f"         {name}")
                if len(bad_frames) > 30:
                    log(f"         … and {len(bad_frames) - 30} more")

            # Step 4: Assemble .mov
            log(f"\n  Step 4: Assembling ProRes .mov")
            success = assemble_mov(corrected_folder, job_name, fps, output, prores_profile, log)

            if success:
                cleanup_temp(corrected_folder, log)
            else:
                log(f"  ✗ Assembly failed — temp frames left in: {corrected_folder}")

        log(f"\n{'='*54}")
        log(f"  All done!  {total_jobs} job(s) processed.")
        log(f"  .mov files: {output}")
        log("=" * 54)

        self.after(0, lambda: self._on_done(True))


# ─── Launch ───────────────────────────────────────────────────────────────────

if __name__ == "__main__":
    app = App()
    app.mainloop()
FILM_CORRECT_GUI_EOF
[ -s "$SCRIPT" ] || fail "Could not save the program to: $SCRIPT"
ok "Saved: $SCRIPT"

# -----------------------------------------------------------------------------
step "Finding Python"
CANDIDATES=()
for v in 3.14 3.13 3.12 3.11 3.10 3.9; do
  CANDIDATES+=("/Library/Frameworks/Python.framework/Versions/$v/bin/python3")
done
CANDIDATES+=("/opt/homebrew/bin/python3" "/usr/local/bin/python3" "/usr/bin/python3")

PY=""
# First choice: a Python that can open windows AND already has the packages
# (that is the one the program has been running with).
for c in "${CANDIDATES[@]}"; do
  [ -x "$c" ] || continue
  if "$c" -c "import tkinter, numpy, PIL" >/dev/null 2>&1; then PY="$c"; break; fi
done
# Otherwise: any Python that can open windows.
if [ -z "$PY" ]; then
  for c in "${CANDIDATES[@]}"; do
    [ -x "$c" ] || continue
    if "$c" -c "import tkinter" >/dev/null 2>&1; then PY="$c"; break; fi
  done
fi
[ -n "$PY" ] || fail "No Python that can open windows was found.
  Install Python from https://www.python.org/downloads/ (the big yellow
  Download button), then run this installer again."
ok "Using: $PY"
if [ "$PY" = "/usr/bin/python3" ]; then
  warn "This is Apple's basic Python. If the window looks wrong or does not"
  warn "open, install Python from python.org and run this installer again."
fi

# -----------------------------------------------------------------------------
pip_install() {
  "$PY" -m pip install --user --quiet "$@" >/dev/null 2>&1 \
    || "$PY" -m pip install --user --quiet --break-system-packages "$@" >/dev/null 2>&1
}

step "Checking add-ons"
if "$PY" -c "import numpy, PIL" >/dev/null 2>&1; then
  ok "Pillow and numpy are installed"
else
  echo "  Installing Pillow and numpy (takes a minute) …"
  pip_install Pillow numpy && "$PY" -c "import numpy, PIL" >/dev/null 2>&1 \
    || fail "Could not install Pillow and numpy. Check the internet connection and run this again."
  ok "Pillow and numpy installed"
fi
if "$PY" -c "import cv2" >/dev/null 2>&1; then
  ok "OpenCV is installed"
else
  echo "  Installing OpenCV, which smooths very dark frames (takes a minute) …"
  if pip_install opencv-python-headless && "$PY" -c "import cv2" >/dev/null 2>&1; then
    ok "OpenCV installed"
  else
    warn "OpenCV could not be installed. The program still works, but very"
    warn "dark frames will not get the extra smoothing."
  fi
fi
if command -v ffmpeg >/dev/null 2>&1; then
  ok "ffmpeg found: $(command -v ffmpeg)"
else
  warn "ffmpeg was not found. Frames will be corrected, but the .mov files"
  warn "cannot be made until it is installed (in Terminal: brew install ffmpeg)."
fi

# -----------------------------------------------------------------------------
step "Creating the $APP_NAME app"
cat > "$LAUNCHER" <<EOF
#!/bin/bash
# Started by the "$APP_NAME" app. Messages and errors go to last_run_log.txt.
export PATH="/opt/homebrew/bin:/usr/local/bin:\$PATH"
exec "$PY" "$SCRIPT" > "$LOG" 2>&1
EOF
chmod +x "$LAUNCHER"

APP_DIR="/Applications"
if [ ! -w "$APP_DIR" ]; then
  APP_DIR="$HOME/Applications"
  mkdir -p "$APP_DIR"
fi
APP="$APP_DIR/$APP_NAME.app"
rm -rf "$APP"
osacompile -o "$APP" \
  -e "do shell script \"/bin/bash \" & quoted form of \"$LAUNCHER\" & \" > /dev/null 2>&1 &\"" \
  >/dev/null 2>&1 || fail "Could not create the app in $APP_DIR"
ok "Created: $APP"

# -----------------------------------------------------------------------------
step "Opening $APP_NAME"
open "$APP"
open -R "$APP"

cat <<EOF

=====================================================================
  All set.

  • The Film Correct window should appear in a few seconds.
  • A Finder window is showing the app. Drag "Film Correct" to your
    Dock to keep it there, or open it from Applications any time.
  • If the window ever doesn't open, the reason is written in:
      $LOG
=====================================================================

EOF
