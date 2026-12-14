"""只在受信任的 main 上运行发布逻辑。只读构建作业单独检出待验证的树。"""

import json
import os
import re
import subprocess
import sys
from pathlib import Path


SOURCE = 'https://github.com/dinkelburg/glancekey.git'
REPO = '01101sam/glancekey'
AUTO, BUILD, REVIEW = range(3)
ASSET = re.compile(
    rb'(?:Mac|iOS|iOSWidgets)/(?:'
    rb'Assets[.]xcassets/[A-Za-z0-9_-]+[.](?:imageset|appiconset)/[A-Za-z0-9_@-]+[.]png'
    rb'|[A-Za-z-]+[.]lproj/Localizable[.]strings|Localizable[.]xcstrings)'
    rb'|Core/Tests/AppCoreTests/__Snapshots__/[A-Za-z0-9_-]+/[A-Za-z0-9_-]+[.](?:png|txt|json)'
)
DOCS = {b'README.md', b'appstore/README.md', b'appstore/ui.css', b'site/public/styles.css'}
# 程序改动只能在隔离的只读作业里试编译，即使测试全过也要人工合并。
CODE = re.compile(
    rb'(?:(?:Mac|iOS|iOSWidgets|Core/(?:Sources|Tests))/(?:[A-Za-z0-9_-]+/)*[A-Za-z0-9_-]+[.]swift'
    rb'|linux/[A-Za-z0-9_]+[.]go|relay/src/[A-Za-z0-9_-]+[.]ts|[A-Za-z]+[.]md)'
)


def run(*args, **options):
    return subprocess.check_output(args, **options).decode().strip()


def sha(value):
    if not re.fullmatch('[0-9a-f]{40}', value):
        raise ValueError('Invalid Git object ID')
    return value


def policy(before, after):
    # 保留原始字节和文件模式。重命名拆成删除和新增，删除一律人工处理。
    raw = subprocess.check_output([
        'git', 'diff', '--raw', '-z', '--no-renames', '--no-ext-diff', before, after, '--',
    ])
    fields = raw.split(b'\0')
    decision = AUTO
    for i in range(0, len(fields) - 1, 2):
        old, new, _, _, status = fields[i].split()
        path = fields[i + 1]
        if new != b'100644' or (old, status) not in {(b':100644', b'M'), (b':000000', b'A')}:
            return REVIEW
        if ASSET.fullmatch(path) or (status == b'M' and path in DOCS):
            continue
        if not CODE.fullmatch(path):
            return REVIEW
        decision = BUILD
    return decision


def candidate(base, upstream):
    common = subprocess.run(['git', 'merge-base', '--all', base, upstream], stdout=subprocess.PIPE)
    if common.returncode == 1:
        return '', 'unrelated'
    common.check_returncode()
    ancestor = common.stdout.decode().strip()
    if ancestor == upstream:
        return '', 'current'
    if len(ancestor.splitlines()) != 1:
        return '', 'ambiguous-base'
    risk = policy(ancestor, upstream)
    if risk == REVIEW:
        return '', 'sensitive'
    merged = subprocess.run(['git', 'merge-tree', '--write-tree', base, upstream], stdout=subprocess.PIPE)
    if merged.returncode == 1:
        return '', 'conflict'
    merged.check_returncode()
    tree = sha(merged.stdout.splitlines()[0].decode())
    risk = max(risk, policy(base, tree))
    if risk == REVIEW:
        return '', 'sensitive'
    return tree, 'auto' if risk == AUTO else 'code'


def api(path, *args):
    return run('gh', 'api', f'repos/{REPO}/{path}', *args)


def ensure_verify(head):
    # 机器人推送不会触发 push 工作流。上次推送后若中断，下次会补发。
    runs = json.loads(api(f'actions/workflows/verify.yml/runs?branch=main&head_sha={head}'))
    if not any(r['event'] in ('push', 'workflow_dispatch') and r['head_sha'] == head
               and r['head_branch'] == 'main' for r in runs['workflow_runs']):
        api('actions/workflows/verify.yml/dispatches', '-f', 'ref=main')


