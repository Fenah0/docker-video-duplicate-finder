# Video Duplicate Finder container

This image runs Video Duplicate Finder (VDF) on sestower to find duplicate videos and
images across the Unraid array and cache pools. This vocabulary separates the work a scan
does once per file from the work it repeats on every run.

## Scanning

**Sample**:
One frame VDF reads from a video at a fixed fraction of its duration and keeps as a small
grayscale image for **comparison**.
_Avoid_: Thumbnail (VDF's setting name), frame grab

**Initial pass**:
The part of a scan that takes **samples** from files that have none stored yet. It reads
and decodes every new file and dominates scan time on a large library.
_Avoid_: First scan, full scan

**Rescan**:
A scan whose files already have their **samples** stored, so VDF reuses them and goes
straight to **comparison**.
_Avoid_: Incremental scan

**Drive class**:
Whether VDF treats a mount as a fast or a slow drive, which sets how many files it reads
from that mount at once. The class an operator assigns can differ from the hardware.
_Avoid_: Drive type

## Matching

**Comparison**:
The phase that decides which files are duplicates from their stored **samples** and, when
enabled, their **AI vectors**.
_Avoid_: Matching pass

**AI vector**:
The image embedding VDF computes for one **sample** or one keyframe, used by the AI checks.
Vectors are comparable only when they come from the same **embedding space**.
_Avoid_: Embedding, AI hash

**Embedding space**:
The model, model revision and input preparation that produced an **AI vector**.
_Avoid_: Model version

**Compatible model**:
An image model whose **AI vectors** VDF can store and compare, and whose verdicts on this
library are good enough to use. Each compatible model defines its own **embedding space**.
_Avoid_: Supported model

**Whole-video AI match**:
The AI check that accepts two files as duplicates when their **AI vectors** at the same
sample positions are, on average, similar enough.
_Avoid_: Union pass, AI matching

**Partial AI detection**:
The AI check that finds a clip of one video inside another from **AI vectors** of
keyframes taken across each video.
_Avoid_: Dense pass, partial matching
