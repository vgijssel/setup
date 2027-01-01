"""Run the repository's pinned linters and formatters.

Moon tasks call this through `bin/lint`. Each project inherits one `lint_<tool>` task per tool
from `.moon/tasks/tasks.yml`, and the root project lints the files that belong to no project.
The selection of files, the path exclusions, and the "report only new findings" behaviour for
prose live here so that every project gets the same rules.
"""

import argparse
import fcntl
import hashlib
import json
import os
import re
import subprocess
import sys
import tomllib
from dataclasses import dataclass, field
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
# The pinned tools come from this checkout unless LINT_TOOLS_ROOT points elsewhere; the tests
# lint a scratch repository with the real checkout's tools.
TOOLS_ROOT = Path(os.environ.get("LINT_TOOLS_ROOT", ROOT))
BIN = TOOLS_ROOT / "bin"
CONFIG = tomllib.loads((ROOT / "libs/lint/config.toml").read_text())
BATCH = 400
FINDING = re.compile(r"^(?P<path>.+?):(?P<line>\d+):(?P<column>\d+):(?P<rest>.*)$")


def tool_path(name):
    return str(BIN / name)


def pnpm_tool(project, binary):
    """Return the deployed binary of a pnpm tool project, building it outside moon."""
    path = (
        TOOLS_ROOT
        / "third_party/javascript/tools"
        / project
        / "dist/node_modules/.bin"
        / binary
    )
    if not path.exists():
        if os.environ.get("MOON_TARGET"):
            sys.exit(
                f"{path} is missing: the task needs a dependency on {project}:build"
            )
        subprocess.run(
            [tool_path("moon"), "run", "--quiet", "--log", "error", f"{project}:build"],
            cwd=TOOLS_ROOT,
            check=True,
        )
    return str(path)


def python_tool(*arguments):
    return [
        tool_path("uv"),
        "run",
        "--quiet",
        "--frozen",
        "--project",
        str(TOOLS_ROOT / "third_party/python-lint"),
        *arguments,
    ]


def shebang(path):
    try:
        with path.open("rb") as handle:
            first = handle.readline(200)
    except OSError:
        return ""
    if not first.startswith(b"#!"):
        return ""
    words = first[2:].decode(errors="replace").split()
    if words and words[0].endswith("/env"):
        words = [word for word in words[1:] if not word.startswith("-")]
    return Path(words[0]).name if words else ""


def is_python(path):
    return path.suffix in (".py", ".pyi") or (
        not path.suffix and shebang(ROOT / path).startswith("python")
    )


def is_shell(path):
    if path.suffix in (".sh", ".bash", ".ksh"):
        return True
    return not path.suffix and shebang(ROOT / path) in ("sh", "bash", "dash", "ksh")


BAZEL_NAMES = {
    "BUILD",
    "BUILD.bazel",
    "WORKSPACE",
    "WORKSPACE.bazel",
    "WORKSPACE.bzlmod",
}
PRETTIER_SUFFIXES = {
    ".cjs",
    ".css",
    ".cts",
    ".gql",
    ".graphql",
    ".htm",
    ".html",
    ".js",
    ".json",
    ".jsx",
    ".less",
    ".markdown",
    ".md",
    ".mjs",
    ".mts",
    ".scss",
    ".ts",
    ".tsx",
    ".yaml",
    ".yml",
}
PROSE_COMMENTS = (
    re.compile(r"^(apps|libs)/.*\.(yaml|yml)$"),
    re.compile(r"^(apps|libs)/.*/templates/.*\.(tpl|txt)$"),
)


@dataclass
class Tool:
    match: object
    check: object
    fix: object = None
    new_findings_only: bool = False
    exclude: list = field(default_factory=list)


def check_vale(files):
    sync_vale_styles()
    markup = [path for path in files if path.suffix in (".md", ".markdown", ".py")]
    comments = [path for path in files if path not in markup]
    output = []
    if markup:
        output += run_collect(
            [
                tool_path("vale"),
                "--no-global",
                f"--output={ROOT / 'libs/prose-lint/line.tmpl'}",
            ],
            markup,
            success=(0, 1),
        )
    if comments:
        output += run_collect(
            python_tool("python", str(ROOT / "libs/prose-lint/comments.py")),
            comments,
            success=(0, 1),
        )
    return output


