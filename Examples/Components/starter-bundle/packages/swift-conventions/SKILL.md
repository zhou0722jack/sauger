---
description: Swift 6 并发安全、错误处理与可测试架构规范
---

# Swift 编码规范

1. 优先使用 Swift Concurrency（`async/await`、`actor`、`Sendable`）隔离可变共享状态，减少裸锁与隐式竞态。
2. 核心纯逻辑与平台 UI（SwiftUI / UIKit）严格分离，保证核心模块可在无 UI 环境执行完整单元测试。
3. 面向用户的错误消息保持准确、简洁、可操作，严禁输出本地绝对路径、原始令牌或内部密钥。
4. 跨平台文件操作统一使用 `URL` 与规范化相对路径，显式防御路径穿越与符号链接逃逸。

详细并发实践请参见 `references/concurrency.md`。
