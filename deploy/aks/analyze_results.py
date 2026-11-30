#!/usr/bin/env python3
"""Calculate the five published AKS benchmark measurements.

The controller ConfigMap supplies run boundaries, saturation timestamps and
settled PVC bytes. VictoriaMetrics supplies stored-row, CPU, RSS and filesystem
write series. The script emits either a Markdown summary or machine-readable
JSON and intentionally reports all five measurements as N/A when an engine did
not complete one full rate step before its first crash/restart.
"""

from __future__ import annotations

import argparse
import json
import statistics
import subprocess
import sys
import urllib.parse
import urllib.request
from dataclasses import dataclass
from typing import Any


STEP_SECONDS = 600
MIB = 1024 * 1024
PROFILES = ("5k", "10k", "15k")
ATTEMPTS = (1, 2, 3)


@dataclass(frozen=True)
class System:
    name: str
    namespace: str


SYSTEMS = (
    System("parseable", "logs-bench-parseable"),
    System("victorialogs", "logs-bench-victorialogs"),
    System("loki", "logs-bench-loki"),
)


class VictoriaMetrics:
    def __init__(self, base_url: str, step: int = 15) -> None:
        self.base_url = base_url.rstrip("/")
        self.step = step
        self._cache: dict[tuple[str, int, int], list[tuple[float, float]]] = {}

    def series(self, query: str, start: int, end: int) -> list[tuple[float, float]]:
        key = (query, start, end)
        if key in self._cache:
            return self._cache[key]
        params = urllib.parse.urlencode(
            {"query": query, "start": start, "end": end, "step": self.step}
        )
        url = f"{self.base_url}/prometheus/api/v1/query_range?{params}"
        with urllib.request.urlopen(url, timeout=120) as response:
            payload = json.load(response)
        if payload.get("status") != "success":
            raise RuntimeError(f"VictoriaMetrics query failed: {payload}")
        result = payload["data"]["result"]
        if len(result) != 1:
            raise RuntimeError(
                f"expected one series, received {len(result)} for query: {query}"
            )
        points = [(float(ts), float(value)) for ts, value in result[0]["values"]]
        if not points:
            raise RuntimeError(f"empty series for query: {query}")
        self._cache[key] = points
        return points


def interpolate(points: list[tuple[float, float]], timestamp: float) -> float:
    previous: tuple[float, float] | None = None
    for point in points:
        if point[0] == timestamp:
            return point[1]
        if point[0] < timestamp:
            previous = point
            continue
        if previous is None:
            return point[1]
        ratio = (timestamp - previous[0]) / (point[0] - previous[0])
        return previous[1] + ratio * (point[1] - previous[1])
    return points[-1][1]


def counter_delta(
    points: list[tuple[float, float]], start: float, end: float
) -> float:
    value = interpolate(points, end) - interpolate(points, start)
    if value < 0:
        raise RuntimeError(f"counter reset between {start} and {end}")
    return value


def values_between(
    points: list[tuple[float, float]], start: float, end: float
) -> list[float]:
    values = [value for timestamp, value in points if start <= timestamp <= end]
    if not values:
        raise RuntimeError(f"no samples between {start} and {end}")
    return values


def stored_query(system: System) -> str:
    if system.name == "loki":
        # Loki acknowledges only after appending to its WAL. The benchmark uses
        # this durable acceptance counter because Loki has no inexpensive exact
        # stored-row count.
        return 'sum(logbench_lines_sent_total{system="loki"})'
    return f'sum(logbench_stored_rows{{system="{system.name}"}})'


def resource_queries(system: System) -> dict[str, str]:
    namespace = system.namespace
    return {
        "cpu": (
            "sum(rate(container_cpu_usage_seconds_total"
            f'{{namespace="{namespace}",container!="",container!="POD",'
            'metrics_path="/metrics/cadvisor"}[1m]))'
        ),
        "memory": (
            "sum(container_memory_rss"
            f'{{namespace="{namespace}",container="",image="",'
            'metrics_path="/metrics/cadvisor"})'
        ),
        "writes": (
            "sum(rate(container_fs_writes_bytes_total"
            f'{{namespace="{namespace}",container="",image="",'
            'metrics_path="/metrics/cadvisor"}[1m]))'
        ),
    }


def required_int(state: dict[str, str], key: str) -> int:
    try:
        return int(state[key])
    except KeyError as error:
        raise RuntimeError(f"missing controller state key: {key}") from error


