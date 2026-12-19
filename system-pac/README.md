# macOS 企业 PAC 合并

此模块适用于已登录企业网络客户端、当前网络服务使用企业 HTTPS PAC 的 Mac。仅在组织允许自定义代理的设备上使用。原有 `install.rb` 不会启用本模块。

## 交给新 Mac 上的 Codex

可以直接使用下面的提示词。

> 克隆 https://github.com/devillove084/ProxyCli 到 ~/ProxyCli，已有仓库先检查修改并安全快进更新。阅读两个 README 和安装脚本，按文档实际部署无 GUI 的 Mihomo 和 system-pac。先备份，检查企业网络客户端、当前网卡、端口和已有服务。按架构安装官方稳定版 Mihomo，准备官方地理库，提示我在本机私下填写 subscription.url，使用仓库的节点 02 刷新流程和新加坡选线。终端按需加载 proxy.zsh，保留原有 NO_PROXY 并确保本机回调直连。不要打开全局手动代理或 TUN。确认核心可用后运行 system-pac 的 install 和 check。测试指定域名、企业内网、终端开关和登录自启配置，报告实测结果、未验证项及回滚步骤。不要重启或主动断开企业网络连接，不要输出订阅、节点凭据、企业 PAC 内容或地址。

## 安装前

1. 完成[主文档](../README.md)中的核心安装和首次加载，确认默认的新加坡出口可用。个人的 `direct.rules`、`reject.rules` 和终端例外另行在本机维护。
2. 确认系统正在使用可信的企业 PAC，手动 HTTP、HTTPS 和 SOCKS 均关闭。首次安装以当前 PAC 为信任起点。不要使用其他机器的 PAC 地址。
3. 需要 macOS 的 `/usr/bin/python3`、`/usr/bin/swiftc` 和可用的命令行开发工具。使用已登录桌面的普通用户执行。若系统要求管理员授权，在系统对话框中处理。
4. 查看 [domains.json](domains.json)。列表中的域名及其子域名交给 Mihomo，实际出口由 Mihomo 决定。`localhost`、`127.0.0.1` 和 `::1` 始终直连，其他请求按原始 PAC 函数处理。只有遵循系统代理的应用使用这层分流，终端 `proxy_on` 直接使用 Mihomo。

## 安装和检查

在仓库根目录执行。

```sh
/usr/bin/python3 system-pac/manage.py install
/usr/bin/ruby "$HOME/.config/mihomo/run-job.rb" refresh
/usr/bin/python3 system-pac/manage.py check
```

安装或卸载模块后，手动刷新一次订阅，让内核同步加入或移除 PAC 域名优先规则。刷新失败不会替换当前内核配置。

安装时识别主网络服务，检查企业 PAC、企业网络客户端的 13659 端口监听、Mihomo 控制 socket、17890 和 17892 端口。已有同名目录或服务时停止，避免覆盖手工安装。安装器在私有目录 `~/.config/system-proxy-pac/` 编译监听程序、保存原始 PAC，并创建两个登录自启服务。

| LaunchAgent | 职责 |
| --- | --- |
| `local.system-proxy-pac` | 在 `http://127.0.0.1:17892/system.pac` 提供合并 PAC，每 15 分钟直接刷新企业源 |
| `local.system-proxy-pac.reconnect` | 监听系统代理和主网络变化，验证新源后恢复合并 PAC |

仅支持当前适配的企业 URL 格式，路径以两段 12 和 32 位十六进制标识开头，后接两个固定路径段。重连时要求 HTTPS 主机、端口和后两段均与安装时一致。遇到认证跳转、非受信任的 HTTPS 证书、手动关闭 PAC 或其他来源时不会强制切换。源刷新失败会保留同源缓存。不同网络服务共用一份当前企业源，适合同一企业网络内的有线和无线切换。

`check` 验证当前服务的 PAC 设置、合并结果、核心和两个 LaunchAgent 的加载情况。再用浏览器实际打开指定站点和公司内网站点。可用以下命令单独测试核心出口。

```sh
curl -q --proxy http://127.0.0.1:17890 --noproxy '' --head --fail https://api.github.com/
```

首次登录或自然重连后再执行一次 `check`。系统代理受管理或检查失败时先核实企业客户端状态，不要强制改写管理设置。

## 回滚和升级

```sh
/usr/bin/python3 system-pac/manage.py uninstall
```

卸载先停止监听，再将仍指向本地 PAC 的受管网络服务恢复到各自最近记录的企业 PAC 地址，保留用户另行设置的其他地址及开关状态。若恢复失败，保留 PAC 服务，检查原网络服务是否被删除或改名。恢复成功后卸载 PAC 服务，并把私有目录移至同级带时间戳的备份目录。企业地址可能过期，必要时让企业客户端重新连接。Mihomo 和终端配置独立保留。

更新模块时先卸载，再从新版本安装。备份、缓存、日志和公司 URL 含本机信息，请勿提交或分享。

## 离线测试

测试使用临时目录、模拟系统命令和虚构的 PAC。需要 Node.js 和 macOS Swift 编译器。

```sh
/usr/bin/python3 -B system-pac/test_pac.py -v
```
