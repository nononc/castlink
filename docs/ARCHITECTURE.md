# 架构设计

## 1. 概述

CastLink 将 iPhone 的 CarPlay 车载界面投射到车机。系统由三部分组成：

- **内容源**：在手机本机接收车载界面的画面与声音，输出统一的媒体帧。
- **会话编排**：将一个内容源与一个接收端相连，负责生命周期、重连与收尾。
- **接收端**：按车机或浏览器支持的协议发送媒体帧，并回传触控、按键等输入事件。

架构采用端口与适配器（六边形架构）：

- 内容源与接收端以插件形式接入，二者可任意组合。
- 各协议的解析、封包与状态机为不含 I/O 的纯 Swift 模块。
- 网络、编码、时钟、存储、蓝牙等平台能力抽象为端口，分别由真实适配器和仿真适配器实现。

## 2. 分层

```
┌───────────────────────────────────────────────────────────────┐
│ App 组合根 (App/CastLinkApp) · 界面 (Sources/AppUI)            │
├───────────────────────────────────────────────────────────────┤
│ 展示层 (Sources/Presentation)                                  │
│   界面文案 · 首页状态 · 投屏记录 · 诊断记录                    │
├───────────────────────────────────────────────────────────────┤
│ 应用核心 (Sources/AppCore)                                     │
│   CastController · 设备发现 · 设置 · 失败归因                  │
├───────────────────────────────────────────────────────────────┤
│ 会话编排 (Sources/CastLinkCore)                                │
│   SessionCoordinator · MediaFrame · InputEvent · RuntimeEnv   │
├────────────────────────────┬──────────────────────────────────┤
│ 内容源插件                 │ 接收端插件                        │
│   CarPlayLoopbackSource    │   EasyConnReverseSink             │
│   CarPlaySameDeviceSource  │   CarLifeSink                     │
│                            │   BrowserReceiverSink             │
├────────────────────────────┴──────────────────────────────────┤
│ 协议模块 (Sources/Protocols/*，无 I/O)                         │
│   IAP2 · RTSPMessage · CarPlayPairing · CarPlayCrypto ·       │
│   CarPlayScreenStream · EasyConnProtocol · CarLifeProtocol ·  │
│   BinaryPlist · TLV8 · OPACK · WebSocketCodec · VideoFraming  │
├───────────────────────────────────────────────────────────────┤
│ 端口 (Sources/CastLinkPorts)                                   │
│   TimeSource · RandomSource · Transport · TransportFabric ·   │
│   DatagramFabric · ServiceBrowser · ServiceAdvertiser ·       │
│   VideoEncoderFactory · AudioCapture · KeyValueStore ·        │
│   ConnectivityMonitor · BluetoothCarConnecting                │
├────────────────────────────┬──────────────────────────────────┤
│ 真实适配器                 │ 仿真适配器 (Sources/Simulation)   │
│   AppleNetworking          │   InMemoryFabric                  │
│   PosixNetworking          │   InMemoryDatagramNetwork         │
│   AppleMedia               │   InMemoryServiceDirectory        │
│   SystemRuntime            │   VirtualClock                    │
└────────────────────────────┴──────────────────────────────────┘
```

依赖规则：

- 依赖方向自上而下，端口层不依赖任何其他模块。
- 协议模块、内容源与接收端只依赖端口层与 `CastLinkCore`，不引用 `Network`、`VideoToolbox`、`CoreBluetooth` 等平台框架，
  因此可在 Linux 上编译并运行测试。
- 真实适配器与仿真适配器实现同一组端口，可互换。真实适配器仅在组合根（`App/CastLinkApp`）接入。
- `CarPlaySameDeviceSource` 及其配件通道桥接属实验性模块，可整体裁剪（登记于 `Tools/ci/removable.txt`）。
- 部分协议模块含改写自其他开源项目（CarWithin、DashCast.Ford、pyatv）的代码，出处与许可见 `THIRD_PARTY_NOTICES.md`。

模块与目录的对应关系见 [PACKAGE-LAYOUT.md](PACKAGE-LAYOUT.md)，图示见 [DIAGRAMS.md](DIAGRAMS.md)。

## 3. 核心数据类型

内容源与接收端之间只传递以下两种类型（定义于 `Sources/CastLinkCore`）：

