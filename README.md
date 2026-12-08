# Campus Net Doctor

**代理连不上？先别换机场。九成是 DNS 被掐了。**

<p align="center">
  <a href="docs/demo.png"><img src="docs/demo.png" alt="修好之后：curl 返回 401" width="100%"></a>
  <sub>修好之后长这样 —— <code>401</code> 就是成功：请求已经到达 OpenAI，只是没带 API key</sub>
</p>

一个脚本，把「节点能 ping 通、代理却返回 502」这类问题拆成 7 个可判定的检查项，
逐项给结论，最后输出一条能直接执行的修复建议。

```
--- 3/7  经代理访问 api.openai.com ---
  状态码           502
  [FAIL] 502 Bad Gateway —— 本地代理活着，但上游节点拒绝 / 不可达

--- 4/7  DoH 端点可达性（HTTPS 上的 DNS）---
  [FAIL] doh.pub          000  超时 / 失败
  [FAIL] dns.alidns.com   000  超时 / 失败
  [FAIL] 1.1.1.1          000  超时 / 失败

--- 5/7  普通 UDP DNS 对照 ---
  [OK]   223.5.5.5          741 ms

  >> DoH 被阻断 —— 这就是根因
```

---

## 它解决什么问题

在校园网、公司网、酒店网这类**策略较严**的网络里，代理经常出现一种很迷惑的状态：

- 节点域名能 ping 通
- 手动 `openssl` 连节点端口，TLS 握手成功
- 换个节点、换个协议（Trojan / VLESS / anytls）、换个客户端，**全都没用**
- 客户端日志里只有一句 `502 Bad Gateway`，或者每个请求卡满 5 秒后超时
- 切到手机热点，**立刻就好了**

如果这些描述你全中，大概率不是节点的问题，是**客户端解析不出节点域名**。

## 为什么会这样

代理客户端要连节点，得先把节点域名解析成 IP。很多订阅配置为了防污染，
把这一步交给 DoH（DNS over HTTPS）：

```yaml
proxy-server-nameserver:
  - "https://doh.pub/dns-query"        # ← 问题在这
```

而部分校园网 / 企业网会**阻断 DoH**。于是：

```
客户端 → 查 doh.pub 解析节点域名 → 超时
       → 拿不到节点 IP → 连不上节点
       → 返回 502
```

**最容易误判的地方**：你自己在命令行 `ping` 节点域名是通的，因为系统 DNS（UDP 53）没被封；
只有客户端用的那条 DoH 通道断了。所以"节点明明是好的"这个判断，恰恰把你带偏。

修法很简单：把 DoH 换成普通 UDP DNS。

```yaml
proxy-server-nameserver:
  - "223.5.5.5"
```

## 快速开始

### Windows

```powershell
# 下载后直接跑，不需要管理员权限
.\campus-net-doctor.ps1

# 指定端口 / 目标 / 节点域名
.\campus-net-doctor.ps1 -ProxyPort 7890 -Target chatgpt.com -NodeDomain hka.example.com
```

> 如果提示「无法加载文件，因为在此系统上禁止运行脚本」：
> ```powershell
> Set-ExecutionPolicy -Scope Process -Bypass
> ```

### macOS / Linux

```bash
chmod +x campus-net-doctor.sh
./campus-net-doctor.sh

./campus-net-doctor.sh -p 7890 -t chatgpt.com -n hka.example.com
```

退出码：`0` 链路正常，`1` 发现问题，`2` 缺少依赖（curl）。

### JSON 输出（便于脚本调用）

```powershell
# Windows
$r = .\campus-net-doctor.ps1 -Json | ConvertFrom-Json
if ($r.verdict.code -ne 'ok') { Write-Warning $r.verdict.title }
```

```bash
# macOS / Linux
./campus-net-doctor.sh --json | jq '.verdict'
```

`verdict.code` 的取值：

| code | 含义 |
|---|---|
| `ok` | 链路正常 |
| `proxy_not_running` | 代理端口没监听（程序没起来） |
| `tunnel_down` | 端口在监听，但隧道没建立（程序开着、没点连接） |
| `doh_blocked` | DoH 被阻断（本工具最有价值的判定） |
| `upstream_502` | 上游节点拒绝 |
| `region_blocked` | 只是地区封锁 |
| `unknown` | 未匹配到已知问题 |

## 检查项

