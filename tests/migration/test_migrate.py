#!/usr/bin/env python3
"""
Tests for migrate-from-huly.sh that need no running Docker daemon (only the docker
compose CLI, for `docker compose config`). Each test builds an upstream Huly folder from
the pristine files in migration/huly-v0.7.426, changes it the way a user would, runs the
migration with --dry-run against a copy of this repository and checks the staged result.

Run: python3 -m unittest discover -s tests/migration -v
"""
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest

REPO = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
BASE = os.path.join(REPO, "migration", "huly-v0.7.426")
sys.path.insert(0, os.path.join(REPO, "migration"))
sys.path.insert(0, os.path.dirname(__file__))

import customize_huly  # noqa: E402
import huly_migrate  # noqa: E402

CONF = {
    "HOST_ADDRESS": "huly.example.com", "SECURE": "true", "HTTP_PORT": "8090", "HTTP_BIND": "127.0.0.1",
    "TITLE": "Huly", "DEFAULT_LANGUAGE": "en", "LAST_NAME_FIRST": "true", "CR_DATABASE": "defaultdb",
    "CR_USERNAME": "selfhost", "COCKROACH_SECRET": "cr-secret", "REDPANDA_ADMIN_USER": "superadmin",
    "REDPANDA_SECRET": "rp-secret", "HULY_SECRET": "huly-secret", "VOLUME_ELASTIC_PATH": "",
    "VOLUME_FILES_PATH": "", "VOLUME_CR_DATA_PATH": "", "VOLUME_CR_CERTS_PATH": "", "VOLUME_REDPANDA_PATH": "",
}


def tree_hash(path):
    h = hashlib.sha256()
    for root, dirs, files in os.walk(path):
        dirs[:] = sorted(d for d in dirs if d not in (".git", ".migration", "__pycache__"))
        for name in sorted(files):
            full = os.path.join(root, name)
            h.update(os.path.relpath(full, path).encode())
            if not os.path.islink(full):
                h.update(open(full, "rb").read())
    return h.hexdigest()


class MigrationFixture(unittest.TestCase):
    """An upstream Huly folder and a copy of this repository, in a temporary directory."""
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="migrate-test-")
        self.huly = os.path.join(self.tmp, "huly-selfhost")
        self.repo = os.path.join(self.tmp, "platform-selfhost")
        os.makedirs(self.huly)
        for f in ("compose.yml", ".huly.nginx"):
            shutil.copy(os.path.join(BASE, f), self.huly)
        template = open(os.path.join(BASE, ".template.huly.conf")).read()
        conf = re.sub(r"\$\{(\w+)\}", lambda m: CONF.get(m.group(1), ""), template)
        open(os.path.join(self.huly, "huly_v7.conf"), "w").write(conf)
        os.symlink("huly_v7.conf", os.path.join(self.huly, ".env"))
        for name, value in ((".huly.secret", "huly-secret"), (".cr.secret", "cr-secret"), (".rp.secret", "rp-secret")):
            open(os.path.join(self.huly, name), "w").write(value + "\n")
        shutil.copytree(REPO, self.repo, symlinks=True,
                        ignore=shutil.ignore_patterns(".git", ".migration", "__pycache__", "backups", "node_modules",
                                                      "huly_v7.conf", "custom.conf", "compose.override.yml", "*.secret"))

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def edit(self, name, old, new):
        path = os.path.join(self.huly, name)
        text = open(path).read()
        self.assertIn(old, text, f"fixture: {old!r} not in {name}")
        open(path, "w").write(text.replace(old, new, 1))

    def migrate(self, *args, expect=0):
        r = subprocess.run([os.path.join(self.repo, "migrate-from-huly.sh"), self.huly, "--dry-run", *args],
                           capture_output=True, text=True)
        self.output = r.stdout + r.stderr
        self.assertEqual(r.returncode, expect, self.output)
        return self.output

    def staged(self, name):
        path = os.path.join(self.repo, ".migration", "stage", name)
        return open(path).read() if os.path.exists(path) else None

    def plan(self):
        return open(os.path.join(self.repo, ".migration", "plan.md")).read()

    def effective_compose(self):
        """compose.yml + the staged override, as docker compose resolves them."""
        shutil.copy(os.path.join(self.repo, ".migration", "stage", "compose.override.yml"), self.repo)
        r = subprocess.run(["docker", "compose", "--project-directory", self.repo, "-p", "t",
                            "-f", os.path.join(self.repo, "compose.yml"),
                            "-f", os.path.join(self.repo, "compose.override.yml"),
                            "config", "--format", "json", "--no-interpolate"],
                           capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, r.stderr)
        cfg = json.loads(r.stdout)
        for svc in cfg["services"].values():
            svc["environment"] = huly_migrate.env_to_dict(svc.get("environment"))
        return cfg