```swift
enum MediaFrame {
    case video(VideoFrame)   // 已编码的 H.264 / H.265 访问单元（Annex-B）、时间戳、关键帧标记
    case audio(AudioFrame)   // PCM 或已编码音频、时间戳、声道数、采样率、音频通道
    case meta(StreamMeta)    // 分辨率、帧率、方向变化等
}

enum InputEvent {
    case touch(TouchEvent)   // 触控；坐标为画面内的归一化比例（0…1）
    case rotary(RotaryEvent) // 旋钮
    case key(KeyEvent)       // 按键
    case siri(SiriEvent)     // 唤起 Siri
    case nightMode(Bool)     // 车机昼夜模式
    case keyframeRequest     // 接收端请求关键帧
}
```

## 4. 接口

以下为节选，完整定义见 `Sources/CastLinkPorts` 与 `Sources/CastLinkCore/Plugins.swift`。

### 4.1 端口

| 端口 | 职责 | 真实适配器 | 仿真适配器 |
| --- | --- | --- | --- |
| `TimeSource` | 当前时刻与定时器 | 系统单调时钟 | `VirtualClock` |
| `RandomSource` | 随机字节 | 系统随机源 | `DeterministicRandom` |
| `Transport` / `TransportListener` / `TransportFabric` | 字节流连接的建立、监听与收发 | `Network.framework`、BSD 套接字 | `InMemoryFabric` |
| `DatagramFabric` / `DatagramSocket` | UDP 数据报 | `PosixDatagramFabric` | `InMemoryDatagramNetwork` |
| `ServiceBrowser` / `ServiceAdvertiser` | 局域网服务发现与广播 | Bonjour | `InMemoryServiceDirectory` |
| `VideoEncoderFactory` / `VideoEncoder` | 视频编码 | `VideoToolbox` | `SyntheticVideoEncoderFactory` |
| `KeyValueStore` | 键值存储 | `UserDefaults` | `InMemoryKeyValueStore` |

```swift
protocol TimeSource {
    func now() -> Instant
    func schedule(after: TimeSpan, _ work: @escaping @Sendable () -> Void) -> CancelToken
}

protocol Transport {
    func send(_ data: Data) async throws
    var incoming: AsyncStream<Data> { get }
    func close() async
}

protocol TransportFabric: TransportConnector {
    func listen(on endpoint: TransportEndpoint) throws -> any TransportListener
}
```

`RuntimeEnv` 汇集一次运行所需的全部端口（`clock`、`random`、`fabric`、`datagrams`、`serviceBrowser`、`serviceAdvertiser`、
`videoEncoders`、`connectivity`、`localAddresses`、`notes`），由调用方注入。

### 4.2 内容源

```swift
protocol ProjectionSource {
    var id: SourceID { get }
    var capabilities: SourceCapabilities { get }
    func start(prefer: NegotiatedFormat, env: RuntimeEnv) async throws -> AsyncStream<MediaFrame>
    func inject(_ event: InputEvent) async
    func reformat(to format: NegotiatedFormat) async -> Bool
    func stop() async
}
```

| 实现 | 说明 |
| --- | --- |
| `CarPlayLoopbackSource` | 在手机本机充当车载界面的接收端，包含控制面、画面流与事件通道；跨平台 |
| `CarPlaySameDeviceSource` | 在 `CarPlayLoopbackSource` 之上增加配件通道、`/auth-setup` 以及 UDP 音频与对时；实验性 |

### 4.3 接收端

```swift
protocol ProjectionSink {
    var id: SinkID { get }
    var capabilities: SinkCapabilities { get }
    func discover(env: RuntimeEnv) -> AsyncStream<DiscoveredPeer>
    func peerEvents(env: RuntimeEnv) -> AsyncThrowingStream<PeerEvent, any Error>
    func connect(to peer: DiscoveredPeer, env: RuntimeEnv) async throws -> any SinkSession
}

protocol SinkSession {
    var negotiated: NegotiatedFormat { get }
    func receiverAccepted() async
    func send(_ frame: MediaFrame) async throws
    var inputEvents: AsyncStream<InputEvent> { get }
    func closed() async
    var formatChanges: AsyncStream<NegotiatedFormat> { get }
    var presenceChanges: AsyncStream<SinkPresence> { get }
    var audioOutputChanges: AsyncStream<SinkAudioOutput> { get }
    func pauseAudio() async
    func resumeAudio() async
    func teardown() async
}
```

