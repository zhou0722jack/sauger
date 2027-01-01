# 待办附件、接手与恢复

## 016 在任务中心或右侧事项里处理评论和问题

- 点「添加本机附件」，可选截图或照片、文件、报告和日志。图片会重编码去掉原图元数据。文件沿用聊天导入限制，支持最多 256 KiB 的 UTF-8 文本、20 页以内的 PDF 和图片。每个附件最多 4 MiB，每条评论最多 4 项、总共 8 MiB。允许仅发附件。
- 导入日志会自动遮盖常见凭据、部分私有路径和邮箱，扩展名为 .log 的文本同样处理。预览后再保存，自动遮盖无法识别所有业务敏感信息。含私钥的文本会被拒绝。附件与卡片都保存在本机，评论历史里可点开预览。
- 勾选「转交时允许接手 Bot 的模型读取这些附件」才会在转交复核中发送对应文件。该选项随评论保存，后续转交同样适用。整次接手仍受单轮 4 项、8 MiB 限制，超限会在发送前停止并提示。默认关闭。
- 在任务组的排队或就绪步骤上添加决策。每题可独立设置单选、多选或自由回复，推荐项只作标记。工具 gate_create 的 mode 可取 single、multiple、free，options 按行提供，recommended 必须是本题某一项。省略 mode 沿用可自由补充的旧行为。
- 在决策卡、聊天确认面板或原聊天用 `/answer 决策编号 答案` 回复。多选每行一项。首次决定落盘后不能被其他答复覆盖。「稍后处理」保留阻塞关系，可从决策列表回看、答复、查看待办历史并返回相关聊天。

## 017 转交给另一名本机 Bot 或用户

在待办详情的「负责人」里选择接收 Bot，或让 Bot 调用 item_assign 后在确认面板选择「转交」。同一张卡保留验收标准、证据、评论、附件、进度和来源链接。选择「我」则进入待你处理，撤销之前待办的续办授权。

每次更换 Bot 会产生一个独立的转交编号。编号先写入原卡，再进入 BotWake 队列，重启补发沿用同一编号。通知邮件只用于提示。只有转交唤醒事件会发起接手复核。原 Bot 的自动复核、后续派发和迟到结果都需核对当前归属。已启动的外部程序需要用户在原聊天中停止。

接收 Bot 在「事件唤醒」中打开与当前工作位置和中转站匹配的「自动处理到期事件」后，可在前台空闲时自动接手一次，也可手动点「立即处理」。接收方需要启用且具备自动批准权限。原卡属于项目时，双方须在相同工作树和中转站。独立空间只转交卡片数据，接收 Bot 仅能读取自己的工作空间。待答问题阻塞全部分支、待办暂停、正在等待外部条件或原执行者尚在工作时不领取。

复核使用接收 Bot 的模型，可能产生费用。模型会收到任务说明、验收进度、最近记录以及用户选择的可转交附件。它可继续只读检查、分析和报告，结果回写到原卡并关联接收方聊天。不会继承原 Bot 的执行、连接器、工作树写入权限或原聊天历史。原任务组保留来源绑定。中断或失败的接手需先核对实际结果才可手动重排。

### 在接收方授权续办

1. 打开接收方任务中心的原卡，点「授权接收方继续执行」。检查接收 Bot、工作空间、中转站、模型和具体步骤。已关联任务组时只列出就绪和等待前置步骤的任务。没有任务组时由用户填写本次指令，待办内容和模型答复都不能自行授权。
2. 点「确认并继续执行」授予一次执行权限。尚未复核时只领取原转交事件一次，使用只读工具完成复核并保存记录，随后单独领取用户授权。已复核的待办可以直接执行。仅启用自动事件处理、接收通知或原 Bot 具有写权限都不会触发写入。
3. 接收方须启用并允许自动批准与委派。每一步都核对本次授权、接收方配置、目录身份和计划。接收方在隔离文本副本中修改，合并前重新核对权限。执行不开放命令、外部连接器、嵌套派发或自动提交。原任务组继续使用同一份依赖和派发记录，已完成步骤不会重跑。
4. 结果回填原卡和接收方聊天。任务组全部完成且原验收条件仍满足才可自动结单。独立步骤或仍缺验收证据时保留实际执行结果，等待用户核对。可在原卡点「撤销接续授权」停止后续派发和未合并写入。已合并的修改会保留。
5. 未领取的单次授权可在复核已确认完成后恢复。执行中断、事件结算不明、任务组变更、暂停、重新转交或权限变化时停止续办，核对现场后须重新授权。

