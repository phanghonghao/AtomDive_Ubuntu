"""Render a soft rising and falling bell for the microphone switches."""
import math
import struct
import sys
import wave
from pathlib import Path


def bell(path, first, last, duration):
    rate = 48_000
    data = bytearray()
    for i in range(round(rate * duration)):
        t = i / rate
        # Integrate an exponential glide, settling onto the sustained note.
        phase = math.tau * (last * t + (first - last) * (1 - math.exp(-24 * t)) / 24)
        envelope = (1 - math.exp(-95 * t)) * math.exp(-9 * t) * min(1, (duration - t) / 0.05)
        tone = math.sin(phase) + 0.19 * math.sin(2 * phase) + 0.07 * math.sin(3.01 * phase)
        data.extend(struct.pack("<h", round(14_000 * tone * envelope)))
    with wave.open(str(path), "wb") as cue:
        cue.setparams((1, 2, rate, 0, "NONE", "not compressed"))
        cue.writeframes(data)


if __name__ == "__main__":
    output = Path(sys.argv[1])
    output.mkdir()
    bell(output / "start.wav", 261.63, 329.63, 0.70)
    bell(output / "end.wav", 261.63, 220.00, 0.75)
