#!/usr/bin/env python3
"""Runs check-identity.py against small throw-away repositories."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parent.parent / 'check-identity.py'
GOOD = ('voyd', 'noreply@voydapps.github.io')
OTHER = ('Somebody Else', 'somebody@example.com')


class CheckIdentityTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix='shrike-identity-')
        self.addCleanup(temp.cleanup)
        self.repo = Path(temp.name)
        self.git('init', '--quiet')
        # History from before the UTC rule: a local time zone, tagged the same way.
        self.old = self.commit('old', zone='+0100')
        self.tag('v0.1.0', zone='+0100')

    def git(self, *args, env=None):
        base = {k: v for k, v in os.environ.items() if not k.startswith('GIT_')}
        base.update(GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM='1')
        base.update(env or {})
        return subprocess.check_output(['git', '-C', str(self.repo), *args], env=base, text=True).strip()

    def env(self, author=GOOD, committer=GOOD, zone='+0000'):
        return {'GIT_AUTHOR_NAME': author[0], 'GIT_AUTHOR_EMAIL': author[1],
                'GIT_COMMITTER_NAME': committer[0], 'GIT_COMMITTER_EMAIL': committer[1],
                'GIT_AUTHOR_DATE': f'1700000000 {zone}', 'GIT_COMMITTER_DATE': f'1700000000 {zone}'}

    def commit(self, message, **kwargs):
        self.git('commit', '--quiet', '--allow-empty', '-m', message, env=self.env(**kwargs))
        return self.git('rev-parse', 'HEAD')

    def tag(self, name, message='release', **kwargs):
        self.git('tag', '-a', name, '-m', message, env=self.env(**kwargs))

    def run_check(self, repo=None):
        return subprocess.run([sys.executable, str(SCRIPT), str(repo or self.repo), '--utc-since', self.old],
                              capture_output=True, text=True)

    def assert_fails(self, *expected):
        result = self.run_check()
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        for text in expected:
            self.assertIn(text, result.stdout)
        for private in OTHER:
            self.assertNotIn(private, result.stdout + result.stderr)

    def test_clean_history_passes_and_old_time_zones_are_accepted(self):
        self.commit('new')
        self.tag('v0.2.0')
        result = self.run_check()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_other_author_fails_without_printing_the_name(self):
        self.commit('new', author=OTHER)
        self.assert_fails(': author')

    def test_other_committer_fails(self):
        self.commit('new', committer=OTHER)
        self.assert_fails(': committer')

    def test_coauthor_line_fails(self):
        self.commit('new\n\nCo-authored-by: Somebody Else <somebody@example.com>')
        self.assert_fails('Co-Authored-By line')

    def test_local_time_zone_after_the_boundary_fails(self):
        self.commit('new', zone='+0100')
        self.assert_fails('author time zone', 'committer time zone')

    def test_bad_commit_reachable_only_from_a_tag_fails(self):
        good = self.git('rev-parse', 'HEAD')
        self.commit('side', author=OTHER)
        self.tag('v0.2.0')
        self.git('reset', '--quiet', '--hard', good)
        self.assert_fails(': author')

    def test_other_tagger_fails(self):
        self.commit('new')
        self.tag('v0.2.0', committer=OTHER)
        self.assert_fails('tag v0.2.0: tagger')

    def test_tagger_time_zone_fails(self):
        self.commit('new')
        self.tag('v0.2.0', zone='+0100')
        self.assert_fails('tag v0.2.0: tagger time zone')

    def test_lightweight_tag_fails(self):
        self.git('tag', 'v0.2.0')
        self.assert_fails('tag v0.2.0: not annotated')

    def test_missing_boundary_commit_fails(self):
        self.old = 'f' * 40
        self.assert_fails('is missing')

    def test_shallow_clone_fails(self):
        self.commit('new')
        with tempfile.TemporaryDirectory(prefix='shrike-identity-shallow-') as other:
            subprocess.run(['git', 'clone', '--quiet', '--depth', '1', self.repo.as_uri(), other],
                           check=True, capture_output=True)
            result = self.run_check(other)
        self.assertEqual(result.returncode, 1)
        self.assertIn('shallow', result.stdout)


if __name__ == '__main__':
    unittest.main(verbosity=2)
