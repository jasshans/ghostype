"""Release notes are read from git history, so these tests build a small repository."""
import importlib.util
import os
import pathlib
import subprocess
import tempfile
import unittest

SPEC = importlib.util.spec_from_file_location(
    "build_release_notes", pathlib.Path(__file__).resolve().parents[1] / "build_release_notes.py")
release_notes = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(release_notes)


def git(*args):
    identity = ["-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false"]
    subprocess.run(["git", *identity, *args], check=True, capture_output=True)


def commit(message):
    git("commit", "--allow-empty", "-m", message)


def merge_pull_request(number, title, *messages):
    git("switch", "-c", f"branch-{number}")
    for message in messages:
        commit(message)
    git("switch", "main")
    git("merge", "--no-ff", f"branch-{number}", "-m", f"Merge pull request #{number} from me/branch\n\n{title}")


class BuildReleaseNotesTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.addCleanup(os.chdir, os.getcwd())
        os.chdir(folder.name)
        git("init", "-b", "main")
        commit("Older change\n\nRelease-note: Shipped with the previous release.")
        commit("Bump version to 1.0.1 [skip ci]")

    def test_lists_notes_or_titles_since_the_previous_release(self):
        merge_pull_request(
            1, "Internal title",
            "Fix Tab\n\nRelease-note: Tab works again\nafter a restart.\nRelease-note: Second note.\n\nWhy it broke.",
            "Fix the tests\n\nRelease-note:\n\nNothing to tell.",
            "Fix Esc\n\nRelease-note: Esc closes the list.\nCo-Authored-By: Me <me@example.com>")
        merge_pull_request(2, "Show the <b> key & more", "wip")
        merge_pull_request(3, "Tidy the build [skip ci]", "Tidy the build")
        commit("Add a thing\n\nBump version to one that works.")

        changes = release_notes.changes_since_last_release()

        self.assertEqual(changes, [
            "Tab works again after a restart.", "Second note.", "Esc closes the list.",
            "Show the <b> key & more", "Add a thing"])
        self.assertIn("- Show the &lt;b> key & more\n", release_notes.render_markdown(changes))
        self.assertIn("<li>Show the &lt;b&gt; key &amp; more</li>", release_notes.render_html("1.0.1", changes))
        self.assertNotIn("]]>", release_notes.render_html("1.0.1", ["Ends the feed ]]> early"]))

    def test_a_release_without_changes_still_says_something(self):
        self.assertEqual(
            release_notes.changes_since_last_release(), ["Internal maintenance and build improvements."])


if __name__ == "__main__":
    unittest.main()