TOOLS = {
    "actionlint": Tool(
        match=lambda path: re.fullmatch(
            r"\.github/workflows/[^/]+\.ya?ml", path.as_posix()
        ),
        check=lambda: [tool_path("actionlint")],
    ),
    "black": Tool(
        match=is_python,
        check=lambda: [tool_path("black"), "--check"],
        fix=lambda: [tool_path("black"), "--quiet"],
    ),
    "buildifier": Tool(
        match=lambda path: path.name in BAZEL_NAMES
        or path.name == "MODULE.bazel"
        or path.suffix == ".bzl",
        check=lambda: [tool_path("buildifier"), "-mode=check"],
        fix=lambda: [tool_path("buildifier"), "-mode=fix"],
    ),
    "isort": Tool(
        match=is_python,
        check=lambda: [
            tool_path("isort"),
            "--check-only",
            "--settings-path",
            str(ROOT),
        ],
        fix=lambda: [tool_path("isort"), "--quiet", "--settings-path", str(ROOT)],
    ),
    "prettier": Tool(
        match=lambda path: path.suffix in PRETTIER_SUFFIXES,
        check=lambda: [
            pnpm_tool("prettier", "prettier"),
            "--check",
            "--ignore-unknown",
            "--log-level=warn",
        ],
        fix=lambda: [
            pnpm_tool("prettier", "prettier"),
            "--write",
            "--ignore-unknown",
            "--log-level=warn",
        ],
    ),
    "renovate": Tool(
        match=lambda path: path.as_posix()
        in (
            "renovate.json",
            "renovate.json5",
            ".github/renovate.json",
            ".renovaterc.json",
        ),
        check=lambda: [
            pnpm_tool("renovate", "renovate-config-validator"),
            "--strict",
            "--no-global",
        ],
    ),
    "ruff": Tool(
        match=is_python,
        check=lambda: [tool_path("ruff"), "check", "--quiet", "--force-exclude"],
    ),
    "shellcheck": Tool(match=is_shell, check=lambda: [tool_path("shellcheck")]),
    "taplo": Tool(
        match=lambda path: path.suffix == ".toml",
        check=lambda: [tool_path("taplo"), "format", "--check"],
        fix=lambda: [tool_path("taplo"), "format"],
    ),
    "vale": Tool(
        match=lambda path: path.suffix in (".md", ".markdown", ".py")
        or any(pattern.match(path.as_posix()) for pattern in PROSE_COMMENTS),
        check=check_vale,
        new_findings_only=True,
    ),
    "yamllint": Tool(
        match=lambda path: path.suffix in (".yaml", ".yml"),
        check=lambda: [
            tool_path("yamllint"),
            "--strict",
            "--format=parsable",
            f"--config-file={ROOT / '.yamllint.yaml'}",
        ],
    ),
}
FIX_ORDER = ["isort", "black", "buildifier", "taplo", "prettier"]


def glob_regex(pattern):
    """Translate a gitignore-style glob into a regular expression over repository paths."""
    parts = []
    index = 0
    while index < len(pattern):
        if pattern.startswith("**/", index):
            parts.append("(?:.*/)?")
            index += 3
        elif pattern.startswith("**", index):
            parts.append(".*")
            index += 2
        elif pattern[index] == "*":
            parts.append("[^/]*")
            index += 1
        elif pattern[index] == "?":
            parts.append("[^/]")
            index += 1
        else:
            parts.append(re.escape(pattern[index]))
            index += 1
    return re.compile("".join(parts) + "(?:/.*)?$")


GLOBAL_EXCLUDE = [glob_regex(pattern) for pattern in CONFIG.get("exclude", [])]
for name, settings in CONFIG.get("tools", {}).items():
    TOOLS[name].exclude = [
        glob_regex(pattern) for pattern in settings.get("exclude", [])
    ]


def excluded(tool, path):
    text = path.as_posix()
    return any(pattern.match(text) for pattern in GLOBAL_EXCLUDE + tool.exclude)


def git(*arguments, check=True):
    return subprocess.run(
        ["git", *arguments], cwd=ROOT, capture_output=True, text=True, check=check
    ).stdout


def listed_files(paths):
    """Return tracked and untracked, non-ignored regular files beneath the given paths."""
    output = git(
        "ls-files", "-z", "--cached", "--others", "--exclude-standard", "--", *paths
    )
    files = []
    for name in sorted(set(filter(None, output.split("\0")))):
        path = ROOT / name
        if path.is_file() and not path.is_symlink():
            files.append(Path(name))
    return files


