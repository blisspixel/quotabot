"""Guard the repository's advisory-only dependency update policy."""

from __future__ import annotations

import re
import tomllib
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
DEPENDABOT = ROOT / ".github" / "dependabot.yml"
INTAKE = ROOT / ".github" / "workflows" / "dependency-advisory-intake.yml"
WORKFLOWS = ROOT / ".github" / "workflows"


_PUB_GET = re.compile(r"(?<![\w-])(?:dart|flutter)\s+pub\s+get\b")
_LOCKFILE_FLAG = re.compile(r"(?<!\S)--enforce-lockfile(?:\s|$)")
_SHELL_COMMAND_END = re.compile(r"\r?\n|&&|\|\||[;|]")
_SHELL_CONTINUATION = re.compile(r"(?:\\|`)\s*\r?\n\s*")


def _workflow_run_scripts(text: str) -> list[str]:
    """Extract inline and block-style workflow run scripts without PyYAML."""
    lines = text.splitlines()
    scripts: list[str] = []
    index = 0
    while index < len(lines):
        match = re.match(r"^(?P<indent>\s*)run:\s*(?P<value>.*)$", lines[index])
        if match is None:
            index += 1
            continue

        value = match.group("value").strip()
        if value not in {"|", "|-", "|+", ">", ">-", ">+"}:
            scripts.append(value)
            index += 1
            continue

        base_indent = len(match.group("indent"))
        block: list[str] = []
        index += 1
        while index < len(lines):
            line = lines[index]
            if line.strip() and len(line) - len(line.lstrip()) <= base_indent:
                break
            block.append(line)
            index += 1

        nonempty_indents = [
            len(line) - len(line.lstrip()) for line in block if line.strip()
        ]
        content_indent = min(nonempty_indents, default=base_indent + 1)
        content = [line[content_indent:] if line.strip() else "" for line in block]
        if value.startswith(">"):
            scripts.append(" ".join(part.strip() for part in content))
        else:
            scripts.append("\n".join(content))

    return scripts


def _assert_workflow_pub_gets_are_locked(text: str, source: str) -> None:
    violations: list[str] = []
    for script in _workflow_run_scripts(text):
        normalized = _SHELL_CONTINUATION.sub(" ", script)
        for match in _PUB_GET.finditer(normalized):
            invocation = _SHELL_COMMAND_END.split(normalized[match.start() :], 1)[0]
            invocation = re.sub(r"\s+#.*$", "", invocation).strip()
            if _LOCKFILE_FLAG.search(invocation) is None:
                violations.append(invocation)

    if violations:
        rendered = ", ".join(repr(violation) for violation in violations)
        raise AssertionError(
            f"{source} resolves pub dependencies without --enforce-lockfile: {rendered}"
        )


def _update_blocks(text: str) -> dict[tuple[str, str], str]:
    blocks: dict[tuple[str, str], str] = {}
    pattern = re.compile(
        r'^  - package-ecosystem: "(?P<ecosystem>[^"]+)"\n'
        r"(?P<body>.*?)(?=^  - package-ecosystem:|\Z)",
        re.MULTILINE | re.DOTALL,
    )
    for match in pattern.finditer(text):
        body = match.group("body")
        directory = re.search(r'^    directory: "([^"]+)"$', body, re.MULTILINE)
        if directory is None:
            raise AssertionError(f"{match.group('ecosystem')}: directory is missing")
        blocks[(match.group("ecosystem"), directory.group(1))] = body
    return blocks


def _job_blocks(text: str) -> dict[str, str]:
    _, jobs = text.split("\njobs:\n", maxsplit=1)
    pattern = re.compile(
        r"^  (?P<name>[a-zA-Z0-9_-]+):\n"
        r"(?P<body>.*?)(?=^  [a-zA-Z0-9_-]+:\n|\Z)",
        re.MULTILINE | re.DOTALL,
    )
    return {
        match.group("name"): match.group("body") for match in pattern.finditer(jobs)
    }


