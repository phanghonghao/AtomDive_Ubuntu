"""Optional CPU-only SenseVoice transcription of decoded WebRTC audio."""

import asyncio
from collections import deque
from pathlib import Path
from threading import Lock

import numpy as np

RATE = 48_000
END_SILENCE = int(0.6 * RATE)
MAX_SAMPLES = 20 * RATE


def asr_factory(directory):
    """Load local weights once; return a fresh utterance buffer per call/epoch."""
    import sherpa_onnx

    folder = Path(directory).expanduser()
    model, tokens = folder / "model.int8.onnx", folder / "tokens.txt"
    for path in (model, tokens):
        if not path.is_file():
            raise FileNotFoundError(path)
    recognizer = sherpa_onnx.OfflineRecognizer.from_sense_voice(
        model=str(model), tokens=str(tokens), provider="cpu", num_threads=2,
        language="auto", use_itn=True,
    )
    lock = Lock()

    def decode(samples):
        # The recognizer resamples to its native rate. Only the CPU decode is shared.
        with lock:
            stream = recognizer.create_stream()
            stream.accept_waveform(RATE, samples)
            recognizer.decode_stream(stream)
            return stream.result.text.strip() or None

    return lambda: _utterances(decode)


def _utterances(decode):
    # Short preroll preserves quiet consonants. Each incoming Opus chunk is typically 20 ms.
    preroll = deque(maxlen=6)
    speech = []
    total = voiced = quiet = 0

    async def transcribe(pcm: bytes) -> str | None:
        nonlocal total, voiced, quiet
        if not pcm:
            return None
        if len(pcm) % 4:
            raise ValueError("Expected stereo s16le PCM")
        mono = np.frombuffer(pcm, dtype="<i2").reshape(-1, 2).mean(axis=1, dtype=np.float32) / 32768
        if np.mean(mono * mono) >= 0.01 ** 2:
            if not voiced:
                speech.extend(preroll)
                preroll.clear()
            voiced += mono.size
            quiet = 0
        elif not voiced:
            preroll.append(mono)
            return None
        else:
            quiet += mono.size

        total += mono.size
        if total <= MAX_SAMPLES:
            speech.append(mono)
        else:
            # Never turn an incomplete, truncated voice command into an instruction.
            speech.clear()
        if quiet < END_SILENCE:
            return None
        audio = np.concatenate(speech) if speech and voiced >= RATE // 8 else None
        speech.clear()
        total = voiced = quiet = 0
        if audio is not None:
            return await asyncio.to_thread(decode, audio)
        return None

    return transcribe
