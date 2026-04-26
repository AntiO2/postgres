#!/usr/bin/env python3
from __future__ import annotations

import argparse
import csv
import math
import re
from collections import defaultdict
from pathlib import Path

import matplotlib.pyplot as plt
from matplotlib.ticker import LogFormatterMathtext


LINE_RE = re.compile(
    r"bmh_bench\|round=(?P<round>\d+)\|threshold=(?P<threshold>\d+)\|force_mode=(?P<force_mode>-?\d+)\|bmh=(?P<bmh>on|off|engineer)\|"
    r"pos=(?P<pos>[^|]+)\|text_len=(?P<text_len>\d+)\|pattern_len=(?P<pattern_len>\d+)\|"
    r"loops=(?P<loops>\d+)\|matched=(?P<matched>\d+)\|elapsed_ns=(?P<elapsed_ns>[\d.]+)\|"
    r"ns_per_call=(?P<ns_per_call>[\d.]+)"
)

TEXT_FIXED = [512, 4096, 16384]
PATTERN_FIXED = [1, 2, 4, 8, 16, 32, 64, 512, 1024]
PATTERN_AXIS = [1, 2, 4, 8, 16, 32, 64, 512, 1024, 2048, 4096, 8192, 16384]
POSITIONS = ["mid", "random", "tail"]

TITLE_FONTSIZE = 16
LABEL_FONTSIZE = 14
TICK_FONTSIZE = 12
LEGEND_FONTSIZE = 13


def parse_log(path: Path):
    rows = []
    for line in path.read_text().splitlines():
        m = LINE_RE.search(line)
        if not m:
            continue
        row = m.groupdict()
        for key in ("round", "threshold", "force_mode", "text_len", "pattern_len", "loops", "matched"):
            row[key] = int(row[key])
        row["elapsed_ns"] = float(row["elapsed_ns"])
        row["ns_per_call"] = float(row["ns_per_call"])
        rows.append(row)
    return rows


def aggregate(rows):
    grouped = defaultdict(list)
    for row in rows:
        key = (row["force_mode"], row["bmh"], row["pos"], row["text_len"], row["pattern_len"])
        grouped[key].append(row["ns_per_call"])
    return {k: sum(v) / len(v) for k, v in grouped.items()}


def mode_value(bmh: str) -> int:
    return 1 if bmh == "on" else 0


def write_summary(rows, outdir: Path):
    agg = aggregate(rows)
    with (outdir / "summary.csv").open("w", newline="") as f:
        writer = csv.writer(f)
        writer.writerow(["force_mode", "bmh", "pos", "text_len", "pattern_len", "mean_ns_per_call"])
        for key, value in sorted(agg.items()):
            writer.writerow([*key, value])


def plot_fixed_text(agg, outdir: Path):
    for pos in POSITIONS:
        fig, axes = plt.subplots(1, len(TEXT_FIXED), figsize=(18, 5), sharey=True)
        if len(TEXT_FIXED) == 1:
            axes = [axes]
        for ax, text_len in zip(axes, TEXT_FIXED):
            valid_xs = sorted({k[4] for k in agg if k[2] == pos and k[3] == text_len})
            for bmh, style in (("on", "-"), ("off", "--"), ("engineer", ":")):
                force_mode = 1 if bmh == "on" else 0 if bmh == "off" else -1
                xs = []
                ys = []
                for pattern_len in sorted({k[4] for k in agg if k[0] == force_mode and k[1] == bmh and k[2] == pos and k[3] == text_len}):
                    val = agg.get((force_mode, bmh, pos, text_len, pattern_len))
                    if val is None:
                        continue
                    xs.append(pattern_len)
                    ys.append(val)
                ax.plot(xs, ys, style, marker="o", label=f"bmh {bmh}")
            ax.set_xscale("log", base=2)
            if valid_xs:
                ax.set_xlim(min(valid_xs), max(valid_xs))
            ax.margins(x=0)
            ax.set_xticks(PATTERN_AXIS)
            ax.get_xaxis().set_major_formatter(LogFormatterMathtext(base=2))
            ax.set_title(f"text_len={text_len}", fontsize=TITLE_FONTSIZE)
            ax.set_xlabel("pattern_len", fontsize=LABEL_FONTSIZE)
            ax.tick_params(axis="both", labelsize=TICK_FONTSIZE)
            ax.grid(True, alpha=0.3)
        axes[0].set_ylabel("mean ns/call", fontsize=LABEL_FONTSIZE)
        axes[0].legend(fontsize=LEGEND_FONTSIZE)
        fig.suptitle(f"Fixed text_len, pos={pos}", fontsize=TITLE_FONTSIZE + 2)
        fig.tight_layout()
        fig.savefig(outdir / f"fixed_text_{pos}.png", dpi=200)

    fig, axes = plt.subplots(len(POSITIONS), len(TEXT_FIXED), figsize=(18, 14), sharey="row")
    for row, pos in enumerate(POSITIONS):
        for col, text_len in enumerate(TEXT_FIXED):
            ax = axes[row][col]
            valid_xs = sorted({k[4] for k in agg if k[2] == pos and k[3] == text_len})
            for bmh, style in (("on", "-"), ("off", "--"), ("engineer", ":")):
                force_mode = 1 if bmh == "on" else 0 if bmh == "off" else -1
                xs = []
                ys = []
                for pattern_len in sorted({k[4] for k in agg if k[0] == force_mode and k[1] == bmh and k[2] == pos and k[3] == text_len}):
                    val = agg.get((force_mode, bmh, pos, text_len, pattern_len))
                    if val is None:
                        continue
                    xs.append(pattern_len)
                    ys.append(val)
                ax.plot(xs, ys, style, marker="o", label=f"bmh {bmh}")
            ax.set_xscale("log", base=2)
            if valid_xs:
                ax.set_xlim(min(valid_xs), max(valid_xs))
            ax.margins(x=0)
            ax.set_xticks(PATTERN_AXIS)
            ax.get_xaxis().set_major_formatter(LogFormatterMathtext(base=2))
            ax.tick_params(axis="both", labelsize=TICK_FONTSIZE)
            ax.grid(True, alpha=0.3)
            if row == 0:
                ax.set_title(f"text_len={text_len}", fontsize=TITLE_FONTSIZE)
            if col == 0:
                ax.set_ylabel(f"{pos}\nmean ns/call", fontsize=LABEL_FONTSIZE)
            if row == len(POSITIONS) - 1:
                ax.set_xlabel("pattern_len", fontsize=LABEL_FONTSIZE)

    handles, labels = axes[0][0].get_legend_handles_labels()
    fig.legend(handles, labels, loc="upper center", ncol=3, fontsize=LEGEND_FONTSIZE)
    fig.suptitle("Fixed text_len", fontsize=TITLE_FONTSIZE + 2)
    fig.tight_layout(rect=(0, 0, 1, 0.95))
    fig.savefig(outdir / "fixed_text_all.png", dpi=200)