# Literal tokens only. An expression can evaluate true, and GitHub's default
# queue of single cancels the pending middle run. Checked 2026-11-16.
_CONCURRENCY_KEY = re.compile(r"^(?P<indent>[ \t]*)concurrency:[ \t]*(?P<rest>.*)$")
_CANCEL_ANY = re.compile(r"^[ \t]*cancel-in-progress[ \t]*:")
_CANCEL_OK = re.compile(r"^[ \t]*cancel-in-progress:[ \t]*false[ \t]*(?:#.*)?$")
_QUEUE_ANY = re.compile(r"^[ \t]*queue[ \t]*:")
_QUEUE_OK = re.compile(r"^[ \t]*queue:[ \t]*max[ \t]*(?:#.*)?$")
_ACTIONLINT_QUEUE_IGNORE = 'unexpected key "queue" for "concurrency" section'
_ACTIONLINT_MACOS_26_IGNORE = 'label "macos-26" is unknown'
_ACTIONLINT_UBUNTU_26_IGNORE = 'label "ubuntu-26\\.04" is unknown'
_ACTIONLINT_UBUNTU_26_ARM_IGNORE = 'label "ubuntu-26\\.04-arm" is unknown'


def _line_indent(line: str) -> int:
    return len(line) - len(line.lstrip(" \t"))


def concurrency_blocks(text: str) -> list[tuple[int, list[str]]]:
    """Return each concurrency block as a 1-based line and its body lines."""
    lines = text.splitlines()
    blocks: list[tuple[int, list[str]]] = []
    index = 0
    while index < len(lines):
        match = _CONCURRENCY_KEY.match(lines[index])
        if match is None:
            index += 1
            continue
        line_no = index + 1
        rest = match.group("rest").strip()
        if rest and not rest.startswith("#"):
            blocks.append((line_no, [rest]))
            index += 1
            continue
        base = len(match.group("indent"))
        body: list[str] = []
        index += 1
        while index < len(lines):
            line = lines[index]
            if line.strip() and _line_indent(line) <= base:
                break
            body.append(line)
            index += 1
        blocks.append((line_no, body))
    return blocks


def _content_lines(body: list[str]) -> list[str]:
    return [line for line in body if line.strip() and not line.strip().startswith("#")]


def concurrency_problems(text: str, source: str = "<workflow>") -> list[str]:
    """Problems when a workflow can cancel a run or drop a pending one."""
    problems: list[str] = []
    for line_no, line in enumerate(text.splitlines(), start=1):
        if _CANCEL_ANY.match(line) and _CANCEL_OK.match(line) is None:
            problems.append(
                f"{source}:{line_no}: cancel-in-progress must be the literal false"
            )
    for line_no, body in concurrency_blocks(text):
        content = _content_lines(body)
        where = f"{source}:{line_no}"
        cancel_any = [line for line in content if _CANCEL_ANY.match(line)]
        cancel_ok = [line for line in content if _CANCEL_OK.match(line)]
        queue_any = [line for line in content if _QUEUE_ANY.match(line)]
        queue_ok = [line for line in content if _QUEUE_OK.match(line)]
        if len(cancel_any) != 1 or len(cancel_ok) != 1:
            problems.append(f"{where}: cancel-in-progress must be the literal false")
        if len(queue_any) != 1 or len(queue_ok) != 1:
            problems.append(f"{where}: queue must be the literal max")
    return problems


def _checkout_blocks(text: str) -> list[str]:
    lines = text.splitlines()
    blocks: list[str] = []
    for index, line in enumerate(lines):
        if "uses: actions/checkout@" not in line:
            continue
        uses_indent = len(line) - len(line.lstrip())
        step_indent = uses_indent if line.lstrip().startswith("- ") else uses_indent - 2
        block = [line]
        for following in lines[index + 1 :]:
            following_indent = len(following) - len(following.lstrip())
            if following.strip() and following_indent <= step_indent:
                break
            block.append(following)
        blocks.append("\n".join(block))
    return blocks


