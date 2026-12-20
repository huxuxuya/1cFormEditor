#!/usr/bin/env python3
"""Compare current 1C form screenshots against baseline images and build diff previews."""

from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

from PIL import Image, ImageChops, ImageDraw, ImageFont


def _load_rgb(path: Path) -> Image.Image:
    with Image.open(path) as img:
        return img.convert("RGB")


def _compute_diff(
    baseline: Image.Image,
    current: Image.Image,
    pixel_threshold: int,
) -> tuple[int, int, float, Image.Image, bool]:
    """Return (diff_pixels, total_pixels, diff_ratio, diff_overlay, resized)."""
    resized = baseline.size != current.size
    if resized:
        target_size = (
            max(baseline.width, current.width),
            max(baseline.height, current.height),
        )
        base_canvas = Image.new("RGB", target_size, (245, 245, 245))
        curr_canvas = Image.new("RGB", target_size, (245, 245, 245))
        base_canvas.paste(baseline, (0, 0))
        curr_canvas.paste(current, (0, 0))
        baseline = base_canvas
        current = curr_canvas

    raw_diff = ImageChops.difference(baseline, current)
    r, g, b = raw_diff.split()
    max_channel = ImageChops.lighter(ImageChops.lighter(r, g), b)
    mask = max_channel.point(lambda v: 255 if v > pixel_threshold else 0)

    histogram = mask.histogram()
    diff_pixels = histogram[255] if len(histogram) > 255 else 0
    total_pixels = baseline.width * baseline.height
    diff_ratio = (diff_pixels / total_pixels) if total_pixels else 0.0

    # Dim current image and highlight changed pixels in bright red.
    dimmed = current.point(lambda v: int(v * 0.45 + 140))
    red_layer = Image.new("RGB", current.size, (220, 38, 38))
    diff_overlay = Image.composite(red_layer, dimmed, mask)

    return diff_pixels, total_pixels, diff_ratio, diff_overlay, resized


def _make_side_by_side(
    baseline: Image.Image,
    current: Image.Image,
    diff_img: Image.Image,
) -> Image.Image:
    gap = 12
    header_h = 30
    max_h = max(baseline.height, current.height, diff_img.height)
    total_w = baseline.width + current.width + diff_img.width + gap * 4
    total_h = max_h + header_h + gap * 2

    canvas = Image.new("RGB", (total_w, total_h), (248, 250, 252))
    draw = ImageDraw.Draw(canvas)
    font = ImageFont.load_default()

    panels = [
        ("Before (baseline)", baseline),
        ("After (current)", current),
        ("Diff", diff_img),
    ]
    x = gap
    for label, img in panels:
        draw.text((x + 4, 8), label, fill=(30, 41, 59), font=font)
        canvas.paste(img, (x, header_h + gap))
        draw.rectangle(
            [x - 1, header_h + gap - 1, x + img.width, header_h + gap + img.height],
            outline=(203, 213, 225),
            width=1,
        )
        x += img.width + gap

    return canvas


def compare_directories(
    baseline_dir: Path,
    current_dir: Path,
    output_dir: Path,
    *,
    pixel_threshold: int = 8,
    diff_ratio_threshold: float = 0.001,
    pattern: str = "*.png",
    preview_base_url: str = "",
) -> dict:
    output_dir.mkdir(parents=True, exist_ok=True)
    diff_dir = output_dir / "diff"
    compare_dir = output_dir / "compare"
    diff_dir.mkdir(parents=True, exist_ok=True)
    compare_dir.mkdir(parents=True, exist_ok=True)

    baseline_files = (
        {p.name: p for p in sorted(baseline_dir.glob(pattern)) if p.is_file()}
        if baseline_dir.is_dir()
        else {}
    )
    current_files = (
        {p.name: p for p in sorted(current_dir.glob(pattern)) if p.is_file()}
        if current_dir.is_dir()
        else {}
    )
    all_names = sorted(set(baseline_files) | set(current_files))

    items = []
    counts = {"unchanged": 0, "changed": 0, "resized": 0, "new": 0, "missing": 0}

    for name in all_names:
        base_path = baseline_files.get(name)
        curr_path = current_files.get(name)

        if base_path and not curr_path:
            counts["missing"] += 1
            items.append(
                {
                    "name": name,
                    "status": "MISSING",
                    "diff_pixels": 0,
                    "total_pixels": 0,
                    "diff_ratio": 0.0,
                    "diff_percent": 0.0,
                    "baseline_size": None,
                    "current_size": None,
                }
            )
            continue

        if curr_path and not base_path:
            curr_img = _load_rgb(curr_path)
            counts["new"] += 1
            items.append(
                {
                    "name": name,
                    "status": "NEW",
                    "diff_pixels": 0,
                    "total_pixels": curr_img.width * curr_img.height,
                    "diff_ratio": 0.0,
                    "diff_percent": 0.0,
                    "baseline_size": None,
                    "current_size": list(curr_img.size),
                }
            )
            continue

        assert base_path is not None and curr_path is not None
        base_img = _load_rgb(base_path)
        curr_img = _load_rgb(curr_path)
        diff_pixels, total_pixels, diff_ratio, diff_overlay, resized = _compute_diff(
            base_img, curr_img, pixel_threshold
        )

        if resized:
            status = "RESIZED"
            counts["resized"] += 1
        elif diff_ratio > diff_ratio_threshold:
            status = "CHANGED"
            counts["changed"] += 1
        else:
            status = "UNCHANGED"
            counts["unchanged"] += 1

        diff_file = None
        compare_file = None
        if status in ("CHANGED", "RESIZED"):
            diff_file = f"diff/{name}"
            compare_file = f"compare/{name}"
            diff_overlay.save(diff_dir / name, format="PNG")
            collage = _make_side_by_side(base_img, curr_img, diff_overlay)
            collage.save(compare_dir / name, format="PNG")

        items.append(
            {
                "name": name,
                "status": status,
                "diff_pixels": diff_pixels,
                "total_pixels": total_pixels,
                "diff_ratio": round(diff_ratio, 6),
                "diff_percent": round(diff_ratio * 100, 3),
                "baseline_size": list(base_img.size),
                "current_size": list(curr_img.size),
                "diff_image": diff_file,
                "compare_image": compare_file,
            }
        )

    has_visual_changes = (counts["changed"] + counts["resized"] + counts["missing"]) > 0
    report = {
        "schema_version": 1,
        "pixel_threshold": pixel_threshold,
        "diff_ratio_threshold": diff_ratio_threshold,
        "has_changes": has_visual_changes,
        "counts": counts,
        "total": len(items),
        "items": items,
    }

    (output_dir / "visual-diff.json").write_text(
        json.dumps(report, ensure_ascii=False, indent=2) + "\n", encoding="utf-8"
    )
    markdown = render_markdown(report, preview_base_url=preview_base_url)
    (output_dir / "visual-diff.md").write_text(markdown, encoding="utf-8")
    return report


