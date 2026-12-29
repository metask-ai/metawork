# 按功能查文档

先看要改的功能在哪一行，只读列出的章节。产品范围另见[产品需求](requirements.md#5-产品功能需求)，界面另见 [UI 设计规范](ui-design.md)。

| 要改什么 | 先读 | 涉及时再读 |
| --- | --- | --- |
| 发消息、排队、停止 | [消息准入](product-architecture.md#22-workspace-与-task-admission) | [队列交互](ui-design.md#81-slashcommand-与-skill-draft)、[输入协议](renderer-bridge-contract.md#输入停止与上下文整理) |
| 重启、恢复、共享会话 | [恢复](product-architecture.md#46-conversation-attachment-recovery)、[共享会话](product-architecture.md#410-共享会话) | [恢复时的连接器](product-architecture.md#task-恢复目录刷新与关闭)、[持有和让出](agentcore-integration.md#持有和让出共享会话) |
| 连接器：添加、登录、停用 | [MCP](product-architecture.md#25-mcp-authority) | [登录与恢复](product-architecture.md#oauth-发现同意与事务恢复)、[设置界面](ui-design.md#54-mcp-服务) |
| 回复、工具分组、翻页 | [输出协议](renderer-bridge-contract.md#run-输出活动与记录) | [对话渲染](ui-design.md#72-agent-对话渲染机制)、[快照传输](renderer-bridge-contract.md#2-productdelivery-与-snapshot-transport) |
| 项目、附件、文件变更、预览 | [工作区](requirements.md#51-工作区)、[附件](product-architecture.md#26-文件-attachment-staging) | [变更记录](product-architecture.md#44-file-changes-artifact-transaction)、[预览与成果](ui-design.md#12-文件预览文件变更与结果文件) |
| 账号、模型、请求取消 | [登录](account-architecture.md#5-metask-oauth-与-identity-合同)、[模型](product-architecture.md#21-models-aggregate-与-account-handoff) | [协议](completion-architecture.md#3-provider-与协议)、[取消](completion-architecture.md#6-取消与生命周期) |
| 技能、Office、工具审批 | [技能](product-architecture.md#24-skill-authority-与本地资产)、[审批](requirements.md#55-审批与输入) | [工具](agentcore-integration.md#host-tools)、[审批界面](ui-design.md#10-权限策略) |
| 定时任务、消息页 | [定时任务](product-architecture.md#23-scheduled-task)、[消息页](product-architecture.md#210-消息收件箱) | [定时协议](renderer-bridge-contract.md#定时任务)、[消息协议](renderer-bridge-contract.md#inbox-commands) |
| 保存、删除、改数据格式 | [放哪里](data-storage.md#1-先分种类)、[改格式](data-storage.md#6-改格式) | [落盘](filesystem.md#5-落盘)、[SQL](storage-architecture.md#3-backend-neutral-sql-contract)、[过渡兼容](transition-compatibility.md#登记表) |
| 模块归属、进程、安全、日志 | [模块归属](project-structure.md#2-稳定源码根)、[进程](architecture.md#5-部署状态与故障域) | [安全边界](architecture.md#6-安全边界)、[日志隐私](logging.md#5-隐私) |
| 升级 SDK、换依赖 | [Native SDK](architecture.md#35-native-sdk)、[AgentCore ABI](agentcore-abi-v1.md#1-范围与机器真源) | [调用与恢复](agentcore-abi-v1.md#3-调用与恢复验收) |
| 发版、安装、应用内更新 | [发布流程](release.md#从版本提交到正式产物)、[更新](product-architecture.md#28-应用内更新) | [macOS](macos-distribution.md#正式-dmg)、[Windows](windows-distribution.md#签名边界) |
| 选测试、判断能否交付 | [选验证入口](validation.md#按失败模式选择验证入口) | [测试归属](validation.md#测试归属)、[没验证的](validation.md#未闭合验证缺口) |