| 实现 | 说明 |
| --- | --- |
| `EasyConnReverseSink` | 亿连（EasyConn），Wi‑Fi 反向连接 |
| `CarLifeSink` | 百度 CarLife，七通道 |
| `BrowserReceiverSink` | 浏览器接收端：HTTP、WebSocket、WebCodecs / MSE、WebAudio |

接收端实现须遵守以下约定：

- `connect` 返回只表示握手完成。编排器核对目标、应用声音策略后才调用 `receiverAccepted()`；直接使用宿时由调用方确认。
- `closed()` 在会话判定对端已断开时返回（默认实现一直等待至被取消）。画面静止时编排层不调用 `send`，需依靠该接口感知断开。
- `send` 所在任务被取消时应尽快返回，是否抛错均可。
- 亿连通过 `PictureAdmittingSession` 报告画面是否入队。`cast.picture.first` 与等待首图的界面以接纳为准；
  源端计量、预览和被拒的 IDR 都不算首图。入队不代表网络写成或车机已经显示。
- `teardown` 始终在已取消的任务中调用：告别消息可发则发，不得等待；连接、监听端口、定时器与任务必须照常释放。
- 包装会话的装饰层须原样转发 `receiverAccepted()`、`closed()`、`presenceChanges`、`formatChanges`、音频状态与音频控制接口。

**蓝牙到局域网的交接。** `BluetoothCarPicker` 在前台恢复扫描时，若一个只凭名字识别的陌生候选已有一整个
让先期没有新广播，须重新听到它。补全旧包资料不刷新广播时刻。已认出的车、带服务的广播和系统不重复
上报的后台扫描不受此限。GATT 待写按外设与特征对象归属，旧外设的可写通知不能取走当前待发块。

用户已发起蓝牙连接时，局域网公告和停扫前排队的蓝牙广播仍更新清单，但不另起自动连接抢占目标。
从点按到连接器第一次报「在办」最多让出 3 秒；已经在办的以实际收场为准。这个保护不改变自动连接开关。
已有保存的热点、正在经蓝牙询问最新信息时，允许同一车机键的目标提前从局域网直连；迟到的取回结果不重启投屏。

车机答「网已通」不代表手机已经得到可用地址。新网络仍在发现、蓝牙交接仍有效且没有匹配候选时，
`CastController` 在当前局域网短等最多 3 秒，不另外发起蓝牙请求；点名的编号到达即可继续。
没有明确目标时，交接前刚出现的唯一候选也从出现时算满 3 秒，之后重新取当前清单；稳定单车不额外等，
候选不唯一就不自动选择。搜满一轮只结束等待，仍按当前网段过滤遗留的旧网公告。
DNS-SD 中 TXT 和端口先到时继续等地址；同一地址的最后一份
记录撤销后，若没有其他地址则撤回列表项，地址回来再报出现。列表变化本身不拆已建立的会话。

## 5. 会话编排

`SessionCoordinator.run(source:sink:peer:env:…)` 执行一次投屏：连接接收端，按协商格式启动内容源，逐帧转发媒体帧，
将输入事件回注内容源，并负责重连与收尾。编排层不依赖具体协议与具体内容源。

### 5.1 生命周期与取消

- **及时感知断开。** 无帧可发时，发帧循环同时等待三类事件：内容源产出新帧、当前会话报告断开（`closed()`）、链路掉线。
  发送受阻时，发帧任务可被单独取消，在途的 `send` 随之取消，不依赖连接自身的停滞检测。帧按需向内容源拉取；
  拉取期间会话断开时，该帧留给下一条会话。
- **发送受阻期间的排队可观测。** 内容源与发帧循环之间的帧流不设上限；`send` 受阻解除后，排队的帧按序照发。
  对时间戳为到达时刻的内容源（`SourceCapabilities.videoStampedOnArrival`），发帧循环在交帧前计算该帧已等待的时长，
  等待超过 250 ms 的各段记为 `session.video.waited`（`VideoWaitWatch`）。此项只观测，不丢帧。
- **收尾与停止不被阻塞。** 回注事件（触控、按键、会话结束时为仍按下的触点补发的取消事件、重连后的关键帧请求）
  进入同一队列，由单一任务按序送入内容源；编排层不等待 `source.inject` 返回。会话收尾在已取消的任务中进行。
- **停止立即生效。** 停止即取消 `run` 所在任务；所有等待点（等待热点、重连退避、等待下一帧）均响应取消。

对应用例：`Tests/FaultInjectionTests` 中的 `IdleSourceDisconnectTests`、`StopNeverHangsTests`、`StuckSendTests`。