def analyze_run(
    vm: VictoriaMetrics,
    state: dict[str, str],
    profile: str,
    attempt: int,
    system: System,
) -> dict[str, Any]:
    prefix = f"{profile}_attempt_{attempt}"
    start = required_int(state, f"{prefix}_start_epoch")
    end = required_int(state, f"{prefix}_end_epoch")
    saturation_value = state.get(f"{prefix}_{system.name}_saturation_epoch")
    saturation = int(saturation_value) if saturation_value else None

    query_start = start - 60
    query_end = end + 180
    stored = vm.series(stored_query(system), query_start, query_end)
    queries = resource_queries(system)
    cpu = vm.series(queries["cpu"], query_start, query_end)
    memory = vm.series(queries["memory"], query_start, query_end)
    writes = vm.series(queries["writes"], query_start, query_end)

    stages: list[dict[str, float | int]] = []
    stage = 0
    while True:
        stage_start = start + stage * STEP_SECONDS
        stage_end = stage_start + STEP_SECONDS
        if stage_end > end:
            break
        if saturation is not None and stage_end > saturation:
            stage += 1
            continue
        stored_lines = counter_delta(stored, stage_start, stage_end)
        stored_rate = stored_lines / STEP_SECONDS
        if stored_rate <= 0:
            stage += 1
            continue
        write_rate = statistics.mean(values_between(writes, stage_start, stage_end))
        stages.append(
            {
                "stage": stage,
                "target_lines_per_second": 150_000 + stage * 20_000,
                "ingest_lines_per_second": stored_rate,
                "cpu_cores": statistics.mean(
                    values_between(cpu, stage_start, stage_end)
                ),
                "memory_gib": max(values_between(memory, stage_start, stage_end))
                / (1024**3),
                "disk_write_bytes_per_line": write_rate / stored_rate,
            }
        )
        stage += 1

    final_count = interpolate(stored, end)
    disk_bytes = required_int(state, f"{prefix}_{system.name}_disk_bytes")
    storage = (
        disk_bytes / final_count * 1_000_000 / MIB if final_count > 0 else None
    )

    if not stages:
        return {
            "profile": profile,
            "attempt": attempt,
            "system": system.name,
            "measurement": None,
            "n_a_reason": "no complete 10-minute step before first saturation",
            "stored_or_durably_accepted_lines": final_count,
            "settled_disk_bytes": disk_bytes,
            "storage_mib_per_million_lines": None,
        }

    ceiling = max(stages, key=lambda item: item["ingest_lines_per_second"])
    return {
        "profile": profile,
        "attempt": attempt,
        "system": system.name,
        "measurement": ceiling,
        "n_a_reason": None,
        "stored_or_durably_accepted_lines": final_count,
        "settled_disk_bytes": disk_bytes,
        "storage_mib_per_million_lines": storage,
    }


def aggregate_runs(runs: list[dict[str, Any]]) -> dict[str, Any]:
    measurements = [run["measurement"] for run in runs]
    resource_keys = (
        "ingest_lines_per_second",
        "cpu_cores",
        "memory_gib",
        "disk_write_bytes_per_line",
    )
    averages: dict[str, float | None] = {}
    if any(measurement is None for measurement in measurements):
        averages.update({key: None for key in resource_keys})
        averages["storage_mib_per_million_lines"] = None
        return averages

    for key in resource_keys:
        averages[key] = statistics.mean(
            measurement[key] for measurement in measurements
        )

    storage_values = [
        run["storage_mib_per_million_lines"]
        for run in runs
        if run["storage_mib_per_million_lines"] is not None
    ]
    averages["storage_mib_per_million_lines"] = (
        statistics.mean(storage_values) if len(storage_values) == len(runs) else None
    )
    return averages


def load_state(path: str | None, namespace: str, configmap: str) -> dict[str, str]:
    if path:
        with open(path, encoding="utf-8") as state_file:
            payload = json.load(state_file)
    else:
        result = subprocess.run(
            [
                "kubectl",
                "-n",
                namespace,
                "get",
                "configmap",
                configmap,
                "-o",
                "json",
            ],
            check=True,
            capture_output=True,
            text=True,
        )
        payload = json.loads(result.stdout)
    state = payload.get("data", payload)
    if not isinstance(state, dict):
        raise RuntimeError("controller state must be a JSON object or ConfigMap")
    return {str(key): str(value) for key, value in state.items()}


def fmt(value: float | None, decimals: int) -> str:
    return "N/A" if value is None else f"{value:,.{decimals}f}"


def markdown(summary: dict[str, dict[str, dict[str, float | None]]]) -> str:
    lines = [
        "| Streams | System | Ingest (lines/s) | CPU (cores) | Peak RSS (GiB) | Disk writes (bytes/line) | Settled storage (MiB/M lines) |",
        "| --- | --- | ---: | ---: | ---: | ---: | ---: |",
    ]
    for profile in PROFILES:
        for system in SYSTEMS:
            values = summary[profile][system.name]
            lines.append(
                "| "
                + " | ".join(
                    (
                        profile,
                        system.name,
                        fmt(values["ingest_lines_per_second"], 0),
                        fmt(values["cpu_cores"], 2),
                        fmt(values["memory_gib"], 2),
                        fmt(values["disk_write_bytes_per_line"], 1),
                        fmt(values["storage_mib_per_million_lines"], 1),
                    )
                )
                + " |"
            )
    return "\n".join(lines)


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--vm-url",
        default="http://127.0.0.1:8428",
        help="VictoriaMetrics base URL (default: %(default)s)",
    )
    parser.add_argument(
        "--state-json",
        help="saved controller ConfigMap JSON; kubectl is used when omitted",
    )
    parser.add_argument(
        "--state-namespace", default="logs-bench-monitoring"
    )
    parser.add_argument(
        "--state-configmap", default="benchmark-nine-run-state"
    )
    parser.add_argument(
        "--format", choices=("markdown", "json"), default="markdown"
    )
    return parser.parse_args()


def main() -> int:
    args = parse_args()
    state = load_state(args.state_json, args.state_namespace, args.state_configmap)
    vm = VictoriaMetrics(args.vm_url)
    runs: list[dict[str, Any]] = []
    summary: dict[str, dict[str, dict[str, float | None]]] = {}
    for profile in PROFILES:
        summary[profile] = {}
        for system in SYSTEMS:
            system_runs = [
                analyze_run(vm, state, profile, attempt, system)
                for attempt in ATTEMPTS
            ]
            runs.extend(system_runs)
            summary[profile][system.name] = aggregate_runs(system_runs)

    if args.format == "json":
        json.dump({"summary": summary, "runs": runs}, sys.stdout, indent=2)
        sys.stdout.write("\n")
    else:
        print(markdown(summary))
        print(
            "\nN/A means the engine completed no full 10-minute step before "
            "its first crash or restart. All five measurements are N/A because "
            "partial crash-run values are not comparable with complete steps."
        )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
