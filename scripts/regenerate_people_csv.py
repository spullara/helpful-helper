#!/usr/bin/env python3
from pathlib import Path
import shutil
import sys
import re


SOURCE_ROOT = Path.home() / "Projects/sutterface-export-20251215/Sutterface"
REPO_ROOT = Path(__file__).resolve().parents[1]
DEST_IMAGES = REPO_ROOT / "HelpfulHelper/images"
DEST_CSV = REPO_ROOT / "HelpfulHelper/people.csv"
UUID_PNG_PATTERN = re.compile(
    r"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\.png$"
)


def warn(message: str) -> None:
    print(f"WARNING: {message}", file=sys.stderr)


def fail(message: str) -> int:
    print(f"ERROR: {message}", file=sys.stderr)
    return 1


def collect_rows(source_root: Path) -> tuple[list[tuple[Path, str, str, str]], dict[str, int]]:
    directories = sorted(
        (path for path in source_root.iterdir() if path.is_dir()),
        key=lambda path: path.name,
    )
    stats = {
        "directories_scanned": len(directories),
        "directories_skipped_no_dash": 0,
        "images_copied": 0,
        "duplicates_skipped": 0,
        "commas_sanitized": 0,
        "non_uuid_png_skipped": 0,
        "errors": 0,
    }
    seen_short_names: set[str] = set()
    rows: list[tuple[Path, str, str, str]] = []

    for directory in directories:
        full_name = directory.name
        if " - " not in full_name:
            stats["directories_skipped_no_dash"] += 1
            continue

        short_name = full_name.split(" - ", 1)[0].strip()
        if not short_name:
            return rows, {**stats, "fatal": fail(f"empty short name in {full_name!r}")}
        if "," in short_name:
            return rows, {**stats, "fatal": fail(f"comma found in short name {short_name!r}")}
        if "," in full_name:
            warn(f"{full_name}: replacing comma with semicolon for CSV compatibility")
            full_name = full_name.replace(",", ";")
            stats["commas_sanitized"] += 1
        if short_name in seen_short_names:
            print(f"skipping duplicate {short_name}")
            stats["duplicates_skipped"] += 1
            continue

        pngs = sorted(
            (path for path in directory.iterdir() if path.is_file() and path.suffix.lower() == ".png"),
            key=lambda path: path.name,
        )
        if len(pngs) != 1:
            warn(f"{full_name}: expected 1 PNG, found {len(pngs)}; skipping")
            stats["errors"] += 1
            continue

        filename = pngs[0].name
        if "," in filename:
            return rows, {**stats, "fatal": fail(f"comma found in PNG filename {filename!r}")}
        if not UUID_PNG_PATTERN.match(filename):
            warn(f"{full_name}: PNG filename {filename!r} is not a UUID; skipping")
            stats["non_uuid_png_skipped"] += 1
            continue

        seen_short_names.add(short_name)
        rows.append((pngs[0], short_name, full_name, filename))

    return rows, stats


def clear_old_images(destination: Path) -> int:
    destination.mkdir(parents=True, exist_ok=True)
    deleted = 0
    for pattern in ("*.png", "*.jpg"):
        for image in destination.glob(pattern):
            image.unlink()
            deleted += 1
    return deleted


def main() -> int:
    if not SOURCE_ROOT.is_dir():
        return fail(f"source directory not found: {SOURCE_ROOT}")

    rows, stats = collect_rows(SOURCE_ROOT)
    if "fatal" in stats:
        return int(stats["fatal"])

    deleted_images = clear_old_images(DEST_IMAGES)
    csv_lines: list[str] = []
    for source_png, short_name, full_name, filename in rows:
        shutil.copy2(source_png, DEST_IMAGES / filename)
        csv_lines.append(f"{short_name},{full_name},{filename}")
        stats["images_copied"] += 1

    DEST_CSV.write_text("\n".join(csv_lines) + "\n", encoding="utf-8")

    print(f"directories scanned: {stats['directories_scanned']}")
    print(f"directories skipped (no dash): {stats['directories_skipped_no_dash']}")
    print(f"images copied: {stats['images_copied']}")
    print(f"duplicates skipped: {stats['duplicates_skipped']}")
    print(f"commas sanitized: {stats['commas_sanitized']}")
    print(f"non-UUID PNGs skipped: {stats['non_uuid_png_skipped']}")
    print(f"errors: {stats['errors']}")
    print(f"old images deleted: {deleted_images}")
    print(f"wrote: {DEST_CSV}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())