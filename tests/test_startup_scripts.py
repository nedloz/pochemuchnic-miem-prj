"""Изолированные проверки запуска: без Docker Engine и настоящего sudo.

python3 -m unittest discover -s tests -p test_startup_scripts.py -v
"""
import importlib.util
import json
import os
from pathlib import Path
import socket
import shutil
import subprocess
import stat
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("startup_state", ROOT / "scripts/startup_state.py")
state = importlib.util.module_from_spec(spec)
spec.loader.exec_module(state)


class ReadinessTests(unittest.TestCase):
    def test_json_array_and_json_lines(self):
        rows = [{"Service": "api", "State": "running", "Health": "healthy"},
                {"Service": "minio-init", "State": "exited", "ExitCode": 0}]
        for text in (json.dumps(rows), "\n".join(map(json.dumps, rows))):
            self.assertTrue(state.ready(text, {"api", "minio-init"}))

    def test_missing_service_is_not_ready(self):
        self.assertFalse(state.ready('[{"Service":"api","State":"running"}]', {"api", "db"}))

    def test_backend_exit_zero_is_not_success(self):
        self.assertFalse(state.ready('[{"Service":"api","State":"exited","ExitCode":0}]', {"api"}))

    def test_unhealthy_starting_and_failed_init(self):
        for health in ("starting", "unhealthy"):
            self.assertFalse(state.ready(json.dumps([{"Service": "api", "State": "running", "Health": health}]), {"api"}))
        for code in (1, "1", None):
            self.assertFalse(state.ready(json.dumps([{"Service": "minio-init", "State": "exited", "ExitCode": code}]), {"minio-init"}))

    def test_empty_and_unrelated_containers(self):
        self.assertFalse(state.ready("[]", {"api"}))
        self.assertTrue(state.ready('[{"Service":"api","State":"running"},{"Service":"old","State":"exited"}]', {"api"}))


class DockerTransportTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.directory = Path(self.temp.name)
        self.socket = socket.socket(socket.AF_UNIX)
        socket_path = self.directory / "docker.sock"
        try:
            self.socket.bind(str(socket_path))
        except PermissionError:
            # Некоторые sandbox запрещают bind даже для Unix-сокетов.
            socket_path = Path("/var/run/docker.sock")
            if not socket_path.exists() or not stat.S_ISSOCK(socket_path.stat().st_mode):
                self.skipTest("Unix sockets unavailable in this sandbox")
        self.addCleanup(self.socket.close)
        self.env = dict(os.environ, PATH=str(self.directory) + os.pathsep + os.environ["PATH"],
                        SUDO_USER="", DOCKER_HOST="unix://" + str(socket_path),
                        DOCKER_CONTEXT="test-context", DOCKER_CONFIG=str(self.directory / "user-config"),
                        COMPOSE_PROFILES="pki", TRANSPORT_LOG=str(self.directory / "log"))
        self.write("docker", '''#!/bin/bash
printf 'docker:%s:context=%s:profiles=%s\\n' "$*" "${DOCKER_CONTEXT:-}" "${COMPOSE_PROFILES:-}" >> "$TRANSPORT_LOG"
if [[ ${1:-} == --config ]]; then shift 2; fi
if [[ ${1:-} == info ]]; then
    [[ ${MOCK_DIRECT:-} == 1 || ${MOCK_SUDO:-} == 1 ]]
else
    printf '%s\\n' "$@"
fi
''')
        self.write("sudo", '''#!/bin/bash
printf 'sudo:%s\\n' "$*" >> "$TRANSPORT_LOG"
[[ ${1:-} == -v ]] && exit 0
[[ ${1:-} == -n ]] && shift
[[ ${1:-} == -v ]] && exit 0
export MOCK_SUDO=1
exec "$@"
''')

    def write(self, name, contents):
        target = self.directory / name
        target.write_text(contents)
        target.chmod(0o755)

    def run_wrapper(self):
        return subprocess.run(["bash", str(ROOT / "scripts/docker.sh"), "compose", "version"],
                              env=self.env, text=True, capture_output=True)

    def test_direct_access_never_uses_sudo(self):
        self.env["MOCK_DIRECT"] = "1"
        result = self.run_wrapper()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("sudo:", (self.directory / "log").read_text())

    def test_sudo_keeps_user_context_config_and_compose_environment(self):
        result = self.run_wrapper()
        self.assertEqual(result.returncode, 0, result.stderr)
        log = (self.directory / "log").read_text()
        self.assertIn("sudo:-v", log)
        self.assertIn("--config " + self.env["DOCKER_CONFIG"], log)
        self.assertIn("context=test-context:profiles=pki", log)
        self.assertIn("compose\nversion", result.stdout)

    def test_empty_profile_override_is_preserved(self):
        self.env["COMPOSE_PROFILES"] = ""
        result = self.run_wrapper()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("COMPOSE_PROFILES= ", (self.directory / "log").read_text())

    def test_remote_engine_failure_does_not_use_sudo(self):
        self.env["DOCKER_HOST"] = "tcp://example.invalid:2376"
        result = self.run_wrapper()
        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn("sudo:", (self.directory / "log").read_text())

    def test_sudo_failure_stops_before_operation(self):
        self.write("sudo", "#!/bin/bash\nexit 1\n")
        result = self.run_wrapper()
        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn("docker:compose", (self.directory / "log").read_text())

    def test_help_and_invalid_arguments_do_not_call_docker(self):
        for argument, code in (("--help", 0), ("--invalid", 1)):
            result = subprocess.run(["bash", str(ROOT / "scripts/up.sh"), argument],
                                    env=self.env, text=True, capture_output=True)
            self.assertEqual(result.returncode, code, result.stderr)
        self.assertFalse((self.directory / "log").exists())


