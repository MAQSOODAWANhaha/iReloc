# 固定定位状态与恢复流程

[返回使用方式](../README.md#使用方式) · [确认规则](#确认需要几个点) · [订阅中断](#订阅中断后会发生什么) · [日志排查](#怎样从日志还原一次变化) · [停止与恢复](#停止后怎样确认已恢复)

适用于 iReloc v1.0.1 的**固定定位**模式。旧版界面和日志可能缺少部分信息。轨迹和摇杆有独立的起点与运动判断，不能套用下文的 80 米规则。

地图上的目标是你设置的位置。要核实系统最近返回的位置，点左上角状态栏，查看「定位实测与日志」里的**来源、距目标距离、水平精度和更新时间**。「定位已确认」只说明 iReloc 最近收到了符合条件的系统定位。其他应用收到的位置需要单独验证。

## 五个主状态如何变化

过去单独显示的「等待定位更新」「定位质量不足」「正在复核偏离」现在都归入**定位待复核**，具体原因显示在下方。连接、重连、等待订阅、等待第二点和等待稳定也只作为进度显示。下图列出常见路径，实际使用中可以跳过某些状态。

```mermaid
flowchart TD
    Start["开始定位或更新到此位置"] --> W["等待确认"]
    W -->|"满足首次确认条件"| C["定位已确认"]
    W -->|"来源、精度或距离需核实"| R["定位待复核"]
    C -->|"更新超时、水平精度不足或出现偏差"| R
    R -->|"新读数满足恢复条件"| C
    R -->|"同一已确认目标持续偏离"| D["已偏离目标"]
    D -->|"收到首个匹配点或偏离证据过期"| R
    W -->|"订阅超时且需要检查"| F["定位服务异常"]
    R -->|"订阅超时且无近期匹配"| F
    F -->|"服务恢复，需重新建立确认"| W
    F -->|"同一目标保留了上次确认记录"| R
```

运行中关闭定位权限或「精确位置」，会直接进入**定位服务异常**。恢复权限后需要重新确认。只在地图上浏览其他地点不会切换目标，点击「更新到此位置」后才按新目标重新计数。点击「停止并恢复」后转入[本机位置验证](#停止后怎样确认已恢复)。

| 地图主状态 | 日志中的 `display_state` | 如何处理 |
| --- | --- | --- |
| 等待确认 | `waiting_initial_confirmation` | 看下方进度。连接、等待订阅、等待第二点和等待稳定期间，先等当前步骤完成。 |
| 定位已确认 ✓ | `confirmed`、`horizontal_match_vertical_risk` | 水平位置达标。垂直精度下降会显示附注，单凭这条告警无需刷新。 |
| 定位待复核 | `awaiting_update`、`quality_insufficient`、`reviewing_deviation` | 核对上次实测时间和偏差。证据不足时继续观察，偏离复核超时仍无结论时可按提示手动处理。 |
| 已偏离目标 | `sustained_deviation`、`suspected_snapback` | 查看连续读数、来源和误差。只有额外证据指向启动前的本机位置时才提示疑似回弹。 |
| 定位服务异常 | `service_fault` | 先检查定位权限和精确位置。若权限正常，再检查订阅及刷新提示。 |

日志保留九种 `display_state`，便于区分同一标题下的不同原因。另一个字段 `state` 记录内部确认进度。

| `state` | `confirmed` | `has_lock` | 怎样理解 |
| --- | --- | --- | --- |
| `pending` | false | false | 尚未确认当前目标。切换目标后从这里重新开始。 |
| `confirmed` | true | true | 已满足确认条件。从首次等待或恢复状态进入时记录 `accessory_location_confirmed`。 |
| `degraded` | false | true | 暂时缺少可靠更新，保留内部锁。恢复确认时记录 `location_quality_recovered`。 |
| `recovering` | false | false | 已释放内部锁，等待新证据。需结合最近实测判断是静默、订阅中断还是实际偏离。 |

因此，`confirmed=false` 和 `has_lock=true` 可以同时出现。要判断位置是否真的变了，还要看 `position_status`、`quality_status` 和 `callback_status`。

## 确认需要几个点

启动或切换目标时，应用按本机上次已知位置与目标的距离确定 `target_range`，同一目标运行期间保持该分级。启动时距离未知的，收到首个合格的本机读数后补上分级和参考点，仅限首次确认之前。**15 km 用于首次确认的距离分级，80 米用于核对每个回传点**。两者都是 iReloc 的判断规则。

1. **检查服务和通信。** 需要定位权限、精确位置、有效订阅，以及当前订阅、目标和授权条件下至少两条定位消息的 ACK。累计 ACK 增加只能证明发生过通信。
2. **检查单个位置。** 坐标有效，时间戳在当前观察窗口内、严格递增且不在未来，处理时年龄小于 10 秒。系统须标明外设来源，且没有明确标记为软件模拟。水平误差估计须在 0～80 米内，实测距离须严格小于 80 米。
3. **按下表从上到下判断。** 计数使用合格的系统定位样本。每次批量回调只有最后一个点进入确认流程。

| 场景 | 所需合格新样本 |
| --- | --- |
| 严格复核，`requires_strict_reconfirmation=true` | 2 个，近距离目标同样适用 |
| 同一目标曾确认，仅有短暂静默或软重连，且未触发严格复核 | 1 个 |
| 新目标距离已知且不超过 15 km | 1 个 |
| 新目标超过 15 km，或距离未知 | 2 个 |

在订阅和 ACK 都有效时，一条非外设读数或明确超出误差范围的偏离就可能触发严格复核。定位权限或「精确位置」中断、系统时间回拨，或距同一目标上次确认的合格读数已达 120 秒，也会要求重新取得两个点。**即使应用要求两个点重新确认，也可能还没有足够证据判定「已偏离目标」。**

**为什么看到 1/2 可以先等？** 应用以第一条合格读数的测量时间为起点锁定配对期限，第二条须在截止前完成处理。候选过期、下一条参与评估的读数不合格或观察窗口重置时需要重新计数。恢复时，若合格点距上次异常点不足 1 秒，可能还要等待稳定期及下一条合格读数。计时结束本身不会确认位置。

| 看什么 | 默认冷启动 | 已测得约 15 秒的稳定回调间隔 |
| --- | ---: | ---: |
| 处理时的样本年龄 `fix_age_s` | 小于 10 秒 | 小于 10 秒 |
| 等待更新 `awaiting_update_s` | 20 秒 | 约 23.25 秒 |
| 新候选的配对窗口 `pairing_window_s` | 25 秒 | 约 29 秒 |
| 长时间静默检查 `stall_threshold_s` | 45 秒 | 约 46.5 秒 |

例如，远距离目标的两条合格读数相隔 15 秒，各自的 `fix_age_s` 都是 0.1 秒。它们可以在默认的 25 秒窗口内配对。回调间隔变长不会延长已经建立的候选期限。用 `valid_sample_count`、`required_fixes` 和 `candidate_remaining_s` 判断进度。确认时的 `2/2` 随后变成 `1/1`，表示同一目标只需一个合格新点就能维持确认。

## 订阅中断后会发生什么

`location_stopped` 表示系统停止请求外设定位。应用会撤销当前确认，同一目标可保留历史确认。已有订阅进入中断时，空订阅快照和随后的停止通知只重置一次窗口，避免清掉两者之间刚收到的读数。

```mermaid
flowchart TD
    Gap["订阅中断，撤销当前确认"] --> Check{"订阅已恢复？"}
    Check -->|"是"| Verify["检查当前 ACK 和新样本"]
    Check -->|"否"| Match{"曾确认且中断后仍匹配？"}
    Match -->|"是"| Observe["定位待复核，保留手动入口"]
    Observe -->|"新读数、证据过期或订阅变化"| Check
    Match -->|"否"| Wake["按条件尝试恢复订阅"]
    Wake -->|"恢复成功"| Verify
    Wake -->|"超时，仍缺少匹配证据"| Prompt["提示检查定位服务"]
    Prompt -->|"重试、刷新或收到新读数"| Check
```

- **仍在目标附近。** 中断后若持续收到近期、精度合格、明确由外设产生且未标记为模拟的匹配点，应用会推迟自动重启定位监听和自动重连。缺少订阅或 ACK 时不能重新确认。匹配过期或出现相反证据后，应用会重新评估恢复条件。
- **只收到远处的本机读数。** 对曾确认的目标，`far_non_accessory_streak` 可在没有订阅或 ACK 时独立累计。连续可靠的远点会要求恢复后双点复核，但不会增加 `outside_streak` 或单独触发疑似回弹。
- **时间或权限改变。** 系统时间回拨后重新建立观察窗口。若缺订阅则恢复订阅等待，若已有订阅则继续确认检查。关闭再打开精确位置后，旧候选和旧确认失效，恢复后需重新取得当前有效的 ACK 和合格读数。
- **如何操作。** `location_observation_advisory` 建议观察，`refresh_required` 建议检查。等待第二点或等待稳定时，自动提示暂缓。确认后撤销旧提示。「重试」有 4 秒冷却，已确认、正在重连、等待证据或画中画引导中会拦截重复请求，原因可查 `manual_retry_blocked`。「手动刷新」会打开引导，倒计时结束仍须核对新读数。

## 误差持续上升和定位丢失

系统可能继续返回与目标吻合的位置，但误差估计越来越大，最后改用本机位置。ACK 正常只说明数据已送达，不能说明系统仍在采用它。

1. **预警。** 固定定位下，垂直误差多次上升且达到 20 米时，`is_frozen=true`。短暂持平不会解除，误差回落超过 10% 或 60 秒不再上升才解除。水平误差同时达到 15 米，并至少为本轮最低值的两倍时，应用会轻推定位监听并记录 `location_drift_nudge`。每次间隔至少 120 秒，每次确认最多 3 次。轻推不会断开链路，能否让误差回落要看随后的样本。
2. **丢失。** 已确认的目标持续偏离，且约 20 秒内没有恢复时，应用自动重连一次，记录 `auto_lock_reconnect`。每次丢失只重连一次，手动重试后的 90 秒内不自动重连。仍未恢复时记录 `refresh_required`，需要手动重试或重新开关定位服务。
3. **通知。** 应用在后台时，持续偏离会触发一条本地通知，记录 `location_loss_notified`。首次确认后，应用在前台时申请通知权限。拒绝后不再提醒，定位功能不受影响。两条通知至少间隔 5 分钟，内容不含坐标或地点名称。

重连或手动重试不会撤销已成立的偏离结论。新链路上的首个偏离读数会直接显示「已偏离目标」，收到目标附近的读数后才解除。

## 怎样从日志还原一次变化

打开「定位实测与日志」，先看默认的「业务事件」，再到「诊断」核对样本。查找 `FFFA` 或 `acknowledged` 时切到「全部」。搜索只在当前分类内生效。「复制全部日志」导出当前保留的全部脱敏记录，不受分类和关键词限制。

用 `session_id`、`target_revision` 定位同一会话和目标，再用 `window_revision` 区分观察窗口。检查第一条记录的 `dropped_events` 可判断是否有旧记录被移除。`location_sample` 会抽样记录，`backfilled=true` 表示补录先前的样本。日志行数不能代替 `callback_count` 或 `sample_count`。

| 现象 | 应查的证据 |
| --- | --- |
| 应用没有新位置 | `callback_timeout` 表示回调不及时，`fix_timeout` 表示有回调但没有新的可用点。`last_callback_s`、`last_accepted_s`、`last_match_s` 分别记录距上次回调、接纳样本、单点达标的秒数。拒收原因见 `ignored_*`。长静默可记录 `location_update_silent`。 |
| 订阅停止，实测仍距目标 0.04 米 | 若 `is_subscribed=false`、`is_accessory=true`，先看读数年龄和水平精度。符合观察条件时显示待复核。`accessory_lock_lost` 只说明确认被撤销。 |
| ACK 在增加，系统位置已远离目标 | 核对 `is_accessory`、`is_simulated`、`distance_m`、`accuracy_m` 和 `outside_streak`。来源标志缺失时，该信息未知。 |
| 锁屏后或切网时异常 | 在 `app_foreground` 中查看 `background_duration_s`，比较 `background_max_send_gap_s`、`background_max_ack_gap_s` 和 `background_max_callback_gap_s`。若只有回调间隔变长，就不能据此认定应用已被挂起。`network` 和 `network_at_processing` 分别描述接收及处理读数时的网络路径。 |
| 误差上升或丢失前后实际发送了什么 | `sent_hdop`、`sent_sats` 是最近一次发送的精度参数，`sent_offset_m` 是发送坐标与目标的偏移。`session_started` 的 `micro_jitter` 表示启动时是否开启微漂移。开启时偏移会变化，关闭时应为 0。 |
| 距离为什么是整数 | 导出时，100 米以上的距离取整到 100 米，1 公里以上取整到 1 公里，避免由精确距离反推本机位置。100 米以内保留原值。 |
| 同一批回调跨越前后台 | 批次摘要的 `batch_callback_index` 对应末条样本的 `callback_count`。两者共用接收时的 `is_background` 和 `ack_count`。例如 `ack_count=1`、`ack_count_at_processing=2` 表示排队期间又收到一次 ACK。`has_ack` 取决于处理时当前订阅、目标与授权对应的有效 ACK。 |
| 同一批定位中出现不同来源 | `location_batch_source_changed` 记录批内来源变化。`location_batch_device_observed` 表示批内较早点出现了新鲜本机读数，最后一点未体现。单独一条批次摘要不足以证明持续切换来源。 |

**怎样判断偏离？** 目标须曾确认。订阅和 ACK 有效时，连续同类来源的可用样本须满足 `distance_m > 80 + accuracy_m`，相邻间隔小于 60 秒，首尾跨度至少 1 秒。例如距目标 90 米、水平误差 20 米时，误差范围仍与目标区域重叠，只能复核。若连续的非外设读数距目标约 10,940 公里，水平误差即使有数公里，也能排除目标。

**怎样判断疑似回弹？** 还需连续、精度合格的非外设读数接近首次确认前的本机参考点。参考点在采用时须小于 15 秒，使用时须小于 300 秒。`reference_status=expired` 或 `unavailable` 时，无法核实是否回到了原来的本机位置。

**静默后偏离，再回到目标时，业务页会留下哪些记录？** `location_update_silent` 后，内部可能一直处于 `recovering`。如果此时连续收到远点，「业务事件」会显示首次 `display_state=sustained_deviation` 的 `location_sample`，升级为 `suspected_snapback` 时也会保留对应样本。重新确认后记录 `accessory_location_confirmed`。如果状态变化事件本身已包含该证据，业务页不会重复展示同一条样本。

## 停止后怎样确认已恢复

| 事件 | 含义 |
| --- | --- |
| `session_stop_requested` | `reason=user_stop` 表示主动停止，`switch` 表示切换会话。 |
| `session_ended` | 旧会话已结束。自然到期或错误退出也可产生此事件。 |
| `real_location_recovery_started` | 开始一次本机定位验证。按 `recovery_attempt` 区分重试。 |
| `real_location_restored` | 已收到本次验证开始后生成、年龄小于 15 秒的合格本机新位置。 |
| `real_location_recovery_ended` | 此次验证因超时、权限限制、取消或其他任务接管而结束。查看 `recovery_result`。 |

主动停止或正常到期后，应用会等待本机新读数。切换成功时由新会话接管，终止错误也可能直接退出。缺少恢复成功记录时，只能说日志尚未证实恢复。

实现与测试可查 [确认条件与计时](../iReloc/Core/Confirmation/LocationFixAssessment.swift)、[偏离证据](../iReloc/Core/Confirmation/LocationEvidence.swift)、[界面与诊断](../iReloc/Core/Diagnostics/LocationSessionDiagnostics.swift)、[会话协调](../iReloc/Core/State/iRelocViewModel.swift)、[会话生命周期](../iReloc/Core/Session/LocationSessionController.swift)、[停止后的恢复](../iReloc/Core/Session/RealLocationRecovery.swift) 和 [固定定位回归测试](../iRelocTests/FixedLocationReviewTests.swift)。
