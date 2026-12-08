首个可用版本。

## 功能

把「节点能 ping 通、代理却返回 502」这类问题拆成 7 个可判定的检查项：

1. 系统代理配置
2. 代理端口监听
3. 经代理访问目标站点（401 / 403 / 502 / 000）
4. DoH 端点可达性
5. 普通 UDP DNS 对照
6. 直连对照
7. 代理出口 IP 归属

输出一条可以直接执行的修复建议，并给出 `verdict.code` 供脚本调用。

## 平台

- `campus-net-doctor.ps1` — Windows PowerShell 5.1+（文件带 BOM，兼容中文）
- `campus-net-doctor.sh` — macOS / Linux（LF 换行）

两个版本检查项一致，都支持 JSON 输出（`-Json` / `--json`）。

## 典型场景

校园网封了 DoH，客户端用 `https://doh.pub/dns-query` 解析节点域名 → 解析超时 → 所有节点都连不上 → 表现为 502。

这个故障极具误导性：手动 ping 节点是通的、TLS 也能握手，因为系统 DNS 走的是 UDP 53，只有客户端那条 DoH 通道断了。修法是把 `proxy-server-nameserver` 换成 UDP DNS。

## 验证

两个脚本都在真实环境跑通后才发布：

- Windows 版：`401` 判定、JSON 结构、退出码均已验证
- Shell 版：`bash -n` 语法检查 + `--json` 输出经 `json.load` 解析验证
