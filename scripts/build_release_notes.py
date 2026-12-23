#!/usr/bin/env python3
"""Build the release notes for one Ghostype release.

The release job calls this before generating the appcast. It collects everything that landed since the
version bump the job pushed after the previous release, and writes the same list twice: as an HTML
fragment for the appcast's <description> element, so Sparkle's update dialog shows plain release notes
instead of rendering the GitHub release page in a web view, and as Markdown for the GitHub release.

Every pull request or direct push is listed by the "Release-note:" lines in its commit messages, which
say in plain words what changed for the user. Without such lines it is listed by its title.

Why its own file: turning git history into safe HTML (escaping, CDATA safety,
empty-range fallback) is a pure text transformation. Keeping it out of the
workflow YAML and out of generate_appcast.py (which stays a dumb template
renderer with explicit inputs) makes both easier to test and reason about.
"""

from __future__ import annotations

import argparse
import html
import re
import subprocess
import sys

# A note may wrap over several lines. It ends at a blank line, the next note, or a "Co-Authored-By:" line.
RELEASE_NOTE = re.compile(
    r"^Release-note:[ \t]*(\S.*?)(?=\n\s*\n|\n(?:Release-note|[\w-]+-by):|\Z)",
    re.DOTALL | re.IGNORECASE | re.MULTILINE,
)


def run_git(*args: str) -> str:
    process = subprocess.run(
        ["git", *args],
        check=False,
        capture_output=True,
        text=True,
    )
    if process.returncode != 0:
        raise SystemExit(f"git {' '.join(args)} failed:\n{process.stderr.strip()}")
    return process.stdout


def title(commit: str) -> str:
    """The pull request's title when GitHub merged one, otherwise the commit's own subject."""
    subject, *body = run_git("log", "-1", "--format=%s%n%b", commit).strip().splitlines()
    if subject.startswith("Merge pull request"):
        return next((line.strip() for line in body if line.strip()), subject)
    return subject


def changes_since_last_release() -> list[str]:
    """What this release ships on top of the previous one, oldest first."""
    last_bump = run_git("log", "-1", "--format=%H", r"--grep=^Bump version to .* \[skip ci\]$").strip()
    changes: list[str] = []
    for commit in run_git("log", "--first-parent", "--reverse", "--format=%H", f"{last_bump}..HEAD").split():
        messages = run_git("log", "--reverse", "--format=%B%n", f"{commit}^..{commit}")
        notes = [" ".join(note.split()) for note in RELEASE_NOTE.findall(messages)]
        name = title(commit)
        if notes:
            changes += notes
        elif "[skip ci]" not in name:  # Those do not change the app, so users need not hear of them.
            changes.append(name)
    return changes or ["Internal maintenance and build improvements."]


def render_html(version: str, changes: list[str]) -> str:
    """Minimal HTML fragment. Sparkle renders it in the update dialog's notes pane."""
    items = "\n".join(f"<li>{html.escape(change, quote=False)}</li>" for change in changes)
    fragment = f"<h3>What\u2019s new in {html.escape(version, quote=False)}</h3>\n<ul>\n{items}\n</ul>\n"
    # The fragment is embedded in a CDATA section; make sure it can't terminate it.
    return fragment.replace("]]>", "]]&gt;")


def render_markdown(changes: list[str]) -> str:
    """Bullet list for the GitHub release, whose title already names the version."""
    # GitHub drops text that looks like an unknown HTML tag.
    return "".join(f"- {change.replace('<', '&lt;')}\n" for change in changes)


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="Build Ghostype release notes.")
    parser.add_argument("--version", required=True, help="Marketing version, e.g. 0.1.3")
    parser.add_argument("--build", required=True, help="Build number, e.g. 15")
    parser.add_argument("--output", required=True, help="Where to write the HTML fragment")
    parser.add_argument("--markdown-output", required=True, help="Where to write the Markdown list")
    return parser.parse_args()


def main() -> int:
    args = parse_args()
    changes = changes_since_last_release()
    with open(args.output, "w", encoding="utf-8") as handle:
        handle.write(render_html(args.version, changes))
    with open(args.markdown_output, "w", encoding="utf-8") as handle:
        handle.write(render_markdown(changes))
    print(f"Wrote release notes for {args.version} ({len(changes)} change(s)) -> {args.output}, {args.markdown_output}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
