"""Миграция секретов и Compose-конфигурация без сервисных dotenv-файлов."""
import contextlib
import importlib.util
import io
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("migrate_env", ROOT / "scripts/migrate_env.py")
migration = importlib.util.module_from_spec(spec)
spec.loader.exec_module(migration)


class MigrationTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        (self.root / ".env").write_text("AUTH_SMTP_PORT=2525\nINGESTWOKRER_DATABASE_URL='postgresql://legacy/db'\n")
        (self.root / ".env.example").write_text("AUTH_SECRET_KEY=CHANGE_ME\nAUTH_SMTP_PORT=587\nCHAT_LOG_LEVEL=INFO\n")
        (self.root / "docker-compose.yml").write_text(
            "services:\n  auth-svc:\n    environment:\n"
            "      SECRET_KEY: ${AUTH_SECRET_KEY:-CHANGE_ME}\n"
            "      SMTP_PORT: ${AUTH_SMTP_PORT:-587}\n"
            "      DATABASE_URL: ${AUTH_DATABASE_URL:-postgresql://root/db}\n"
            "  chat-svc:\n    environment:\n      LOG_LEVEL: ${CHAT_LOG_LEVEL:-INFO}\n")
        local = self.root / "services/auth-svc/.env"
        local.parent.mkdir(parents=True)
        local.write_text("SECRET_KEY='secret$with#characters'\nSMTP_PORT=465\nDATABASE_URL=postgresql://stale/db\nOLD_UNUSED=unused\n")
        self.local = local

    def migrate(self, apply):
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            migration.migrate(self.root, apply)
        self.assertNotIn("secret$with#characters", output.getvalue())
        return output.getvalue()

    def test_dry_run_leaves_files_unchanged(self):
        before = (self.root / ".env").read_bytes()
        self.migrate(False)
        self.assertEqual(before, (self.root / ".env").read_bytes())
        self.assertTrue(self.local.exists())
        self.assertFalse((self.root / "secrets").exists())

    def test_migration_keeps_secret_root_priority_backup_and_is_idempotent(self):
        before = self.local.read_bytes()
        self.migrate(True)
        result = migration.read_env(self.root / ".env")
        self.assertEqual(result["AUTH_SECRET_KEY"], "'secret$with#characters'")
        self.assertEqual(result["AUTH_SMTP_PORT"], "2525")
        self.assertEqual(result["CHAT_LOG_LEVEL"], "INFO")
        self.assertEqual(result["INGEST_DATABASE_URL"], "'postgresql://legacy/db'")
        self.assertNotIn("INGESTWOKRER_DATABASE_URL", result)
        self.assertNotIn("AUTH_DATABASE_URL", result)
        self.assertNotIn("OLD_UNUSED", result)
        self.assertFalse(self.local.exists())
        backups = list((self.root / "secrets/env-backups").iterdir())
        self.assertEqual(len(backups), 1)
        saved = backups[0] / "services/auth-svc/.env"
        self.assertEqual(saved.read_bytes(), before)
        self.assertEqual(saved.stat().st_mode & 0o777, 0o600)
        snapshot = (self.root / ".env").read_bytes()
        self.migrate(True)
        self.assertEqual((self.root / ".env").read_bytes(), snapshot)
        self.assertEqual(len(list((self.root / "secrets/env-backups").iterdir())), 1)

    def test_multiline_value_aborts_before_writes(self):
        self.local.write_text("SECRET_KEY='multi\nline'\n")
        before = (self.root / ".env").read_bytes()
        with self.assertRaises(ValueError):
            self.migrate(True)
        self.assertEqual((self.root / ".env").read_bytes(), before)
        self.assertTrue(self.local.exists())
        self.assertFalse((self.root / "secrets").exists())


@unittest.skipUnless(shutil.which("docker"), "Docker CLI required (Engine is not used)")
class ComposeConfigurationTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        shutil.copyfile(ROOT / ".env.example", self.root / ".env")
        for source in ROOT.glob("docker-compose*.yml"):
            shutil.copyfile(source, self.root / source.name)
        with (self.root / ".env").open("a") as output:
            output.write("\nAUTH_SECRET_KEY='test-jwt-secret$literal'\nCHAT_LOG_LEVEL=DEBUG\n"
                         "REDIS_AUTH_PASSWORD=test-auth-password\nREDIS_CHAT_PASSWORD=test-chat-password\n"
                         "REDIS_PROMETHEUS_PASSWORD=test-exporter-password\n")
        self.env = {k: os.environ[k] for k in ("PATH", "HOME", "SYSTEMROOT", "DOCKER_CONFIG") if k in os.environ}

    def config(self, overlays):
        args = ["docker", "compose", "--profile", "pki", "--profile", "observability"]
        for name in ["docker-compose.yml", *overlays]:
            args += ["-f", name]
        result = subprocess.run(args + ["config", "--format", "json"], cwd=self.root,
                                env=self.env, text=True, capture_output=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        return json.loads(result.stdout)

    def test_base_and_full_stack_need_only_root_env_and_scope_secrets(self):
        for overlays in ([], ["docker-compose.cpu.yml"],
                         ["docker-compose.pki.yml", "docker-compose.mtls.yml", "docker-compose.observability.yml",
                          "docker-compose.observability.mtls.yml", "docker-compose.observability.dbcert.yml",
                          "docker-compose.cpu.yml"]):
            with self.subTest(overlays=overlays):
                config = self.config(overlays)
                for name, service in config["services"].items():
                    self.assertNotIn("env_file", service)
                    if name != "auth-svc":
                        self.assertNotIn("SECRET_KEY", service.get("environment", {}))
                        self.assertNotIn("AUTH_SECRET_KEY", service.get("environment", {}))
                auth = config["services"]["auth-svc"]["environment"]
                # Compose config экранирует $ для повторного чтения сгенерированной конфигурации.
                self.assertEqual(auth["SECRET_KEY"].replace("$$", "$"), "test-jwt-secret$literal")
                self.assertEqual(config["services"]["chat-svc"]["environment"]["LOG_LEVEL"], "DEBUG")
                ingest = config["services"]["ingest-worker"]["environment"]["DATABASE_URL"]
                self.assertIn("ingest_user", ingest)
                self.assertEqual(config["services"]["db-svc"]["environment"]["POSTGRES_PORT"], "5432")

    def test_compose_defaults_are_documented_in_single_example(self):
        example = migration.read_env(ROOT / ".env.example")
        fields = migration.mappings((ROOT / "docker-compose.yml").read_text())
        for service, mapping in fields.items():
            for source, name in mapping.items():
                if source not in migration.MANAGED:
                    self.assertIn(name, example, f"{service}: undocumented {name}")


if __name__ == "__main__":
    unittest.main()
