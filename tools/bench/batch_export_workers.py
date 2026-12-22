#!/usr/bin/env python3
"""Fixture-only, one-Mac experiment. Takes a prebuilt tessera CLI, not photo paths."""

import argparse
from array import array
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
from hashlib import sha256
import json
import os
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import tempfile
from time import perf_counter


FLAGS = ("--format", "jpeg", "--long-edge", "640", "--quality", "88",
         "--metadata", "none", "--name", "{name}")
MIB = 1024 * 1024


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def make_dng(path, width, height, seed):
    # Same uncompressed Bayer layout as raw-decode/tests/support::bayer_dng_sized.
    def tag(number, kind, *values):
        if isinstance(values[0], bytes):
            return number, kind, len(values[0]), values[0]
        code = {3: "H", 4: "I", 5: "I", 10: "i"}[kind]
        return (number, kind, len(values) // (2 if kind in (5, 10) else 1),
                struct.pack("<" + code * len(values), *values))

    matrix = (1, 1, 0, 1, 0, 1, 0, 1, 1, 1, 0, 1, 0, 1, 0, 1, 1, 1)
    tags = [
        tag(254, 4, 0), tag(256, 4, width), tag(257, 4, height), tag(258, 3, 16),
        tag(259, 3, 1), tag(262, 3, 32803), tag(271, 2, b"NIKON\0"),
        tag(272, 2, b"NIKON D850\0"), tag(273, 4, 0), tag(274, 3, 1),
        tag(277, 3, 1), tag(278, 4, height), tag(279, 4, width * height * 2),
        tag(33421, 3, 2, 2), tag(33422, 1, bytes([0, 1, 1, 2])),
        tag(50706, 1, bytes([1, 4, 0, 0])), tag(50707, 1, bytes([1, 1, 0, 0])),
        tag(50708, 2, b"Synthetic Test\0"), tag(50710, 1, bytes([0, 1, 2])),
        tag(50711, 3, 1), tag(50714, 5, 0, 1), tag(50717, 4, 65535),
        tag(50721, 10, *matrix), tag(50722, 10, *matrix),
        tag(50728, 5, 1, 2, 1, 1, 2, 3), tag(50778, 3, 21), tag(50779, 3, 17),
    ]
    table, extra = bytearray(), bytearray()
    image_offset = 14 + 12 * len(tags) + sum(len(data) for *_, data in tags if len(data) > 4)
    for number, kind, count, data in sorted(tags):
        if number == 273:
            data = struct.pack("<I", image_offset)
        table.extend(struct.pack("<HHI", number, kind, count))
        if len(data) > 4:
            table.extend(struct.pack("<I", 14 + 12 * len(tags) + len(extra)))
            extra.extend(data)
        else:
            table.extend(data.ljust(4, b"\0"))
    with path.open("wb") as out:
        out.write(b"II\x2a\x00\x08\x00\x00\x00" + struct.pack("<H", len(tags)))
        out.write(table + b"\0" * 4 + extra)
        row = [x * 9000 // width for x in range(width)]
        for y in range(height):
            base = 2500 + y * 6000 // height + seed * 1100
            pixels = array("H", (base + x for x in row))
            if sys.byteorder != "little":
                pixels.byteswap()
            pixels.tofile(out)


def recipe_path(source):
    return source.with_suffix(".dng.xmp")


def write_recipe(source, exposure):
    recipe_path(source).write_text(
        '<rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">'
        '<rdf:Description xmlns:crs="http://ns.adobe.com/camera-raw-settings/1.0/"'
        f' crs:Exposure2012="{exposure}"/></rdf:RDF>', encoding="utf-8")


@dataclass(frozen=True)
class Revision:
    source: str
    recipe: str
    flags: tuple

    @classmethod
    def read(cls, source):
        with source.open("rb") as raw:
            return cls(file_digest(raw).hexdigest(),
                       sha256(recipe_path(source).read_bytes()).hexdigest(), FLAGS)


def file_digest(raw):
    digest = sha256()
    for block in iter(lambda: raw.read(MIB), b""):
        digest.update(block)
    return digest


@dataclass(frozen=True)
class Attempt:
    job: str
    number: int
    revision: Revision


@dataclass(frozen=True)
class Delivery:
    attempt: Attempt
    jpeg: bytes
    pid: int
    worker_ms: float


def sized_sources_bytes(source):
    return source.stat().st_size + recipe_path(source).stat().st_size


def stage(source, lane_dir):
    start = perf_counter()
    lane_dir.mkdir(parents=True, exist_ok=True)
    staged = lane_dir / source.name
    shutil.copyfile(source, staged)
    shutil.copyfile(recipe_path(source), recipe_path(staged))
    return staged, round((perf_counter() - start) * 1000, 3)


def plan(source_bytes, result_bytes, local_ms, peers, control_ms=4):
    """Estimate completion (one running job per lane, no shared resource model)."""
    lanes = {"local": [0.0, local_ms, 0, frozenset()]}
    lanes.update({name: [wait, run, bytes_per_ms, warm]
                  for name, (wait, run, bytes_per_ms, warm) in peers.items()})
    decisions = {}
    for job, size in source_bytes.items():
        candidates = {}
        for lane, (queue, service, rate, warm) in lanes.items():
            upload = (0 if job in warm else size) if rate else 0
            returned = result_bytes[job] if rate else 0
            transfer = (upload + returned) / rate if rate else 0
            eta = queue + service + transfer + (control_ms if rate else 0)
            candidates[lane] = {
                "eta_ms": round(eta, 3), "queue_ms": round(queue, 3),
                "service_ms": round(service, 3), "transfer_ms": round(transfer, 3),
                "source_bytes": upload, "result_bytes": returned,
            }
        chosen = min(candidates, key=lambda lane: candidates[lane]["eta_ms"])
        lanes[chosen][0] = candidates[chosen]["eta_ms"]
        decisions[job] = {"chosen": chosen, "candidates": candidates}
    return decisions


def check_policy():
    size, result, local = {"photo": 16 * MIB}, {"photo": 256 * 1024}, 100
    warm = frozenset({"photo"})
    cold = frozenset()
    cases = {
        "warm_beats_copy": ({"a": (0, 60, 25_000, warm), "b": (0, 45, 25_000, cold)}, "a"),
        "busy_warm_loses": ({"a": (120, 60, 25_000, warm), "b": (0, 45, 25_000, cold)}, "local"),
        "fast_cold_can_win": ({"a": (120, 60, 25_000, warm), "b": (0, 45, 500_000, cold)}, "b"),
        "slower_warm_loses": ({"a": (0, 130, 25_000, warm)}, "local"),
    }
    observed = {}
    for label, (peers, expected) in cases.items():
        decision = plan(size, result, local, peers)["photo"]
        require(decision["chosen"] == expected, f"bad placement: {label}")
        observed[label] = decision
    return observed


def comparable_jpeg(jpeg):
    """Compare without the Little CMS creation time; do not change published bytes."""
    require(jpeg.startswith(b"\xff\xd8") and jpeg.endswith(b"\xff\xd9"), "incomplete JPEG")
    at = 2
    while jpeg[at:at + 2] != b"\xff\xda":
        require(len(jpeg) - at >= 4 and jpeg[at] == 0xff, "invalid JPEG header")
        length, = struct.unpack_from(">H", jpeg, at + 2)
        end = at + 2 + length
        require(length >= 2 and end < len(jpeg), "invalid JPEG segment")
        if jpeg[at:at + 2] == b"\xff\xe2":
            label = b"ICC_PROFILE\0\x01\x01"
            start = at + 4 + len(label)
            if jpeg[at + 4:start] == label and start + 40 <= end:
                require(jpeg[start + 36:start + 40] == b"acsp", "invalid ICC profile header")
                return jpeg[:start + 24] + b"\0" * 12 + jpeg[start + 36:]
        at = end
    return jpeg


def decoded_pixels(jpeg, bmp):
    subprocess.run(["/usr/bin/sips", "-s", "format", "bmp", jpeg, "--out", bmp],
                   check=True, capture_output=True)
    data = bmp.read_bytes()
    offset, = struct.unpack_from("<I", data, 10)
    _, width, height, planes, bpp, compression = struct.unpack_from("<IiiHHI", data, 14)
    require(data.startswith(b"BM") and planes == 1 and bpp in (24, 32) and compression == 0,
            "unexpected ImageIO BMP format")
    row_bytes = width * (bpp // 8)
    stride = (row_bytes + 3) & ~3
    require(offset + abs(height) * stride <= len(data), "truncated ImageIO BMP")
    rows = tuple(data[i:i + row_bytes] for i in range(offset, offset + abs(height) * stride, stride))
    return width, height, bpp, rows


def compare_local_parallel(baseline, parallel, expected):
    different_encodes = []
    with tempfile.TemporaryDirectory(dir=parallel.parent) as tmp:
        for job, jpeg in expected.items():
            name = f"{job}.jpg"
            if comparable_jpeg((parallel / name).read_bytes()) == comparable_jpeg(jpeg):
                continue
            # A wider Rayon export pool can select the restart-marker JPEG encoder.
            first = decoded_pixels(baseline / name, Path(tmp) / "serial.bmp")
            second = decoded_pixels(parallel / name, Path(tmp) / "parallel.bmp")
            require(first == second, f"{job}: local parallel export changed decoded pixels")
            different_encodes.append(job)
    return different_encodes


class Trial:
    def __init__(self, cli, root):
        self.cli = cli
        self.root = root
        self.catalog = root / "must-not-create"
        self.env = {
            "PATH": os.defpath, "HOME": str(root), "TMPDIR": str(root),
            "TESSERA_APP_DIR": str(self.catalog), "TESSERA_EXPORT_BACKEND": "cpu",
            "RAYON_NUM_THREADS": "1",
        }
        self.active = {}
        self.committed = set()
        self.owner = os.getpid()

    def start(self, source):
        job = source.stem
        number = 1 + self.active[job].number if job in self.active else 1
        request = Attempt(job, number, Revision.read(source))
        self.active[job] = request
        return request

    def call(self, source, out, kill=False, jobs=1):
        cmd = [self.cli, "--app-dir", self.catalog, "--json", "export",
               source, "--out", out, *FLAGS, "--jobs", str(jobs)]
        start = perf_counter()
        with subprocess.Popen(cmd, cwd=self.root, env=self.env, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE) as child:
            if kill:
                child.kill()
            try:
                stdout, stderr = child.communicate(timeout=120)
            except subprocess.TimeoutExpired:
                child.kill()
                child.communicate()
                raise
            elapsed = (perf_counter() - start) * 1000
            if child.returncode != 0:
                raise subprocess.CalledProcessError(child.returncode, cmd, stdout, stderr)
            require(json.loads(stdout)["completed"] > 0, "no completed exports")
            return child.pid, round(elapsed, 3)

    def render(self, request, source, lane, kill=False):
        actual = Attempt(source.stem, request.number, Revision.read(source))
        require(actual == request, "worker source or recipe does not match request")
        out = self.root / "attempts" / lane / f"{request.job}-{request.number}"
        pid, elapsed = self.call(source, out, kill)
        require(Revision.read(source) == actual.revision, "worker inputs changed mid-render")
        jpeg = (out / f"{source.stem}.jpg").read_bytes()
        require(jpeg.startswith(b"\xff\xd8") and jpeg.endswith(b"\xff\xd9"), "incomplete JPEG")
        return Delivery(actual, jpeg, pid, elapsed)

    def publish(self, delivery, current):
        attempt = delivery.attempt
        job = current.stem
        if (job in self.committed or attempt != self.active.get(job)
                or attempt.revision != Revision.read(current)):
            return False
        require(os.getpid() == self.owner, "only the owner may publish")
        out = self.root / "published"
        out.mkdir(exist_ok=True)
        with tempfile.NamedTemporaryFile(dir=out) as temp:
            temp.write(delivery.jpeg)
            temp.flush()
            os.link(temp.name, out / f"{job}.jpg")
        self.committed.add(job)
        return True

def run(cli, root, width):
    trial = Trial(cli, root)
    inputs = root / "inputs"
    inputs.mkdir()
    photos = {}
    for seed in range(6):
        source = inputs / f"photo-{seed}.dng"
        make_dng(source, width, width * 3 // 4, seed)
        write_recipe(source, 0.25)
        photos[source.stem] = source

    baseline = root / "baseline"
    _, serial_ms = trial.call(inputs, baseline)
    expected = {job: (baseline / f"{job}.jpg").read_bytes() for job in photos}
    comparable = {job: comparable_jpeg(jpeg) for job, jpeg in expected.items()}
    require(len(set(comparable.values())) == len(photos), "fixtures must render distinctly")
    parallel = root / "local-parallel"
    _, parallel_ms = trial.call(inputs, parallel, jobs=3)

    # The owner seeds copies to model existing peer-local originals, not warm OS caches.
    warm_stage_ms = 0.0
    for i, source in enumerate(photos.values()):
        lane = ("a", "b")[i % 2]
        _, ms = stage(source, root / "cache" / lane)
        warm_stage_ms += ms
    start = perf_counter()
    source_sizes = {job: sized_sources_bytes(source) for job, source in photos.items()}
    output_sizes = {job: len(jpeg) for job, jpeg in expected.items()}
    requests = {job: trial.start(source) for job, source in photos.items()}
    jobs = list(photos)
    service = max(serial_ms / len(jobs), 10)
    peers = {
        lane: (0, service, 25_000, frozenset(jobs[i::2]))
        for i, lane in enumerate(("a", "b"))
    }
    decisions = plan(source_sizes, output_sizes, service, peers)
    require({d["chosen"] for d in decisions.values()} >= {"a", "b"}, "both peers must be used")

    def run_lane(lane):
        results = []
        for job, source in photos.items():
            if decisions[job]["chosen"] != lane:
                continue
            staged, stage_ms, copied = source, 0, 0
            if lane != "local":
                staged = root / "cache" / lane / source.name
                if not staged.exists():
                    staged, stage_ms = stage(source, staged.parent)
                    copied = source_sizes[job]
            try:
                results.append((job, trial.render(requests[job], staged, lane), stage_ms, copied))
            except (subprocess.CalledProcessError, subprocess.TimeoutExpired):
                if lane == "local":
                    raise
                results.append((job, None, stage_ms, copied))
        return results

    timings = {}
    with ThreadPoolExecutor(max_workers=2) as pool:
        workers = [pool.submit(run_lane, lane) for lane in ("a", "b")]
        for batch in [run_lane("local"), *(worker.result() for worker in workers)]:
            for job, delivery, stage_ms, copied in batch:
                fallback = delivery is None
                if fallback:
                    delivery = trial.render(trial.start(photos[job]), photos[job], "local")
                require(comparable_jpeg(delivery.jpeg) == comparable[job],
                        f"{job}: not equal to serial export")
                commit_start = perf_counter()
                require(trial.publish(delivery, photos[job]), f"{job}: rejected current export")
                timings[job] = {
                    "pid": delivery.pid, "cli_ms": delivery.worker_ms, "stage_ms": stage_ms,
                    "copied_source_bytes": copied, "fallback": fallback,
                    "owner_commit_ms": round((perf_counter() - commit_start) * 1000, 3),
                }
    split_ms = (perf_counter() - start) * 1000
    require(not any(t["fallback"] for t in timings.values()), "warm scenario unexpectedly failed")

    source = inputs / "fault.dng"
    shutil.copyfile(photos["photo-0"], source)
    write_recipe(source, 0.25)
    older = trial.start(source)
    staged, cold_ms = stage(source, root / "cache" / "fault")
    late = trial.render(older, staged, "a")
    require(comparable_jpeg(late.jpeg) == comparable["photo-0"], "cold copy changed JPEG")
    lost = trial.start(source)
    require(not trial.publish(late, source), "superseded attempt was accepted")
    try:
        trial.render(lost, staged, "a", kill=True)
    except subprocess.CalledProcessError as error:
        require(error.returncode == -9, f"expected killed worker, got {error.returncode}")
    else:
        raise RuntimeError("worker did not drop")
    retry = trial.start(source)
    recovered = trial.render(retry, source, "local")
    require(comparable_jpeg(recovered.jpeg) == comparable_jpeg(late.jpeg),
            "local retry changed JPEG for the same revision")
    require(not trial.publish(late, source), "late reply after local retry was accepted")
    require(trial.publish(recovered, source), "local recovery did not publish")
    require(not trial.publish(recovered, source), "local recovery published twice")

    source = inputs / "recipe-change.dng"
    shutil.copyfile(photos["photo-0"], source)
    write_recipe(source, 0.25)
    request = trial.start(source)
    stale_source, _ = stage(source, root / "cache" / "a")
    stale = trial.render(request, stale_source, "a")
    shutil.copyfile(photos["photo-1"], source)
    require(not trial.publish(stale, source), "replaced RAW was accepted")
    shutil.copyfile(photos["photo-0"], source)
    write_recipe(source, 1.25)
    late_edit = trial.render(request, stale_source, "b")
    require(not trial.publish(late_edit, source), "stale recipe was accepted")
    correct = trial.render(trial.start(source), source, "local")
    require(comparable_jpeg(correct.jpeg) != comparable_jpeg(stale.jpeg),
            "edit did not affect actual fixture output")
    require(trial.publish(correct, source), "current recipe was rejected")
    require(not trial.publish(correct, source), "duplicate commit was accepted")
    require(not trial.catalog.exists(), "path export created or opened the catalog")
    different_encodes = compare_local_parallel(baseline, parallel, expected)
    return {
        "serial_batch_ms": serial_ms, "local_jobs_3_ms": parallel_ms,
        "local_jobs_3_equal_pixels_different_jpeg": different_encodes,
        "split_wall_ms": round(split_ms, 3),
        "warm_seed_copy_ms_excluded": round(warm_stage_ms, 3),
        "source_bytes": source_sizes, "jpeg_bytes": output_sizes, "placement": decisions,
        "attempts": timings, "cold_copy": {"bytes": sized_sources_bytes(staged), "ms": cold_ms},
        "initial_killed_worker_retry_equal": True, "superseded_and_stale_rejected": True,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--tessera", type=Path, help="path to a prebuilt tessera binary")
    mode.add_argument("--policy-only", action="store_true", help="check modeled placement only")
    parser.add_argument("--width", type=int, choices=(1024, 2048, 4096), default=2048)
    args = parser.parse_args()
    evidence = {"simulated_placement": check_policy()}
    if args.tessera:
        with tempfile.TemporaryDirectory(prefix="tessera-export-proof-") as tmp:
            evidence["local_process_trial"] = run(args.tessera.resolve(strict=True),
                                                  Path(tmp).resolve(), args.width)
    print(json.dumps(evidence, indent=2))


if __name__ == "__main__":
    try:
        main()
    except subprocess.CalledProcessError as error:
        sys.exit(f"{error}\n{error.stderr.decode(errors='replace')}")