class MigrationTest(MigrationFixture):

    def test_pristine_install_carries_values_only(self):
        self.migrate()
        self.assertIsNone(self.staged("compose.override.yml"))
        self.assertIsNone(self.staged(".huly.nginx"))
        self.assertIsNone(self.staged("custom.conf"))
        seed = self.staged("huly_v7.conf")
        self.assertIn("HOST_ADDRESS=huly.example.com", seed)
        self.assertIn("DOCKER_NAME=huly_v7", seed)
        self.assertIn("DB_TYPE=cockroach", seed)
        self.assertNotIn("TITLE=", seed, "upstream default title must not be carried")
        self.assertNotIn("HULY_VERSION", seed)
        self.assertEqual(self.staged(".cr.secret").strip(), "cr-secret")

    def test_dry_run_changes_nothing(self):
        customize_huly.main(self.huly)
        before = (tree_hash(self.huly), tree_hash(self.repo))
        self.migrate()
        self.assertEqual(before, (tree_hash(self.huly), tree_hash(self.repo)))

    def test_typical_customizations(self):
        customize_huly.main(self.huly)
        self.migrate()
        cfg = self.effective_compose()
        svc = cfg["services"]
        self.assertEqual(svc["mail"]["image"], "platformcollective/mail:${HULY_VERSION}")
        self.assertEqual(svc["mail"]["environment"]["SMTP_PASSWORD"], "${SMTP_PASSWORD}")
        self.assertEqual(svc["mailpit"]["image"], "axllent/mailpit:v1.21")
        env = svc["transactor"]["environment"]
        self.assertEqual(env.get("MIGRATION_TEST_FLAG"), "kept")
        # our own changes to transactor survive
        self.assertEqual(env.get("FRONT_URL"), "http${SECURE:+s}://${HOST_ADDRESS}")
        self.assertIn("mem_limit", svc["transactor"])
        self.assertIn("mailpit", svc["nginx"]["depends_on"])
        # changes identical to ours are not carried over
        override = self.staged("compose.override.yml")
        self.assertNotIn("redpanda", override)
        self.assertNotIn("minio:", override)
        self.assertNotIn("account:", override)
        self.assertNotIn("front:", override)
        for name, s in svc.items():
            self.assertFalse(s.get("image", "").startswith("hardcoreeng/"), name)
        custom = self.staged("custom.conf")
        self.assertIn("SMTP_PASSWORD=mailpit-accepts-anything", custom)
        self.assertIn("MAIL_DISPLAY_NAME='Acme Mail $team'", custom)
        self.assertEqual(self.staged("mailpit-extra.conf"), "carried-over-config\n")

        nginx = self.staged(".huly.nginx")
        self.assertIn("client_max_body_size 1G;", nginx)
        self.assertNotIn("client_max_body_size 100M;", nginx)
        self.assertIn("location /_mailpit/ {", nginx)
        self.assertIn("resolver 127.0.0.11", nginx, "our own nginx changes must survive")

    def test_install_from_before_upstream_switched_to_silo(self):
        # upstream v0.7.426 as released (e8c0350): minio/minio, changed later without a new version
        self.edit("compose.yml", 'image: "pgsty/silo"', 'image: "minio/minio"')
        self.migrate()
        self.assertIsNone(self.staged("compose.override.yml"))
        self.assertIn("`minio`: your `image` `minio/minio` is what upstream had", self.plan())
        self.assertNotIn("Check before migrating", self.plan())

    def test_install_from_before_silo_with_customizations(self):
        self.edit("compose.yml", 'image: "pgsty/silo"', 'image: "minio/minio"')
        customize_huly.main(self.huly)
        # a real conflict elsewhere: --on-conflict=theirs must not bring minio/minio back
        self.edit("compose.yml", "      - FRONT_URL=http://localhost:8087\n", "      - FRONT_URL=https://huly.example.com\n")
        self.migrate("--on-conflict=theirs")
        svc = self.effective_compose()["services"]
        self.assertTrue(svc["minio"]["image"].startswith("pgsty/silo:"), svc["minio"]["image"])
        self.assertEqual(svc["minio"]["healthcheck"]["test"], ["CMD", "silo", "healthcheck", "ready"])

    def test_uncommented_location_uses_our_version(self):
        text = open(os.path.join(self.huly, ".huly.nginx")).read()
        start = text.index("    #location /_love {")
        end = text.index("#}", start) + 2
        block = re.sub(r"(?m)^(\s*)#", r"\1", text[start:end])
        open(os.path.join(self.huly, ".huly.nginx"), "w").write(text[:start] + block + text[end:])
        self.migrate()
        nginx = self.staged(".huly.nginx")
        m = re.search(r"\n    location /_love \{(.*?)\n    \}", nginx, re.S)
        self.assertIsNotNone(m, nginx)
        self.assertIn("set $upstream http://love:8096;", m.group(1))
        self.assertNotRegex(m.group(1), r"\n\s*#")
        self.assertIn("#location /_aibot {", nginx, "other commented blocks stay commented")

    def test_conflict_stops_by_default(self):
        self.edit("compose.yml", "      - FRONT_URL=http://localhost:8087\n", "      - FRONT_URL=https://huly.example.com\n")
        self.migrate(expect=1)
        self.assertIn("FRONT_URL", self.plan().split("## Conflicts")[1])

    def test_conflict_theirs_and_ours(self):
        self.edit("compose.yml", "      - FRONT_URL=http://localhost:8087\n", "      - FRONT_URL=https://huly.example.com\n")
        self.migrate("--on-conflict=theirs")
        env = self.effective_compose()["services"]["transactor"]["environment"]
        self.assertEqual(env["FRONT_URL"], "https://huly.example.com")
        self.migrate("--on-conflict=ours")
        self.assertIsNone(self.staged("compose.override.yml"))

    def test_removed_env_and_service(self):
        self.edit("compose.yml", "      - LAST_NAME_FIRST=${LAST_NAME_FIRST:-true}\n", "")
        text = open(os.path.join(self.huly, "compose.yml")).read()
        start, end = text.index("  rekoni:\n"), text.index("  transactor:\n")
        open(os.path.join(self.huly, "compose.yml"), "w").write(text[:start] + text[end:])
        self.migrate()
        svc = self.effective_compose()["services"]
        self.assertNotIn("LAST_NAME_FIRST", svc["transactor"]["environment"])
        self.assertIn("SERVER_SECRET", svc["transactor"]["environment"])
        self.assertEqual(svc["rekoni"].get("profiles"), ["disabled"])

    def test_pinned_and_renamed_images(self):
        self.edit("compose.yml", "  # hulypulse:\n",
                  "  hulypulse:\n    image: hardcoreeng/service_hulypulse:${HULY_PULSE_VERSION:-0.1.29}\n"
                  "    restart: unless-stopped\n  # hulypulse_old:\n")
        self.edit("compose.yml", "hardcoreeng/front:${HULY_VERSION}", "hardcoreeng/front:v0.7.426")
        self.migrate()
        svc = self.effective_compose()["services"]
        self.assertEqual(svc["hulypulse"]["image"], "platformcollective/hulypulse:${HULY_VERSION}")
        self.assertEqual(svc["front"]["image"], "platformcollective/front:${HULY_VERSION}")

    def test_unknown_upstream_image_is_refused(self):
        self.edit("compose.yml", "  rekoni:\n", "  mystery:\n    image: hardcoreeng/mystery:${HULY_VERSION}\n  rekoni:\n")
        self.migrate(expect=1)
        self.assertIn("hardcoreeng/mystery", self.plan().split("## Cannot migrate")[1])

    def test_relative_paths(self):
        self.edit("huly_v7.conf", "VOLUME_FILES_PATH=", "VOLUME_FILES_PATH=./data/files")
        os.makedirs(os.path.join(self.huly, "data", "files"))
        open(os.path.join(self.huly, "extra.yaml"), "w").write("x: 1\n")
        self.edit("compose.yml", "  rekoni:\n",
                  "  sidecar:\n    image: alpine:3\n    volumes:\n      - ./extra.yaml:/extra.yaml:ro\n"
                  "      - ./data:/data\n  rekoni:\n")
        self.migrate()
        self.assertIn(f"VOLUME_FILES_PATH={self.huly}/data/files", self.staged("huly_v7.conf"))
        self.assertEqual(self.staged("extra.yaml"), "x: 1\n")
        vols = {v["target"]: v["source"] for v in self.effective_compose()["services"]["sidecar"]["volumes"]}
        self.assertEqual(vols["/data"], os.path.join(self.huly, "data"))
        self.assertTrue(vols["/extra.yaml"].endswith("extra.yaml"))

    def test_custom_docker_name_and_title(self):
        self.edit("huly_v7.conf", "DOCKER_NAME=huly_v7", "DOCKER_NAME=acme")
        self.edit("huly_v7.conf", "TITLE=Huly", "TITLE=Acme Tracker")
        self.migrate()
        seed = self.staged("huly_v7.conf")
        self.assertIn("DOCKER_NAME=acme", seed)
        self.assertIn("TITLE='Acme Tracker'", seed)

    def test_secret_in_config_wins_over_file(self):
        self.edit("huly_v7.conf", "CR_USER_PASSWORD=cr-secret", "CR_USER_PASSWORD=edited-by-hand")
        self.migrate()
        self.assertEqual(self.staged(".cr.secret").strip(), "edited-by-hand")

    def test_v6_install_is_refused(self):
        os.remove(os.path.join(self.huly, ".env"))
        os.rename(os.path.join(self.huly, "huly_v7.conf"), os.path.join(self.huly, "huly.conf"))
        self.migrate(expect=1)
        self.assertIn("v0.6", self.output)

    def test_custom_conf_is_quoted_for_bash_and_compose(self):
        with open(os.path.join(self.huly, "huly_v7.conf"), "a") as f:
            f.write("SPACED=hello world\nDOLLAR=a$b\nLITERAL='x$y'\nSUBST=$(touch pwned)\n")
        self.migrate()
        custom_path = os.path.join(self.repo, ".migration", "stage", "custom.conf")
        # setup.sh sources it
        r = subprocess.run(["bash", "-c", f'set -e; source "{custom_path}"; printf "%s|%s|%s|%s" '
                            '"$SPACED" "$DOLLAR" "$LITERAL" "$SUBST"'],
                           capture_output=True, text=True, cwd=self.tmp)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(r.stdout, "hello world|a$b|x$y|$(touch pwned)")
        self.assertFalse(os.path.exists(os.path.join(self.tmp, "pwned")))
        # Compose reads it as an env file
        compose = os.path.join(self.tmp, "c.yml")
        open(compose, "w").write("services:\n  x:\n    image: alpine\n    environment:\n"
                                 "      - SPACED=${SPACED}\n      - DOLLAR=${DOLLAR}\n      - LITERAL=${LITERAL}\n")
        r = subprocess.run(["docker", "compose", "-f", compose, "--env-file", custom_path, "-p", "q",
                            "config", "--format", "json"], capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, r.stderr)
        env = huly_migrate.env_to_dict(json.loads(r.stdout)["services"]["x"]["environment"])
        # `config` writes a literal '$' as '$$' so its output stays literal too
        values = tuple(env[k].replace("$$", "$") for k in ("SPACED", "DOLLAR", "LITERAL"))
        self.assertEqual(values, ("hello world", "a$b", "x$y"))
        checks = self.plan().split("## Check before migrating")[1].split("\n## ")[0]
        self.assertIn("`DOLLAR`", checks)
        self.assertNotIn("`LITERAL`", checks, "a single-quoted value was literal already")

    def test_repeatable_nginx_directives(self):
        self.edit(".huly.nginx", "location /_rekoni {",
                  "location /_rekoni {\n        proxy_hide_header X-One;\n        proxy_hide_header X-Two;")
        self.migrate()
        nginx = self.staged(".huly.nginx")
        self.assertIn("proxy_hide_header X-One;", nginx)
        self.assertIn("proxy_hide_header X-Two;", nginx)

    def test_own_image_is_flagged(self):
        self.edit("compose.yml", "hardcoreeng/front:${HULY_VERSION}", "myreg/front:patched")
        self.migrate()
        checks = self.plan().split("## Check before migrating")[1].split("\n## ")[0]
        self.assertIn("myreg/front:patched", checks)
        self.assertEqual(self.effective_compose()["services"]["front"]["image"], "myreg/front:patched")

    def test_project_name_missing(self):
        self.edit("huly_v7.conf", "DOCKER_NAME=huly_v7\n", "")
        self.migrate(expect=1)
        self.assertIn("--project=NAME", self.output)
        self.migrate("--project=old_huly")
        self.assertIn("DOCKER_NAME=old_huly", self.staged("huly_v7.conf"))
        self.assertIn("project `old_huly` is kept", self.plan())

    def test_other_source_version_is_flagged(self):
        self.edit("huly_v7.conf", "HULY_VERSION=v0.7.426", "HULY_VERSION=v0.7.353")
        self.migrate()
        checks = self.plan().split("## Check before migrating")[1].split("\n## ")[0]
        self.assertIn("v0.7.353", checks)

    def test_pristine_has_nothing_to_check(self):
        self.migrate()
        self.assertNotIn("## Check before migrating", self.plan())

    def test_env_file_build_and_variable_paths(self):
        open(os.path.join(self.huly, "sidecar.env"), "w").write("A=1\n")
        self.edit("compose.yml", "  rekoni:\n",
                  "  sidecar:\n    build: ./sidecar\n    env_file: ./sidecar.env\n    volumes:\n"
                  "      - ${SIDECAR_DATA:-./sidecar-data}:/data\n  rekoni:\n")
        self.migrate()
        self.assertEqual(self.staged("sidecar.env"), "A=1\n")
        svc = self.effective_compose()["services"]["sidecar"]
        self.assertEqual(svc["build"]["context"], os.path.join(self.huly, "sidecar"))
        checks = self.plan().split("## Check before migrating")[1].split("\n## ")[0]
        self.assertIn("SIDECAR_DATA", checks)
        self.assertIn("built from", checks)


