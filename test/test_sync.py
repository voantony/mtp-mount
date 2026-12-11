#!/usr/bin/env python3
"""Comprehensive unit and CLI integration tests for scripts/mtp-sync."""

from __future__ import annotations

import builtins
import hashlib
import importlib.machinery
import importlib.util
import io
import json
import os
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple

REPO_ROOT = Path(__file__).resolve().parent.parent
SCRIPT_PATH = REPO_ROOT / "scripts" / "mtp-sync"


def load_mtp_sync():
    prev_bytecode = sys.dont_write_bytecode
    sys.dont_write_bytecode = True
    try:
        loader = importlib.machinery.SourceFileLoader("mtp_sync", str(SCRIPT_PATH))
        spec = importlib.util.spec_from_loader(loader.name, loader)
        assert spec is not None
        mod = importlib.util.module_from_spec(spec)
        sys.modules[loader.name] = mod
        loader.exec_module(mod)
        return mod
    finally:
        sys.dont_write_bytecode = prev_bytecode


mtp_sync = load_mtp_sync()


def write_bytes(path: Path, data: bytes, mtime: Optional[float] = None) -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(data)
    if mtime is not None:
        os.utime(path, (mtime, mtime))
    return path


def read_bytes(path: Path) -> bytes:
    return path.read_bytes()


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


