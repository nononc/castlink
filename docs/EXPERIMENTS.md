# 实验功能

设置中的「实验功能」页提供尚在验证阶段的可选开关。实验项的代码清单位于 `Sources/AppCore/Experiments.swift`（`Experiments.all`），
本文档为其台账；用例 `ExperimentsTests.testTheLedgerInTheDocumentMatchesTheLiveTable` 核对两者一致。

## 规则

1. 面向使用者的试验项不得仅通过启动参数提供。需在设备上验证的可选方案放入「实验功能」页：每项一个开关或多档选择，
   默认关闭（默认开启的在表中注明），附简短说明；取值持久化，非默认取值写入诊断记录，并注明生效时机。
   正式签名的安装包同样提供该页。
2. 生命周期：**测试中** → 验证有效则**转正**（改为默认生效并移除开关）；无效则**已删**（开关与对应代码一并移除）。
3. 调试启动参数（`-CastLink…`，仅调试构建生效）用于自动化与测试台，可覆盖同名实验开关，覆盖结果同样写入诊断记录。
4. 实验项的标识一经发布不得更改。

## 维护步骤

| 操作 | 步骤 |
|---|---|
| 新增 | 在 `Experiments.all` 增加一项；在 `CastCopy` 补充中英文标题与说明；在「当前实验项」表中增加一行，状态为「测试中」 |
| 转正 | 将行为改为默认生效；从 `Experiments.all` 与文案中移除开关；将该行移至「已结项」，状态为「转正」 |
| 移除 | 删除开关与对应代码；将该行移至「已结项」，状态为「已删」 |

## 当前实验项

表中顺序与 `Experiments.all` 一致。实验项的取值记入诊断事件 `experiments.on`（`on=` 列出非默认项，全部为默认值时记 `-`；
`at=launch|cast|changed`）。由调试启动参数覆盖时另记 `debug.display` / `debug.network`。

