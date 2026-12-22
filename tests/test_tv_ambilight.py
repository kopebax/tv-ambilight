"""Run: python3 -m unittest discover tests   (no TV or LED strip needed)"""
import argparse, asyncio, shutil, sys, unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent.parent))
import tv_ambilight as t

RED, BLUE, BLACK = (200, 0, 0), (0, 0, 200), (0, 0, 0)


def frame(*rows):
    return b"".join(bytes(c) for row in rows for c in row)


class Colours(unittest.TestCase):
    def colours(self, data, mode="columns"):
        return [tuple(round(c) for c in rgb) for rgb in t.target_colors(data, mode, 1.0, 1.0)]

    def test_columns_follow_the_picture(self):
        out = self.colours(frame(*[[RED] * 10 + [BLUE] * 10] * t.ROWS))
        self.assertEqual((len(out), out[0], out[-1]), (20, RED, BLUE))

    def test_letterbox_does_not_darken(self):
        rows = [[BLACK] * 10] * 2 + [[RED] * 10] * (t.ROWS - 4) + [[BLACK] * 10] * 2
        self.assertEqual(self.colours(frame(*rows)), [RED] * 10)

    def test_single_is_the_mean(self):
        self.assertEqual(self.colours(frame(*[[RED] * 5 + [BLUE] * 5] * t.ROWS), "single"), [(100, 0, 100)] * 10)

    def test_black_picture(self):
        for mode in ("columns", "single"):
            self.assertEqual(self.colours(bytes(10 * t.ROWS * 3), mode), [BLACK] * 10)

    def test_boost_stays_in_range(self):
        for rgb in ((255, 255, 255), (255, 10, 0), (1, 2, 3)):
            self.assertTrue(all(0 <= c <= 255 for c in t.boost(rgb, 5.0, 1.2)))


@unittest.skipUnless(shutil.which("ffmpeg"), "needs ffmpeg")
class Decoding(unittest.TestCase):
    def test_generated_picture(self):
        async def first_frame():
            reader = t.FrameReader(argparse.Namespace(test=True, pixels=30))
            task = asyncio.create_task(reader.run())
            for _ in range(100):
                if reader.latest:
                    break
                await asyncio.sleep(0.1)
            reader.stop()
            await asyncio.wait_for(task, 5)
            return reader.latest
        data = asyncio.run(first_frame())
        self.assertEqual(len(data or b""), 30 * t.ROWS * 3)
        self.assertGreater(len(set(data)), 10)


if __name__ == "__main__":
    unittest.main()
