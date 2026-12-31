# GitHub MCP 连接器示例

该组件演示标准远端 HTTPS Streamable HTTP MCP 清单配置：

- 仅声明密钥槽位 `GITHUB_MCP_TOKEN`，实际令牌在「组件中心」填入并由系统 Keychain 隔离保存；
- 通过 `allowed_hosts` 限定允许访问的主机范围；
- 在首次调用远端工具前仍会经过用户确认提示。