| 标识 | 状态 | 模块 | 生效时机 | 行为 | 对应的启动参数 | 诊断记录 | 验证情况 |
|---|---|---|---|---|---|---|---|
| `videoBackpressure` | 测试中 | 同机源 | 下次投屏 | 发往车机的视频帧积压时暂停从手机读取视频（单次最长 1 秒，随后间隔 1 秒），促使手机端自行降码率 | `-CastLinkVideoBackpressure` | `carplay.receiver.video_backpressure` | 待在弱网（约 2 Mbps）条件下对比验证 |
| `quietWhenSilent` | 测试中 | 亿连音频 | 下次投屏 | 某路音频连续 2 秒全零时停止向车机发送静音包并告知播放结束，恢复有声时重新声明并在前面补一小段数据，以降低待机时的带宽占用与发热 | `-CastLinkQuietWhenSilent` | `easyconn.audio.quiet`、`easyconn.audio.totals`（`quiets=` / `unsent=`） | 已通过仿真用例；待在设备上验证静音判定及恢复后首段音频的完整性 |
| `cornerMasks` | 测试中 | 同机源 | 下次投屏 | 「圆角」：向手机请求原生 `cornerMasks`（不重编码），开启时不再声明安全区 | `-CastLinkCornerMasks` | `cast.interface.size … cornerMasks=1` | 待在设备上验证显示效果 |
| `audioFeedbackV2` | 测试中 | 同机源 | 下次投屏 | 音频反馈包改用浮点采样率并附带收包时刻，验证是否消除系统音频时间戳告警 | `-CastLinkAudioFeedbackV2` | 系统日志中音频时间戳相关日志 | 待在设备上验证 |
| `ignoreActivation` | 测试中 | 亿连协议 | 下次投屏 | **默认开**：接收端发来授权校验（`0x103B0`）时改为返回空应答（`0x103B1`），不返回「不支持」；用户可手动关闭（关闭后记 `ignoreActivation=off`）。只修改本端应答，不联网、不替车机激活、不读取或记录车机校验载荷 | `-CastLinkIgnoreActivation`（与开关取或，可强制开） | `easyconn.license.ignored`、`experiments.on` | 已通过仿真用例；待在未激活的车机上验证 |
| `siriCarMic` | 测试中 | 同机源 / 亿连 | 下次投屏 | 「Siri 使用车机麦克风」（默认关）：仅针对 Siri 语音识别流（`speechRecognition`，电话流保持原样）开启车机麦克风上行与 Siri 回复下行转车机。即使车机报无麦也尝试请求录音；入队后 2.5 秒仍无完整 PCM 样本则结束请求，已开始写的另发停录，未发的直接作废，不因换速率自动重试。新要求、撤回及计数含义见[音频说明](ARCHITECTURE.md#53-音频)。关闭「投屏时传输声音」时不生效并在设置页置灰 | `-CastLinkCarMicUplink`、`-CastLinkForwardVoiceAudio`（与开关取或；调试参数同时覆盖通话流） | `carplay.same_device.started … siriCarMic=1`、`carplay.receiver.microphone`、`carplay.udp_audio.stopped`、`easyconn.mic` 及其 `command`、`reply`、`samples`、`switch`、`session.microphone` | 已通过仿真用例与单元测试；车机的实际授权、可用电平、回声及 Siri 识别效果须在驻车时另验 |
| `wifiChannel` | 测试中 | 同机源 | 下次投屏 | 「车机热点信道」（几选一，默认 36）：请手机连接车机热点的消息（`0x4301`）中所带的信道，可选 36、149、153、157、161。该信道仅作为手机查找该网络时的提示，应用无法读取车机热点实际所用的信道，故由使用者选择；用于验证所带信道与实际信道一致时，手机连接车机热点的用时是否缩短 | `-CastLinkWiFiChannel`（给出时优先于所选档位） | `carplay.iap2.session_requested channel=`、`experiments.on`（`wifiChannel=ch<信道>`） | 已通过单元测试；待在车机上对比手机连接车机热点的用时（`ble.cast.stage stage=wifi_joined afterMs=`） |
| `callFreeze` | 测试中 | 同机源 / 保活 | 下次投屏 | 「通话期间的处理」（三选一，默认「关闭」）：通话打断保活所用的静音后，系统给予后台的时间（约 30 秒）用完即暂停应用；车载连接通常仍在，但恢复运行后手机一侧的声音会断续一分钟左右。两档互斥，用于在设备上对比：① `rebuild`「恢复后重新连接」——同机源在出过画面后每秒检查一次自身是否被暂停过（闹钟迟到的时长即暂停时长），暂停 5 秒及以上时在恢复运行后主动断开手机的控制连接，随后按「手机断开」的既有流程请手机重新连接，画面中断数秒；② `location`「通话时使用定位」——静音让出满 10 秒仍未恢复播放时开启定位（最低精度，不读取、不记录位置）；系统报有通话在进行（含响铃）时只等 3 秒，其他打断期间来电的把剩余等待缩到 3 秒，静音恢复播放或投屏结束即关闭；静音实际未停止的「让出」（声音去向进出蓝牙通话）不计入；需在后台模式中声明定位，并需「始终」定位权限：选中该档时即请求（先「使用 App 期间」，同意后再请求「始终」），开始投屏时与应用回到前台时补请求；权限不是「始终」时，设置页该行改为说明此档不生效及修改途径，并提供「允许使用定位」或「前往设置」按钮 | 无 | `rebuild`：`carplay.same_device.started recallAfterFreezeMs=`（本次投屏已启用）、`carplay.same_device.recall reason=frozen frozenMs=`、`carplay.receiver.control event=hungUp`；`location`：`app.keepalive status=standin reason=` / `status=standin_ended ms=`、`app.keepalive.location`（`state=` 为 `asked`、`began`、`skipped`、`failed`、`ended` 之一）；两档均可对照 `process.frozen`、`experiments.on`（`callFreeze=rebuild` 或 `callFreeze=location`） | 已通过单元测试与仿真集成测试；两档均待在设备上以超过 40 秒的通话验证：`rebuild` 看恢复后是否不再断续、画面中断多久（已有记录中 5 次「手机断开后重新请求连接」从断开到新关键帧为 2.1–2.4 秒；暂停 28.8 秒的一次之后约 70 秒内出现 32 次声音间隙，暂停 2.1 秒的一次之后至投屏结束的 7 分钟内至多 3 次——逐次记录每段会话只留 5 条，该次仅有总数），`location` 看通话期间是否不再出现 `process.frozen`（定位能否在通话中阻止暂停尚未在设备上证实） |

## 仅作为调试启动参数的项

以下参数仅用于自动化测试、行为对照与问题排查，不提供实验功能开关：

- 会话编排与亿连链路：`-CastLinkNoGoodbyeBeforeLinkLoss`、`-CastLinkNoLateClose`、`-CastLinkNoMirrorNudge`、`-CastLinkNoEarlySource`。
- 内容源与界面尺寸：`-CastLinkHotspotWithWiFi`、`-CastLinkNoAutoReassociate`、`-CastLinkNoSafeArea`、`-CastLinkNoPhysicalSize`、`-CastLinkCarPlayFeatures`。
- 平台适配器与蓝牙探测：`-CastLinkPosixSockets` 及蓝牙探测相关参数。

完整列表见 [DEVELOPMENT.md](DEVELOPMENT.md) 第 10 节。

## 默认生效的相关机制

以下机制不设开关、默认生效，此处列出对应的诊断记录。机制说明见 [ARCHITECTURE.md](ARCHITECTURE.md) 5.3 节。

### 音频被车机占用后的恢复

「投屏时传输声音」开启时生效。

| 诊断记录 | 含义 |
|---|---|
| `carplay.receiver.modes` | 发出 `event=take` 后，手机是否响应 `audio=accessory` 并暂停播放 |
| `session.audio.returned` | `by=restart quietMs=`：本条会话内静音后重新起播，等网和重连间隔不计入；`by=source`：内容源取回主音频；`by=receiver`：接收端归还 |
| `easyconn.audio.totals type=tts` | 播报轨内遇到格式变化时，`converted` 为按当前格式换算的输入包数，`rejectedPCM` 为无法换算的输入包数。两项均为零时省略。不能用包数代替车端播放时长。 |

### 蓝牙通话后音乐没有恢复

在「投屏记录」里找到对应的一次，正常停投后「导出本次记录」。`app.audio.path` 只跟实际投屏编号 `n`，后台快捷指令
单独等车时不记录。即使单次导出带前后两分钟的连接日志，也不带那段时间里其他投屏或等车时的通话快照。
同一次启动内，迟到的 `cast.end` 按编号归还原来那次投屏，不会截断下一次投屏的通话记录和导出范围。
系统通知到达时取样，`queuedMs` 是等到记账的时间。最后一通电话结束后约 1 秒、5 秒各取一次 `event=followUp`；
没有通话通知时也会观察退出蓝牙免提。`window` 标识本轮，`afterMs` 是实际间隔。新通话、重新进入免提或停投时，
旧观察结束；复查时先看到下一通忙线也一样，下次挂断重新计时。挂断和同一次退出免提先后到达只算一轮。
只读、不自动续播。

| 字段 | 怎么读 |
|---|---|
| `phone`、`output` | 系统通话状态（`idle`、`pending`、`connected`、`held` 或 `unknown`）与 CastLink 音频会话的输出种类。`hfp` 是蓝牙免提，`a2dp` 是蓝牙媒体。前者也可能是 Siri，后者不代表车机已选蓝牙音乐。`resume` 是系统中断结束的提示，不是音乐已恢复。 |
| `hfpBefore`、`hfpNow` | 路由通知前后是否涉及蓝牙免提（输入或输出）。`previousOutput` 是上次观察到的输出；中间切得很快时，即使两次看到的输出相同，通知仍可能带有退出免提的证据。 |
| `otherAudio` | iOS 此刻是否报告有其他应用在播放音频。音乐走传统蓝牙时，可区分「出口回到 `a2dp`」和「系统又观测到音频活动」；不知道是哪个应用，也可能只是提示音。 |
| `ecLink`、`ecFocus`、`ecFocusN`、`ecFocusAgeMs`、`ecHold` | 亿连业务连接序号（`-` 为当前没有连接）、最近收到的焦点码、累计通知次数、距最近一次通知的毫秒数、本端是否暂停或让声。即使逐条焦点日志已满，快照仍更新。`4147 → 4144` 是短暂失焦后恢复，`4145` 是长期失焦。 |
| `musicIn`、`musicOut` | 进入亿连发送器、写成功的主音乐 PCM 包数。计入源的静音包，不计播报和发送器垫音。只在同一 `ecLink` 内比较增量；`off:leftToPhone` 时没有投屏音乐是预期行为。 |
| `musicInSignal`、`musicOutSignal`、对应的 `…AgeMs` | 上述包中电平超过底噪阈值的包数，以及距上一次这种包的时间。`musicIn` 增长但 `musicInSignal` 不变说明进来的只有静音或很低的电平；有电平但没写出时查让声、排队和写失败。 |
| `musicStarts`、`ecWriteFailed`、`ecWriteCancelled` | 音乐声明写成次数、音频写任务是否因传输错误或取消退出。`easyconn.audio.totals` 的音乐计数等在途写返回后再结算；任务被取消但传输已成功，仍计写成。通话中换了 `ecLink` 且有新声明，挂断后有效包仍在写但无声，需另核车端是否获焦。 |

诊断看不到其他应用的真实出声口、车端播放器的获焦结果或扬声器输出。通话与路由记录不包含号码、联系人、通话标识、
设备名称或音频内容。`carplay.same_device.call_started/ended` 指投屏会话，不是电话。

### 「投屏时传输声音」

| 取值 | 行为 |
|---|---|
| 开（默认） | 音频随投屏发送至接收端 |
| 关 | 内容源不向手机声明投屏音频（`/info` 不含 `audioFormats`），音频保持手机的默认输出路由；亿连在首连和整体重建通过目标核对后发送 `0x20210`（`{"sendPlayEvent":false}`），请求车机切换至蓝牙音乐 |

该设置在开始投屏时读取，并在该次投屏内保持不变；投屏期间修改，下次投屏生效。

### 亿连邀请走哪张网

`easyconn.connected` 的 `local` 是邀请前按实际子网掩码选出的本地地址或脱敏类别，`route` 表示连接时使用的约束。
`via` 才是用这条邀请连接的本地地址反查到的接口；拿不到或有歧义时为 `unknown`。`route=any` 表示未绑定，
不保证使用了 `local`。已经选定的接口或地址消失时，旧邀请停止，由上层重新判断网络和目标车。

### 手机未建立音频流

接收端已声明投屏音频、但手机在建立画面流时未建立任何音频流（`SETUP` 未请求 100 / 101 / 102）时，首页与详情页的「声音」
一行显示「未传输（手机未向投屏提供声音）」（`SessionAudio.off(.phoneSendsNone)`）；手机随后建立音频流时恢复为正常状态。

### 画面帧发给接收端之前的等待

接收端的 `send` 受阻期间，内容源照常交帧，这些帧在内容源与发帧循环之间排队；受阻解除后按序照发。
这一段只观测、不改变行为，仅对时间戳为到达时刻的内容源生效（`SourceCapabilities.videoStampedOnArrival`：
`CarPlayLoopbackSource`、`CarPlaySameDeviceSource`）。无帧等待超过 250 ms 时不产生记录。

| 诊断记录 | 含义 |
|---|---|
| `session.video.waited` | 一段连续的等待（帧交给接收端时已等待 ≥ 250 ms）结束时记一笔：`spell=`（本会话第几段）、`maxMs=`（最久的一帧）、`frames=` / `bytes=`（该段交出的帧数与字节数）、`forMs=`（该段持续时长）；会话结束时该段仍未结束则附 `open=1`。每条会话逐段记录至多 8 段，其余在会话结束时合并为一笔（`spells=`、`maxMs=`、`frames=`、`bytes=`） |

## 已结项

状态为「转正」或「已删」。已结项不再出现在 `Experiments.all` 中。

| 标识 | 状态 | 模块 | 说明 |
|---|---|---|---|
| `shortcutCast` | 转正 | 控制器 / App | 系统「快捷指令」中的「开始投屏」与「在后台开始投屏」两个操作默认可用，不设开关；设置页「快捷指令」一页分别给出前台投屏、后台投屏创建自动化的步骤。「开始投屏」把 App 带到前台，诊断记录 `shortcut.run`（`action=cast`、`outcome=`；开始投屏时附 `n=`）。「在后台开始投屏」不打开 App、手机锁定时也可运行（iOS 16 按 `AudioStartingIntent` 登记，iOS 17 及以上另按 `AudioPlaybackIntent` 登记）：在后台开启静音保活并经蓝牙向车机获取热点，诊断记录 `shortcut.run action=cast_background`；静音保活的开启、定时探询与结束记入 `shortcut.probe` |
