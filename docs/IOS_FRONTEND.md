# Dots Bridge iOS 界面

使用原生 SwiftUI，最低 iOS 16。项目仍由 `ios/project.yml` 生成。沿用原来的 Bridge、OpenAI Connector、Keychain 和聊天记录格式。Windows 客户端与服务端不受影响。

## 使用

- **对话**　点顶部 Dot 头像展开连接状态、订阅数量和游标。左上角可切换通信模式。右上角菜单提供接收器控制、刷新、导出及清空本机记录。
- **消息**　点正文查看详情，长按复制。点击等待状态旁的刷新按钮，按请求 ID 查询进度。Webhook 接收与 Dot 回复分别显示。查看历史时，右下角显示返回最新消息的按钮和新增条数。
- **搜索**　点输入框左侧放大镜或在右上角菜单内搜索。支持正文、类型、请求 ID、事件 ID 和 Bridge 消息 ID。选择结果后定位并短暂高亮。
- **服务**　下拉刷新，展开 OAuth 参数和指令模板。订阅左滑后仍需确认才会删除。
- **配置**　连接信息需要保存。外观选项即时生效，可直接重播消息动效。预览只渲染本地样例，不写入消息历史或发起网络请求。系统开启「减弱动态效果」后，消息使用淡入。
- **日志**　可同时按级别和关键词筛选。左滑复制单条，右上角可复制或清空全部记录。

## 动画依据与实现边界

参考 [Swiftgram/Telegram-iOS 的 ChatMessageTransitionNode.swift](https://github.com/Swiftgram/Telegram-iOS/blob/ce4d535ae715c7c700b109d4f44d0cf528c10276/submodules/TelegramUI/Sources/ChatMessageTransitionNode.swift#L349-L415) 的发送时序和物理参数，独立实现 SwiftUI 版本。此处没有引入 Telegram 协议、上游 UI 框架、图形资源或第三方依赖。仅覆盖 Dots Bridge 已有的文字会话及相关界面，未移植 Swiftgram 中的通话、媒体、贴纸和多会话等功能。

| 项目 | 实现 |
| --- | --- |
| 弹簧 | 水平刚度 400、阻尼 40，速度为纵向的两倍。纵向刚度 300、阻尼 26，列表使用同一动画。 |
| 缩放 | 发送气泡以右下角为锚点，在 0.5 秒内先缩至 90% 再恢复，缩小阶段占 30%。 |
| 平滑 | 两轴各用独立的三次贝塞尔曲线，持续 0.3 秒。 |
| 淡入 | 0.16 秒，无位移和缩放，自动滚动不使用弹簧。 |

SwiftUI 自行计算弹簧收敛时间，滚动距离和键盘高度也会影响视觉结果。与上游的逐帧一致性未经验证。

## 构建与检查

在装有 Xcode、XcodeGen 的 Mac 上运行以下命令，或使用仓库已有的 Build iOS IPA 工作流。

```sh
cd ios
xcodegen generate
xcodebuild -project DotsBridge.xcodeproj -scheme DotsBridge -showdestinations
xcodebuild test -project DotsBridge.xcodeproj -scheme DotsBridge \
  -destination "platform=iOS Simulator,id=$SIM_ID" CODE_SIGNING_ALLOWED=NO
```

将 `SIM_ID` 设为上一条命令列出的可用模拟器 UDID。真机安装需要有效签名。

### 设备验收清单

1. 在小屏 iPhone、横屏 iPad 和超大字号下检查长文本、键盘避让、时间和双状态换行。
2. 无密钥时打开配置，返回对话确认输入草稿仍在。对照浅色、深色和减弱动态效果检查三种主题及动效。
3. 使用已授权的测试 Bridge 分别验证原生 API、WS、SSE 和 REST。检查进度、回复、推送、取消与超时查询，确认查询不会重发消息。
4. 打开多日历史，向上滚动时接收新消息。检查阅读位置、未读数、返回最新、搜索跳转和重新打开应用时的定位。
5. 取消清空记录、清空日志和删除订阅的确认框，核对数据保持不变。验证配置密钥在切换页面后重新隐藏。
