"""用临时 Git 仓库测试真实合并树，拦截所有 GitHub API 和推送请求。"""

import json
import os
import tempfile
import unittest
from contextlib import redirect_stdout
from io import StringIO
from pathlib import Path
from unittest.mock import patch

import upstream as sync


class UpstreamTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.addCleanup(os.chdir, Path.cwd())
        os.chdir(temp.name)
        sync.run('git', 'init', '-q', '-b', 'main')
        sync.run('git', 'config', 'commit.gpgSign', 'false')
        sync.run('git', 'config', 'user.name', 'test')
        sync.run('git', 'config', 'user.email', 'ci@example.invalid')
        self.initial = self.commit('README.md', 'initial')
        self.base = self.commit('scripts/local.sh', 'local')
        sync.run('git', 'switch', '-q', '-c', 'upstream', self.initial)

    def commit(self, path, value):
        Path(path).parent.mkdir(parents=True, exist_ok=True)
        Path(path).write_text(value)
        sync.run('git', 'add', '--', path)
        sync.run('git', 'commit', '-qm', 'fixture')
        return sync.run('git', 'rev-parse', 'HEAD')

    def test_resources_preserve_local_changes(self):
        for path in ('README.md', 'iOS/Assets.xcassets/Icon.appiconset/icon.png',
                     'Mac/en.lproj/Localizable.strings', 'iOS/Localizable.xcstrings',
                     'Core/Tests/AppCoreTests/__Snapshots__/Widget/card.png'):
            tip = self.commit(path, 'changed')
            tree, reason = sync.candidate(self.base, tip)
            self.assertEqual(reason, 'auto')
            self.assertEqual(sync.run('git', 'show', f'{tree}:{path}'), 'changed')
            self.assertEqual(sync.run('git', 'show', tree + ':scripts/local.sh'), 'local')

    def test_source_is_build_only(self):
        tip = self.commit('Mac/MenuView.swift', 'example')
        tree, reason = sync.candidate(self.base, tip)
        self.assertEqual(reason, 'code')
        self.assertEqual(sync.run('git', 'show', tree + ':Mac/MenuView.swift'), 'example')

    def test_stage_rehydrates_only_the_planned_tree(self):
        tip = self.commit('README.md', 'new')
        sync.run('git', 'branch', '-m', 'main', 'fork')
        sync.run('git', 'branch', '-m', 'main')
        sync.run('git', 'switch', '-q', 'fork')
        with (patch.object(sync, 'SOURCE', str(Path.cwd())),
              patch.dict(os.environ, GITHUB_SHA=self.base, GITHUB_OUTPUT='outputs'),
              redirect_stdout(StringIO())):
            sync.main('plan')
            planned = dict(line.split('=') for line in Path('outputs').read_text().splitlines())
            self.assertEqual(planned['upstream'], tip)
            os.environ.update(UPSTREAM=tip, TREE='0' * 40)
            with self.assertRaises(SystemExit):
                sync.main('stage')
            self.assertEqual(Path('README.md').read_text(), 'initial')
            os.environ['TREE'] = planned['tree']
            sync.main('stage')
            self.assertEqual(Path('README.md').read_text(), 'new')
            self.assertEqual(sync.run('git', 'write-tree'), planned['tree'])

    def test_sensitive_paths_and_mode_changes(self):
        for path in ('scripts/run.sh', '.github/workflows/test.yml', 'project.yml',
                     'relay/wrangler.jsonc', 'iOS/DeviceKey.swift\nREADME.md', 'linux/go.sum'):
            tip = self.commit(path, 'changed')
            self.assertEqual(sync.candidate(self.base, tip), ('', 'sensitive'))
            sync.run('git', 'reset', '--hard', self.initial)
        for mode in ('100755', '120000'):
            blob = sync.run('git', 'rev-parse', self.initial + ':README.md')
            sync.run('git', 'update-index', '--cacheinfo', f'{mode},{blob},README.md')
            self.assertEqual(sync.policy(self.initial, sync.run('git', 'write-tree')), sync.REVIEW)

    def test_conflicts_and_ancestry(self):
        tip = self.commit('README.md', 'upstream')
        sync.run('git', 'switch', '-q', 'main')
        local = self.commit('README.md', 'local')
        self.assertEqual(sync.candidate(local, tip), ('', 'conflict'))
        self.assertEqual(sync.candidate(local, self.initial), ('', 'current'))

    def test_publish_requires_a_matching_success_and_recovers_dispatch(self):
        tip = self.commit('README.md', 'new')
        tree, reason = sync.candidate(self.base, tip)
        sync.run('git', 'switch', '-q', 'main')
        commands = []
        published = {}
        original = sync.run

        def offline(*args, **kwargs):
            if args[0] == 'gh':
                commands.append(args)
                if 'git/ref/heads/main' in args[2]:
                    return self.base
                return json.dumps({'workflow_runs': []})
            if 'push' in args:
                oid, branch = args[-1].split(':')
                self.assertNotIn(branch, published)
                published[branch] = oid
            elif 'ls-remote' in args:
                return published.get(args[-1], '')
            else:
                return original(*args, **kwargs)

        with (redirect_stdout(StringIO()), patch.object(sync, 'run', offline),
              patch.dict(os.environ, TREE=tree, VALIDATION='failure')):
            sync.publish(self.base, tip, tree, reason)
            os.environ.update(TREE='0' * 40, VALIDATION='success')
            sync.publish(self.base, tip, tree, reason)
            review = f'refs/heads/manual-review/{self.base}-{tip}'
            self.assertEqual(list(published), [review])
            self.assertEqual(original('git', 'show', published[review] + ':README.md'), 'initial')
            os.environ.update(TREE=tree)
            sync.publish(self.base, tip, tree, reason)
            head = published['refs/heads/main']
            self.assertEqual(original('git', 'rev-parse', head + '^{tree}'), tree)
            self.assertEqual(sync.candidate(head, tip), ('', 'current'))
            self.assertTrue(commands[-1][2].endswith('/verify.yml/dispatches'))
            with patch.object(sync, 'api', return_value=json.dumps({'workflow_runs': [
                {'head_sha': head, 'head_branch': 'main', 'event': 'workflow_dispatch'}]})) as api:
                sync.ensure_verify(head)
                self.assertEqual(api.call_count, 1)


if __name__ == '__main__':
    unittest.main()
