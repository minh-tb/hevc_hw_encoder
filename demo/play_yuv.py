#!/usr/bin/env python3
"""
demo/play_yuv.py
Standalone YUV420p (8-bit / 10-bit) video player supporting single or side-by-side
playback with lazy on-demand frame decoding, Play/Pause, Prev/Next stepping, and FPS control.
"""

import argparse
import os
import sys
import tkinter as tk
from PIL import Image, ImageTk


def compute_display_scale(num_streams, width, requested_scale):
    """Return display scale factor, auto-fitting wide HD streams to a laptop screen."""
    if requested_scale is not None:
        if requested_scale <= 0:
            raise ValueError("--scale must be greater than 0.")
        return float(requested_scale)
    if width <= 256:
        return 4.0 if num_streams == 1 else (3.0 if num_streams <= 3 else 2.0)
    return min(1.0, 1440.0 / (float(num_streams) * float(width)))


def yuv_bytes_to_pil(raw, width, height, bit_depth, disp_w, disp_h, scale):
    """Convert raw YUV420p frame bytes to a resized RGB PIL.Image using fast C ops."""
    cw = width // 2
    ch = height // 2
    bpp = 2 if bit_depth > 8 else 1
    y_bytes = width * height * bpp
    uv_bytes = cw * ch * bpp

    if bit_depth > 8:
        k = 255.0 / float((1 << bit_depth) - 1)
        yi = (
            Image.frombytes("I;16", (width, height), raw[:y_bytes])
            .convert("I")
            .point(lambda v: v * k)
            .convert("L")
        )
        ui = (
            Image.frombytes("I;16", (cw, ch), raw[y_bytes:y_bytes + uv_bytes])
            .convert("I")
            .point(lambda v: v * k)
            .convert("L")
            .resize((width, height), Image.NEAREST)
        )
        vi = (
            Image.frombytes("I;16", (cw, ch), raw[y_bytes + uv_bytes:])
            .convert("I")
            .point(lambda v: v * k)
            .convert("L")
            .resize((width, height), Image.NEAREST)
        )
    else:
        yi = Image.frombytes("L", (width, height), raw[:y_bytes])
        ui = Image.frombytes("L", (cw, ch), raw[y_bytes:y_bytes + uv_bytes]).resize(
            (width, height), Image.NEAREST
        )
        vi = Image.frombytes("L", (cw, ch), raw[y_bytes + uv_bytes:]).resize(
            (width, height), Image.NEAREST
        )

    rgb = Image.merge("YCbCr", (yi, ui, vi)).convert("RGB")
    if disp_w != width or disp_h != height:
        resample = Image.NEAREST if scale > 1.0 else Image.BILINEAR
        rgb = rgb.resize((disp_w, disp_h), resample)
    return rgb


