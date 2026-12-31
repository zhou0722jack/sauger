# Swift 6 并发参考

## Actor 与 Sendable 原则

- 跨并发域传递的值类型应显式遵循 `Sendable`、`Equatable`（与按需 `Codable`）。
- 仅在底层确有线程安全保障（例如私有串行锁保护内部状态）时使用 `@unchecked Sendable`，并在类型注释中说明不变式。
- 所有 UI 状态更新与 SwiftUI 绑定收敛在 `@MainActor`；文件 I/O、哈希计算和归档扫描放到后台任务执行，并响应 `Task.checkCancellation()`。
