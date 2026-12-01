# AGENTS.md

給在這個 repo 工作的 coding agent。架構細節在 [DEVELOP.md](DEVELOP.md)，使用說明在 [README.md](README.md)。

Looper 是 macOS 原生多軌 live looper（Swift + SwiftUI + CoreAudio + CoreMIDI），工作流參考 Boss RC-505。

## 指令

| 指令 | 用途 |
|---|---|
| `./build.sh` | 建置 `build/Looper.app`（release，`./build.sh debug` 為除錯版） |
| `./test.sh` | engine 離線測試，AddressSanitizer 與 `-O` 兩種組態都要過 |
| `./tools.sh smoke` | CoreAudio 實機 smoke test（只開輸出，不需要麥克風權限） |
| `./tools.sh preview out.png [w] [h]` | 用假狀態離線渲染 UI 成 PNG，可用 Read 工具檢視 |

安裝到本機：

```sh
./build.sh && pkill -x Looper; rm -rf /Applications/Looper.app && ditto build/Looper.app /Applications/Looper.app
```

## 硬性規則

- **零第三方相依。** 只用 Apple toolchain 的 `swiftc` 直接編譯，不用 SwiftPM、npm、pip 等。使用者要求任何會拉第三方程式碼的工具都必須在 Docker 內執行，而 macOS app 無法在 Linux container 建置，所以不要引入相依。
- **音訊執行緒不可配置記憶體、不可上鎖、不可做 I/O。** 範圍是 `LoopEngine.process` 以下所有呼叫，以及 `AudioIO.render`。只用預先配置的 `UnsafeMutablePointer`，不要 append 或修改 Swift Array、Dictionary、String，不要 `print`、不要呼叫 Objective-C。
- **Swift 的 bounds check 在音訊執行緒會直接 trap 讓 app 閃退。** 用 subscript 之前先確認 count 正確（見下方 AudioBufferList 陷阱）。
- **改 engine 一定要跑 `./test.sh`**，行為改變要在 `Tests/main.swift` 新增或更新情境。測試是 sample 精準的，不要放寬容許誤差來讓測試通過。
- **改 UI 要用 `./tools.sh preview`** 檢查 1400×860 與最小視窗 1180×760 兩種尺寸。`Menu` 等 AppKit 控制項在預覽中會顯示成黃色方塊，屬正常。
- **改 CoreAudio 層要跑 `./tools.sh smoke`。**
- **不要從 agent 端開啟有輸入的音訊串流。** macOS 會跳出麥克風權限視窗而且歸屬到終端機。需要完整實機測試時請使用者自己操作 app。
- 不要改時間模型（transport time、latency 補償、press timestamp）除非真的理解 DEVELOP.md 的推導並補上測試。

## Git

- Commit author 固定為 `djosix <djosicks@gmail.com>`（已寫在本 repo 的 local git config）。
- 每次完成變更後 commit 並 push 到 `origin`（`git@github.com:djosix/looper.git`）的 `main`。
- 不要加 `Co-Authored-By`，不要開新 branch。
- Commit message 用英文祈使句，第一行精簡描述，需要時在內文說明原因。

## 已知陷阱

- **SourceKit 的「Cannot find type ... in scope」是誤報。** 專案沒有 Xcode project，編輯器看不到其他檔案。以 `./build.sh` 的結果為準。
- **頂層程式碼只能放在 `main.swift`。** 多檔編譯時其他檔名會報 statements are not allowed at the top level。
- **`Binding` 會和 SwiftUI 撞名**，所以對應資料型別叫 `ControlBinding`。
- **`@Observable` 每次賦值都會通知**，即使值沒變。`AppModel.tick()` 是 60 Hz，一律透過 `update(_:_:)` 只在值改變時賦值。
- **AudioBufferList 的 `mNumberBuffers` 必須先設定再用 subscript 寫入。** 換裝置後它還是舊裝置的聲道數，曾造成換輸出裝置就閃退（見 `AudioIO.prepareInputList`）。
- **裝置 UID 空字串代表系統預設**，存入設定前要正規化成 `nil`，否則裝置監聽會誤判為斷線。
- **Aggregate device 的聲道順序是輸出裝置在前。** 輸入裝置的聲道從 `output.inputChannels` 開始，換任一裝置都要重設各軌的輸入路由（`AppModel.selectDevices`）。
- **建立或銷毀自己的 aggregate 也會觸發 `kAudioHardwarePropertyDevices` 監聽。** `devicesChanged` 比對可見裝置 UID 集合，避免重啟迴圈。
- **長按指令帶的是按下當下的 host time，不是長按觸發的時間。** engine 靠這個判斷「這次按下是否開始了目前的疊錄」。`pressTime` 的時間上限是 4 秒，不要改小。
- **`build.sh` 用 ad-hoc 簽章**，每次重編 cdhash 都會變，macOS 可能再次詢問麥克風權限。
- UI 控制項標籤用英文（REC、DUB、PLAY 等音樂器材慣例），說明文字與提示訊息用臺灣繁體中文。
- 文件：README.md 給使用者，DEVELOP.md 寫架構與設計理由，AGENTS.md 寫規則與陷阱。新增功能時三者一起更新。
