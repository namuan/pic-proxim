# PicProxim

A minimal macOS Swift CLI to find “near-duplicate” photos using Apple’s Vision feature prints (`VNGenerateImageFeaturePrintRequest`).

Original: https://shutterslim.com/blog/2026/01/18/vision-framework-image-similarity/

- Groups images by time proximity (default: 10 minutes)
- Computes Vision feature prints per image
- Compares feature prints only within each time cluster
- Caches feature prints + pairwise distances (SQLite)
- Can score duplicates and suggest the “best” photo to keep

## Requirements

- macOS (Vision is Apple-platform only)
- Xcode Command Line Tools (`xcode-select --install`)
- SwiftPM (bundled with Xcode CLT)

> Note: This CLI reads image files from a folder. It does **not** access Photos.app.

## Setup

```bash
cd /path/to/pic-proxim
swift build
```

## Usage

Scan a directory of images:

```bash
swift run PicProxim scan \
  --dir "/path/to/images" \
  --threshold 0.35 \
  --gap-minutes 10 \
  --cache "./picproxim.sqlite"
```

### Flags

- `--dir`: Directory to scan (required)
- `--threshold`: Max Vision distance to consider “similar” (default: `0.35`)
- `--gap-minutes`: New time cluster after this many minutes between shots (default: `10`)
- `--extensions`: Comma-separated list of image extensions (default: `jpg,jpeg,png,heic,tif,tiff`)
- `--print-pairs`: Print every matching pair (default: `true`)
- `--cache`: Path to SQLite DB for caching (optional)
- `--best-only`: Print “KEEP/DROP” suggestions per similarity group

### Output

- Prints clusters (time buckets) and any similar matches inside each cluster.
- Distances closer to `0.0` are more similar.

## Notes / Limitations

- First run can be slow; subsequent runs are faster with `--cache`.
- Feature-print generation is expensive; large folders will take time.
- Vision’s model is a black box; you will need to tune `--threshold`.
- “Best photo” scoring is heuristic (sharpness + face landmark presence + resolution + recency) and will sometimes pick wrong.

## Example

```bash
swift run PicProxim scan --dir "~/Pictures/Trip" --threshold 0.35
```

If you want, I can extend this next with:
- Composition scoring (rule-of-thirds-ish)
- A proper “trash” workflow (move to a quarantine folder)
- Photos.app integration (PhotoKit) + internal trash bin
- A small grid review UI (SwiftUI)
