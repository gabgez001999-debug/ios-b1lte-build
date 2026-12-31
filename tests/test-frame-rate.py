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
/* frames of `cost` ms (+ up to `jitter`), one at a time, begun at a tick that asks; returns fps of the last 5 s */
static double run(b2l_pace &p, double cost, double jitter, int secs, double *spread, int *changes) {
	static uint64_t t = 1000000000000ull; static unsigned r = 1;
	uint64_t step = 16666667, done = 0, last = 0; int n = 0; double s = 0, s2 = 0; *changes = 0;
	for (int i = 0; i < secs * 60; i++) {
		t += step;
		while (done && done <= t) {
			b2l_pace_frame(&p, done);
			/* shown at the panel's next tick */
			uint64_t shown = (done + step - 1) / step;
			if (last && i > (secs - 5) * 60) { double g = (double)(shown - last); n++; s += g; s2 += g * g; }
			last = shown; done = 0;
		}
		bool c, ask = b2l_pace_tick(&p, t, &c); *changes += c;
		if (ask && !done) { r = r * 1103515245u + 12345u; done = t + (uint64_t)((cost + jitter * ((r >> 16) % 1000) / 1000) * 1e6); }
	}
	*spread = n ? sqrt(fabs(s2 / n - (s / n) * (s / n))) : 0;
	return n / 5.0;
}
int main() {
	b2l_pace p; double sp; int ch;
	b2l_pace_init(&p, 0);
	double f = run(p, 8, 3, 20, &sp, &ch);  printf("light   %.1f fps spread %.2f changes %d\n", f, sp, ch); assert(f > 58 && !p.half && ch == 0);
	f = run(p, 12, 16, 30, &sp, &ch);       printf("mixed   %.1f fps spread %.2f changes %d\n", f, sp, ch); assert(f > 28 && f < 31 && p.half);
	f = run(p, 8, 3, 60, &sp, &ch);         printf("light   %.1f fps spread %.2f changes %d\n", f, sp, ch); assert(f > 58 && !p.half);
	f = run(p, 20, 8, 60, &sp, &ch);        printf("heavy   %.1f fps spread %.2f changes %d\n", f, sp, ch); assert(f > 28 && f < 31 && ch <= 4);
	b2l_pace_init(&p, 30); f = run(p, 5, 0, 10, &sp, &ch); printf("held 30 %.1f\n", f); assert(f > 28 && f < 31 && ch == 0);
	b2l_pace_init(&p, 60); f = run(p, 12, 16, 10, &sp, &ch); printf("held 60 %.1f spread %.2f\n", f, sp); assert(!p.half && ch == 0);
	puts("frame rate PASS");
}
'''
with tempfile.TemporaryDirectory() as td:
    c = Path(td) / 't.cpp'; c.write_text(SRC)
    subprocess.run(['c++', '-std=c++17', '-Wall', '-Wextra', '-Werror', '-I', str(root / 'xnu-overlay/iokit/Kernel/arm'), str(c), '-o', td + '/t', '-lm'], check=True)
    subprocess.run([td + '/t'], check=True)