| # | 检查 | 作用 |
|---|---|---|
| 1 | 系统代理配置 | 读注册表 / `networksetup` / 环境变量，确认代理有没有被启用 |
| 2 | 代理端口监听 | 区分「客户端没起来」和「起来了但连不上」 |
| 3 | 经代理访问目标 | 拿真实状态码，这是判断链路是否可用的唯一硬指标 |
| 4 | DoH 端点可达性 | 三个 DoH 端点逐个测，定位是不是它被断 |
| 5 | 普通 UDP DNS 对照 | 关键对照组：DoH 挂了但 UDP 正常 = 定向阻断 |
| 6 | 直连对照 | 判断是「地区封锁」还是「网络不通」 |
| 7 | 代理出口 IP | 确认流量真的出国了，而不是走了国内中转 |

## 状态码怎么读

| 返回 | 含义 | 下一步 |
|---|---|---|
| `401` | ✅ 链路通了，只是请求没带认证 | 无需处理 |
| `403` + `unsupported_country_region_territory` | 走的是直连，被地区封锁 | 代理没生效 |
| `502` | 本地代理活着，**上游节点拒绝 / 不可达** | 查 DNS 解析、订阅状态 |
| `000` | 超时 / 连接被重置 / TLS 握手失败 | 端口没监听＝客户端没起来；端口在监听＝隧道没建立（见 `tunnel_down`） |

**`401` 和 `403` 的区别是判断代理是否真正生效最可靠的办法**——`401` 说明请求已经到达目标服务器了。

## 各客户端怎么改 DNS

| 客户端 | 位置 |
|---|---|
| **Clash Verge / Verge Rev** | 设置 → 覆写（Override）→ 打开「覆写 DNS」 |
| **FlClash / 各类套壳** | 设置 → 覆写 → Override Dns |
| **Clash for Windows** | Settings → 覆写，或直接改 `config.yaml` 的 `dns` 段 |
| **GlobalFast / FlClash 套壳** | 界面通常没有 Override Dns 开关；需同时检查 `%APPDATA%\GlobalFast\config.yaml` 与 `profiles\*.yaml` |
| **mihomo 裸配置** | 直接改 `config.yaml` |

改的时候注意三点：

1. **`proxy-server-nameserver` 是命门**，它专门负责解析节点域名
2. **`nameserver` 也要一起换**，否则网页解析同样会卡
3. **`fallback` 里如果有 `tls://8.8.4.4`（853 端口）也要删**，TLS DNS 同样可能被阻断

### GlobalFast / 套壳客户端特别注意

实测 GlobalFast v3.x 的界面里找不到 Override Dns 开关，只改 `shared_preferences.json` 里的
`overrideDns: true` **并不足以保证生效**。这轮排障中出现了这些现象：

- `config.yaml` 已改成 UDP DNS，但核心仍在连 `doh.pub`（解析到 `1.12.12.12:443`）和阿里 DoH（`223.5.5.5:443`）
- `profiles\<id>.yaml` 订阅原文里仍保留 DoH；订阅更新会把它写回去
- 即使把顶层节点从「故障转移」改成直连真实节点，核心仍可能卡在解析阶段，完全不连接节点
- 打开 `external-controller: 127.0.0.1:9090` 后 9090 也没监听，说明套壳核心实际读取的配置路径可能与界面展示的不是同一个

排查这类客户端时建议：

1. **同时改** `config.yaml` 和 `profiles\*.yaml`，不要只改一个。
2. 订阅更新后重新检查；这类改动很可能被覆盖，需要再改一次。
3. 如果改完仍然只有 DoH 连接、没有任何节点连接，优先怀疑客户端缓存 / 内置配置路径，而不是继续换节点。
4. 用本脚本区分：`doh_blocked` 是 DNS 通道被封；`tunnel_down` 是端口在监听但隧道没建立。
5. 最省心的兜底：换一个配置路径透明、能直接编辑 `config.yaml` 的客户端，或直接在路由器 / 上层网络放行 DoH。

## 其他常见结论

脚本还会给出这几类判断：

- **「代理客户端没有真正启动」** — 端口没监听。Windows 上多半是没以管理员身份运行，装不了服务 / 驱动
- **「上游节点拒绝（502）」** — DNS 正常的情况下，基本就是订阅到期、流量用完或节点失效，去面板看
- **「只是地区封锁」** — 直连 403 且代理不通，需要一条能出国的通道
- **「未匹配到已知问题」** — 把完整输出贴到 issue

## 局限

- 只做**诊断**，不修改任何配置
- 第 4、5 项测的是**本机 DNS 环境**，不经过代理，所以「DoH 被阻断」不代表代理一定不可用（客户端改用 UDP DNS 后就能工作）
- 端口吞吐、DPI 特征识别等更深层的问题不在覆盖范围内
- macOS 的系统代理读取依赖 `networksetup`，只覆盖 Wi-Fi 与 Ethernet

## License

MIT