class BaseSyncTest(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory(prefix="mtp_sync_test_")
        self.root = Path(self.tmp.name)
        self.state_dir = self.root / "state"
        self.state_dir.mkdir()
        self.store = mtp_sync.JournalStore(str(self.state_dir))
        self.out = io.StringIO()
        self.err = io.StringIO()
        self.engine = mtp_sync.SyncEngine(
            store=self.store,
            out=self.out,
            err=self.err,
            sleep_fn=lambda _s: None,
        )

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def run_cli(self, *args: str) -> subprocess.CompletedProcess:
        env = os.environ.copy()
        env["MTP_SYNC_STATE_DIR"] = str(self.state_dir)
        return subprocess.run(
            [sys.executable, str(SCRIPT_PATH), *args],
            env=env,
            capture_output=True,
            text=True,
            check=False,
        )


class TestPushPull(BaseSyncTest):
    def test_push_and_pull_nested_tree_excludes_clutter(self) -> None:
        src = self.root / "mac_books"
        dev = self.root / "device_books"
        back = self.root / "mac_pull"

        write_bytes(src / "novel.epub", b"EPUB\x00\x01\x02" * 500)
        write_bytes(src / "sub" / "notes.txt", b"hello kindle\n")
        write_bytes(src / "sub" / "deep" / "cover.bin", os.urandom(8192))
        # macOS clutter and partial files that must be excluded by default
        write_bytes(src / ".DS_Store", b"junk")
        write_bytes(src / "._novel.epub", b"appledouble")
        write_bytes(src / ".Trashes" / "deleted.epub", b"trash")
        write_bytes(src / ".Spotlight-V100" / "index", b"spot")
        write_bytes(src / "sub" / "temp.mtppart", b"partial")
        write_bytes(src / "sub" / "temp.mtptmp", b"tmp")
        # Custom exclude
        write_bytes(src / "sub" / "draft.bak", b"backup")

        opts = mtp_sync.SyncOptions(excludes=["*.bak"])
        rc = self.engine.run_oneway("push", str(src), str(dev), opts)
        self.assertEqual(rc, mtp_sync.EXIT_OK)

        # Expected files exist and match bit-for-bit
        self.assertEqual(read_bytes(dev / "novel.epub"), read_bytes(src / "novel.epub"))
        self.assertEqual(read_bytes(dev / "sub" / "notes.txt"), b"hello kindle\n")
        self.assertEqual(
            read_bytes(dev / "sub" / "deep" / "cover.bin"),
            read_bytes(src / "sub" / "deep" / "cover.bin"),
        )

        # Clutter and custom excludes did NOT copy
        for excluded in (
            dev / ".DS_Store",
            dev / "._novel.epub",
            dev / ".Trashes",
            dev / ".Spotlight-V100",
            dev / "sub" / "temp.mtppart",
            dev / "sub" / "temp.mtptmp",
            dev / "sub" / "draft.bak",
        ):
            self.assertFalse(excluded.exists(), f"{excluded} should have been excluded")

        # Now pull from device back to a fresh local folder
        rc = self.engine.run_oneway("pull", str(dev), str(back), mtp_sync.SyncOptions(verify=True))
        self.assertEqual(rc, mtp_sync.EXIT_OK)
        self.assertEqual(read_bytes(back / "novel.epub"), read_bytes(src / "novel.epub"))
        self.assertEqual(read_bytes(back / "sub" / "notes.txt"), b"hello kindle\n")
        self.assertEqual(
            read_bytes(back / "sub" / "deep" / "cover.bin"),
            read_bytes(src / "sub" / "deep" / "cover.bin"),
        )

    def test_single_file_push_and_pull(self) -> None:
        src_file = write_bytes(self.root / "book.azw3", b"KINDLE-DATA" * 100)
        dev_dir = self.root / "dev"
        dev_dir.mkdir()
        rc = self.engine.run_oneway("push", str(src_file), str(dev_dir), mtp_sync.SyncOptions())
        self.assertEqual(rc, mtp_sync.EXIT_OK)
        self.assertEqual(read_bytes(dev_dir / "book.azw3"), read_bytes(src_file))

        local_out = self.root / "pulled.azw3"
        rc = self.engine.run_oneway("pull", str(dev_dir / "book.azw3"), str(local_out), mtp_sync.SyncOptions())
        self.assertEqual(rc, mtp_sync.EXIT_OK)
        self.assertEqual(read_bytes(local_out), read_bytes(src_file))

    def test_oneway_delete_opt_in(self) -> None:
        src = self.root / "src"
        dst = self.root / "dst"
        write_bytes(src / "keep.txt", b"keep")
        write_bytes(dst / "keep.txt", b"keep")
        write_bytes(dst / "stale.txt", b"old")

        # Without --delete: stale.txt remains
        rc = self.engine.run_oneway("push", str(src), str(dst), mtp_sync.SyncOptions(delete=False))
        self.assertEqual(rc, mtp_sync.EXIT_OK)
        self.assertTrue((dst / "stale.txt").exists())

        # With --delete: stale.txt is removed
        rc = self.engine.run_oneway("push", str(src), str(dst), mtp_sync.SyncOptions(delete=True))
        self.assertEqual(rc, mtp_sync.EXIT_OK)
        self.assertFalse((dst / "stale.txt").exists())
        self.assertTrue((dst / "keep.txt").exists())


class TestResumeAndPartial(BaseSyncTest):
    def test_mid_batch_drop_and_resume_skips_completed(self) -> None:
        src = self.root / "src"
        dst = self.root / "dst"
        for i in range(1, 6):
            write_bytes(src / f"file_{i}.bin", bytes([i]) * (1024 * i))

        copied_first_run: List[str] = []
        real_copy = self.engine.copy_file

        def flaky_copy(src_path: str, dst_path: str, **kwargs: Any) -> Tuple[int, Optional[str]]:
            name = os.path.basename(src_path)
            if name == "file_3.bin":
                raise OSError(5, "Input/output error: USB disconnected")
            copied_first_run.append(name)
            return real_copy(src_path, dst_path, **kwargs)

        self.engine.copy_file = flaky_copy  # type: ignore[method-assign]
        opts = mtp_sync.SyncOptions(retries=0)
        rc = self.engine.run_oneway("push", str(src), str(dst), opts)
        self.assertEqual(rc, mtp_sync.EXIT_IO_ERROR)
        self.assertEqual(copied_first_run, ["file_1.bin", "file_2.bin"])

        job_id = mtp_sync.compute_job_id("push", str(src), str(dst))
        job = self.store.load_job(job_id)
        self.assertIsNotNone(job)
        assert job is not None
        self.assertEqual(job["state"], "interrupted")
        self.assertEqual(job["done_files"], 2)
        self.assertEqual(job["total_files"], 5)
        self.assertIn(f"mtp-sync resume {job_id}", self.err.getvalue())

        # Now restore copy_file with a tracker and resume (omitting JOB_ID since only 1 incomplete)
        copied_second_run: List[str] = []

        def tracked_copy(src_path: str, dst_path: str, **kwargs: Any) -> Tuple[int, Optional[str]]:
            copied_second_run.append(os.path.basename(src_path))
            return real_copy(src_path, dst_path, **kwargs)

        self.engine.copy_file = tracked_copy  # type: ignore[method-assign]
        rc = self.engine.run_resume(None)
        self.assertEqual(rc, mtp_sync.EXIT_OK)

        # Files 1 and 2 must NOT be re-copied; only 3, 4, 5 copied
        self.assertEqual(copied_second_run, ["file_3.bin", "file_4.bin", "file_5.bin"])

        job_after = self.store.load_job(job_id)
        assert job_after is not None
        self.assertEqual(job_after["state"], "completed")
        self.assertEqual(job_after["done_files"], 5)

        for i in range(1, 6):
            self.assertEqual(read_bytes(dst / f"file_{i}.bin"), bytes([i]) * (1024 * i))

    def test_byte_offset_resume_reads_only_remaining_bytes(self) -> None:
        src_dir = self.root / "dev"
        dst_dir = self.root / "local"
        dst_dir.mkdir()

        total_size = 200_000
        prefix_len = 73_216
        payload = os.urandom(total_size)
        src_file = write_bytes(src_dir / "large.epub", payload)

        # Pre-populate .mtppart with the first prefix_len bytes
        part_file = dst_dir / "large.epub.mtppart"
        part_file.write_bytes(payload[:prefix_len])

        # Wrap builtins.open to spy on seek() and read() bytes on src_file
        real_open = builtins.open
        seek_offsets: List[int] = []
        bytes_read_from_src = 0

        class SpyReader:
            def __init__(self, inner: Any) -> None:
                self._inner = inner

            def seek(self, offset: int, whence: int = 0) -> int:
                seek_offsets.append(offset)
                return self._inner.seek(offset, whence)

            def read(self, size: int = -1) -> bytes:
                nonlocal bytes_read_from_src
                data = self._inner.read(size)
                bytes_read_from_src += len(data)
                return data

            def __enter__(self) -> "SpyReader":
                self._inner.__enter__()
                return self

            def __exit__(self, *args: Any) -> Any:
                return self._inner.__exit__(*args)

        def spy_open(file: Any, mode: str = "r", *args: Any, **kwargs: Any) -> Any:
            fh = real_open(file, mode, *args, **kwargs)
            if os.path.abspath(str(file)) == os.path.abspath(str(src_file)) and "r" in mode:
                return SpyReader(fh)
            return fh

        builtins.open = spy_open  # type: ignore[assignment]
        try:
            opts = mtp_sync.SyncOptions(chunk_mb=0.05)  # ~50 KiB chunks
            rc = self.engine.run_oneway("pull", str(src_dir), str(dst_dir), opts)
        finally:
            builtins.open = real_open

        self.assertEqual(rc, mtp_sync.EXIT_OK)
        self.assertEqual(seek_offsets, [prefix_len])
        self.assertEqual(bytes_read_from_src, total_size - prefix_len)
        self.assertFalse(part_file.exists(), ".mtppart should be atomically replaced")
        self.assertEqual(read_bytes(dst_dir / "large.epub"), payload)

    def test_verify_catches_corrupt_partial_and_recovers_on_retry(self) -> None:
        src_dir = self.root / "dev"
        dst_dir = self.root / "local"
        dst_dir.mkdir()

        payload = b"ABCDEFGHIJ" * 5000
        write_bytes(src_dir / "book.bin", payload)

        # Put CORRUPTED prefix in .mtppart
        part_file = dst_dir / "book.bin.mtppart"
        part_file.write_bytes(b"Z" * 10000)

        # With retries=0 and --verify: must fail with VerificationError / EXIT_IO_ERROR and unlink corrupt part
        rc = self.engine.run_oneway(
            "pull", str(src_dir), str(dst_dir), mtp_sync.SyncOptions(verify=True, retries=0)
        )
        self.assertEqual(rc, mtp_sync.EXIT_IO_ERROR)
        self.assertIn("SHA-256 mismatch", self.err.getvalue())
        self.assertFalse(part_file.exists())
        self.assertFalse((dst_dir / "book.bin").exists())

        # Now put corrupted prefix again, with retries=1: retry 1 downloads fresh and succeeds!
        part_file.write_bytes(b"Z" * 10000)
        rc = self.engine.run_oneway(
            "pull", str(src_dir), str(dst_dir), mtp_sync.SyncOptions(verify=True, retries=1)
        )
        self.assertEqual(rc, mtp_sync.EXIT_OK)
        self.assertEqual(read_bytes(dst_dir / "book.bin"), payload)

    def test_verify_detects_same_size_different_content(self) -> None:
        src = self.root / "src"
        dst = self.root / "dst"
        write_bytes(src / "same_len.txt", b"hello")
        write_bytes(dst / "same_len.txt", b"world")

        rc = self.engine.run_oneway("push", str(src), str(dst), mtp_sync.SyncOptions(verify=True))
        self.assertEqual(rc, mtp_sync.EXIT_OK)
        self.assertEqual(read_bytes(dst / "same_len.txt"), b"hello")


class TestBisync(BaseSyncTest):
    def test_initial_merge_and_zero_transfers_despite_mtp_mtime_drift(self) -> None:
        left = self.root / "left"
        right = self.root / "right"
        left.mkdir()
        right.mkdir()

        write_bytes(left / "from_mac.txt", b"mac content", mtime=1700000000.0)
        write_bytes(right / "from_kindle.txt", b"kindle content", mtime=1700000500.0)

        # Wrap copy_file to simulate MTP NOT preserving mtime on left->right uploads!
        real_copy = self.engine.copy_file
        copy_calls: List[Tuple[str, str]] = []

        def mtp_sim_copy(src_path: str, dst_path: str, **kwargs: Any) -> Tuple[int, Optional[str]]:
            copy_calls.append((src_path, dst_path))
            res = real_copy(src_path, dst_path, **kwargs)
            if not kwargs.get("use_partial", False):
                # Simulate MTP setting a wildly different wall-clock mtime on upload
                os.utime(dst_path, (1700099999.0, 1700099999.0))
            return res

        self.engine.copy_file = mtp_sim_copy  # type: ignore[method-assign]

        # 1st run: initial merge
        rc = self.engine.run_bisync(str(left), str(right), mtp_sync.SyncOptions())
        self.assertEqual(rc, mtp_sync.EXIT_OK)
        self.assertEqual(read_bytes(right / "from_mac.txt"), b"mac content")
        self.assertEqual(read_bytes(left / "from_kindle.txt"), b"kindle content")
        self.assertEqual(len(copy_calls), 2)

        # Verify mtime on right actually differs from left by ~100,000s
        self.assertGreater(
            abs(os.stat(right / "from_mac.txt").st_mtime - os.stat(left / "from_mac.txt").st_mtime),
            1000.0,
        )

        # 2nd run: must perform ZERO unnecessary transfers!
        copy_calls.clear()
        rc = self.engine.run_bisync(str(left), str(right), mtp_sync.SyncOptions())
        self.assertEqual(rc, mtp_sync.EXIT_OK)
        self.assertEqual(copy_calls, [], "Second bisync run should do zero transfers despite MTP mtime drift")

    def test_one_sided_edits_propagate_both_directions(self) -> None:
        left = self.root / "left"
        right = self.root / "right"
        left.mkdir()
        right.mkdir()

        write_bytes(left / "a.txt", b"v1", mtime=1700000000.0)
        write_bytes(right / "b.txt", b"v1", mtime=1700000000.0)

        self.assertEqual(self.engine.run_bisync(str(left), str(right), mtp_sync.SyncOptions()), mtp_sync.EXIT_OK)

        # Edit a.txt on left, edit b.txt on right
        write_bytes(left / "a.txt", b"v2 from left", mtime=1700000100.0)
        write_bytes(right / "b.txt", b"v2 from right", mtime=1700000100.0)

        self.assertEqual(self.engine.run_bisync(str(left), str(right), mtp_sync.SyncOptions()), mtp_sync.EXIT_OK)
        self.assertEqual(read_bytes(right / "a.txt"), b"v2 from left")
        self.assertEqual(read_bytes(left / "b.txt"), b"v2 from right")

    def test_one_sided_delete_safe_by_default_and_propagated_with_flag(self) -> None:
        left = self.root / "left"
        right = self.root / "right"
        left.mkdir()
        right.mkdir()

        write_bytes(left / "doc.txt", b"original", mtime=1700000000.0)
        self.assertEqual(self.engine.run_bisync(str(left), str(right), mtp_sync.SyncOptions()), mtp_sync.EXIT_OK)
        self.assertTrue((right / "doc.txt").exists())

        # Delete on right
        (right / "doc.txt").unlink()

        # Default (delete=False): left copy is NOT deleted
        self.assertEqual(
            self.engine.run_bisync(str(left), str(right), mtp_sync.SyncOptions(delete=False)),
            mtp_sync.EXIT_OK,
        )
        self.assertTrue((left / "doc.txt").exists())
        self.assertFalse((right / "doc.txt").exists())

        # With delete=True: deletion propagates to left
        self.assertEqual(
            self.engine.run_bisync(str(left), str(right), mtp_sync.SyncOptions(delete=True)),
            mtp_sync.EXIT_OK,
        )
        self.assertFalse((left / "doc.txt").exists())
        self.assertFalse((right / "doc.txt").exists())

    def test_modify_wins_over_delete(self) -> None:
        left = self.root / "left"
        right = self.root / "right"
        left.mkdir()
        right.mkdir()

        write_bytes(left / "note.txt", b"v1", mtime=1700000000.0)
        self.assertEqual(self.engine.run_bisync(str(left), str(right), mtp_sync.SyncOptions()), mtp_sync.EXIT_OK)

        # Delete on right, modify on left
        (right / "note.txt").unlink()
        write_bytes(left / "note.txt", b"v2 edited", mtime=1700000200.0)

        self.assertEqual(
            self.engine.run_bisync(str(left), str(right), mtp_sync.SyncOptions(delete=True)),
            mtp_sync.EXIT_OK,
        )
        self.assertEqual(read_bytes(left / "note.txt"), b"v2 edited")
        self.assertEqual(read_bytes(right / "note.txt"), b"v2 edited")

    def _setup_conflict(self, name: str) -> Tuple[Path, Path]:
        left = self.root / f"{name}_left"
        right = self.root / f"{name}_right"
        left.mkdir()
        right.mkdir()
        write_bytes(left / "shared.txt", b"base", mtime=1700000000.0)
        self.assertEqual(self.engine.run_bisync(str(left), str(right), mtp_sync.SyncOptions()), mtp_sync.EXIT_OK)
        # Modify both sides with different content and timestamps
        write_bytes(left / "shared.txt", b"left version", mtime=1700000100.0)
        write_bytes(right / "shared.txt", b"right version newer", mtime=1700000500.0)
        return left, right

    def test_conflict_both(self) -> None:
        left, right = self._setup_conflict("both")
        rc = self.engine.run_bisync(str(left), str(right), mtp_sync.SyncOptions(conflict="both"))
        self.assertEqual(rc, mtp_sync.EXIT_OK)

        # Original path has left's version on both sides
        self.assertEqual(read_bytes(left / "shared.txt"), b"left version")
        self.assertEqual(read_bytes(right / "shared.txt"), b"left version")

        # Conflict copy has right's version on both sides
        left_conflicts = list(left.glob("shared.conflict-*.txt"))
        right_conflicts = list(right.glob("shared.conflict-*.txt"))
        self.assertEqual(len(left_conflicts), 1)
        self.assertEqual(len(right_conflicts), 1)
        self.assertEqual(left_conflicts[0].name, right_conflicts[0].name)
        self.assertEqual(read_bytes(left_conflicts[0]), b"right version newer")
        self.assertEqual(read_bytes(right_conflicts[0]), b"right version newer")

        # Subsequent bisync should be a no-op
        copy_calls: List[str] = []
        real_copy = self.engine.copy_file
        self.engine.copy_file = lambda *a, **kw: (copy_calls.append(a[0]), real_copy(*a, **kw))[1]  # type: ignore[method-assign]
        self.assertEqual(
            self.engine.run_bisync(str(left), str(right), mtp_sync.SyncOptions(conflict="both")),
            mtp_sync.EXIT_OK,
        )
        self.assertEqual(copy_calls, [])

    def test_conflict_left_right_newer_skip(self) -> None:
        # conflict=left
        l1, r1 = self._setup_conflict("c_left")
        self.assertEqual(self.engine.run_bisync(str(l1), str(r1), mtp_sync.SyncOptions(conflict="left")), 0)
        self.assertEqual(read_bytes(l1 / "shared.txt"), b"left version")
        self.assertEqual(read_bytes(r1 / "shared.txt"), b"left version")

        # conflict=right
        l2, r2 = self._setup_conflict("c_right")
        self.assertEqual(self.engine.run_bisync(str(l2), str(r2), mtp_sync.SyncOptions(conflict="right")), 0)
        self.assertEqual(read_bytes(l2 / "shared.txt"), b"right version newer")
        self.assertEqual(read_bytes(r2 / "shared.txt"), b"right version newer")

        # conflict=newer (right has mtime 1700000500 > left 1700000100)
        l3, r3 = self._setup_conflict("c_newer")
        self.assertEqual(self.engine.run_bisync(str(l3), str(r3), mtp_sync.SyncOptions(conflict="newer")), 0)
        self.assertEqual(read_bytes(l3 / "shared.txt"), b"right version newer")
        self.assertEqual(read_bytes(r3 / "shared.txt"), b"right version newer")

        # conflict=skip
        l4, r4 = self._setup_conflict("c_skip")
        self.assertEqual(self.engine.run_bisync(str(l4), str(r4), mtp_sync.SyncOptions(conflict="skip")), 0)
        self.assertEqual(read_bytes(l4 / "shared.txt"), b"left version")
        self.assertEqual(read_bytes(r4 / "shared.txt"), b"right version newer")


class TestDryRunStatusCleanCLI(BaseSyncTest):
    def test_dry_run_makes_zero_modifications(self) -> None:
        src = self.root / "src"
        dst = self.root / "dst"
        write_bytes(src / "a.txt", b"abc")

        rc = self.engine.run_oneway("push", str(src), str(dst), mtp_sync.SyncOptions(dry_run=True))
        self.assertEqual(rc, mtp_sync.EXIT_OK)
        self.assertFalse(dst.exists())
        self.assertEqual(self.store.list_jobs(), [])

        # Bisync dry-run
        dst.mkdir()
        write_bytes(dst / "b.txt", b"xyz")
        rc = self.engine.run_bisync(str(src), str(dst), mtp_sync.SyncOptions(dry_run=True))
        self.assertEqual(rc, mtp_sync.EXIT_OK)
        self.assertFalse((dst / "a.txt").exists())
        self.assertFalse((src / "b.txt").exists())

    def test_cli_status_and_clean_and_multiple_incomplete_resume(self) -> None:
        s1 = self.root / "s1"
        d1 = self.root / "d1"
        write_bytes(s1 / "f.txt", b"hello")

        # Run push via CLI subprocess
        res = self.run_cli("push", str(s1), str(d1))
        self.assertEqual(res.returncode, 0, msg=res.stderr)
        self.assertEqual(read_bytes(d1 / "f.txt"), b"hello")

        # status shows 1 completed job
        st = self.run_cli("status")
        self.assertEqual(st.returncode, 0)
        self.assertIn("completed", st.stdout)
        self.assertIn("push", st.stdout)

        # status --json parses cleanly
        st_json = self.run_cli("status", "--json")
        self.assertEqual(st_json.returncode, 0)
        jobs = json.loads(st_json.stdout)
        self.assertEqual(len(jobs), 1)
        job_id = jobs[0]["job_id"]

        # Create 2 synthetic interrupted jobs and verify `resume` without ID lists them and exits non-zero
        for idx in (1, 2):
            self.store.save_job({
                "version": 1,
                "job_id": f"deadbeef000{idx}",
                "mode": "push",
                "src": str(s1),
                "dst": str(self.root / f"d_inc_{idx}"),
                "state": "interrupted",
                "created_at": mtp_sync.utc_now_iso(),
                "updated_at": mtp_sync.utc_now_iso(),
                "options": mtp_sync.SyncOptions().to_dict(),
                "total_files": 1,
                "done_files": 0,
                "total_bytes": 5,
                "done_bytes": 0,
                "completed": {},
                "in_progress": None,
                "last_error": "dropped",
            })

        res_ambig = self.run_cli("resume")
        self.assertNotEqual(res_ambig.returncode, 0)
        self.assertIn("deadbeef0001", res_ambig.stderr)
        self.assertIn("deadbeef0002", res_ambig.stderr)

        # clean (default): removes only completed job, leaves the 2 interrupted jobs
        c1 = self.run_cli("clean")
        self.assertEqual(c1.returncode, 0)
        remaining_ids = {j["job_id"] for j in self.store.list_jobs()}
        self.assertNotIn(job_id, remaining_ids)
        self.assertEqual(remaining_ids, {"deadbeef0001", "deadbeef0002"})

        # clean specific JOB_ID
        c2 = self.run_cli("clean", "deadbeef0001")
        self.assertEqual(c2.returncode, 0)
        self.assertEqual({j["job_id"] for j in self.store.list_jobs()}, {"deadbeef0002"})

        # clean --all
        c3 = self.run_cli("clean", "--all")
        self.assertEqual(c3.returncode, 0)
        self.assertEqual(self.store.list_jobs(), [])


if __name__ == "__main__":
    unittest.main(verbosity=2)