class StartupIntegrationTests(unittest.TestCase):
    def test_cpu_pki_enables_renewers_and_preserves_overlay(self):
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            project = directory / "project"
            shutil.copytree(ROOT / "scripts", project / "scripts")
            for name in ("gen_user_context_keys.py", "gen_redis_acl.py", "gen_minio_credentials.py", "migrate_env.py"):
                (project / "scripts" / name).write_text("pass\n")
            for service in ("embedding-svc", "auth-svc", "library-svc", "chat-svc", "graph-rag-svc", "ingest-worker", "db-svc"):
                target = project / "services" / service
                target.mkdir(parents=True)
                (target / "Dockerfile").touch()
            (project / ".env").write_text("TEST=1\n")
            (project / "pki").mkdir()
            (project / "pki/root_ca.crt").write_text("mock root\n")
            bindir = directory / "bin"
            bindir.mkdir()
            docker = bindir / "docker"
            docker.write_text('''#!/usr/bin/env python3
import json, os, sys
args = sys.argv[1:]
with open(os.environ["STARTUP_LOG"], "a") as log:
    log.write(json.dumps(args) + "\\n")
if args == ["info"] or args == ["compose", "version"]:
    sys.exit(0)
if "config" in args:
    if "--environment" in args:
        print("COMPOSE_FILE=docker-compose.yml:docker-compose.pki.yml")
    elif "--services" in args:
        print("postgres\\nstep-ca\\npostgres-certs\\nminio-init")
    elif "--format" in args:
        cfg = {"services": {"postgres": {"command": ["ssl_cert_file=/pki/tls.crt"]}}, "volumes": {}}
        # Compose excludes inactive pki services and their volumes.
        if "--profile" in args:
            cfg["volumes"]["step_ca_data"] = {"name": "custom_step_ca_data"}
        print(json.dumps(cfg))
elif "ps" in args and "--format" in args:
    print(json.dumps([{ "Service": s, "State": "running" } for s in ("postgres", "step-ca", "postgres-certs")] +
                     [{"Service": "minio-init", "State": "exited", "ExitCode": 0}]))
''')
            docker.chmod(0o755)
            env = dict(os.environ, PATH=str(bindir) + os.pathsep + os.environ["PATH"],
                       SUDO_USER="", STARTUP_LOG=str(directory / "log"))
            result = subprocess.run(["bash", str(project / "scripts/up.sh"), "--cpu"],
                                    env=env, text=True, capture_output=True, timeout=10)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            calls = [json.loads(line) for line in (directory / "log").read_text().splitlines()]
            builds = [args for args in calls if "--build" in args]
            self.assertEqual(len(builds), 1)
            self.assertIn("--profile", builds[0])
            self.assertIn("pki", builds[0])
            self.assertIn("docker-compose.cpu.yml", builds[0])
            self.assertFalse((project / "services/auth-svc/.env").exists())


if __name__ == "__main__":
    unittest.main()