def render_markdown(report: dict, *, preview_base_url: str = "") -> str:
    base = preview_base_url.rstrip("/")
    counts = report["counts"]
    lines = ["### Визуальное сравнение скриншотов (Было / Стало)", ""]

    if report["total"] == 0:
        lines.append("_Скриншоты для сравнения отсутствуют._")
        return "\n".join(lines) + "\n"

    summary_parts = [
        f"без изменений: **{counts['unchanged']}**",
        f"изменено: **{counts['changed']}**",
        f"изменился размер: **{counts['resized']}**",
        f"новые: **{counts['new']}**",
        f"пропали: **{counts['missing']}**",
    ]
    lines.append("Итого: " + ", ".join(summary_parts) + ".")
    lines.append("")
    lines.append("| Скриншот | Статус | Отличие | Размер |")
    lines.append("| --- | --- | --- | --- |")

    status_badge = {
        "UNCHANGED": "✅ UNCHANGED",
        "CHANGED": "⚠️ CHANGED",
        "RESIZED": "⚠️ RESIZED",
        "NEW": "🆕 NEW",
        "MISSING": "❌ MISSING",
    }

    for item in report["items"]:
        badge = status_badge.get(item["status"], item["status"])
        diff_txt = f"{item['diff_percent']:.3f}%" if item["status"] in ("CHANGED", "RESIZED", "UNCHANGED") else "—"
        b_size = f"{item['baseline_size'][0]}×{item['baseline_size'][1]}" if item.get("baseline_size") else "—"
        c_size = f"{item['current_size'][0]}×{item['current_size'][1]}" if item.get("current_size") else "—"
        size_txt = c_size if b_size == c_size else f"{b_size} → {c_size}"
        lines.append(f"| `{item['name']}` | {badge} | {diff_txt} | {size_txt} |")

    lines.append("")

    if base:
        changed = [i for i in report["items"] if i["status"] in ("CHANGED", "RESIZED")]
        unchanged = [i for i in report["items"] if i["status"] == "UNCHANGED"]
        new_items = [i for i in report["items"] if i["status"] == "NEW"]

        for item in changed:
            name = item["name"]
            lines.append(f"#### ⚠️ `{name}` ({item['diff_percent']:.3f}% отличий)")
            lines.append("")
            lines.append("| Было (baseline) | Стало (current) | Diff |")
            lines.append("| --- | --- | --- |")
            lines.append(
                f"| ![before]({base}/baseline/{name}) "
                f"| ![after]({base}/current/{name}) "
                f"| ![diff]({base}/diff/{name}) |"
            )
            lines.append("")

        if new_items:
            lines.append("<details><summary>🆕 Новые скриншоты (ещё нет baseline)</summary>")
            lines.append("")
            for item in new_items:
                name = item["name"]
                lines.append(f"**`{name}`**")
                lines.append(f"![current]({base}/current/{name})")
                lines.append("")
            lines.append("</details>")
            lines.append("")

        if unchanged:
            lines.append("<details><summary>✅ Без изменений</summary>")
            lines.append("")
            for item in unchanged:
                name = item["name"]
                lines.append(f"**`{name}`** ({item['diff_percent']:.3f}%)")
                lines.append(f"![current]({base}/current/{name})")
                lines.append("")
            lines.append("</details>")
            lines.append("")

    return "\n".join(lines) + "\n"


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--baseline-dir", type=Path, required=True)
    parser.add_argument("--current-dir", type=Path, required=True)
    parser.add_argument("--output-dir", type=Path, required=True)
    parser.add_argument("--pixel-threshold", type=int, default=8)
    parser.add_argument("--diff-ratio-threshold", type=float, default=0.001)
    parser.add_argument("--pattern", default="*.png")
    parser.add_argument("--preview-base-url", default="")
    parser.add_argument("--fail-on-diff", action="store_true")
    args = parser.parse_args(argv)

    report = compare_directories(
        args.baseline_dir,
        args.current_dir,
        args.output_dir,
        pixel_threshold=args.pixel_threshold,
        diff_ratio_threshold=args.diff_ratio_threshold,
        pattern=args.pattern,
        preview_base_url=args.preview_base_url,
    )
    print(
        f"Visual diff complete: total={report['total']} "
        f"unchanged={report['counts']['unchanged']} "
        f"changed={report['counts']['changed']} "
        f"resized={report['counts']['resized']} "
        f"new={report['counts']['new']} "
        f"missing={report['counts']['missing']}"
    )
    if args.fail_on_diff and report["has_changes"]:
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