class DependencyPolicyTest(unittest.TestCase):
    def test_automated_version_update_pull_requests_are_disabled(self) -> None:
        text = DEPENDABOT.read_text(encoding="utf-8")
        blocks = _update_blocks(text)
        expected = {
            ("github-actions", "/"),
            ("pub", "/collector"),
            ("pub", "/app"),
            ("npm", "/integrations/mcp_clients"),
            ("pip", "/integrations/litellm"),
        }

        self.assertEqual(expected, set(blocks))
        for identity, body in blocks.items():
            with self.subTest(update=identity):
                self.assertRegex(
                    body,
                    r'(?m)^    target-branch: "main"$',
                )
                self.assertRegex(
                    body,
                    r"(?m)^    open-pull-requests-limit: 0$",
                )
                self.assertRegex(
                    body,
                    r'(?m)^    rebase-strategy: "disabled"$',
                )
                self.assertRegex(
                    body,
                    r'(?m)^      prefix: "advisory\(deps\)"$',
                )
                self.assertRegex(
                    body,
                    r'(?m)^      - "dependencies"$',
                )
                self.assertRegex(
                    body,
                    r'(?m)^      - "advisory-only"$',
                )

    def test_agent_rules_reject_dependabot_branches(self) -> None:
        text = (ROOT / "AGENTS.md").read_text(encoding="utf-8")
        self.assertRegex(
            text,
            r"Never merge, amend, or reuse a\s+Dependabot branch",
        )
        claude = (ROOT / "CLAUDE.md").read_text(encoding="utf-8")
        self.assertEqual(claude, "@AGENTS.md\n")

    def test_intake_uses_trusted_second_stage(self) -> None:
        text = INTAKE.read_text(encoding="utf-8")
        self.assertIn("workflow_run:", text)
        self.assertIn("workflows: [CI]", text)
        self.assertIn("branches: ['dependabot/**']", text)
        self.assertIn("ref: main", text)
        self.assertIn("persist-credentials: false", text)
        self.assertNotIn("pull_request_target:", text)
        self.assertNotIn("workflow_run.head_sha", text)

    def test_dependabot_jobs_are_not_executed(self) -> None:
        workflows = (
            "ci.yml",
            "codeql.yml",
            "dependency-review.yml",
            "gitleaks.yml",
        )
        guard = "if: github.actor != 'dependabot[bot]'"
        for name in workflows:
            with self.subTest(workflow=name):
                text = (ROOT / ".github" / "workflows" / name).read_text(
                    encoding="utf-8"
                )
                blocks = _job_blocks(text)
                self.assertTrue(blocks)
                for job, body in blocks.items():
                    with self.subTest(workflow=name, job=job):
                        self.assertIn(guard, body)

        ci = (ROOT / ".github" / "workflows" / "ci.yml").read_text(encoding="utf-8")
        self.assertIn("tools.test_archive_dependabot_advisory", ci)

    def test_quality_workflows_run_on_stacked_pull_requests(self) -> None:
        workflows = (
            "ci.yml",
            "codeql.yml",
            "dependency-review.yml",
            "gitleaks.yml",
        )
        limiter = re.compile(r"(?m)^  pull_request:\n    branches: \[main\]$")
        for name in workflows:
            with self.subTest(workflow=name):
                text = (ROOT / ".github" / "workflows" / name).read_text(
                    encoding="utf-8"
                )
                self.assertRegex(text, r"(?m)^  pull_request:\s*$")
                self.assertIsNone(limiter.search(text))

    def test_litellm_resolver_uses_the_supported_python_line(self) -> None:
        metadata = tomllib.loads(
            (ROOT / "integrations" / "litellm" / "pyproject.toml").read_text(
                encoding="utf-8"
            )
        )
        self.assertEqual(">=3.11", metadata["project"]["requires-python"])

        runtime = (ROOT / "integrations" / "litellm" / ".python-version").read_text(
            encoding="utf-8"
        )
        self.assertRegex(runtime, r"^3\.15\.3\n?$")

        ci = (ROOT / ".github" / "workflows" / "ci.yml").read_text(encoding="utf-8")
        jobs = _job_blocks(ci)
        self.assertIn("python-version: '3.15.3'", jobs["static-quality"])
        self.assertIn("python-version: '3.15.3'", jobs["test"])
        self.assertIn("node-version: '26.13.1'", jobs["test"])
        self.assertIn(
            "uses: actions/setup-node@949feb2413d6458794dcd2491c4babbbce0c15c1"
            " # v7.1.0",
            jobs["test"],
        )
        self.assertIn("os: [ubuntu-26.04, macos-26, windows-latest]", jobs["test"])
        self.assertNotIn("python-version: ['3.11'", jobs["test"])
        litellm = jobs["litellm-python"]
        self.assertIn("runs-on: ubuntu-26.04", litellm)
        self.assertNotIn("macos", litellm)
        self.assertNotIn("windows", litellm)
        self.assertIn(
            "python-version: ['3.11', '3.12', '3.13', '3.14', '3.15.3']",
            litellm,
        )
        self.assertIn(
            "python -m unittest test_quotabot_router.py test_quotabot_proxy_integration.py",
            litellm,
        )
        self.assertNotIn("python-version: '3.13'", ci)
        self.assertNotIn("python-version: '3.14'", ci)
        self.assertNotIn("python-version: '3.15'", ci)

        requirements = (
            ROOT / "integrations" / "litellm" / "requirements.in"
        ).read_text(encoding="utf-8")
        self.assertIn("Python 3.15.3 is the default", requirements)
        self.assertIn("Python 3.11 through 3.15.3 are tested", requirements)
        self.assertIn(
            "litellm 1.115.0 declares Requires-Python >=3.10,<3.16",
            requirements,
        )

        lock = (ROOT / "integrations" / "litellm" / "requirements.txt").read_text(
            encoding="utf-8"
        )
        self.assertIn(
            "--universal --generate-hashes --python-version 3.11 --no-header",
            requirements,
        )
        self.assertNotIn("autogenerated by", lock)

    def test_litellm_direct_pins_match_hash_locked_dependencies(self) -> None:
        directory = ROOT / "integrations" / "litellm"
        requirements = (directory / "requirements.in").read_text(encoding="utf-8")
        lock = (directory / "requirements.txt").read_text(encoding="utf-8")
        declarations = [
            line
            for line in requirements.splitlines()
            if line and not line.startswith("#")
        ]
        self.assertTrue(declarations, "runtime dependencies must be declared")
        for declaration in declarations:
            with self.subTest(requirement=declaration):
                match = re.fullmatch(
                    r"([\w.-]+)(?:\[[\w,.-]+\])?==(\d+(?:\.\d+)*)"
                    r"(?: ; (?:python_full_version (?:<|>=) \"3\.\d+\""
                    r"|sys_platform != \"win32\"))?",
                    declaration,
                )
                self.assertIsNotNone(
                    match, "direct dependencies require exact stable pins"
                )
                assert match is not None
                package, version = match.groups()
                self.assertRegex(
                    lock,
                    rf"(?mi)^{re.escape(package)}=={re.escape(version)}"
                    r"(?: ; (?:python_full_version (?:<|>=) '3\.\d+'"
                    r"|sys_platform != 'win32'))? \\\n"
                    r"    --hash=sha256:[0-9a-f]{64}",
                )

    def test_ci_and_release_enforce_committed_pub_lockfiles(self) -> None:
        expected = {
            "ci.yml": (
                "dart pub get --enforce-lockfile",
                "flutter pub get --enforce-lockfile",
                "flutter analyze --no-pub",
                "flutter test --no-pub --coverage",
            ),
            "currency.yml": ("dart pub get --enforce-lockfile",),
            "release.yml": (
                "dart pub get --enforce-lockfile",
                "flutter pub get --enforce-lockfile",
            ),
        }
        for name, commands in expected.items():
            with self.subTest(workflow=name):
                text = (ROOT / ".github" / "workflows" / name).read_text(
                    encoding="utf-8"
                )
                for command in commands:
                    self.assertIn(command, text)
                _assert_workflow_pub_gets_are_locked(text, name)

        workflow_paths = sorted(WORKFLOWS.glob("*.yml")) + sorted(
            WORKFLOWS.glob("*.yaml")
        )
        for path in workflow_paths:
            with self.subTest(workflow=path.name, policy="all-workflows"):
                _assert_workflow_pub_gets_are_locked(
                    path.read_text(encoding="utf-8"),
                    path.name,
                )

    def test_every_checkout_discards_its_git_credential(self) -> None:
        workflow_paths = sorted(WORKFLOWS.glob("*.yml")) + sorted(
            WORKFLOWS.glob("*.yaml")
        )
        checkout_count = 0
        for path in workflow_paths:
            blocks = _checkout_blocks(path.read_text(encoding="utf-8"))
            checkout_count += len(blocks)
            for block in blocks:
                with self.subTest(workflow=path.name, checkout=block.splitlines()[0]):
                    self.assertIn("persist-credentials: false", block)
        self.assertGreater(checkout_count, 0)

    def test_pub_lockfile_scanner_covers_every_workflow_run_style(self) -> None:
        guarded = (
            "jobs:\n"
            "  inline:\n"
            "    run: dart pub get --enforce-lockfile\n"
            "  literal:\n"
            "    run: |\n"
            "      flutter pub get \\\n"
            "        --enforce-lockfile\n"
            "  powershell:\n"
            "    run: |\n"
            "      dart pub get `\n"
            "        --enforce-lockfile\n"
            "  folded:\n"
            "    run: >-\n"
            "      flutter pub get\n"
            "      --enforce-lockfile\n"
        )
        _assert_workflow_pub_gets_are_locked(guarded, "guarded.yml")

        unguarded = {
            "inline": "jobs:\n  test:\n    run: dart pub get\n",
            "literal": "jobs:\n  test:\n    run: |\n      flutter pub get\n",
            "continued": (
                "jobs:\n  test:\n    run: |\n      dart pub get \\\n        --offline\n"
            ),
            "folded": (
                "jobs:\n  test:\n    run: >\n      flutter pub get\n      --offline\n"
            ),
        }
        for style, workflow in unguarded.items():
            with (
                self.subTest(style=style),
                self.assertRaisesRegex(
                    AssertionError,
                    "without --enforce-lockfile",
                ),
            ):
                _assert_workflow_pub_gets_are_locked(workflow, f"{style}.yml")

    def test_source_setup_and_packaging_enforce_committed_lockfiles(self) -> None:
        expected = {
            "setup.ps1": (
                "& (Join-Path $scriptDir 'package-cli.ps1')",
                "-Arguments @('pub', 'get', '--enforce-lockfile')",
                "-Arguments @('build', 'windows', '--release', '--no-pub')",
            ),
            "setup.sh": (
                "dart pub get --enforce-lockfile",
                "flutter pub get --enforce-lockfile",
                "flutter build macos --release --no-pub",
                "flutter build linux --release --no-pub",
            ),
            "package-cli.ps1": ("dart pub get --enforce-lockfile",),
            "package-cli.sh": ("dart pub get --enforce-lockfile",),
            "package-windows.ps1": (
                "'pub', 'get', '--enforce-lockfile'",
                "'build', 'windows', '--release', '--no-pub'",
            ),
            "package-macos.sh": (
                "flutter pub get --enforce-lockfile",
                "flutter build macos --release --no-pub",
            ),
            "package-linux.sh": (
                "flutter pub get --enforce-lockfile",
                "flutter build linux --release --no-pub",
            ),
        }
        for name, commands in expected.items():
            with self.subTest(script=name):
                text = (ROOT / "tools" / name).read_text(encoding="utf-8")
                for command in commands:
                    self.assertIn(command, text)

    def test_ci_and_release_toolchains_are_reproducible(self) -> None:
        flutter_version = "3.50.0"
        flutter_commit = "ab2912035e160d9cad6306df307576da6128ebdb"
        flutter_workflows = (
            "ci.yml",
            "currency.yml",
            "install-smoke.yml",
            "release.yml",
        )
        for name in flutter_workflows:
            with self.subTest(workflow=name):
                text = (ROOT / ".github" / "workflows" / name).read_text(
                    encoding="utf-8"
                )
                self.assertIn("./tools/setup-flutter-ci.ps1", text)
                self.assertIn(f"-FlutterVersion '{flutter_version}'", text)
                self.assertIn(f"-ExpectedCommit '{flutter_commit}'", text)
                self.assertNotIn("subosito/flutter-action@", text)
                self.assertNotIn("channel: stable", text)

        flutter_setup = (ROOT / "tools" / "setup-flutter-ci.ps1").read_text(
            encoding="utf-8"
        )
        self.assertIn(f"[string]$FlutterVersion = '{flutter_version}'", flutter_setup)
        self.assertIn(f"[string]$ExpectedCommit = '{flutter_commit}'", flutter_setup)
        self.assertIn("https://github.com/flutter/flutter.git", flutter_setup)
        self.assertIn("rev-parse HEAD", flutter_setup)
        self.assertIn("if ($actualCommit -ne $ExpectedCommit)", flutter_setup)

        release = (ROOT / ".github" / "workflows" / "release.yml").read_text(
            encoding="utf-8"
        )
        self.assertIn("sdk: '3.14.0'", release)
        setup_python = (
            "uses: actions/setup-python@5fda3b95a4ea91299a34e894583c3862153e4b97"
            " # v7.0.0"
        )
        python_counts = {
            "release.yml": 19,
            "install-smoke.yml": 2,
            "macos-signing-rehearsal.yml": 2,
            "windows-signing-rehearsal.yml": 3,
        }
        for name, count in python_counts.items():
            with self.subTest(workflow=name):
                text = (ROOT / ".github" / "workflows" / name).read_text(
                    encoding="utf-8"
                )
                self.assertEqual(count, text.count(setup_python))
                self.assertEqual(count, text.count("python-version: '3.15.3'"))
                self.assertNotIn("python-version: '3.13'", text)
                self.assertNotIn("python-version: '3.14'", text)
                self.assertNotIn("python-version: '3.15'", text)
                self.assertNotIn("ece7cb06caefa5fff74198d8649806c4678c61a1", text)
                self.assertNotIn("pip-install:", text)

        ci = (ROOT / ".github" / "workflows" / "ci.yml").read_text(encoding="utf-8")
        self.assertEqual(3, ci.count(setup_python))
        self.assertEqual(2, ci.count("python-version: '3.15.3'"))
        self.assertNotIn("ece7cb06caefa5fff74198d8649806c4678c61a1", ci)
        self.assertNotIn("pip-install:", ci)
        self.assertIn("dart run coverage:format_coverage", ci)
        self.assertNotIn("dart pub global activate coverage", ci)
        self.assertNotIn("dart pub global run coverage:format_coverage", ci)

    def test_ci_enforces_python_and_workflow_lint(self) -> None:
        ci = (ROOT / ".github" / "workflows" / "ci.yml").read_text(encoding="utf-8")
        static_job = _job_blocks(ci)["static-quality"]
        self.assertIn(
            "astral-sh/ruff-action@278981a28ce3188b1e39527901f38254bf3aac89",
            static_job,
        )
        self.assertIn("version: '0.17.8'", static_job)
        self.assertIn("args: 'check --output-format=github'", static_job)
        self.assertIn("args: 'format --check'", static_job)
        self.assertIn("actionlint_1.7.7_linux_amd64.tar.gz", static_job)
        self.assertIn(
            "023070a287cd8cccd71515fedc843f1985bf96c436b7effaecce67290e7e0757",
            static_job,
        )
        self.assertIn("sha256sum --check --strict", static_job)
        self.assertNotIn("-ignore", static_job)
        self.assertNotIn("actionlint.yaml", static_job)

    def test_workflows_queue_pending_runs_without_cancelling(self) -> None:
        paths = sorted(WORKFLOWS.glob("*.yml")) + sorted(WORKFLOWS.glob("*.yaml"))
        self.assertGreaterEqual(len(paths), 7)
        counts: dict[str, int] = {}
        for path in paths:
            text = path.read_text(encoding="utf-8")
            problems = concurrency_problems(text, path.name)
            self.assertEqual([], problems, path.name)
            counts[path.name] = len(concurrency_blocks(text))
        self.assertEqual(
            {
                "currency.yml": 1,
                "dependency-advisory-intake.yml": 1,
                "install-smoke.yml": 1,
                "macos-signing-rehearsal.yml": 1,
                "release.yml": 1,
                "windows-signing-rehearsal.yml": 1,
            },
            {name: count for name, count in counts.items() if count},
        )
        self.assertEqual(0, counts["ci.yml"])
        self.assertNotIn(
            "codeql.yml", {name for name, count in counts.items() if count}
        )

    def test_concurrency_policy_rejects_cancellable_or_single_queues(self) -> None:
        samples = {
            "true": (
                "concurrency:\n  group: g\n  cancel-in-progress: true\n  queue: max\n"
            ),
            "expression": (
                "concurrency:\n"
                "  cancel-in-progress: ${{ github.ref == 'refs/heads/main' }}\n"
                "  queue: max\n"
            ),
            "quoted false": (
                'concurrency:\n  cancel-in-progress: "false"\n  queue: max\n'
            ),
            "missing queue": (
                "concurrency:\n  group: g\n  cancel-in-progress: false\n"
            ),
            "queue single": (
                "concurrency:\n  cancel-in-progress: false\n  queue: single\n"
            ),
            "one line": "concurrency: ci-${{ github.ref }}\n",
            "job level true": (
                "jobs:\n"
                "  test:\n"
                "    concurrency:\n"
                "      cancel-in-progress: true\n"
                "      queue: max\n"
            ),
            "duplicate cancel": (
                "concurrency:\n"
                "  cancel-in-progress: false\n"
                "  cancel-in-progress: true\n"
                "  queue: max\n"
            ),
        }
        for name, text in samples.items():
            with self.subTest(name=name):
                self.assertNotEqual([], concurrency_problems(text, name))

    def test_concurrency_policy_accepts_a_literal_queue(self) -> None:
        text = (
            "name: Example\n"
            "concurrency:\n"
            "  group: g # shared release\n"
            "  cancel-in-progress: false\n"
            "  queue: max\n"
            "jobs:\n"
            "  publish:\n"
            "    concurrency:\n"
            "      group: inner\n"
            "      cancel-in-progress: false # keep the running job\n"
            "      queue: max\n"
        )
        self.assertEqual([], concurrency_problems(text, "ok"))
        self.assertEqual([], concurrency_problems("name: CI\non: push\n", "plain"))

    def test_workflows_pin_hosted_ubuntu_26_04(self) -> None:
        workflow_dir = ROOT / ".github" / "workflows"
        paths = sorted(workflow_dir.glob("*.yml")) + sorted(workflow_dir.glob("*.yaml"))
        self.assertGreater(len(paths), 0)
        for path in paths:
            text = path.read_text(encoding="utf-8")
            with self.subTest(workflow=path.name):
                self.assertNotIn("ubuntu-latest", text)
                self.assertNotIn("ubuntu-24.04", text)
                self.assertNotIn("ubuntu-22.04", text)
                self.assertNotIn("ubuntu-20.04", text)

    def test_actionlint_ignores_are_the_queue_key_and_unknown_hosted_labels(
        self,
    ) -> None:
        config_path = ROOT / ".github" / "actionlint.yaml"
        config = config_path.read_text(encoding="utf-8")
        ignores = re.findall(r"(?m)^      - '([^']*)'$", config)
        one_block = [
            _ACTIONLINT_QUEUE_IGNORE,
            _ACTIONLINT_MACOS_26_IGNORE,
            _ACTIONLINT_UBUNTU_26_IGNORE,
            _ACTIONLINT_UBUNTU_26_ARM_IGNORE,
        ]
        expected = one_block + one_block
        self.assertEqual(expected, ignores)
        self.assertIn(".github/workflows/**/*.yml:", config)
        self.assertIn(".github/workflows/**/*.yaml:", config)
        queue = re.compile(_ACTIONLINT_QUEUE_IGNORE)
        self.assertIsNotNone(
            queue.search(
                'unexpected key "queue" for "concurrency" section. '
                'expected one of "cancel-in-progress", "group"'
            )
        )
        self.assertIsNone(
            queue.search('unexpected key "not-a-key" for "concurrency" section')
        )
        label = re.compile(_ACTIONLINT_MACOS_26_IGNORE)
        self.assertIsNotNone(
            label.search(
                'label "macos-26" is unknown. available labels are "ubuntu-latest"'
            )
        )
        self.assertIsNone(label.search('label "macos-15" is unknown'))
        self.assertIsNone(label.search('label "macos-26-intel" is unknown'))
        ubuntu = re.compile(_ACTIONLINT_UBUNTU_26_IGNORE)
        self.assertIsNotNone(
            ubuntu.search(
                'label "ubuntu-26.04" is unknown. available labels are "ubuntu-24.04"'
            )
        )
        self.assertIsNone(ubuntu.search('label "ubuntu-24.04" is unknown'))
        self.assertIsNone(ubuntu.search('label "ubuntu-26.04-arm" is unknown'))
        ubuntu_arm = re.compile(_ACTIONLINT_UBUNTU_26_ARM_IGNORE)
        self.assertIsNotNone(ubuntu_arm.search('label "ubuntu-26.04-arm" is unknown'))
        self.assertIsNone(ubuntu_arm.search('label "ubuntu-26.04" is unknown'))
        self.assertIsNone(ubuntu_arm.search('label "ubuntu-24.04-arm" is unknown'))
        self.assertNotIn(".*", config)
        self.assertNotIn("self-hosted-runner:", config)


if __name__ == "__main__":
    unittest.main()
