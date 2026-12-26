#!/usr/bin/env python3
"""Fails when a commit or tag is not fit to be public.

    python3 Scripts/check-identity.py [REPO]     REPO defaults to the current folder

Run it in a clone of the public repository before every push; CI and the
release gate run it too. It checks every commit reachable from HEAD or from a
tag, and every tag:

  * author, committer and tagger are voyd <noreply@voydapps.github.io>
  * no Co-Authored-By line
  * the time zone is UTC, except in the history up to UTC_SINCE, which was
    published with local time zones and cannot be rewritten
  * tags are annotated, so that each one has a tagger to check

It prints only the commit or tag and which field is wrong, never the value:
the value may be exactly what must not end up in a public log.
"""
import argparse
import subprocess
import sys

IDENTITY = ('voyd', 'noreply@voydapps.github.io')
# Last public commit with a local time zone (tag v0.2.34).
UTC_SINCE = 'd6edffd9a3dfa43fbe1b0004b695b1eb4c68c768'
UTC = '+0000'


def git(repo, *args):
    return subprocess.check_output(['git', '--no-replace-objects', '-C', str(repo), *args],
                                   text=True, errors='replace', stderr=subprocess.DEVNULL)


def has_coauthor(message):
    return any(line.strip().lower().startswith('co-authored-by:') for line in message.splitlines())


def zone(raw_date):
    return raw_date.split()[-1] if raw_date.split() else ''


def check(repo, utc_since=UTC_SINCE):
    """Returns a list of problems; empty means the history may be published."""
    if git(repo, 'rev-parse', '--is-shallow-repository').strip() != 'false':
        return ['shallow clone: the full history is needed (fetch-depth: 0)']
    try:
        old = set(git(repo, 'rev-list', utc_since, '--').split())
    except subprocess.CalledProcessError:
        return [f'commit {utc_since[:8]} is missing: this is not a full clone of the public repository']
    problems = []
    log = git(repo, 'log', '-z', '--date=raw',
              '--format=%H%x01%an%x01%ae%x01%ad%x01%cn%x01%ce%x01%cd%x01%B', '--tags', 'HEAD', '--')
    for record in log.split('\0'):
        if not record:
            continue
        sha, an, ae, ad, cn, ce, cd, message = record.split('\x01', 7)
        wrong = []
        if (an, ae) != IDENTITY:
            wrong.append('author')
        if (cn, ce) != IDENTITY:
            wrong.append('committer')
        if has_coauthor(message):
            wrong.append('Co-Authored-By line')
        if sha not in old:
            if zone(ad) != UTC:
                wrong.append('author time zone')
            if zone(cd) != UTC:
                wrong.append('committer time zone')
        if wrong:
            problems.append(f'commit {sha[:8]}: {", ".join(wrong)}')
    for name in git(repo, 'for-each-ref', '--format=%(refname)', 'refs/tags').splitlines():
        short = name.removeprefix('refs/tags/')
        if git(repo, 'cat-file', '-t', name).strip() != 'tag':
            problems.append(f'tag {short}: not annotated')
            continue
        header, _, message = git(repo, 'cat-file', 'tag', name).partition('\n\n')
        tagger = next((line[len('tagger '):] for line in header.splitlines()
                       if line.startswith('tagger ')), '')
        who, _, when = tagger.rpartition('> ')
        wrong = []
        if who != f'{IDENTITY[0]} <{IDENTITY[1]}':
            wrong.append('tagger')
        if has_coauthor(message):
            wrong.append('Co-Authored-By line')
        target = git(repo, 'rev-parse', f'{name}^{{commit}}').strip()
        if target not in old and zone(when) != UTC:
            wrong.append('tagger time zone')
        if wrong:
            problems.append(f'tag {short}: {", ".join(wrong)}')
    return problems


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument('repo', nargs='?', default='.')
    parser.add_argument('--utc-since', default=UTC_SINCE,
                        help='last commit that may carry a local time zone (for tests)')
    options = parser.parse_args(argv)
    problems = check(options.repo, options.utc_since)
    for problem in problems:
        print(f'FAIL: {problem}')
    if problems:
        return 1
    print('identity OK: every commit and tag is by the public identity')
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
