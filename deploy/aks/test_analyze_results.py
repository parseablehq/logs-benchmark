import pathlib
import sys
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).parent))
import analyze_results


class AnalyzeResultsTest(unittest.TestCase):
    def test_interpolate_and_counter_delta(self):
        points = [(0.0, 10.0), (10.0, 30.0), (20.0, 70.0)]
        self.assertEqual(analyze_results.interpolate(points, 5), 20)
        self.assertEqual(analyze_results.counter_delta(points, 5, 15), 30)

    def test_resource_average_is_na_if_any_run_has_no_complete_step(self):
        valid = {
            "measurement": {
                "ingest_lines_per_second": 100.0,
                "cpu_cores": 2.0,
                "memory_gib": 3.0,
                "disk_write_bytes_per_line": 4.0,
            },
            "storage_mib_per_million_lines": 10.0,
        }
        invalid = {
            "measurement": None,
            "storage_mib_per_million_lines": 20.0,
        }
        result = analyze_results.aggregate_runs([valid, valid, invalid])
        self.assertIsNone(result["ingest_lines_per_second"])
        self.assertIsNone(result["cpu_cores"])
        self.assertEqual(result["storage_mib_per_million_lines"], 40 / 3)

    def test_three_valid_runs_are_averaged(self):
        runs = []
        for value in (1.0, 2.0, 3.0):
            runs.append(
                {
                    "measurement": {
                        "ingest_lines_per_second": value,
                        "cpu_cores": value,
                        "memory_gib": value,
                        "disk_write_bytes_per_line": value,
                    },
                    "storage_mib_per_million_lines": value,
                }
            )
        result = analyze_results.aggregate_runs(runs)
        for value in result.values():
            self.assertEqual(value, 2.0)


if __name__ == "__main__":
    unittest.main()