MUTATING_COMPOSE = {"up", "down", "start", "stop", "restart", "run", "pull", "create", "rm", "exec", "kill"}
MUTATING_DOCKER = {"run", "start", "stop", "restart", "rm", "create", "kill", "exec"}

DOCKER_SHIM = """#!/usr/bin/env bash
# Records every docker call; fakes the ones that need a daemon with images (compose run =
# nginx -t, compose pull) and passes the rest to the real docker CLI.
printf '%s\\n' "$*" >> "$DOCKER_LOG"
[ "$1" = pull ] && exit 0
if [[ " $* " == *" compose "* ]]; then
    case " $* " in *" run "*|*" pull "*) exit 0 ;; esac
    if [ -n "${FAKE_STACK:-}" ]; then
        # a running stack, for the start and verify steps
        case " $* " in
            *" up "*) exit 0 ;;
            *" ps -aq "*) echo cid; exit 0 ;;
            *" logs workspace"*) printf '%s\\n' "${FAKE_WORKSPACE_LOG:-}"; exit 0 ;;
            *" exec -T cockroach "*) printf 'count\\tcount\\n%s\\n' "$FAKE_SQL"; exit 0 ;;
        esac
    fi
fi
if [ -n "${FAKE_STACK:-}" ] && [ "$1" = inspect ]; then
    case "$*" in
        *State.Status*) echo running ;;
        *Health*) echo healthy ;;
        *ExitCode*) echo 0 ;;
        *) echo unless-stopped ;;
    esac
    exit 0
fi
exec REAL_DOCKER "$@"
"""


