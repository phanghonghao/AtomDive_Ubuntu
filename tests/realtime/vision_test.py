"""Verify the size of single-screen frames passed to the visual encoder."""

from io import BytesIO
from unittest.mock import patch

from PIL import Image

from session_test import SessionFixture


class VisionTest(SessionFixture):
    async def test_high_resolution_agent_frame_reaches_encoder_with_full_view(self):
        data = BytesIO()
        Image.new("RGB", (2880, 1800), "white").save(data, "JPEG")
        with patch.object(self.engine, "encode", wraps=self.engine.encode) as encode:
            await self.session.video(data.getvalue(), 0)
            encoded = await self.expect("input_video_frame.encoded")
        with Image.open(BytesIO(encode.call_args.args[0])) as image:
            self.assertEqual(image.size, (1536, 960))
        self.assertEqual(encoded["region"], (0, 0, 1000, 1000))