def project_sources():
    """Return every moon project's source directory, read from moon's own workspace graph."""
    graph = ROOT / ".moon/cache/states/workspaceGraph.json"
    try:
        nodes = json.loads(graph.read_text())["project_graph"]["nodes"]
        return [node["source"] for node in nodes]
    except (OSError, KeyError, TypeError, ValueError):
        output = subprocess.run(
            [tool_path("moon"), "query", "projects", "--json"],
            cwd=ROOT,
            capture_output=True,
            text=True,
            check=True,
        ).stdout
        return [project["source"] for project in json.loads(output)["projects"]]


def owned_by_project(files, source):
    """Drop the files that a project nested inside `source` owns and lints itself."""
    prefix = "" if source in (".", "") else source.rstrip("/") + "/"
    nested = tuple(
        other.rstrip("/") + "/"
        for other in project_sources()
        if other not in (".", "") and other.startswith(prefix) and other != source
    )
    return [path for path in files if not path.as_posix().startswith(nested)]


def select_files(arguments):
    if arguments.staged:
        names = git("diff", "--cached", "--name-only", "-z", "--diff-filter=ACMR")
        files = [Path(name) for name in filter(None, names.split("\0"))]
        return [path for path in files if (ROOT / path).is_file()]
    if arguments.paths:
        paths = [
            os.path.relpath(Path(path).resolve(), ROOT) for path in arguments.paths
        ]
        return listed_files(paths)
    scope = os.path.relpath(Path.cwd().resolve(), ROOT)
    files = listed_files([scope])
    # Inside a moon task, lint only what this project owns: a nested project has its own task.
    source = os.environ.get("MOON_PROJECT_SOURCE")
    if source is not None:
        files = owned_by_project(files, source)
    return files


def files_for(tool, files):
    return [path for path in files if not excluded(tool, path) and tool.match(path)]


def tool_environment():
    environment = dict(os.environ)
    environment["PATH"] = f"{BIN}{os.pathsep}{environment.get('PATH', '')}"
    environment["VALE_CONFIG_PATH"] = str(ROOT / ".vale.ini")
    environment.setdefault("UV_PYTHON_PREFERENCE", "only-managed")
    environment.setdefault("RUST_LOG", "warn")
    return environment


def batches(files):
    for start in range(0, len(files), BATCH):
        yield [path.as_posix() for path in files[start : start + BATCH]]


def run_stream(command, files):
    status = 0
    for batch in batches(files):
        result = subprocess.run(command + batch, cwd=ROOT, env=tool_environment())
        status = status or result.returncode
    return status


def run_collect(command, files, success):
    lines = []
    for batch in batches(files):
        result = subprocess.run(
            command + batch,
            cwd=ROOT,
            env=tool_environment(),
            capture_output=True,
            text=True,
        )
        if result.returncode not in success:
            sys.stderr.write(result.stderr)
            sys.stdout.write(result.stdout)
            sys.exit(result.returncode or 1)
        lines += result.stdout.splitlines()
    return lines