### 5.2 触控仲裁

触控有两个来源：接收端屏幕（会话的 `inputEvents`）与手机端预览（`SessionCoordinator.previewTouch(_:)`）。
二者进入同一回注队列，入队前由 `TouchArbiter` 仲裁：

- 先按下的一方取得操作权，直至其全部触点抬起；期间另一方的触控不转发，被拒绝的那次触控整段作废。
  旋钮、按键、昼夜模式等非触控事件不参与仲裁。
- 仲裁与入队在同一把锁内完成（`InputRouter`），两方事件在队列中的顺序与调用顺序一致。
- 预览入口为非阻塞调用，可在任意线程调用，并即时返回结果（`PreviewTouchOutcome`）。自 `run` 报告 `.streaming`
  起至 `run` 退出止接受预览触控，重连期间同样接受。
- 一方中途消失（接收端会话断开、预览关闭、投屏结束）时，编排层为其仍按下的触点补发取消事件。
- 触控位置以画面内的比例表示，原样传递；预览的显示方式与旋转由界面层处理。
- 浏览器的 WebCodecs 与 MSE 会话都不能用纯参数包放开触控。等图期间按下的手指，即使中途出图也要先抬起再按。
- 回注积压时，每指保留必要的远点。正常抬手前若确实收过明显的折返移动，且末点与抬手吻合，再保留这一个
  仍按下的末点。这样只取最后按住位置和读取抬手坐标的两类接收端都能得到回程位置。没有移动样本就不补造，
  抖动门槛仍为 8 像素。取消、同槽重按和换布局不补回程，按键不越过前面的移动。没有积压时逐条发送。

亿连触摸回注到车载界面时，使用同一个手机单调钟，会话结束最多输出两条聚合诊断，不记录坐标、按键、设备标识
或每次操作的时间戳。分位数按毫秒统计，超过 255 ms 采用稀疏分桶，最大值不分桶。

- `easyconn.touch.timing`：只统计当前连接上成功写完的 HID 触摸报告。`input` 是接收端插件收到触摸到
  回注出队，`hid` 是出队到 HID 写完，`sample` 是这份报告使用的最终采样到写完，`oldest` 从被合并掉的
  最早采样算起。每段有 `P50Ms`、`P95Ms`、`MaxMs`，另列样本数和两级队列分别合并了多少次移动。
- `easyconn.touch.follow`：仅当源声明 `videoStampedOnArrival` 时，观察 HID 写完后第一幅进入媒体队列的
  新画面的到达时间、该幅写完时间及随后车机下一次取帧，分段计数。多次触摸只等同一幅时从最早那份报告算一次。
  不跨连接、离屏或布局变更追踪。写完不代表系统已处理，下一幅和下次取帧也不证明操作已在车上显示。

对应用例：`SessionPreviewTouchTests`、`SessionTouchReleaseTests`、`TouchTimingTests`、`TouchReturnPointTests`、
`FullChainEasyConnTouchToCarPlayTests`。

### 5.3 音频

**音频开关。** 设置项「投屏时传输声音」的值在开始投屏时读取，并在该次投屏内保持不变（含重连与因布局变更的重建）；
投屏期间修改，下次投屏生效。关闭时：

- 控制器在内容源请求中标明不携带音频（`SourceRequest.carriesAudio`），车载界面内容源不向手机声明投屏音频，
  手机音频保持其原有输出路由。
- 接收端以 `AudioLeftToPhoneAware.leavingAudioToThePhone()` 的形式连接；亿连在首次及整体重建的会话被接纳后
  各请求一次切换至蓝牙音乐（`0x20210`）。仅恢复画面时不切音源。
- 控制器快照中的音频状态为 `SessionAudio.off(.leftToPhone)`。

**手机未提供音频。** 声明投屏音频后，是否建立音频流由手机在会话建立阶段决定。车载界面内容源在画面流建立时检查
音频流是否已建立，未建立时通过 `SourceActivity.phoneWithholdsAudio` 报告，快照中的音频状态为
`SessionAudio.off(.phoneSendsNone)`；手机随后建立音频流时恢复。

**音频占用与恢复。** 亿连车机将音频输出让给其他音源（如收音机）后，任一会话重新声明音频都会打断该音源。
编排层因此在一次投屏内记录音频输出状态：

