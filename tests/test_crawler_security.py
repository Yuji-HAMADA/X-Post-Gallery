import os
import sys
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "scripts"))
import extract_instagram_media as eim
import extract_media as em
import extract_tiktok_media as etm


class TestCrawlerSecurity(unittest.TestCase):
    def test_resume_file_paths_stay_inside_resume_dir_and_strip_leading_dots(self):
        malicious_inputs = ["..", "../etc/passwd", "...hidden", "", "   ", ".env"]
        for mod in (em, eim, etm):
            resume_dir = os.path.realpath(mod.RESUME_DIR)
            for raw in malicious_inputs:
                path = mod.get_resume_file_path(raw)
                real_parent = os.path.realpath(os.path.dirname(path))
                filename = os.path.basename(path)
                self.assertEqual(real_parent, resume_dir)
                self.assertFalse(filename.startswith("."))
                self.assertTrue(filename.endswith(".json"))
                self.assertNotIn("..", filename)


if __name__ == "__main__":
    unittest.main()