def plot_fixed_pattern(agg, outdir: Path):
    for pos in POSITIONS:
        ncols = 3
        nrows = math.ceil(len(PATTERN_FIXED) / ncols)
        fig, axes = plt.subplots(nrows, ncols, figsize=(5 * ncols, 4 * nrows), sharey=True)
        axes = list(axes.flat)
        for ax in axes[len(PATTERN_FIXED):]:
            ax.axis("off")
        for ax, pattern_len in zip(axes, PATTERN_FIXED):
            for bmh, style in (("on", "-"), ("off", "--"), ("engineer", ":")):
                force_mode = 1 if bmh == "on" else 0 if bmh == "off" else -1
                xs = []
                ys = []
                for text_len in sorted({k[3] for k in agg if k[0] == force_mode and k[1] == bmh and k[2] == pos and k[4] == pattern_len}):
                    val = agg.get((force_mode, bmh, pos, text_len, pattern_len))
                    if val is None:
                        continue
                    xs.append(text_len)
                    ys.append(val)
                ax.plot(xs, ys, style, marker="o", label=f"bmh {bmh}")
            ax.set_xscale("log", base=2)
            valid_xs = sorted({k[3] for k in agg if k[2] == pos and k[4] == pattern_len})
            if valid_xs:
                ax.set_xlim(min(valid_xs), max(valid_xs))
            ax.margins(x=0)
            ax.set_xticks(PATTERN_AXIS)
            ax.get_xaxis().set_major_formatter(LogFormatterMathtext(base=2))
            ax.set_title(f"pattern_len={pattern_len}", fontsize=TITLE_FONTSIZE)
            ax.set_xlabel("text_len", fontsize=LABEL_FONTSIZE)
            ax.tick_params(axis="both", labelsize=TICK_FONTSIZE)
            ax.grid(True, alpha=0.3)
        axes[0].set_ylabel("mean ns/call", fontsize=LABEL_FONTSIZE)
        axes[0].legend(fontsize=LEGEND_FONTSIZE)
        fig.suptitle(f"Fixed pattern_len, pos={pos}", fontsize=TITLE_FONTSIZE + 2)
        fig.tight_layout()
        fig.savefig(outdir / f"fixed_pattern_{pos}.png", dpi=200)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("logfile", type=Path)
    parser.add_argument("--outdir", type=Path, default=Path("."))
    args = parser.parse_args()

    rows = parse_log(args.logfile)
    if not rows:
        raise SystemExit("no benchmark rows found")

    args.outdir.mkdir(parents=True, exist_ok=True)
    agg = aggregate(rows)
    write_summary(rows, args.outdir)
    plot_fixed_text(agg, args.outdir)
    plot_fixed_pattern(agg, args.outdir)


if __name__ == "__main__":
    main()
