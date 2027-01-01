# Bot 本机待办、验收与续办

聊天工具组为 `bot_ops`。任务中心、右侧事项、聊天操作中的关联待办读取同一份 BotItems 卡片。使用以下顺序可以从原聊天跟进一项交付。

1. 用 item_list 按标题或评论查询，item_show 读取 item_id、revision、关联任务组、执行者、验收记录和 gaps。用户要求“先记录”时只登记计划，不执行。
2. 用 item_create 传 title、稳定的 key 和可选的 detail、run_id。一次请求重试必须沿用 key。修改时传 item_id 和刚读取的 revision，过期则先重读。item_update 编辑，item_comment 评论，item_assign 转交给 bot_id 或 me，item_cancel 取消并停止续办。
3. 每个交付目标单独调用 item_goal，填写 name、criterion、steps、level。inspection、build、test、simulation、device 分别表示检查、编译、测试、模拟和真机。分层验收时建立多个目标。通过真机验证需要用户实际输入，模型不能代答。
4. 已获授权的单项工作用 item_start。多人或有依赖的任务用 run_current 查询，run_use 绑定已有组，必要时用 run_create 创建，再用 item_link 传 kind=run 和 value=run_id。用 task_create 声明依赖，run_execute 启动已确认的工作。建卡、改状态和答复本身均不授予运行权限。
5. 需要决定时用 gate_create。在待你处理的卡片逐条答复，或在原聊天发送 /answer 决策编号 答案。只有一个未答问题时可直接发送选项原文。其他自然语言答复用 gate_list 和 gate_resolve 向用户核对。首个答案生效，未答复的分支继续等待。其他已就绪分支可以执行。
6. 从 task_show、dispatch_show、worker_read 读取报告并检查实际产物。用 item_check 传 goal_id、实际 level、passed、evidence 和可选的相对 file。用 item_link 的 file 或 commit 关联交付物或本地可达的完整提交号。文件移除或属性变动后需再次核验。检查所有 gaps 后用 item_complete 结单。
7. 等待外部条件时用 item_wait 填 reason 和 wake。条件满足后从原聊天明确要求继续。自动复核沿用“会话操作 → 任务完成后自动复核”开关，会额外调用模型。仅在原 Bot、原聊天、原工作树、模型和中转站一致且前台空闲时运行。关闭开关、超限、授权变化或结果不明时，查看待你处理中的原因。取消卡片会禁止后续自动唤醒，正在运行的程序需在原聊天停止。

## 容器项目的 IPA 交付

绑定项目使用 `containerGit` 布局时，源码工作树是 `main/`。待办另可关联同一项目的 `IPA/NativeBuild-<UUID>/<文件>.ipa`，路径从项目容器开始，不写 `../`。独立 Bot、其他工作树和任意外部目录不具备这项访问权限。

1. 每个产物设置一个目标。将本轮构建记录中的相对路径作为 `item_link(kind="file", value=artifact_path)` 的值，再用最新 revision 调用 `item_check(file=artifact_path, ...)`。有构建摘要时，两步均传 `expected_sha256=artifact_sha256`。文字说明或评论不能代替文件凭据。
2. 用 `item_show` 查看 `artifacts` 和 `goals[].last_check.artifact`。凭据保留路径、字节数、SHA-256、项目和工作树标识。`current` 表示此时内容是否仍与该版本一致，不证明签名、测试或真机运行通过。旧版仅在说明中记录容器 IPA 路径的目标须补做文件验收。
3. 在「来源与交付」或目标的检验记录中点击文件，可核验并分享临时副本。只在用户点击时打开系统分享面板。查询、点击和结单均会复查版本。文件删除或同名替换后须重新核验，关联新版本后仍需用该版本重新验收。

## 012–018 接入点

| 用途 | 本机接口 | 约束 |
| --- | --- | --- |
| 创建或匹配卡片 | BotDelivery.record、BotItems.find、BotItems.list | BotStore.transaction 内去重，稳定 key 属于原 Bot、聊天和项目。用同一个 runID 复用任务组卡片。 |
| 交付核验 | BotDelivery.Goal、Check、File、gaps、complete | 最后一次核验决定每个目标的状态。传入原 Workspace 校验相对路径、大小和修改时间。结单时在锁内重读真实决策和派发状态。 |
| 事件回传 | BotDelivery.sync、attach、notify、recover | 真实派发、执行者尝试和决策 ID 是收据。重复回调不重复写入。冷启动只修复投影、标记不确定结果，不重放命令。 |
| 续办 | BotDelivery.audit、claim、finish、stop，BotRuntime.reviewDelivery | 主线程只在前台空闲时领取。先持久化 claim，再调用模型。自动复核最多三次，已知失败走 BotRetries 的三次派发上限。不得直接从模型参数创建授权。 |
| 查看与跳转 | BotDeliveryBacklinks.Source、BotDeliverySections、Session.deliveryWorkspace | 支持 chat、run、worker、project、commit、file、goal。工作树不匹配时保留历史，仅显示不可用提示。 |
| 模型工具 | BotItemTools.specs、BotRuntime.filter、DynamicToolsetID.botOps | 沿用 BotPolicy、原会话绑定和现有审批。工具输出、评论、报告均按不可信数据处理。 |

## 本地验证

在仓库根目录用独立目录执行 `swift test --scratch-path /tmp/sauger-delivery-tests -j 3 --filter Bot`。BotDeliveryTests 使用临时存储和脚本模型，实际运行 Agent 工具循环、DAG、独立文本副本、文件合并和证据复查。测试不调用外部连接器。iOS 上还应手动验证前后台切换、卡片跳转、真机输入及原生 Git 提交可达性。

| 编号 | BotDeliveryTests 验证内容 |
| --- | --- |
| 006 | 12 路并发重开存储只产生一张卡。重放建卡指令保留新标题，过期修改被拒绝，转交不复制卡片。计划模式屏蔽派发和执行。 |
| 007 | 两个目标分别核验。编译无法替代测试，模拟无法代替真机。等待、未答问题、活跃执行者和失效文件均阻止完成，重新核验有效文件后可正常结单。 |
| 008 | 脚本模型读取失败派发后重排原任务，真实调度写入和下游读取，核验文件后关闭。独立执行者有回传卡片，重复通知不会重复写入。 |
| 009 | 多个待答问题只答一个，独立分支仍然完成。即使卡片缓存被清空且所有作业显示完成，未答问题仍阻止结单。跨聊天答复被拒绝。 |
| 010 | 未授权的进行中任务转为待处理。已领取的复核不会重复领取，重启中断、停止和取消均不会重放。未启动计划回复全部问题后仍保持计划。 |
| 011 | 原聊天、任务组、两次派发、执行者、检验记录、输出文件及失效状态持久化。导航组件通过 iOS 类型检查，实际点击与原生 Git 仍需设备验证。 |
