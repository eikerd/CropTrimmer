---
date: 2026-12-25 11:54 CST
tool: claude-code
model: claude-opus-5-6
repo: eikerd/CropTrimmer
branch: playback-fallback
pr: https://github.com/eikerd/CropTrimmer/pull/16
state: pr-open
deployed: no
loose_ends: 2 (listed below)
supersedes: none
---

# Open movies macOS cannot play

## What changed, and why

The owner hit "This movie cannot play in the native macOS viewer" and asked: "can this be fixed".
AVFoundation refuses AV1 (no decoder on this Mac), VP9, AVI, WMV, FLV and MKV; the bundled FFmpeg reads them all.

- `MediaEngine.makePreview` writes a temporary H.264 stand-in with the same timing, size and orientation:
  repackage if already H.264, else VideoToolbox, else libx264.
- `EditorModel` views, thumbnails and samples frames from it (`viewingURL(for:)`). Planning and exporting
  still read the original.
- A stand-in survives a rename, and a movie switch while an export compares against it; all go on quit.

Checked with `swift test` and 21 real files or excerpts covering every refused codec/container found.

## Loose ends

- The app in `build/` was running, so it has not been rebuilt: quit it, then `scripts/build-app.sh`.
- Non-square-pixel sources (some WMV/AVI) now open, but encoding still refuses them, as it always has.

## Do first

Three review rounds, scorecard, merge, rebuild.

## Proposed rule changes

None.
