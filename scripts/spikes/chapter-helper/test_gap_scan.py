import subprocess as sp
import unittest
from unittest.mock import patch

import gap_scan


class ScanBoundsTest(unittest.TestCase):
    @patch("gap_scan.ffmpeg", side_effect=sp.TimeoutExpired("ffmpeg", 30))
    def test_timeout_does_not_report_a_complete_scan(self, ffmpeg):
        result = gap_scan.scan("fixture.wav", -40, 2.5)
        self.assertTrue(result["timed_out"])
        self.assertEqual(result["suggestions"], [])
        self.assertIsNone(result["total"])
        self.assertEqual(ffmpeg.call_args.kwargs["timeout"], gap_scan.TIMEOUT)

    @patch("gap_scan.sp.check_output", return_value=b"999\n")
    @patch("gap_scan.ffmpeg")
    def test_cap_reports_truncation_and_keeps_the_first_suggestions(self, ffmpeg, probe):
        log = b"".join(f"silence_end: {n}\n".encode() for n in range(1, 152))
        ffmpeg.return_value = sp.CompletedProcess("ffmpeg", 0, stderr=log)
        result = gap_scan.scan("fixture.wav", -40, 2.5)
        self.assertFalse(result["timed_out"])
        self.assertTrue(result["capped"])
        self.assertEqual(result["total"], 151)
        self.assertEqual(result["suggestions"], list(range(1, 151)))
        self.assertLessEqual(probe.call_args.kwargs["timeout"], gap_scan.TIMEOUT)