def sync_vale_styles():
    """Download the Vale packages named in .vale.ini once per change of that list."""
    packages = re.findall(r"(?m)^Packages\s*=.*$", (ROOT / ".vale.ini").read_text())
    digest = hashlib.sha256("\n".join(packages).encode()).hexdigest()
    styles = ROOT / ".vale/styles"
    marker = styles / ".synced"
    styles.mkdir(parents=True, exist_ok=True)
    with (styles / ".sync.lock").open("w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        if marker.exists() and marker.read_text() == digest:
            return
        subprocess.run(
            [tool_path("vale"), "--no-global", "sync"],
            cwd=ROOT,
            env=tool_environment(),
            check=True,
            stdout=subprocess.DEVNULL,
        )
        marker.write_text(digest)


def merge_base():
    """Return the commit that the current change is measured against, or None."""
    override = os.environ.get("LINT_BASE")
    if override:
        return git("rev-parse", "--verify", f"{override}^{{commit}}").strip()
    for reference in ("origin/main", "main"):
        base = git("merge-base", "HEAD", reference, check=False).strip()
        if base:
            return base
    return None


def changed_lines(files):
    """Map each file to the set of lines it adds against the base, or None for a new file."""
    base = merge_base()
    names = [path.as_posix() for path in files]
    if base is None:
        return dict.fromkeys(names)
    changed = {name: set() for name in names}
    untracked = git("ls-files", "-z", "--others", "--exclude-standard", "--", *names)
    for name in filter(None, untracked.split("\0")):
        changed[name] = None
    added = set(
        filter(
            None,
            git(
                "diff", "-z", "--name-only", "--diff-filter=A", base, "--", *names
            ).split("\0"),
        )
    )
    for name in added:
        changed[name] = None
    diff = git("diff", "-U0", "--no-color", "--no-ext-diff", base, "--", *names)
    current = None
    for line in diff.splitlines():
        if line.startswith("+++ "):
            current = line[6:] if line.startswith("+++ b/") else None
        elif (
            line.startswith("@@")
            and current in changed
            and changed[current] is not None
        ):
            match = re.search(r"\+(\d+)(?:,(\d+))?", line)
            start, count = int(match.group(1)), int(match.group(2) or 1)
            changed[current].update(range(start, start + count))
    return changed


def report_new(findings, files, show_all):
    changed = None if show_all else changed_lines(files)
    new = existing = 0
    for finding in findings:
        match = FINDING.match(finding)
        if match is None:
            print(finding)
            new += 1
            continue
        lines = None if changed is None else changed.get(match["path"], None)
        if changed is None or lines is None or int(match["line"]) in lines:
            print(finding)
            new += 1
        else:
            existing += 1
    print(
        f"{new} new issue{'' if new == 1 else 's'}, "
        f"{existing} existing issue{'' if existing == 1 else 's'} hidden",
        file=sys.stderr,
    )
    return 1 if new else 0


def check(arguments):
    tool = TOOLS[arguments.tool]
    files = files_for(tool, select_files(arguments))
    if not files:
        return 0
    if tool.new_findings_only:
        show_all = arguments.all_lines or os.environ.get("LINT_ALL") == "1"
        return report_new(tool.check(files), files, show_all)
    return run_stream(tool.check(), files)


def fingerprint(files):
    return {path: (ROOT / path).read_bytes() for path in files}


def fix(arguments):
    files = select_files(arguments)
    before = fingerprint(files)
    # Files whose working copy already differs from the index cannot be restaged safely.
    partial = set(git("diff", "--name-only", "-z").split("\0")) - {""}
    status = 0
    for name in FIX_ORDER:
        tool = TOOLS[name]
        selected = files_for(tool, files)
        if selected:
            status = run_stream(tool.fix(), selected) or status
    if arguments.staged:
        changed = [path for path in files if (ROOT / path).read_bytes() != before[path]]
        restage = [
            path.as_posix() for path in changed if path.as_posix() not in partial
        ]
        if restage:
            git("add", "--", *restage)
        blocked = [path for path in changed if path.as_posix() in partial]
        for path in blocked:
            print(
                f"{path}: formatted, but also has unstaged changes; stage it again",
                file=sys.stderr,
            )
        status = status or (1 if blocked else 0)
    return status


def parse(argv):
    parser = argparse.ArgumentParser(
        prog="bin/lint", description=__doc__.splitlines()[0]
    )
    commands = parser.add_subparsers(dest="command", required=True)
    for name, help_text in (
        ("check", "report findings of one tool"),
        ("fix", "apply formatters"),
    ):
        command = commands.add_parser(name, help=help_text)
        if name == "check":
            command.add_argument("tool", choices=sorted(TOOLS))
            command.add_argument(
                "--all-lines",
                action="store_true",
                help="report existing prose findings too (also LINT_ALL=1)",
            )
        else:
            command.add_argument(
                "--staged", action="store_true", help="only staged files"
            )
        command.add_argument(
            "paths", nargs="*", help="files or directories (default: cwd)"
        )
    commands.add_parser("tools", help="list the tool names")
    arguments = parser.parse_args(argv)
    if arguments.command != "check":
        arguments.all_lines = False
    if arguments.command != "fix":
        arguments.staged = False
    return arguments


def main(argv=None):
    arguments = parse(argv if argv is not None else sys.argv[1:])
    if arguments.command == "tools":
        print("\n".join(sorted(TOOLS)))
        return 0
    if arguments.command == "check":
        return check(arguments)
    return fix(arguments)


if __name__ == "__main__":
    sys.exit(main())
