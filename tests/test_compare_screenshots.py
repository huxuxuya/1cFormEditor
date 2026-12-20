import json
import sys
import tempfile
import unittest
from pathlib import Path

try:
    from PIL import Image, ImageDraw
except ImportError:  # pragma: no cover - optional in stdlib-only portable CI
    Image = None
    ImageDraw = None

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))

if Image is not None:
    import compare_screenshots  # noqa: E402


def _make_image(path: Path, size=(120, 80), bg=(255, 255, 255), box=None):
    img = Image.new("RGB", size, bg)
    if box is not None:
        draw = ImageDraw.Draw(img)
        draw.rectangle(box, fill=(0, 90, 200))
    img.save(path, format="PNG")


@unittest.skipIf(Image is None, "Pillow is not installed")
class CompareScreenshotsTests(unittest.TestCase):
    def test_unchanged_changed_resized_new_and_missing(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            base_dir = tmp_path / "baseline"
            curr_dir = tmp_path / "current"
            out_dir = tmp_path / "out"
            base_dir.mkdir()
            curr_dir.mkdir()

            # Unchanged
            _make_image(base_dir / "same.png", box=(10, 10, 40, 40))
            _make_image(curr_dir / "same.png", box=(10, 10, 40, 40))

            # Changed
            _make_image(base_dir / "moved.png", box=(10, 10, 40, 40))
            _make_image(curr_dir / "moved.png", box=(50, 10, 80, 40))

            # Resized
            _make_image(base_dir / "resized.png", size=(100, 60))
            _make_image(curr_dir / "resized.png", size=(120, 60))

            # New
            _make_image(curr_dir / "added.png", box=(5, 5, 25, 25))

            # Missing
            _make_image(base_dir / "gone.png", box=(5, 5, 25, 25))

            report = compare_screenshots.compare_directories(
                base_dir,
                curr_dir,
                out_dir,
                pixel_threshold=8,
                diff_ratio_threshold=0.001,
                preview_base_url="https://raw.githubusercontent.com/org/repo/ci-previews/pr-42",
            )

            self.assertTrue(report["has_changes"])
            self.assertEqual(
                report["counts"],
                {"unchanged": 1, "changed": 1, "resized": 1, "new": 1, "missing": 1},
            )

            self.assertTrue((out_dir / "diff" / "moved.png").is_file())
            self.assertTrue((out_dir / "compare" / "moved.png").is_file())
            self.assertTrue((out_dir / "diff" / "resized.png").is_file())
            self.assertFalse((out_dir / "diff" / "same.png").exists())

            saved = json.loads((out_dir / "visual-diff.json").read_text(encoding="utf-8"))
            self.assertEqual(saved["total"], 5)

            md = (out_dir / "visual-diff.md").read_text(encoding="utf-8")
            self.assertIn("Было (baseline)", md)
            self.assertIn("Стало (current)", md)
            self.assertIn("https://raw.githubusercontent.com/org/repo/ci-previews/pr-42/baseline/moved.png", md)
            self.assertIn("https://raw.githubusercontent.com/org/repo/ci-previews/pr-42/current/moved.png", md)
            self.assertIn("https://raw.githubusercontent.com/org/repo/ci-previews/pr-42/diff/moved.png", md)

    def test_pixel_threshold_ignores_minor_noise(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            base_dir = tmp_path / "baseline"
            curr_dir = tmp_path / "current"
            out_dir = tmp_path / "out"
            base_dir.mkdir()
            curr_dir.mkdir()

            _make_image(base_dir / "noisy.png", bg=(200, 200, 200))
            _make_image(curr_dir / "noisy.png", bg=(204, 198, 202))

            report = compare_screenshots.compare_directories(
                base_dir, curr_dir, out_dir, pixel_threshold=8, diff_ratio_threshold=0.001
            )
            self.assertFalse(report["has_changes"])
            self.assertEqual(report["counts"]["unchanged"], 1)

    def test_empty_directories_do_not_fail(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            report = compare_screenshots.compare_directories(
                tmp_path / "missing-base",
                tmp_path / "missing-curr",
                tmp_path / "out",
            )
            self.assertFalse(report["has_changes"])
            self.assertEqual(report["total"], 0)
            self.assertTrue((tmp_path / "out" / "visual-diff.md").is_file())


if __name__ == "__main__":
    unittest.main()
