.PHONY: doctor mac ios relay release build install install-updater updater-plist check-update update test-selfhost

doctor mac ios build install release:
	@scripts/selfhost $@

relay:
	@scripts/deploy-relay

# 只打印配置可供审阅。install-updater 会在当前用户登录时自动检查并安装更新。
updater-plist:
	@scripts/selfhost-update --plist

install-updater:
	@scripts/selfhost-update --install-agent

check-update:
	@scripts/selfhost-update --check

update:
	@scripts/selfhost-update

test-selfhost:
	@/usr/bin/python3 -I scripts/selfhost-test