- 当前会话报告被占用（`SinkAudioOutput.displaced`）或上层调用 `pauseAudio()` 后，该次投屏内自动重连建立的新会话
  在发送首帧前即被置为不出声。
- 恢复出声的途径：接收端在被占用的会话内报告归还；内容源的音乐停止一段时间后重新开始；内容源报告手机取回主音频。
  后两者经 `resumeAudio()` 重新声明。
- 重新起播的识别由 `AudioRestartWatch` 完成：音乐通道静音 1 秒以上（全零、低底噪或无数据包）后重新出现有效音频，
  即视为重新起播；持续发声与播报通道不计入。诊断记录为 `session.audio.returned by=restart quietMs=`。
- 被占用状态同时通知内容源（`ProjectionSource.setReceiverHoldsAudio`）。车载界面内容源据此在协议层取走主音频，
  手机暂停播放（可通过 `CarPlaySameDeviceConfig.yieldsMainAudio` 关闭）。用户在车载界面上重新播放时，手机取回主音频，
  内容源经 `audioReclaims()` 报告，编排层执行 `resumeAudio()`。
- `run` 的 `audioDisplaced` 参数表示该次投屏开始时即处于被占用状态。控制器只让紧接着自动连回同一台已知车机的
  投屏在 120 秒内继承该状态，换车和手动开投不继承。
- 上报的音频状态（`onAudioOutput`）为合成结果，被占用的记录优先于新会话自身的状态。
- 上述记录随 `run` 结束而清除，不持久化；接收端不跨会话保存音频状态。

每条会话可开始送帧时重新计静默，等网、握手和重连期间不计。已知限制：有声书、播客的句间停顿超过 1 秒时，
`AudioRestartWatch` 仍可能误判为重新起播。电话与语音助手音频属于独立通道，不计入音乐。

**亿连播报。** 停止应答不能证明车机已排空旧块或归还音频焦点。到期后在写入间隙发停止，不等音乐队列清空；
同类还有包待发或正在写时不抢先停。连续播报换格式时，`PromptPCM` 将新块换算成已声明的采样率和声道数。
如果下一句到来时，按已发送的 PCM 长度和本机时钟估算，前一句即使实时播放也仍有余量，则重开仍用原格式。
不延迟停止，不等待车端确认；过了估计末尾、明确暂停或换连接后按新句格式开轨。

流 100 的提醒与流 101 的提示可以进入同一播报轨。`AudioFrame.Origin` 区分原始来源和每次新开的流，
重采样余数与插值历史互不借用。仍按到达顺序发送，不主动混音。出现多路时 `easyconn.audio.sources`
记录各原始来源送到发送器的 PCM 时长、首块到最晚块末尾的本机跨度和来源切换次数，不表示车端实际同时播放。

**短乱序与缺样本。** 同机的 `100/alert`、`101/default` 未压缩 PCM，只有两侧等长且时间戳恰好跳过一块时，
才暂存后一包，等待预算为块时长的四分之一、最多 5 ms。等到缺块、再来更新的包或到期都会放行。
正常 TEARDOWN 时先交完已收的末块、等转发结束再摘掉通道；暂停、同类换线或取消时作废。
不延迟首包或顺序包，不改变反馈时钟、音乐、压缩音频及语音流的处理。
`carplay.udp_audio.samples` 按流记录解码样本帧数、有效时长、空产出，未压缩 PCM 另列恢复的乱序包和未覆盖的采样。
暂停和解码空产出断开前后两段的计算。时间戳空档不等于确定丢包，发送侧 `gaps=0` 也不代表内容完整。

**实时读数。** `AudioLaneMeter` 把源最近一秒有数据与完整 PCM 的最高电平分开：全零、低电平、有效信号。
压缩数据本身不作电平判断。仅在会话正在传输且有有效信号时点亮指示；不据此判定车机已播放。
更换来源或格式时清除旧电平。此读数不参与音源切换。

**通话与 Siri 经车机。** 设置项「通话和 Siri 使用车机」默认开启，开投时确定，须同时开启投屏传声（见
[EXPERIMENTS.md](EXPERIMENTS.md)「默认生效的相关机制」）。开启的投屏接入 `telephony` 与 `speechRecognition` 两路：
下行解码后转发至接收端，上行取接收端麦克风，两路规则相同。亿连车机在握手中报无麦克风的照常请求录音（该会话对上层
报「未知」而非「无」），但不能替车机授权。`input=false` 立即撤回上行，即使替换的
声音通道创建失败；TEARDOWN、结束和换线都不把队列中的旧块转给新出口。已在写的块无法撤回。