class YuvStream:
    """On-demand binary YUV420p reader with decoded PIL frame cache."""

    def __init__(self, path, width, height, bit_depth, disp_w, disp_h, scale):
        if not os.path.exists(path):
            raise FileNotFoundError(f"YUV file not found: {path}")

        self.path = path
        self.name = os.path.basename(path)
        self.width = width
        self.height = height
        self.bit_depth = bit_depth
        self.disp_w = disp_w
        self.disp_h = disp_h
        self.scale = scale

        bpp = 2 if bit_depth > 8 else 1
        sample_cnt = width * height + 2 * (width // 2) * (height // 2)
        self.frame_bytes = sample_cnt * bpp
        total_size = os.path.getsize(path)
        self.avail = total_size // self.frame_bytes
        if self.avail < 1:
            raise ValueError(
                f"{path} ({total_size} B) is smaller than one {width}x{height} "
                f"{bit_depth}-bit frame ({self.frame_bytes} B)."
            )

        self._fh = open(path, "rb")
        self._pil_cache = {}

    def get_pil(self, idx):
        """Return cached or freshly decoded PIL.Image for frame index idx."""
        if idx not in self._pil_cache:
            self._fh.seek(idx * self.frame_bytes)
            raw = self._fh.read(self.frame_bytes)
            if len(raw) < self.frame_bytes:
                raise EOFError(f"Unexpected short read in {self.path} at frame {idx}.")
            self._pil_cache[idx] = yuv_bytes_to_pil(
                raw, self.width, self.height, self.bit_depth,
                self.disp_w, self.disp_h, self.scale
            )
        return self._pil_cache[idx]

    def close(self):
        if self._fh is not None:
            self._fh.close()
            self._fh = None


def open_streams(yuv_files, width, height, bit_depth, max_frames, requested_scale):
    """Validate all YUV inputs and initialize lazy stream readers."""
    scale = compute_display_scale(len(yuv_files), width, requested_scale)
    disp_w = max(1, int(round(width * scale)))
    disp_h = max(1, int(round(height * scale)))

    streams = [
        YuvStream(path, width, height, bit_depth, disp_w, disp_h, scale)
        for path in yuv_files
    ]

    synced_count = min(s.avail for s in streams)
    if max_frames is not None:
        synced_count = min(synced_count, max_frames)
    if synced_count < 1:
        for s in streams:
            s.close()
        raise ValueError("No frames available to play with the requested --frames limit.")

    return streams, synced_count, scale, disp_w, disp_h


class YuvPlayerApp:
    """Tkinter multi-pane YUV video player with lazy decoding and playback controls."""

    def __init__(self, root, streams, num_frames, width, height, bit_depth, fps, scale, disp_w, disp_h):
        self.root = root
        self.streams = streams
        self.num_frames = num_frames
        self.width = width
        self.height = height
        self.bit_depth = bit_depth
        self.scale = scale
        self.disp_w = disp_w
        self.disp_h = disp_h
        self.cur_idx = 0
        self.playing = True
        self._after_id = None

        self.fps_var = tk.StringVar(value=self._fmt_fps(fps))
        self.loop_var = tk.BooleanVar(value=True)

        self.root.title(f"HEVC YUV Player ({width}x{height} {bit_depth}-bit)")
        self.root.configure(bg="#0b1220")
        self.root.resizable(False, False)
        self.root.protocol("WM_DELETE_WINDOW", self.quit_app)

        self.tk_frames = [{} for _ in self.streams]

        self._build_ui()
        self._bind_keys()
        self._render_frame(0)
        self._schedule_next()

    @staticmethod
    def _fmt_fps(fps):
        return str(int(fps)) if float(fps).is_integer() else f"{fps:g}"

    def _get_tk_frame(self, s_idx, idx):
        cache = self.tk_frames[s_idx]
        if idx not in cache:
            cache[idx] = ImageTk.PhotoImage(self.streams[s_idx].get_pil(idx))
        return cache[idx]

    def _build_ui(self):
        bg = "#0b1220"
        card = "#111b2e"
        fg = "#e2e8f0"
        muted = "#94a3b8"
        btn_bg = "#1e293b"

        hdr = tk.Frame(self.root, bg=bg, padx=14, pady=10)
        hdr.pack(fill=tk.X)

        self.header_lbl = tk.Label(
            hdr,
            text="",
            bg=bg,
            fg=fg,
            font=("Segoe UI", 11, "bold"),
            anchor="w",
        )
        self.header_lbl.pack(side=tk.LEFT)

        tk.Label(
            hdr,
            text=f"{self.width}x{self.height} | {self.bit_depth}-bit | {self.scale:g}x zoom ({self.disp_w}x{self.disp_h})",
            bg=bg,
            fg=muted,
            font=("Segoe UI", 10),
            anchor="e",
        ).pack(side=tk.RIGHT)

        panes = tk.Frame(self.root, bg=bg, padx=12, pady=4)
        panes.pack()

        self.img_labels = []
        for s in self.streams:
            box = tk.Frame(panes, bg=card, bd=1, relief=tk.SOLID, padx=8, pady=8)
            box.pack(side=tk.LEFT, padx=6)
            tk.Label(
                box,
                text=s.name,
                bg=card,
                fg="#38bdf8",
                font=("Consolas", 10, "bold"),
                pady=4,
            ).pack()
            lbl = tk.Label(box, bg="#000000")
            lbl.pack()
            self.img_labels.append(lbl)

        ctrl = tk.Frame(self.root, bg=bg, padx=14, pady=10)
        ctrl.pack(fill=tk.X)

        tk.Button(
            ctrl, text="Prev (<)", command=self.prev_frame,
            bg=btn_bg, fg=fg, activebackground="#334155", activeforeground=fg,
            relief=tk.FLAT, padx=10, pady=4,
        ).pack(side=tk.LEFT, padx=(0, 6))

        self.play_btn = tk.Button(
            ctrl, text="Pause", width=8, command=self.toggle_play,
            bg="#0284c7", fg="#ffffff", activebackground="#0369a1", activeforeground="#ffffff",
            relief=tk.FLAT, padx=10, pady=4,
        )
        self.play_btn.pack(side=tk.LEFT, padx=4)

        tk.Button(
            ctrl, text="Next (>)", command=self.next_frame,
            bg=btn_bg, fg=fg, activebackground="#334155", activeforeground=fg,
            relief=tk.FLAT, padx=10, pady=4,
        ).pack(side=tk.LEFT, padx=(6, 16))

        tk.Label(ctrl, text="FPS:", bg=bg, fg=muted, font=("Segoe UI", 10)).pack(side=tk.LEFT)
        fps_choices = ["1", "2", "5", "10", "15", "30"]
        cur_fps = self.fps_var.get()
        if cur_fps not in fps_choices:
            fps_choices.insert(0, cur_fps)
        fps_menu = tk.OptionMenu(ctrl, self.fps_var, *fps_choices, command=lambda _v: self._on_fps_change())
        fps_menu.config(bg=btn_bg, fg=fg, highlightthickness=0, relief=tk.FLAT, activebackground="#334155")
        fps_menu["menu"].config(bg=card, fg=fg)
        fps_menu.pack(side=tk.LEFT, padx=(4, 16))

        tk.Checkbutton(
            ctrl, text="Loop", variable=self.loop_var,
            bg=bg, fg=fg, selectcolor=card, activebackground=bg, activeforeground=fg,
            font=("Segoe UI", 10),
        ).pack(side=tk.LEFT)

        tk.Button(
            ctrl, text="Quit", command=self.quit_app,
            bg=btn_bg, fg=muted, activebackground="#334155", activeforeground=fg,
            relief=tk.FLAT, padx=10, pady=4,
        ).pack(side=tk.RIGHT)

    def _bind_keys(self):
        self.root.bind("<space>", lambda _e: self.toggle_play())
        self.root.bind("<Left>", lambda _e: self.prev_frame())
        self.root.bind("<Right>", lambda _e: self.next_frame())
        self.root.bind("<Escape>", lambda _e: self.quit_app())
        self.root.bind("q", lambda _e: self.quit_app())
        self.root.bind("Q", lambda _e: self.quit_app())

    def _render_frame(self, idx):
        self.cur_idx = idx
        for s_idx, lbl in enumerate(self.img_labels):
            lbl.configure(image=self._get_tk_frame(s_idx, idx))
        self.header_lbl.configure(text=f"Frame {idx + 1} / {self.num_frames}")

    def _get_delay_ms(self):
        try:
            fps = max(0.2, float(self.fps_var.get()))
        except ValueError:
            fps = 30.0
        return max(15, int(round(1000.0 / fps)))

    def _schedule_next(self):
        if self._after_id is not None:
            self.root.after_cancel(self._after_id)
            self._after_id = None
        if self.playing and self.num_frames > 1:
            self._after_id = self.root.after(self._get_delay_ms(), self._tick)

    def _tick(self):
        self._after_id = None
        if not self.playing:
            return
        nxt = self.cur_idx + 1
        if nxt >= self.num_frames:
            if self.loop_var.get():
                nxt = 0
            else:
                self.playing = False
                self.play_btn.configure(text="Play")
                return
        self._render_frame(nxt)
        self._schedule_next()

    def _on_fps_change(self):
        if self.playing:
            self._schedule_next()

    def toggle_play(self):
        self.playing = not self.playing
        self.play_btn.configure(text="Pause" if self.playing else "Play")
        if self.playing:
            if not self.loop_var.get() and self.cur_idx >= self.num_frames - 1:
                self._render_frame(0)
            self._schedule_next()
        elif self._after_id is not None:
            self.root.after_cancel(self._after_id)
            self._after_id = None

    def next_frame(self):
        self.playing = False
        self.play_btn.configure(text="Play")
        if self._after_id is not None:
            self.root.after_cancel(self._after_id)
            self._after_id = None
        self._render_frame((self.cur_idx + 1) % self.num_frames)

    def prev_frame(self):
        self.playing = False
        self.play_btn.configure(text="Play")
        if self._after_id is not None:
            self.root.after_cancel(self._after_id)
            self._after_id = None
        self._render_frame((self.cur_idx - 1) % self.num_frames)

    def quit_app(self):
        if self._after_id is not None:
            self.root.after_cancel(self._after_id)
            self._after_id = None
        for s in self.streams:
            s.close()
        self.root.destroy()


def run_check_only(streams, num_frames, width, height, bit_depth, scale, disp_w, disp_h):
    """Print headless stream load summary and verify Frame 0 decoding."""
    print(
        f"Loaded {len(streams)} stream(s) | {width}x{height} {bit_depth}-bit "
        f"| Display {disp_w}x{disp_h} ({scale:g}x) | Synced frames: {num_frames}"
    )
    for s in streams:
        img = s.get_pil(0)
        print(f"  - {s.name} ({s.path}): {s.avail} available, playing {num_frames} (frame 0: {img.size} {img.mode})")


DEFAULT_DEMO_YUVS = [
    "orig_foreman_720p_60f_1280x720_10b.yuv",
    "hw_recon.yuv",
    "hw_decoded.yuv",
]


def resolve_default_yuvs():
    """Return existing default demo YUV files located next to this script."""
    demo_dir = os.path.dirname(os.path.abspath(__file__))
    found = [
        os.path.join(demo_dir, name)
        for name in DEFAULT_DEMO_YUVS
        if os.path.exists(os.path.join(demo_dir, name))
    ]
    if not found:
        raise FileNotFoundError(
            f"No YUV files passed and none of the default demo files exist in {demo_dir}."
        )
    return found


def parse_args(argv=None):
    p = argparse.ArgumentParser(description="Play one or more YUV420p files side-by-side.")
    p.add_argument("yuv_files", nargs="*", help="One or more .yuv file paths (defaults to demo/*.yuv)")
    p.add_argument("--width", type=int, default=1280, help="Frame width (default: 1280)")
    p.add_argument("--height", type=int, default=720, help="Frame height (default: 720)")
    p.add_argument("--bit-depth", type=int, choices=[8, 10], default=10, help="Sample bit depth (8 or 10)")
    p.add_argument("--fps", type=float, default=30.0, help="Initial playback FPS (default: 30.0)")
    p.add_argument("--scale", type=float, default=None, help="Display scale factor (default: auto)")
    p.add_argument("--frames", type=int, default=None, help="Max frames to play (default: min common frames)")
    p.add_argument("--check-only", action="store_true", help="Verify loading and exit without GUI")
    return p.parse_args(argv)


def main(argv=None):
    args = parse_args(argv)
    if args.width <= 0 or args.height <= 0 or (args.width % 2) or (args.height % 2):
        print("[ERROR] --width and --height must be positive even integers.", file=sys.stderr)
        return 1

    try:
        yuv_files = args.yuv_files if args.yuv_files else resolve_default_yuvs()
        streams, num_frames, scale, disp_w, disp_h = open_streams(
            yuv_files, args.width, args.height, args.bit_depth, args.frames, args.scale
        )
    except Exception as exc:
        print(f"[ERROR] {exc}", file=sys.stderr)
        return 1

    if args.check_only:
        try:
            run_check_only(streams, num_frames, args.width, args.height, args.bit_depth, scale, disp_w, disp_h)
        finally:
            for s in streams:
                s.close()
        return 0

    root = tk.Tk()
    YuvPlayerApp(
        root, streams, num_frames, args.width, args.height,
        args.bit_depth, args.fps, scale, disp_w, disp_h
    )
    root.mainloop()
    return 0


if __name__ == "__main__":
    sys.exit(main())
