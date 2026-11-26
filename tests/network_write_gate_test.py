"""Exercise the actual admission script against an owned, Unix-only Redis."""

import os
from pathlib import Path
import re
import subprocess
import tempfile
import time
import unittest


EXCLUSION = "irc:holder:maintenance:write-exclusion"
WRITERS = "irc:holder:maintenance:writers"
GATE_SOURCE = (Path(__file__).resolve().parents[1] / "source/ircfiber/network_write_gate.d").read_text(encoding="utf-8")


def gate_constant(name):
    return int(re.search(rf"^enum {name} = ([0-9]+);$", GATE_SOURCE, re.MULTILINE)[1])


STANDARD_LIMIT = gate_constant("NETWORK_WRITER_LIMIT")
LIFECYCLE_LIMIT = STANDARD_LIMIT + gate_constant("NETWORK_CONNECTION_RESERVE")


class NetworkAdmissionTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        directory = tempfile.TemporaryDirectory(prefix="writer-gate-", dir=os.environ.get("JCODE_SCRATCH_DIR"))
        cls.addClassCleanup(directory.cleanup)
        cls.socket = str(Path(directory.name) / "redis.sock")
        process = subprocess.Popen(
            ["redis-server", "--port", "0", "--unixsocket", cls.socket, "--unixsocketperm", "700",
             "--save", "", "--appendonly", "no", "--dir", directory.name, "--loglevel", "warning"],
            stdout=subprocess.DEVNULL,
        )

        def stop():
            if process.poll() is None:
                process.terminate()
                try:
                    process.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait(timeout=5)

        cls.addClassCleanup(stop)
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline and process.poll() is None:
            if Path(cls.socket).is_socket() and cls.redis("PING") == "PONG":
                break
            time.sleep(0.03)
        else:
            raise RuntimeError("fixture Redis did not become ready")
        cls.script = GATE_SOURCE.split('enum NETWORK_WRITER_BEGIN_SCRIPT = q"LUA\n', 1)[1].split('\nLUA";', 1)[0]

    @classmethod
    def redis(cls, *args):
        return subprocess.check_output(
            ["redis-cli", "-s", cls.socket, "--raw", *args], text=True, timeout=5,
        ).strip()

    def setUp(self):
        self.redis("DEL", EXCLUSION, WRITERS)

    def seed(self, count):
        tokens = {f"unresolved-{i:03d}" for i in range(count)}
        self.assertEqual(self.redis("SADD", WRITERS, *sorted(tokens)), str(count))
        return tokens

    def admit(self, token, ceiling=None):
        bounds = [] if ceiling is None else [str(ceiling), str(STANDARD_LIMIT)]
        return self.redis("EVAL", self.script, "2", EXCLUSION, WRITERS, token, *bounds)

    def members(self):
        return set(self.redis("SMEMBERS", WRITERS).splitlines())

    def test_standard_write_can_enter_with_old_roster_still_present(self):
        old = self.seed(256)
        self.assertEqual(self.admit("standard", STANDARD_LIMIT), "admitted")
        self.assertEqual(self.members(), old | {"standard"})
        self.assertEqual(self.redis("TTL", WRITERS), "-1")

    def test_last_standard_slot_is_512(self):
        old = self.seed(511)
        self.assertEqual(self.admit("last", STANDARD_LIMIT), "admitted")
        self.assertEqual(self.admit("overflow", STANDARD_LIMIT), "saturated")
        self.assertEqual(self.members(), old | {"last"})

    def test_explicit_lifecycle_under_standard_limit_does_not_borrow(self):
        old = self.seed(STANDARD_LIMIT - 1)
        self.assertEqual(self.admit("disconnect", LIFECYCLE_LIMIT), "admitted")
        self.assertEqual(self.members(), old | {"disconnect"})

    def test_lifecycle_write_admitted_without_removing_old_records(self):
        old = self.seed(STANDARD_LIMIT)
        self.assertEqual(self.admit("disconnect", LIFECYCLE_LIMIT), "reserved")
        self.assertEqual(self.members(), old | {"disconnect"})
        self.assertEqual(self.redis("TTL", WRITERS), "-1")
        self.assertEqual(self.admit("disconnect", LIFECYCLE_LIMIT), "collision")

    def test_lifecycle_limit_is_bounded(self):
        old = self.seed(527)
        self.assertEqual(self.admit("last", LIFECYCLE_LIMIT), "reserved")
        self.assertEqual(self.admit("overflow", LIFECYCLE_LIMIT), "saturated")
        self.assertEqual(self.members(), old | {"last"})

    def test_existing_exclusion_wins_even_with_reserved_space(self):
        old = self.seed(STANDARD_LIMIT)
        self.redis("SET", EXCLUSION, "fixture-only")
        self.assertEqual(self.admit("routine", STANDARD_LIMIT), "maintenance")
        self.assertEqual(self.admit("disconnect", LIFECYCLE_LIMIT), "maintenance")
        self.assertEqual(self.members(), old)

    def test_missing_bound_cannot_admit(self):
        self.assertEqual(self.admit("unclassified"), "invalid")
        self.assertEqual(self.members(), set())


if __name__ == "__main__":
    unittest.main(verbosity=2)