开录命令在交给传输前核对录音序号与期限。未写就撤回、替换或超时的请求作废，不发开始或无主的停止。
入队后 2.5 秒仍无完整 PCM 样本即结束本次请求；已经开始写的要配对停录，即使写入还未返回。
定时器只等入队后剩余的时间。收到首样本时也按同一期限核对；回调尚未执行时，到期及之后来的包仍只应答。
开始写之前的回包只应答，不交给整形器。写入开始后空包、半个采样不能取消超时，完整的全零样本算数据。

同速率正常换流沿用录音和切块余数，正在录音时仍可换格式。前次无样本结束后，未撤回的连续要求不论采样率
是否改变，仅在再次收到明确的 Siri 操作、3 秒内同一通的下一条语音要求明确要输入且前后均有不同的非零
流号时，才允许再试一次。普通点击、计时器、重复 SETUP 或车端开关事件都不算新操作。TEARDOWN 后再申请
按新要求处理。车机重连可以续上正常录音；无样本结束和已消费的操作跨重连保留。重连期间真正撤回后
再申请才是新要求。旧式省略 `input` 的带端口请求仍兼容，但不能作为重试依据。操作窗口是本地防误触策略。

- `easyconn.mic state=started` 表示接受请求；`easyconn.mic.command` 记录本地写结果及开录排队毫秒，
  `easyconn.mic.reply` 只表示应答。`easyconn.mic.switch` 的开关来自车端 `micStatus`，不作授权或录音判断。
- `easyconn.mic.samples` 在结束时汇总原始字节、整形后样本时长、按块峰值分档的时长、首样本等待与最长相邻到达间隔，
  以及整段最响的样本 `peak`（绝对值，0…32768）和达到人声音量的时长 `loudMs`（该块最响的样本不低于 1024，约 −30 dB）。
  `signalMs` 的门槛仅略高于数字静音（样本超过 8），未接麦克风的输入口的底噪与车内环境声均计入，不能据此判断是否
  录到人声；判断车机麦克风是否可用看 `peak` 与 `loudMs`。
  `session.microphone` 的 `chunks` 是交给源的 20 ms 块，`carplay.receiver.microphone` 的 `sent` 不是数据报数。
- `carplay.udp_audio.stopped` 分列送入编码器的块、暂无输出的次数、产包数、本地写成的包数和错误数
  （`micBlocks`、`micBuffered`、`micEncoded`、`micPackets`、`micErrors`）。写成不等于手机收到，更不能证明
  Siri 识别成功。读数与记录不保存声音内容。

对应用例：`SessionCoordinatorAudioTests`、`CastControllerAudioTests`、`SessionAudioTests`、
`AudioCapabilitySwitchesFullChainTests`、`PromptPlaybackTests`、`CarPlayUDPAudioAndTimingTests`、
`EasyConnMicrophoneTests`、`MicrophoneDeskTests`、`SessionCoordinatorMicrophoneTests`、`LiveStatsLinesTests`。

### 5.4 接收端显示状态

亿连车机的投屏应用退至后台时，可能关闭画面连接、保留业务连接，也可能保留原画面连接。会话通过
`SinkSession.presenceChanges` 报告接收端的显示状态：

| 状态 | 含义 |
| --- | --- |
| `.presenting` | 接收端正在显示投屏画面 |
| `.away` | 接收端切换到了其他界面 |
| `.recovering` | 画面通道已断开，接收端正在自行恢复；超时未恢复则判定失败并进入重连 |

- `.away`、`.recovering` 期间会话保持存活：编排层照常调用 `send`，画面帧由接收端丢弃，音频照常发送，`closed()` 不返回。
- 编排层在此期间不重连、不计为失败，也不执行会使接收端返回投屏界面的操作，仅通过 `onPresence` 上报状态变化。
- 接收端返回时由接收端插件自行恢复并请求关键帧；所需格式变化时按 5.5 处理。
- 亿连在原口重复启动或离屏返回时丢弃未发送的旧画面，等待新关键帧。重复的 SPS/PPS 不能让 P 帧独立起解，
  也不能提前切换触控视图。正常连续播放不丢带重复参数集的 P 帧。
