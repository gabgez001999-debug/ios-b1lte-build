// SPDX-License-Identifier: BSD-2-Clause
// Fixed frame rate. The panel ticks 60 times a second. While the GPU keeps up every tick asks for a frame; when it does not,
// the pictures used to come after 17, 33 or 50 ms in turn, which looks like stutter. Then every second tick asks instead: an
// even 30. Back to 60 once the frames are ready early enough again, and later each time that was too soon.
// Boot-arg b2l_fps: 0 this choice (default), 60 or 30 always that rate. Times in ns; tested by tests/test-frame-rate.py.
#pragma once
#include <stdint.h>

struct b2l_pace {
	uint64_t tick, swap;                 /* the last tick handed out, the last finished frame */
	uint32_t ticks, frames, late, quick; /* this second */
	uint32_t good, need, since;          /* seconds that would do for 60, how many it takes, seconds since the last change */
	uint32_t fixed;                      /* b2l_fps */
	bool half, skip;
};

static inline void
b2l_pace_init(struct b2l_pace *p, uint32_t fps)
{
	*p = b2l_pace();
	p->need = 2;
	p->fixed = fps == 30 || fps == 60 ? fps : 0;
	p->half = p->fixed == 30;
}

/* a frame is complete */
static inline void
b2l_pace_frame(struct b2l_pace *p, uint64_t now)
{
	uint64_t gap = now - p->swap, since = now - p->tick;
	p->swap = now;
	if (gap > 150000000ull) {            /* the first one after a rest says nothing about the rate */
		return;
	}
	p->frames++;
	p->late += gap > 25000000ull;
	p->quick += since < 13000000ull;
}

/* a tick of the panel: true when it asks for a frame */
static inline bool
b2l_pace_tick(struct b2l_pace *p, uint64_t now, bool *changed)
{
	*changed = false;
	if (++p->ticks >= 60) {
		p->since++;
		if (!p->fixed && !p->half && p->frames >= 10 && p->late * 4 > p->frames) {
			p->need = p->since < 6 ? (p->need < 16 ? p->need * 2 : 32) : 2;
			p->half = *changed = true;
			p->since = p->good = 0;
		} else if (!p->fixed && p->half && p->frames >= 15) {
			p->good = p->quick * 10 >= p->frames * 9 ? p->good + 1 : 0;
			if (p->good >= p->need) {
				p->half = false;
				*changed = true;
				p->since = p->good = 0;
			}
		}
		p->ticks = p->frames = p->late = p->quick = 0;
	}
	p->skip = p->half && !p->skip;
	if (p->skip) {
		return false;
	}
	p->tick = now;
	return true;
}
