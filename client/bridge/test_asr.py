"""Only generated samples; no microphone or network access."""

import os
import unittest
import wave

import numpy as np

from .asr import RATE, _utterances, asr_factory

SILENCE = bytes(960 * 4)
TONE = np.tile(np.array([8192, 0], dtype="<i2"), 960).tobytes()


class AudioTest(unittest.IsolatedAsyncioTestCase):
    async def test_endpoint_and_epoch_isolation(self):
        calls = []

        def decode(audio):
            calls.append(audio)
            return "test"

        old, current = _utterances(decode), _utterances(decode)
        for _ in range(12):
            self.assertIsNone(await old(TONE))
        for _ in range(30):
            self.assertIsNone(await current(SILENCE))
        for chunk in [TONE] * 10 + [SILENCE] * 29:
            self.assertIsNone(await current(chunk))
        self.assertEqual(await current(SILENCE), "test")
        self.assertEqual(len(calls), 1)
        self.assertEqual(calls[0].dtype, np.float32)
        self.assertEqual(calls[0].max(), 0.125)
        for chunk in [TONE] + [SILENCE] * 31:
            self.assertIsNone(await current(chunk))
        with self.assertRaises(ValueError):
            await current(b"x")

    async def test_long_audio_is_not_split_into_commands(self):
        transcribe = _utterances(lambda _: self.fail("Unexpected transcript"))
        for chunk in [TONE] * 1001 + [SILENCE] * 31:
            self.assertIsNone(await transcribe(chunk))

    @unittest.skipUnless(os.getenv("SD_ASR") and os.getenv("SD_ASR_WAV"), "requires local SenseVoice and test WAV")
    async def test_synthetic_speech(self):
        transcribe = asr_factory(os.environ["SD_ASR"])()
        transcripts = []
        with wave.open(os.environ["SD_ASR_WAV"], "rb") as wav:
            self.assertEqual((wav.getframerate(), wav.getnchannels(), wav.getsampwidth()), (RATE, 2, 2))
            while chunk := wav.readframes(960):
                if text := await transcribe(chunk):
                    transcripts.append(text)
        for _ in range(32):
            if text := await transcribe(SILENCE):
                transcripts.append(text)
        self.assertEqual(len(transcripts), 1)
        self.assertIn("click the red button", transcripts[0].lower())