- 作为恢复点的 H.264 IDR 须逐片核对 PPS 编号，再找到 PPS 引用的 SPS，并将实际使用的 SPS 放在首位。
  PPS 须读完必需字段；同一条流中分批到达的不同编号可以共存。同号按最后一份生效；移到首位时去掉
  同号冲突的旧 SPS，避免首帧检查和解码器看到不同尺寸。车机重连可以沿用缓存，手机重开画面连接
  则通过 `VideoFrame.Origin` 区分，不能沿用上一条流的参数集、参考画面或垫帧。
  缺参数、引用不匹配、无法从 SPS 本身读取尺寸或车端不支持该档次的画面不放行，不换触控视图、不覆盖垫帧。
  同一缺口亿连只向源请求一次。回环源收到引用不通、或实际引用的 SPS 不符合本次宿要求的 IDR，
  不停止或重置追帧，仍按 1 秒间隔、含首次最多 8 次向手机请求。先起源和正常启动使用相同的宿检查，
  其他接收端不套用亿连的档次限制。检查参数引用不是完整像素解码，车机是否显示仍需独立确认。
- 控制连接、视频连接和画面格式分别计代。旧控制连接不能改尺寸、发按键或释放新触点；离屏时取消已按下的
  触点，不接收新触控。视频拉帧在计入信用时再核对连接；缓存关键帧和取出待写画面时再核对画面代次。
  已交给系统发送的在途写不能撤回。
- 连接确实断开（`closed()` 返回或 `send` 抛错）时才进入重连。

对应用例：`SessionCoordinatorPresenceTests`、`EasyConnMirrorRebuildTests`、`MediaChannelTests`。

### 5.5 画面格式变更

无网时内容源可能需要先起才能带起网络。优先使用同一台接收端的格式记忆，调整分辨率上限只使
`ResolutionLimitable` 协议的记忆失效。亿连缺少格式记忆时，先用有稳定身份的同车协商像素，否则用宏块对齐的估值。
若估错尺寸而手机尚未接入，支持 `InitialScreenAdjustable` 的源可一次校正像素与物理尺寸。控制连接一旦接入即冻结，
不能原地改已声明的屏幕。必须另建源时，已定位的目标使用实际端点，不再按尚未入网处理；本次声音与 DPI 选择不变。

正式出流以首条会话协商出的格式为准。此后格式可能因两种情况变化：重连后协商结果不同；接收端在会话中途变更
（`SinkSession.formatChanges`，如亿连车机重新发送视频配置、浏览器窗口尺寸变化）。两种情况的处理相同：

- 新格式与内容源当前输出不同时，调用 `source.reformat(to:)`。返回 `true` 表示此后输出的帧均为新格式、首帧为关键帧，
  尚未交出的旧格式帧已丢弃。
- 返回 `false`（默认实现）时：仅帧率或音频有无变化，则继续投屏；宽、高或编码变化，则该次投屏以
  `ProtocolError.negotiationFailed` 结束，不再重连。
- 会话中途变更且投屏继续时，调用 `run` 的 `onFormatChange`；重连后的变更由 `.connected` 事件携带。
- 格式变更后，旧格式的画面帧不得发送给接收端；在途的旧帧由接收端插件拦截。
- 格式切换在可取消的任务中执行，内容源应尽快返回；编排层等待其返回后再继续，两次切换不会交叠。

浏览器接收端的编码尺寸策略（`BrowserReceiverSink(sizing:)`）：

| 策略 | 行为 |
| --- | --- |
| `.fixed`（默认） | 始终按配置尺寸编码 |
| `.followsLargestWindow()` | 按在线观众中最大的窗口确定编码尺寸，等比缩放且不超过配置尺寸；宽或高变化超过 20% 并稳定 1 秒后变更 |
| `.followsLeadViewer()` | 仅依据最先连接的观众，按其窗口的屏幕像素上报，不保持比例；用于变更尺寸需整体重建的内容源 |

采用 `.followsLeadViewer()` 时，接收端只负责上报，是否采纳及如何重建由上层决定（`PictureSizeAdoptable`）。

对应用例：`SessionCoordinatorFormatTests`。

## 6. 相关文档

- [工程与包布局](PACKAGE-LAYOUT.md)
- [结构图](DIAGRAMS.md)
- [开发指南](DEVELOPMENT.md)
- [测试策略](TESTING.md)
- [仿真框架](SIMULATION.md)
- [实验功能](EXPERIMENTS.md)
- [参考的开源项目](OPEN-SOURCE-REFERENCES.md)
