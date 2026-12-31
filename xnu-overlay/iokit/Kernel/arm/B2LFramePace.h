// SPDX-License-Identifier: BSD-2-Clause
// The frame clock: a fixed 60 a second (boot-arg b2l_fps, default 60). What follows is the choice b2l_fps=0 makes: the clock ticks 60 times a second while the frames are ready in time. When they are
// not, they would come after 17, 33 or 50 ms in turn, which looks like stutter: then the clock itself goes to an even 50,
// and if that is still too fast to 40, never lower. Back up once the frames are ready early enough again, later each time
// that was too soon. Where even 40 does not help (a video of 30 pictures, or a scene that needs longer), slower ticks only
// cost time: 60 again, and no new try for a while.
// It is not the default: the panel keeps showing 60 pictures a second, on which 50 and 40 are uneven themselves.
// Boot-arg b2l_fps: 0 this choice, 40, 50 or 60 always that rate. Times in ns; tested by tests/test-frame-rate.py.
#pragma once
#include <stdint.h>

static const uint32_t b2l_pace_rates[3] = { 60, 50, 40 };

struct b2l_pace {
	uint64_t tick, swap, second;         /* the last tick, the last finished frame, when this second began */
	uint32_t frames, late, quick;        /* this second */
	uint32_t good, need, since;          /* seconds that would do for the next rate, how many it takes, since the last change */
	uint32_t hold, rest;                 /* seconds left at 60 without a new try; how long the next such time is */
	uint32_t step;                       /* index in b2l_pace_rates */
	bool fixed;                          /* b2l_fps */
};

static inline uint64_t b2l_pace_ns(uint32_t step) { return 1000000000ull / b2l_pace_rates[step]; }

static inline void
b2l_pace_init(struct b2l_pace *p, uint32_t fps)
{
	*p = b2l_pace();
	p->need = 2;
	p->rest = 15;
	for (uint32_t i = 0; i < 3; i++) {
		if (fps == b2l_pace_rates[i]) {
			p->fixed = true;
			p->step = i;
		}
	}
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
	p->late += gap * 2 > b2l_pace_ns(p->step) * 3;
	p->quick += p->step > 0 && since * 5 < b2l_pace_ns(p->step - 1) * 4;
}

/* a tick of the clock; true when the rate changed: the next tick is b2l_pace_ns(p->step) away */
static inline bool
b2l_pace_tick(struct b2l_pace *p, uint64_t now)
{
	uint32_t before = p->step;
	p->tick = now;
	if (p->second == 0) {
		p->second = now;
	}
	if (now - p->second < 1000000000ull) {
		return false;
	}
	p->second = now;
	p->since++;
	if (p->hold > 0) {
		p->hold--;
	} else if (!p->fixed && p->frames >= 10 && p->late * 4 > p->frames) {
		if (p->step < 2) {
			p->need = p->since < 6 && p->step == 0 ? (p->need < 16 ? p->need * 2 : 32) : p->need;
			p->step++;
		} else {                             /* slower did not make it even */
			p->step = 0;
			p->hold = p->rest;
			p->rest = p->rest < 60 ? p->rest * 2 : 120;
		}
	} else if (!p->fixed && p->step > 0 && p->frames >= 15) {
		p->good = p->quick * 10 >= p->frames * 9 ? p->good + 1 : 0;
		if (p->good >= p->need) {
			p->step--;
		}
	}
	if (p->step == 0 && p->since >= 30) {        /* half a minute at 60 went well */
		p->need = 2;
		if (p->hold == 0 && p->frames >= 40) {
			p->rest = 15;
		}
	}
	p->frames = p->late = p->quick = 0;
	if (p->step != before) {
		p->since = p->good = 0;
	}
	return p->step != before;
}
