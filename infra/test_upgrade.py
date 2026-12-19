"""Offline tests. All AWS calls are replaced with a strict fixture."""
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch
import zipfile
import base64

import upgrade as u


class UpgradeTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        root = Path(folder.name)
        profile = root / "profile"
        profile.write_text(json.dumps({"installed":{"client_id":"test"}, "api":"pilot"}))
        package = root / "bootstrap.zip"
        with zipfile.ZipFile(package, "w") as archive:
            binary = zipfile.ZipInfo("bootstrap")
            binary.external_attr = 0o100755 << 16
            archive.writestr(binary, b"\x7fELF\x02\x01" + bytes(12) + b"\xb7\x00")
        self.new = u.checksum(package)
        self.backup = root / "previous"
        self.backup.write_bytes(b"previous release")
        self.old = u.checksum(self.backup)
        self.backup = self.backup.rename(root / (base64.b64decode(self.old).hex() + ".zip"))
        self.writes = []
        self.env = {"STENO_TABLE":"steno-pilot-mailbox", "STENO_API":"pilot", "STENO_CLIENT":"test"}
        self.healthy = True
        self.scoped = True
        self.ttl = "ENABLED"
        mocks = patch.multiple(u, PROFILE=profile, PACKAGE=package, BACKUPS=root, aws=self.aws)
        mocks.start()
        self.addCleanup(mocks.stop)
        output = patch("builtins.print")
        output.start()
        self.addCleanup(output.stop)

    def aws(self, service, op, *args):
        if (service, op) == ("dynamodb", "describe-time-to-live"):
            return {"TimeToLiveDescription":{"TimeToLiveStatus":self.ttl,"AttributeName":"expires"}}
        self.assertEqual(service, "lambda")
        revision = str(len(self.writes))
        if op == "get-function-configuration":
            return dict(Environment={"Variables": self.env}, Runtime="provided.al2023",
                        Architectures=["arm64"], State="Active", LastUpdateStatus="Successful",
                        CodeSha256=self.writes[-1] if self.writes else self.old, RevisionId=revision)
        if op == "update-function-code":
            self.assertEqual(args[args.index("--revision-id")+1],revision)
            path = args[args.index("--zip-file")+1]
            self.writes.append(u.checksum(Path(path.removeprefix("fileb://"))))
            return self.writes[-1]
        if op == "wait":
            self.assertEqual(args[0],"function-updated-v2")
            return None
        self.assertEqual(op,"invoke")
        self.assertEqual(json.loads(args[args.index("--payload")+1]), {"check":"workspace"})
        report = {"healthy":self.healthy, "documents":1, "retentionDays":30}
        if self.scoped:
            report["scopedSync"] = 1
        Path(args[-1]).write_text(json.dumps(report))
        return {"StatusCode":200}

    def test_preflight_apply_and_repeat(self):
        u.upgrade(False)
        self.assertFalse(self.writes)
        u.upgrade(True)
        u.upgrade(True)
        self.assertEqual(self.writes,[self.new])

    def test_concurrent_update_blocks_probe_and_restore(self):
        real = self.aws

        def race(service, op, *args):
            result = real(service, op, *args)
            if self.writes and op == "get-function-configuration":
                result["CodeSha256"] = "someone else's deployment"
            return result

        with patch.object(u, "aws", race), self.assertRaisesRegex(RuntimeError, "concurrent"):
            u.upgrade(True)
        self.assertEqual(self.writes, [self.new])

    def test_unhealthy_restores_previous(self):
        self.healthy = False
        with self.assertRaises(RuntimeError):
            u.upgrade(True)
        self.assertEqual(self.writes,[self.new,self.old])

    def test_missing_sync_capability_restores_previous(self):
        self.scoped = False
        with self.assertRaisesRegex(RuntimeError, "Unexpected workspace"):
            u.upgrade(True)
        self.assertEqual(self.writes,[self.new,self.old])

    def test_mismatches_stop_before_writes(self):
        self.env["STENO_API"] = "another"
        with self.assertRaisesRegex(RuntimeError,"workspace"):
            u.upgrade(True)
        self.env["STENO_API"] = "pilot"
        self.ttl = "DISABLED"
        with self.assertRaisesRegex(RuntimeError,"TTL"):
            u.upgrade(True)
        self.ttl = "ENABLED"
        self.backup.write_bytes(b"bad")
        with self.assertRaisesRegex(RuntimeError,"rollback"):
            u.upgrade(True)
        self.assertFalse(self.writes)


if __name__ == "__main__":
    unittest.main()
