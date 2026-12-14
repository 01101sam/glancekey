# 安装和更新个人版 GlanceKey

此分支使用 `hk.0s.glancekey` 和 `secure-apple-auth.0s.hk`。中继只允许已登记的 Mac 接入。个人版与上游商店版使用不同的钥匙串和配对信息。

## 首次安装

1. 安装 Xcode、XcodeGen、Go、Node.js 和 Git。确认 Xcode 已登录项目所属团队。让开发者模式已开启的 iPhone 和 Mac 处于同一局域网。
2. 执行 `make doctor`。首次安装只选择已配对、通过无线连接的 iPhone 17 Pro Max。安装成功后，本机保存该设备标识。
3. 在 Cloudflare 完成 Wrangler 登录，确认账号管理目标区域。把 Apple 推送密钥放在仓库外，设为仅本人可读写。
4. 使用下方命令准备本机登记信息。把占位值替换为账号标识及原始密钥路径。确认 `relay/wrangler.jsonc` 中的推送环境与密钥相符。
5. 在已提交的版本运行 `make release`。构建成功后，脚本部署 Worker，检查健康状态，再安装两端。

```sh
scripts/deploy-relay --prepare --account "$CLOUDFLARE_ACCOUNT_ID" --key "$APNS_KEY_PATH"
make release
```

安装后打开 Mac 菜单，按系统提示授予辅助功能权限。在应用内保存 Mac 登录密码，再使用 iPhone 扫描配对码。允许通知和实时活动。重启后首次登录仍需手动完成。默认关闭密码对话框审批和 sudo。

## 日常操作

| 命令 | 作用 |
| --- | --- |
| `make build` | 只编译并验证两个签名包 |
| `make install` | 安装现有构建 |
| `make mac`、`make ios` | 单独构建并安装对应应用 |
| `make relay` | 用本地授权部署当前已提交的中继，保留自主域名绑定 |
| `make install-updater` | 装载当前用户的更新程序，更新程序本身修改后需重新执行 |
| `make check-update`、`make update` | 检查或立即更新 |

Mac 菜单的 **Updates** 提供同样的检查和更新操作。更新器每 30 分钟检查一次，只有指定公开仓库主分支的准确提交通过 Verify 后才会在本机签名。手机离线时，下次只重试尚未完成的安装。更新器会在签名或描述文件到期前 14 天开始尝试续期。

GitHub 每天约香港时间 04:17 检查上游。已验证的文档、图片和本地化资源等可自动合并。程序源码先在隔离环境编译，合并需要复核。冲突、工作流、脚本及敏感修改会生成 `manual-review/` 复核说明。公开仓库连续 60 天无活动可能被 GitHub 暂停定时工作流。可在 Actions 手动运行 **Sync upstream**。

## 收到 Mac 审批通知后打开请求

iOS 27 的[通知自动化](https://support.apple.com/zh-cn/149045)可以按 App 和通知文字触发快捷指令。先配对 Mac，在 GlanceKey 设置里打开 **Notify me**。为确保收到普通通知，请关闭 **Show on the Lock Screen**。开启时，提醒可能只出现在实时活动里。

1. 在“快捷指令”中新建快捷指令，取名为“Mac 请求审批”。添加 GlanceKey 的 **Is Approval Required**，在 **Computer** 中选择已配对的 Mac。
2. 添加“如果”，条件为上一步的结果为真。在分支中添加 **Approve Action**，选同一台 Mac。
3. 为这条快捷指令添加“收到通知”自动化，来源选 GlanceKey。可按通知文字筛选，例如 `Studio is waiting for you`。把 `Studio` 换成你的 Mac 名称。若系统提供“立即运行”，选中它。
4. 收到通知后，按 iOS 提示解锁 iPhone。所选 Mac 只有一条有效请求时，**Approve Action** 会直接发起 Face ID 或 Touch ID 验证。若有多条，请核对内容，点对应的 **Approve**。取消验证不会批准请求。
5. 若要在审批后重新锁定 iPhone，请在运行 **Approve Action** 前保存原来的锁定状态。把锁屏动作放在审批动作之后，用保存的状态判断是否需要锁屏。

**Approve Action** 会重新查询所选 Mac，等它确认本次列表中的一条请求后，再返回文本 `Approve` 或 `Deny`。取消 Face ID 后可以在 App 里重试或点 **Deny**。没有有效请求、电脑离线或操作失败时，快捷指令会报错。

iOS 决定锁屏时能否打开 App，也可能中止等待时间过长的快捷指令。

## 中继与推送

外部检查入口为 `/health`。成功只表明配置完整、密钥可用于本地签名。Apple 接受通知和设备显示通知需分别验证。开发版使用 Sandbox，生产版使用包含目标真机的 Ad Hoc 描述文件。切换时先备好对应密钥，执行 `make build` 验证新签名，再同步切换中继和安装包。切换后打开应用重新注册通知。

本机的 `~/Library/Application Support/GlanceKey/` 保存部署信息和设备状态。首次启动时，Mac 只通过加密连接发送登记凭证，握手成功后删除文件。中继保存登记摘要，后续连接须使用原钥匙串凭证。撤销某台电脑时从本地部署配置的 `machines` 中移除对应项，再部署中继。撤销最后一台时先停用中继入口，空名单不会通过健康检查。撤销一部手机请在 Mac 应用内移除配对。

不要向公开仓库上传证书私钥、令牌、设备标识、二维码或签名产物。中继会处理待审批内容，锁屏实时活动会保存显示所需的状态。上游许可见 [LICENSE](LICENSE)。
