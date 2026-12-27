"""Coverage for GitHub runner image changes. No Xcode installation required."""

from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from iphone_simulators import profiles


def runtime(version, *models, available=True, os_name="iOS"):
    return {
        "identifier": f"com.apple.CoreSimulator.SimRuntime.{os_name}-{version.replace('.', '-')}",
        "version": version,
        "isAvailable": available,
        "supportedDeviceTypes": [
            {"identifier": f"com.apple.CoreSimulator.SimDeviceType.{model}"} for model in models
        ],
    }


class PhoneProfiles(unittest.TestCase):
    def test_prefers_latest_pro_max_and_small_screen(self):
        latest = runtime("26.10", "iPhone-17-Pro-Max", "iPhone-16-Pro-Max", "iPhone-17")
        previous = runtime("26.9", "iPhone-SE--3rd-generation-", "iPhone-13-mini")
        large, small = profiles([latest, previous])
        self.assertEqual(large, ("large", latest["identifier"], latest["supportedDeviceTypes"][0]["identifier"]))
        self.assertEqual(small, ("compact", previous["identifier"], previous["supportedDeviceTypes"][0]["identifier"]))

    def test_skips_unsupported_runtimes_and_falls_back_to_standard_width(self):
        current = runtime("17.0", "iPhone-15-Pro-Max", "iPhone-15", "iPad-mini")
        selected = profiles([
            runtime("16.4", "iPhone-13-mini"),
            runtime("26.4", "iPhone-17-Pro-Max", "iPhone-SE--3rd-generation-", available=False),
            runtime("27.0", "iPhone-18-Pro-Max", "iPhone-18", os_name="watchOS"),
            current,
        ])
        self.assertEqual([model.split(".")[-1] for _, _, model in selected], ["iPhone-15-Pro-Max", "iPhone-15"])

    def test_never_silently_reduces_coverage(self):
        for model in ("iPhone-13-mini", "iPhone-15-Pro-Max", "iPad-Pro"):
            with self.subTest(model=model), self.assertRaises(ValueError):
                profiles([runtime("18.0", model)])


if __name__ == "__main__":
    unittest.main()