class RetryPaths(MigrationFixture):
    """Reruns after an interrupted or failed attempt: what a rerun may and may not do.
    docker is replaced by a shim that records every call (see DOCKER_SHIM)."""

    def setUp(self):
        super().setUp()
        self.bin = os.path.join(self.tmp, "bin")
        os.makedirs(self.bin)
        shim = os.path.join(self.bin, "docker")
        open(shim, "w").write(DOCKER_SHIM.replace("REAL_DOCKER", shutil.which("docker")))
        os.chmod(shim, 0o755)
        curl = os.path.join(self.bin, "curl")  # healthcheck.sh probes the front page
        open(curl, "w").write("#!/bin/sh\nprintf 200\n")
        os.chmod(curl, 0o755)
        self.log = os.path.join(self.tmp, "docker.log")
        self.state = os.path.join(self.repo, ".migration-state")

    def run_script(self, *args, expect, **env):
        e = dict(os.environ, PATH=f"{self.bin}:{os.environ['PATH']}", DOCKER_LOG=self.log, **env)
        r = subprocess.run([os.path.join(self.repo, "migrate-from-huly.sh"), self.huly, *args],
                           capture_output=True, text=True, env=e)
        self.output = r.stdout + r.stderr
        self.assertEqual(r.returncode, expect, self.output)

    def docker_calls(self):
        return open(self.log).read().splitlines() if os.path.exists(self.log) else []

    def mutating_calls(self):
        bad = []
        for line in self.docker_calls():
            words = line.split()
            if "compose" in words:
                if MUTATING_COMPOSE & set(words[words.index("compose") + 1:]):
                    bad.append(line)
            elif words and words[0] in MUTATING_DOCKER:
                bad.append(line)
        return bad

    def write_state(self, phase):
        huly = os.path.realpath(self.huly)
        open(self.state, "w").write(f"HULY_DIR={huly}\nPROJECT=huly_v7\nPHASE={phase}\n")
        return open(self.state).read()

    def phase(self):
        return re.search(r"^PHASE=(.*)$", open(self.state).read(), re.M).group(1)

    def test_dry_run_refused_after_switch(self):
        for phase in ("stopped", "started"):
            before = self.write_state(phase)
            self.run_script("--dry-run", expect=1)
            self.assertIn("nothing to dry-run", self.output)
            self.assertEqual(open(self.state).read(), before, phase)
            self.assertEqual(self.mutating_calls(), [], phase)
            self.assertFalse(os.path.exists(os.path.join(self.repo, ".migration")), phase)

    def test_dry_run_before_switch_changes_nothing(self):
        for phase in ("preparing", "prepared"):
            before = self.write_state(phase)
            self.run_script("--dry-run", expect=0)
            self.assertEqual(open(self.state).read(), before, phase)
            self.assertEqual(self.mutating_calls(), [], phase)

    def test_retry_after_failed_pull(self):
        open(os.path.join(self.huly, "nginx.conf"), "w").write(
            open(os.path.join(self.repo, ".template.nginx.conf")).read())
        customize_huly.main(self.huly)
        pristine_nginx = open(os.path.join(self.repo, ".huly.nginx")).read()
        self.run_script("--yes", expect=1, MIGRATE_TEST_FAIL_PULL="1")
        merged_nginx = open(os.path.join(self.repo, ".huly.nginx")).read()
        self.assertNotEqual(merged_nginx, pristine_nginx)
        self.assertEqual(self.phase(), "preparing")
        self.assertTrue(os.path.exists(os.path.join(self.repo, "huly_v7.conf")))
        self.assertEqual(self.mutating_calls(), [], "nothing may run before the pull succeeds")

        # the same source, but another project, is refused
        self.run_script("--yes", "--project=someone_else", expect=1)
        self.assertIn("--project=huly_v7", self.output)
        self.assertEqual(self.phase(), "preparing")

        # a plain rerun redoes the preparation and gets to the end of it
        self.run_script("--yes", expect=1, MIGRATE_TEST_INTERRUPT_AFTER="prepared")
        self.assertIn("MIGRATE_TEST_INTERRUPT_AFTER=prepared", self.output)
        self.assertEqual(self.phase(), "prepared")
        self.assertTrue(os.path.exists(os.path.join(self.repo, "migration-report.md")))
        self.assertIn("compose.override.yml", open(os.path.join(self.repo, ".migration-files")).read())
        # what the first attempt carried over is carried over again, not lost
        self.assertIn("migration-test-marker", open(os.path.join(self.repo, "nginx.conf")).read())
        self.assertEqual(open(os.path.join(self.repo, "mailpit-extra.conf")).read(), "carried-over-config\n")
        self.assertEqual(open(os.path.join(self.repo, ".huly.nginx")).read(), merged_nginx,
                         "the retry must merge against the original .huly.nginx, not the merged one")
        self.assertEqual(open(os.path.join(self.repo, ".migration-orig", ".huly.nginx")).read(), pristine_nginx)
        compose = [l for l in self.mutating_calls() if " compose " in f" {l} "]
        self.assertTrue(all(re.search(r"\b(run|pull)\b", l) for l in compose), compose)

    def test_not_enough_space_for_the_backup(self):
        self.run_script("--yes", expect=1, MIGRATE_TEST_FREE_KB="-1")
        self.assertIn("Not enough free space for the backup", self.output)
        self.assertEqual(self.phase(), "preparing", "nothing switched: a rerun redoes the preparation")
        self.assertFalse([l for l in self.docker_calls() if re.search(r"\b(stop|down)\b", l)], self.docker_calls())

    # ------------------------------------------------------------- verify step
    WORKSPACE_LOG = ("Starting workspace service in region: DEFAULT for operation: all "
                     "for version: 0.7.427 with brandings: {}")

    def started(self):
        """A migration that got as far as `started`, then is run again (resume)."""
        self.run_script("--yes", expect=1, MIGRATE_TEST_INTERRUPT_AFTER="prepared")
        text = open(self.state).read().replace("PHASE=prepared", "PHASE=started")
        open(self.state, "w").write(text)

    def verify(self, expect, log="", sql="1\t0"):
        self.run_script("--yes", "--wait=0", expect=expect,
                        FAKE_STACK="1", FAKE_WORKSPACE_LOG=log, FAKE_SQL=sql)

    def test_ready_when_workspaces_match_the_target_model(self):
        self.started()
        self.verify(0, log=self.WORKSPACE_LOG)
        self.assertEqual(self.phase(), "done")
        self.assertIn("MODEL_VERSION=0.7.427", open(self.state).read())

    def test_model_version_is_remembered(self):
        self.started()
        self.verify(1, log=self.WORKSPACE_LOG, sql="1\t1")   # seen, but not ready yet
        self.assertEqual(self.phase(), "started")
        self.verify(0, log="")                                # logs gone: the state has it
        self.assertEqual(self.phase(), "done")

    def test_unknown_target_model_keeps_started(self):
        # every workspace is active and off the Huly version, but without the target model
        # version nothing says they reached it
        self.started()
        self.verify(1, log="", sql="1\t0")
        self.assertEqual(self.phase(), "started")
        self.assertNotIn("MODEL_VERSION", open(self.state).read())
        report = open(os.path.join(self.repo, "migration-report.md")).read()
        self.assertIn("target model version is unknown", report)
        self.assertIn("docker compose restart workspace", report)
        # and a rerun checks again instead of exiting as already done
        self.verify(0, log=self.WORKSPACE_LOG)
        self.assertEqual(self.phase(), "done")

    def test_unhealthy_services_keep_started(self):
        self.started()
        open(os.path.join(self.bin, "curl"), "w").write("#!/bin/sh\nprintf 502\n")
        self.verify(1, log=self.WORKSPACE_LOG)
        self.assertEqual(self.phase(), "started")
        self.assertIn("not healthy", open(os.path.join(self.repo, "migration-report.md")).read())

    def test_existing_install_is_still_refused(self):
        open(os.path.join(self.repo, "huly_v7.conf"), "w").write("HULY_VERSION=s0.7.432\n")
        self.run_script("--yes", expect=1)
        self.assertIn("already has an install", self.output)

    def test_other_source_is_refused(self):
        open(self.state, "w").write("HULY_DIR=/somewhere/else\nPROJECT=huly_v7\nPHASE=preparing\n")
        self.run_script("--dry-run", expect=1)
        self.assertIn("/somewhere/else", self.output)


class NginxRoundTrip(unittest.TestCase):
    """Without changes, parse + render must give back the same config (whitespace aside),
    or every migrated install would get a reshuffled .huly.nginx."""

    @staticmethod
    def norm(text):
        return [re.sub(r"^#\s*", "#", line.strip()) for line in text.splitlines() if line.strip().strip("#").strip()]

    def test_roundtrip(self):
        for path in (os.path.join(REPO, ".huly.nginx"), os.path.join(BASE, ".huly.nginx")):
            text = open(path).read()
            rendered = "\n".join(huly_migrate.render_nginx(huly_migrate.parse_nginx(text)))
            self.assertEqual(self.norm(rendered), self.norm(text), path)


if __name__ == "__main__":
    unittest.main()
