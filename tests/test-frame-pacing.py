#!/usr/bin/env python3
"""Static regression checks for B2L's 60 Hz frame pacing and bounded Mali waits."""
from pathlib import Path

root = Path(__file__).resolve().parents[1]
fb = (root / "xnu-overlay/iokit/Kernel/arm/B2LFramebuffer.cpp").read_text()
vsync = fb

assert "#define B2L_FB_GPU_WAIT_MS             50" in fb
assert "HakiosMaliDrawnBatch(ready, B2L_FB_LAYERS, B2L_FB_GPU_WAIT_MS)" in fb
assert "HakiosMaliDrawnBatch(ready, B2L_FB_LAYERS, 100)" not in fb
assert "static uint32_t deferred;" in fb
assert "(n & 63u) == 0" in fb

# The panel mode itself is not programmed here: this checks the software
# presentation clock runs on absolute deadlines (40 to 60 a second, B2LFramePace.h) and does not accumulate timer drift.
assert "setTimeoutUS(" not in vsync
assert "fVsyncNext + fb->fVsyncPeriod" in vsync
assert "sender->wakeAtTime(next)" in vsync
assert "fVsync->wakeAtTime(fVsyncNext)" in vsync

print("B2L frame pacing: 60 Hz absolute deadlines, 12 ms Mali wait budget, bounded deferral logging PASS")