### 转交与中断核对

- 转交后，即使接收方有完整权限，也不能从其他聊天用 item_start 替换接手事件。复核完成后仍须从原卡授权。原执行者的工具调用、模型请求、合并、完成记录和自动提交会核对当前负责人、授权批次和执行尝试。若旧执行者迟到，待办会提示核对中断，系统不会采纳其迟到的完成声明。
- 任务组仍保留在来源 Bot。遇到派发中断，先核对工作树、已合并文件及远端操作。进入来源 Bot 的「重试与清理」，核对具体任务和派发次数，再确认重新排队。核对记录只适用于该次派发。再次中断时必须重新核对，既有历史和重试次数会保留。
- 重新排队不会启动任务或恢复旧授权。回到接收方的原卡，核对剩余任务并重新确认单次授权。复核期间暂停会阻止继续读取文件或发起下一轮模型请求，包括网络重试。正常结单或记录等待条件后只允许文本收尾。
- 回归测试见 BotWorkerPermitTests 和 BotRecipientExecutionTests。四项审计复现的测试名分别为 testAuditSenderTransferBeforeMerge、testAuditPauseDuringReview、testAuditStandaloneHandoffStartWithoutGrant 和 testAuditInterruptedThenManualRequeue。

## 018 前台恢复和暂停

- 启动时核对派发、执行者尝试编号、所属 Bot、聊天、工作树指纹、模型和中转站。执行者已经写入明确成功结果时可补记完成，依赖项随之就绪。没有精确匹配的完成记录时保留中断并提示核对。已领取但未完成的复核不会自动重放。
- 回到前台时沿用现有 Session.tickBots 和 BotDelivery.claim。只在原聊天、原环境、自动复核已启用且空闲时续办。用户可以随时在卡片中暂停。解除暂停不会清除等待条件，也不会重新授权已中断的操作。已取消的卡片不会因迟到回调恢复。
- 等待外部条件时记录原因和唤醒条件，满足后在关联聊天明确请求继续。应用不承诺在 iPadOS 挂起期间运行。
- 本地验证可在仓库根目录执行 `swift test --scratch-path /tmp/sauger-bot-016-tests -j 3 --filter BotItemContinuationTests`，或将筛选器改为 `Bot` 运行关联回归。使用离线脚本模型、真实工具循环和临时存储，不连接外部服务。
- 设备验收应覆盖照片图库与文件选择、PDF 预览、问题多选与历史导航、打开接手聊天、前后台切换以及在复核和执行中强退后再次打开。确认暂停、取消、中断提示、待答分支与接手事件数量。

## 接入文件

| 编号 | SaugerCore | App |
| --- | --- | --- |
| 016 | BotItems.swift、BotItemAttachment.swift、BotDecision.swift、BotGates.swift、Tools.swift、BotDeliveryContinuation.swift | AttachmentPicker.swift、BotItemComment.swift、BotItemsView.swift、BotPanelView.swift、BotGatesView.swift、BotDecisionChoices.swift、BotDeliveryView.swift、SaugerApp.swift |
| 017 | BotItemHandoff.swift、BotRecipientGrant.swift、BotRecipientExecution.swift、BotItems.swift、BotItemTools.swift、BotWake.swift、BotDAG.swift、BotRuntime.swift、Agent.swift | Session.swift、BotItemsView.swift、BotWakeView.swift、BotRecipientAuthorization.swift |
| 018 | BotDeliveryRecovery.swift、BotDelivery.swift、BotDeliveryContinuation.swift、BotDAG.swift、BotRuntime.swift | Session.swift、BotItemsView.swift |

核心测试位于 `Tests/SaugerTests/BotItemContinuationTests.swift` 和 `Tests/SaugerTests/BotRecipientExecutionTests.swift`。执行 `swift test --scratch-path /tmp/sauger-bot-017-tests -j 3 --filter BotRecipientExecutionTests` 可单独复核接收方续办。并行开发时可复制 Package.swift、App、Sources、Tests 和 Examples 到独立临时目录后运行。Examples 提供组件回归所需的样例。