def publish(base, upstream, tree, reason):
    if api('git/ref/heads/main', '--jq', '.object.sha') != base:
        sys.exit('main changed; rerun against the new head')
    if reason == 'current':
        ensure_verify(base)
        return
    if reason == 'auto' and os.environ['VALIDATION'] == 'success' and tree == os.environ['TREE']:
        commit = sha(run('git', 'commit-tree', tree, '-p', base, '-p', upstream,
                         '-m', f'Merge verified upstream resources at {upstream}'))
        # 第一父提交固定为基线。远端基线若已移动，租约会拒绝写入。
        run('git', '-c', 'credential.helper=!gh auth git-credential', 'push',
            f'--force-with-lease=refs/heads/main:{base}', 'origin', f'{commit}:refs/heads/main')
        ensure_verify(commit)
        return

    # 仅保存复核指引。把不受信任的上游工作流直接推入本仓库会扩大权限边界。
    branch = f'manual-review/{base}-{upstream}'
    url = f'https://github.com/{REPO}/tree/{branch}'
    print(f'::warning::Manual review required ({reason}, CI {os.environ["VALIDATION"]}): {url}')
    if not run('git', 'ls-remote', '--heads', 'origin', f'refs/heads/{branch}'):
        note = (f'# 上游变更需要人工复核\n\n本地基线 `{base}`，上游 `{upstream}`。\n'
                f'分类 `{reason}`，首次验证结果 `{os.environ["VALIDATION"]}`。\n\n'
                '此分支只保留说明。请在干净的临时工作区从上游取回固定提交，审查后再手动合并。\n\n'
                f'```sh\ngit fetch --no-tags {SOURCE} {upstream}\ngit diff {base}...{upstream}\n```\n')
        blob = sha(run('git', 'hash-object', '-w', '--stdin', input=note.encode()))
        run('git', 'update-index', '--add', '--cacheinfo', f'100644,{blob},UPSTREAM-REVIEW.md')
        commit = sha(run('git', 'commit-tree', run('git', 'write-tree'), '-p', base,
                         '-m', f'Review upstream {upstream}'))
        run('git', '-c', 'credential.helper=!gh auth git-credential', 'push',
            'origin', f'{commit}:refs/heads/{branch}')
    ensure_verify(base)


def main(mode):
    base = sha(os.environ['GITHUB_SHA'])
    if run('git', 'rev-parse', 'HEAD') != base:
        sys.exit('Unexpected checkout')
    ref = 'refs/heads/main' if mode == 'plan' else sha(os.environ['UPSTREAM'])
    run('git', 'fetch', '--no-tags', '--no-recurse-submodules', SOURCE, ref)
    upstream = sha(run('git', 'rev-parse', 'FETCH_HEAD^{commit}'))
    tree, reason = candidate(base, upstream)
    if mode == 'plan':
        print(f'{upstream}: {reason}')
        with Path(os.environ['GITHUB_OUTPUT']).open('a') as output:
            print(f'upstream={upstream}\ntree={tree}', file=output)
    elif mode == 'stage':
        if not tree or tree != os.environ['TREE']:
            sys.exit('Candidate tree mismatch')
        run('git', 'read-tree', '--reset', '-u', tree)
    elif mode == 'publish':
        for role in ('AUTHOR', 'COMMITTER'):
            os.environ[f'GIT_{role}_NAME'] = 'github-actions[bot]'
            os.environ[f'GIT_{role}_EMAIL'] = '41898282+github-actions[bot]@users.noreply.github.com'
        publish(base, upstream, tree, reason)
    else:
        sys.exit('Expected plan, stage or publish')


if __name__ == '__main__':
    main(sys.argv[1])
