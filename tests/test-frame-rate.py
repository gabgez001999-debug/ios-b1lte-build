#!/usr/bin/env python3
"""Runs the frame-rate choice (B2LFramePace.h) against simulated GPU loads."""
from pathlib import Path
import subprocess, tempfile
root = Path(__file__).resolve().parents[1]
SRC = r'''
#include <stdio.h>
#include <math.h>
#include <assert.h>
#include "B2LFramePace.h"
/* frames of `cost` ms (+ up to `jitter`), one at a time, begun at a tick; `every` ms between new pictures (0: always one).
 * Returns the fps of the last 5 s; spread: of the gaps between finished frames, in ms. */
static uint64_t t = 1000000000000ull;
static double run(b2l_pace &p, double cost, double jitter, int secs, double *spread, int *changes, double every = 0) {
	static unsigned r = 1;
	uint64_t end = t + secs * 1000000000ull, done = 0, last = 0, fresh = 0; int n = 0; double s = 0, s2 = 0; *changes = 0;
	while (t < end) {
		uint64_t next = t + b2l_pace_ns(p.step);
		if (done && done <= next) {
			b2l_pace_frame(&p, done);
			if (last && t > end - 5000000000ull) { double g = (double)(done - last) / 1e6; n++; s += g; s2 += g * g; }
			last = done; done = 0;
		}
		t = next;
		*changes += b2l_pace_tick(&p, t);
		if (!done && t >= fresh) {
			r = r * 1103515245u + 12345u;
			done = t + (uint64_t)((cost + jitter * ((r >> 16) % 1000) / 1000) * 1e6);
			fresh = every ? (fresh ? fresh : t) + (uint64_t)(every * 1e6) : 0;
		}
	}
	*spread = n ? sqrt(fabs(s2 / n - (s / n) * (s / n))) : 0;
	printf("cost %2.0f+%2.0f: %.1f fps, spread %.1f ms, clock %u, %d changes\n", cost, jitter, n / 5.0, *spread, b2l_pace_rates[p.step], *changes);
	return n / 5.0;
}
int main() {
	b2l_pace p; double sp; int ch;
	b2l_pace_init(&p, 0);
	double f = run(p, 8, 3, 20, &sp, &ch); assert(f > 58 && p.step == 0 && ch == 0);
	f = run(p, 14, 5, 30, &sp, &ch);       assert(f > 48 && f < 51 && sp < 3);          /* too slow for 60: an even 50 */
	f = run(p, 19, 5, 60, &sp, &ch);       assert(f > 38 && f < 41 && sp < 3);          /* too slow for 50: an even 40 */
	f = run(p, 8, 3, 90, &sp, &ch);        assert(f > 58 && p.step == 0);               /* light again: 60 */
	f = run(p, 28, 3, 60, &sp, &ch);       assert(f > 28 && p.step == 0 && ch <= 12);   /* beyond 40: never worse than at 60 */
	b2l_pace_init(&p, 0);
	f = run(p, 6, 1, 120, &sp, &ch, 33.3333); assert(f > 28 && p.step == 0 && ch <= 12); /* a video of 30 pictures */
	f = run(p, 8, 3, 60, &sp, &ch);        assert(f > 58 && p.step == 0 && ch == 0);
	b2l_pace_init(&p, 40); f = run(p, 5, 0, 10, &sp, &ch);  assert(f > 39 && f < 41 && ch == 0);
	b2l_pace_init(&p, 60); f = run(p, 12, 16, 10, &sp, &ch); assert(p.step == 0 && ch == 0);
	puts("frame rate PASS");
}
'''
with tempfile.TemporaryDirectory() as td:
    c = Path(td) / 't.cpp'; c.write_text(SRC)
    subprocess.run(['c++', '-std=c++17', '-Wall', '-Wextra', '-Werror', '-I', str(root / 'xnu-overlay/iokit/Kernel/arm'), str(c), '-o', td + '/t', '-lm'], check=True)
    subprocess.run([td + '/t'], check=True)
