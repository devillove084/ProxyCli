# ProxyCli

用官方 [Mihomo](https://github.com/MetaCubeX/mihomo) 在 macOS 上运行无图形界面的代理。只监听 `127.0.0.1:17890`，支持 HTTP、HTTPS 和 SOCKS，不启用 TUN 或局域网访问。控制 API 使用私有目录里的 Unix socket，不另开 TCP 管理端口。

## 安装

```sh
git clone https://github.com/devillove084/ProxyCli.git
cd ProxyCli
/usr/bin/ruby install.rb
```

安装器把脚本放到 `~/.config/mihomo`，把用户级 LaunchAgent 放到 `~/Library/LaunchAgents`。它**不会**启动服务、修改系统代理或编辑 `.zshrc`，也不会覆盖内容不同的已有文件。

启动前准备：

| 文件 | 用途 |
|---|---|
| `~/.local/bin/mihomo` | 从 [Mihomo 官方发行页](https://github.com/MetaCubeX/mihomo/releases) 下载与 Mac 架构匹配、已获准运行的可执行文件。 |
| `~/.config/mihomo/subscription.url` | 一行私有 HTTPS 订阅链接，权限 `0600`。不要提交到 Git。 |
| `~/.config/mihomo/GeoSite.dat` | 从 [MetaCubeX 官方地理库](https://github.com/MetaCubeX/meta-rules-dat) 获取 `geosite.dat`。 |
| `~/.config/mihomo/Country.mmdb` | 同一官方数据源的 `country.mmdb`。 |

当前刷新脚本适用于有**订阅专用节点 02** 的 Clash 订阅：先取引导配置，再经该验证节点更新**同一个 HTTPS URL**，最后验证一个真正的新加坡节点。验证节点只用于刷新，不作为日常出口。不带这种二次验证流程的订阅不能直接使用这个刷新脚本。

首次生成配置，再加载服务：

```sh
/usr/bin/ruby "$HOME/.config/mihomo/refresh.rb"

launchctl bootstrap "gui/$(id -u)" "$HOME/Library/LaunchAgents/local.mihomo.core.plist"
```

已有部署不必重复加载。核心在用户**登录后**自启，由 `launchd` 保持运行。

## 使用代理

只给一条命令使用代理：

```sh
curl --proxy http://127.0.0.1:17890 https://api.github.com/
```

在 zsh 中按需切换。加载脚本和执行 `proxy_on` 时会合并大小写 `NO_PROXY` 及本机回环地址。可在加载前设置 `PROXYCLI_NO_PROXY`，用逗号分隔额外的直连地址。`proxy_off` 只关闭代理，不删除直连例外。

```zsh
source "$HOME/.config/mihomo/proxy.zsh"
proxy_on
# 运行需要代理的命令
proxy_off
```

Chrome 和使用 macOS 网络设置的应用，可以在**当前使用的网络服务**里将 Web（HTTP）、安全 Web（HTTPS）和 SOCKS 代理设为 `127.0.0.1:17890`。这是 macOS 的系统代理，不是 TUN；不遵循系统代理或环境变量的应用不一定经过 Mihomo。

## 可选的本机备用代理

如果已有本机 SOCKS5 服务，可以在 `~/.config/mihomo/fallback.yaml` 中填写它的端口和要切换的分组。以下示例假设服务监听 `127.0.0.1:1080`。请替换示例中的端口和分组名，只列出需要切换的 `select` 分组。

```yaml
port: 1080
groups:
  - 默认代理
  - 海外服务
```

```sh
cd "$HOME/.config/mihomo"
/usr/bin/ruby refresh.rb --reload
/usr/bin/ruby route.rb status
/usr/bin/ruby route.rb fallback
/usr/bin/ruby route.rb restore
```

刷新会把 `ProxyCli Fallback` 加到指定分组。切换前脚本验证本机 SOCKS5 服务支持免认证握手，并把原选择保存到 `fallback-state.json`。恢复时保留手动改过的分组，旧节点若已从订阅移除则使用该组第一个非备用选项。停用前先执行 `restore`，再移走 `fallback.yaml` 并重新刷新。未配置时不会添加备用代理。

已有安装请先备份并比对本地改动，将 `route.rb`、`refresh.rb` 和 `select-sg.rb` 一起更新到 `~/.config/mihomo`。安装器会拒绝覆盖内容不同的脚本。

## 可选的企业 PAC 合并模式

如果 Mac 已使用企业 PAC，请保留自动代理配置，跳过上面的手动系统代理设置。先完成 Mihomo 安装并确认代理可用，再按 [企业 PAC 部署、检查与回滚](system-pac/README.md) 操作。此模块独立安装，默认安装器不会启用它。

该模块将 OpenAI、Google、YouTube、GitHub 等指定域名交给 Mihomo，其余请求继续执行本机原始 PAC。支持识别有线和无线网络服务，在企业客户端重新下发匹配的 PAC 后自动恢复合并配置。

## 分流与本机例外

规则从上到下优先匹配：

1. 本机 `reject.rules` 中的 `REJECT`，在 GeoIP 查找之前生效。
2. 本机 `direct.rules` 中的 `DIRECT`。
3. 已安装 system-pac 时，优先匹配列表内域名及其子域名的订阅 `DOMAIN`、`DOMAIN-SUFFIX` 规则；未指定策略的走新加坡选择组，避免国内 CDN 地址导致误直连。
4. 内网和国内规则：`GEOSITE,cn,DIRECT`、`GEOIP,CN,DIRECT`，再匹配其余订阅规则。
5. `GEOSITE,geolocation-!cn` 走新加坡选择组；剩余未命中流量 `MATCH,DIRECT`。

两个可选规则文件都放在 `~/.config/mihomo`，每行一条，只保存自己的实际规则。以下使用保留测试域名作为例子：

```text
# reject.rules：拒绝经过 Mihomo 的指定域名
DOMAIN,telemetry.example.test,REJECT
```

```text
# direct.rules：本机需要直连的额外域名
DOMAIN-SUFFIX,office.example.test,DIRECT
```

规则会在手动刷新配置时重新合并。`REJECT` 是让请求在本机失败，不会让相同流量改走别的出口，也不替代设备的安全策略。

### 单独设置节点域名解析

如果系统 DNS 返回的节点入口连不上，可以在 `~/.config/mihomo/node-dns.yaml` 中为该入口指定 DoH。把示例域名换成订阅中节点的 `server` 域名：

```yaml
edge.example.test: https://223.6.6.6/dns-query
```

执行下方的 `refresh` 后，订阅验证、节点探测和正式配置都使用对应的域名策略。Mihomo 保留节点域名，按 DNS 缓存有效期更新地址。普通网站的解析和企业 PAC 不变。同一域名也可以配置多个 HTTPS 地址组成的 YAML 列表。移走该文件并重新刷新可恢复订阅的 DNS 设置。

## 手动维护

项目不安装定时任务。只有 Mihomo 核心在登录后由 `launchd` 启动并保持运行。订阅、地理库、选线和健康检查按需手动执行：

```sh
/usr/bin/ruby "$HOME/.config/mihomo/run-job.rb" refresh
/usr/bin/ruby "$HOME/.config/mihomo/run-job.rb" geo
/usr/bin/ruby "$HOME/.config/mihomo/run-job.rb" select-sg
/usr/bin/ruby "$HOME/.config/mihomo/run-job.rb" health
```

- **订阅**：每次下载的连接超时为 12 秒，总超时为 60 秒。经节点 02 更新并验证新加坡节点能返回 HTTP 204 后才校验配置和热加载。
- **GeoSite / GeoIP**：从同一官方发布获取 `geosite.dat` 和 `country.mmdb`，核对大小和 SHA-256，用暂存数据校验现有规则后才替换并重启。内容相同不重启；新数据未通过启动或连通性检查时恢复旧库。
- **新加坡选线**每条线路最多测 5 次，至少成功 3 次才参与排名。优先选成功次数多的线路，再比较延迟中位数和最高延迟。没有合格线路时保留当前选择。
- **健康检查**：检查核心进程；发现重启或上次失败时检查本机控制器和代理 HTTPS。
- **通知**：通过 `run-job.rb` 执行时，只通知失败或内核等待系统批准；成功不提醒，同一健康故障不重复提醒。

## 手动更新 Mihomo 内核

内核没有定时更新任务，需要时手动运行官方内核更新器：

```sh
/usr/bin/ruby "$HOME/.config/mihomo/update.rb"
```

如果已经是最新版，命令会直接退出，不重启代理。如果有新版，更新器会从 MetaCubeX 官方发行页下载与本机架构匹配的包，并校验发布方的 SHA-256。系统已放行的新版会进入配置校验和安装流程。

如果显示「等待 macOS 批准」，当前内核不会被替换。新版暂存在 `~/.config/mihomo/core-updates/<版本>/mihomo`。按设备的批准流程放行提示中的**同一份文件**后，再运行：

```sh
/usr/bin/ruby "$HOME/.config/mihomo/update.rb" --apply
```

`--apply` 不会跳过系统执行检查。更新器会用新版校验现有配置，保留旧内核，然后重启 `local.mihomo.core`。版本或 HTTPS 验证失败时会尝试回退。上一个可用的内核文件保存在 `~/.config/mihomo/core-updates/last-good-mihomo`。

更新后可核对运行中的版本和代理连通性：

```sh
curl -q --noproxy '*' --unix-socket "$HOME/.config/mihomo/mihomo.sock" \
  http://localhost/version
curl -q --proxy http://127.0.0.1:17890 --noproxy '' --head --fail \
  https://api.github.com/
```

## 离线测试

在仓库根目录运行以下命令。测试使用临时目录和模拟数据，不修改正在运行的代理。

```sh
/usr/bin/ruby test_proxy.rb
(cd system-pac && python3 -B -m unittest test_pac)
```

## 排查与隐私

```sh
launchctl print "gui/$(id -u)/local.mihomo.core"
curl --noproxy '*' --unix-socket "$HOME/.config/mihomo/mihomo.sock" \
  http://localhost/version
```

核心日志保存在 `~/.config/mihomo/core.stdout.log` 和 `~/.config/mihomo/core.stderr.log`。手动任务的输出直接显示在当前终端。

**此仓库只包含可复用脚本和文档。** 订阅地址、节点及密钥、实际 `config.yaml`、本机直连或拒绝列表、运行日志和地理数据库都留在本机，不提交到 GitHub。
