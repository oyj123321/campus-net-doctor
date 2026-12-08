# v1.0.2 — 文档补充：套壳客户端的配置路径陷阱

这版不改诊断逻辑，只补充一轮 GlobalFast / FlClash 套壳客户端的实测排障结论。

## 新增说明

- GlobalFast v3.x 界面里找不到 Override Dns 开关；只改 `shared_preferences.json` 的 `overrideDns: true` 不足以保证生效。
- `config.yaml` 与 `profiles\*.yaml` 需要同时检查；订阅更新会把 DoH 配置写回。
- 如果核心仍只连 `doh.pub` / 阿里 DoH，且不连接任何节点，优先怀疑客户端缓存或内置配置路径，而不是继续换节点。
- 修正 `000` 状态码说明：它也可能是 TLS 握手失败；端口在监听时对应 `tunnel_down`。
- 保留 `verdict.code` 表与 `tunnel_down` 判定，使用方式不变。

## 仍然适用

诊断脚本的 7 项检查、`-Json` 输出、`verdict.code` 与状态码速查表均保持不变。
