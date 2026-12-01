# DEVELOP.md

Looper 的架構、時間模型與設計理由。開發規則與陷阱見 [AGENTS.md](AGENTS.md)。

## 目錄

| 路徑 | 內容 |
|---|---|
| `Sources/Core/EngineShared.swift` | 指令定義、設定列舉、`EngineParams`、`EngineStatus`、`CommandQueue`、`HostClock` |
| `Sources/Core/LoopTrack.swift` | 每軌緩衝、writer segment 佇列、undo/redo 堆疊 |
| `Sources/Core/LoopEngine.swift` | 即時核心：指令處理、狀態機、writer、undo 作業、混音、click、狀態發布 |
| `Sources/App/AudioIO.swift` | AUHAL 全雙工 I/O 與 render callback |
| `Sources/App/AudioDevices.swift` | 裝置列舉、延遲查詢、aggregate device、內建喇叭偵測 |
| `Sources/App/MIDIInput.swift` | CoreMIDI 輸入（MIDI 1.0 UMP 解析）、熱插拔重連 |
| `Sources/App/Bindings.swift` | `ActionKind`、`ControlAction`、`Trigger`、`ControlBinding`、預設鍵盤對應、按鍵名稱 |
| `Sources/App/ControlRouter.swift` | 輸入事件轉動作、長按判定、learn |
| `Sources/App/AppModel.swift` | UI 狀態、裝置生命週期、設定、鍵盤監聽、匯出 |
| `Sources/App/Settings.swift` | `AppSettings` 持久化、套用到 `EngineParams`、WAV writer |
| `Sources/App/Components.swift`, `MainViews.swift`, `SheetViews.swift` | SwiftUI 介面 |
| `Sources/App/LooperApp.swift` | `@main`、選單指令 |
| `Tests/main.swift` | engine 離線測試 |
| `Tools/Preview`, `Tools/Smoke` | UI 離線渲染、CoreAudio 實機 smoke test |

`Sources/Core` 不依賴 AppKit 或 CoreAudio，可以單獨和測試一起編譯。

## 執行緒與資料流

| 執行緒 | 工作 |
|---|---|
| CoreAudio IO thread | `AudioIO.render` 取輸入、呼叫 `LoopEngine.process`、寫輸出 |
| CoreMIDI thread | `ControlRouter.midi`，按下動作直接推進 `CommandQueue` |
| Main thread | SwiftUI、60 Hz `tick()` 讀狀態、鍵盤事件、長按計時、learn、裝置管理 |

三者之間沒有鎖住音訊執行緒的路徑：

- **UI → 音訊：** `EngineParams` 全部是 `Atomic` 或 `AtomicFloat`，音訊執行緒每個 callback 讀一次。
- **動作 → 音訊：** `CommandQueue` 是 MPSC ring buffer。生產者（main、MIDI）之間用 `OSAllocatedUnfairLock` 互斥，消費者（音訊執行緒）完全 lock-free。
- **音訊 → UI：** `EngineStatus` 全是 atomic，`process` 結尾 `publish()` 寫入，UI 在 `tick()` 讀取。peak 類數值用 `raise`（音訊端取最大值）與 `take`（UI 讀取並歸零）。
- 波形顯示由 main thread 直接讀軌道緩衝（arm64 上對齊的 32-bit 讀取不會撕裂），只用於顯示與匯出。

動作的解析（例如「選取軌」是哪一軌）在音訊執行緒內完成，所以 MIDI 踏板不必經過 main thread，延遲最短。

## 時間模型

**Transport time** 是輸出 frame 的索引，`LoopEngine.now` 是下一個 buffer 第一個 frame 的 transport time。transport time t 的意義是「表演者在那一刻聽到的聲音」。

裝置延遲（frames）：

```
D (round trip)  = inLatency + inSafety + inStreamLatency
                + outLatency + outSafety + outStreamLatency
                + 2 × bufferSize
                + 使用者校正
outputLatency   = outLatency + outSafety + outStreamLatency + bufferSize
```

全雙工 AUHAL 同一個 IO cycle 交付 n 個輸入 frame 並要 n 個輸出 frame，所以輸入 frame j 和輸出 frame j 在同一條時間軸上。推導：

- 輸出 frame k 在 callback 時間 C 之後約 `B + outLatency` 被聽到。
- 輸入 frame j 在 C 之前約 `B + inLatency` 被擷取。
- 兩者同時發生時 `j = k + D`。表演者跟著 k 演奏的聲音，會出現在輸入 frame `k + D`。

因此 **writer 把輸入 frame `t + D` 寫到 transport time t**，錄音自動對齊表演者聽到的拍點。

**按鍵時間：** 每個指令帶 host time（`mach_absolute_time`）。鍵盤用 `NSEvent.timestamp` 換算，MIDI 用封包時間戳記，滑鼠用按下當下。engine 換算成 transport time：

```
pressT = now − age × sampleRate − outputLatency     （age = callback 時間 − 指令 host time，上限 4 秒）
```

也就是「按下那一刻表演者聽到的 frame」。長按指令帶的是按下當下的時間，所以 age 可能超過 0.5 秒，這是上限設為 4 秒的原因。

## `process()` 流程

1. `refreshSettings`：讀延遲校正、晚按容許值、最短 loop 長度。全部空軌時把 cycle 歸零（讓 tempo 模式切換生效）。
2. 輸入寫入 history ring（每聲道 2^19 frames）並更新輸入電平。
3. 取出所有指令並處理，可能立即改狀態或排程未來事件。
4. 錄音達容量上限的軌強制結束。
5. 每軌執行 writer，再執行 undo 作業。
6. 混音：監聽輸入 → 每軌播放（事件在 sample 精準位置觸發）→ click。
7. 套 master volume，寫入 main out 與 click out。
8. `publish()`。

## 軌道狀態機

`TrackPhase`：`empty`、`waitRec`、`recording`、`playing`、`stopped`、`waitPlay`。疊錄是 `playing` 加上 `dubbing` 旗標。

| 狀態 | primary（REC/DUB/PLAY） | stop |
|---|---|---|
| empty | `startRecording` | 無 |
| waitRec | 取消 | 取消 |
| recording（未定結束） | `endRecording`，依 recAction 接 DUB 或 PLAY | `endRecording` 後於結束點停止 |
| recording（已排定結束） | 切換結束後是否接 DUB | 取消接 DUB，於結束點停止 |
| playing | 開始或結束疊錄；若正在停止則取消停止 | 依 stopMode 停止 |
| stopped | `play` | 無 |
| waitPlay | 取消 | 取消 |

未來的轉換用 `eventT` 排程，`renderTrack` 把 buffer 切成事件前後兩段，在精確的 frame 觸發 `fire()`。排定時間已經過去的（晚按回補）在處理指令時立即套用，播放位置以 `(t − startT) mod length` 計算，所以相位正確。

停止、mute、開始播放都透過 `gate` 線性漸變（3 ms），避免爆音。fade out 停止用較慢的 step。clear 時若正在發聲，會用 `tail` 狀態把舊內容淡出。

## Writer segment

錄音不在 callback 直接寫當下輸入，而是每軌有一個 segment 佇列（最多 8 個），writer 游標 `wNextT` 落後 transport D frames，從 history 讀資料：

| 種類 | 寫入方式 |
|---|---|
| `firstPass` | `buf[t − startT] = input`，長度未定 |
| `overdub` | `buf[pos] += input × ramp`，pos = `(t − trackStartT) mod length` |
| `replace` | `buf[pos]` 以 ramp 漸變成 input |

好處是延遲補償、晚按回補、quantize 都是同一套機制：segment 的開始時間可以在過去（只要還在 history 內），writer 會從 history 補寫。

- **接縫 crossfade：** firstPass 開始時擷取起點前 4 ms 的 pre-roll，結束時把 loop 尾端 4 ms 漸變成 pre-roll。播放從最後一個 sample 繞回開頭時，聲音和原本演奏時一樣連續。
- **疊錄 ramp：** 開始與結束各 3 ms，避免切入切出的爆音。
- segment 記住自己的 `trackStartT`、`length`、輸入路由，writer 落後時狀態改變也不會寫錯位置。
- 第一次錄音的第一圈會晚幾 ms 才開始播放：結束按鍵送達前，那幾個 frame 已經輸出了。這是物理限制，測試 T1 有記錄。

## Loop Sync 與 quantize

- `cycleLen` 與 `cycleOrigin` 定義格線。free 模式下第一個結束的錄音決定 cycle；fixed 模式下由 BPM、`beatsPerBar × barsPerCycle` 計算，第一次錄音前有一小節 count-in。
- `quantize(T)`：找到 T 之前最近的格線點（cycle 或 beat）。若 T 在它之後 `tolerance` 內則回傳該點（過去），否則回傳下一個格線點。
- `endRecording`：經過的時間取 cycle 整數倍。超過整數倍不到 tolerance 就截回上一個倍數，否則進位到下一個倍數。
- 其他軌都沒在跑時，播放與錄音立即開始，並把 `cycleOrigin` 重新對齊到按下的時間。
- 全部軌清空時 cycle 歸零。

## Undo / redo

每軌 3 個 undo slot（與主緩衝同容量，calloc 延遲配置）。

- 每次疊錄 pass 開始時配置一個 slot，並推入 `UndoEntry {buf, start, len}`。writer 在第一圈寫入前把原值存到 slot 的同一位置，之後的圈數只疊加。
- undo 與 redo 都是把該區段在主緩衝與 slot 之間 **swap**，swap 兩次即還原，所以 redo 不需要額外空間。
- swap 以每 callback 64k frames 漸進進行，從播放頭所在位置開始，讓聽得到的區域最先翻轉。
- undo 指令先進入每軌 `ops` 佇列，等 writer 閒置（疊錄 segment 收尾完成）才執行。
- 開始新的疊錄會清空 redo、丟棄尚未執行的 ops。slot 不夠時淘汰最舊的 undo 層。
- **硬體式長按：** 播放中按 REC 會開始疊錄，繼續按住觸發 undo 時，若該疊錄的開始時間等於這次按下的時間，就先 `cancelTop` 丟棄這段疊錄，再 undo 上一層。
- `undoRedo` 是單鍵切換：上一個動作是 undo 就 redo，否則 undo。
- 錄音中的 undo：明確的 undo 會取消錄音；長按觸發的 undo 一律忽略，避免踩住踏板丟掉整段。

## 監聽與 click

- 每軌 monitor 模式為 off、on、auto（選取軌或錄音中）。所有需要監聽的輸入來源去重後混入 main，不經過軌道音量。
- 輸出裝置是內建喇叭（transport built-in 且 data source `ispk`）且有輸入時，啟動時自動關閉監聽避免回授。
- click 是正弦波加指數衰減（25 ms），重拍 1760 Hz、其餘 1175 Hz。click out 可指定另一組輸出（例如耳機）。

## 記憶體

- 每軌主緩衝 2 聲道加 3 個 undo slot 各 2 聲道，容量 `maxLoopSeconds × sampleRate`。用 `calloc` 配置，大區塊由 VM 延遲映射，只有實際寫入的頁面占用實體記憶體。
- history 為 32 聲道 × 2^19 frames（48 kHz 約 10.9 秒），同樣延遲映射。`configure` 只清除之前用過的聲道，避免整塊被映射。
- 音訊執行緒第一次寫入新頁面會觸發 page fault（零頁，成本約微秒級），可接受。

## 音訊 I/O

- 單一 AUHAL（`kAudioUnitSubType_HALOutput`）開啟 input element 1 與 output element 0，格式為 Float32 non-interleaved，取樣率等於裝置取樣率。render callback 內以 `AudioUnitRender` 拉 bus 1 的輸入。
- 輸入與輸出是不同裝置時建立私有 aggregate（輸出裝置為 clock 並排在前、輸入裝置開 drift compensation）。aggregate 的 UID 前綴是 `tw.trapa.looper.aggregate`，會從裝置清單過濾掉。
- 換裝置時 `AudioIO.open` 先停止並銷毀舊的 unit 與 aggregate。取樣率相同就沿用 engine（loop 保留），不同就重建 engine（loop 清除）。
- `devicesChanged` 只在可見裝置集合改變時動作：指定的裝置消失就停止並顯示錯誤，回來就自動重啟。

## 控制

- `Trigger`：鍵盤（keyCode 加修飾鍵）、MIDI note、CC、program change。`Gesture`：press 或 hold。
- press 立即執行；同一 trigger 有 hold 對應時在 main thread 排計時器，放開前到時就以原按下時間送出 hold 動作。
- CC 預設 momentary：越過 64 視為按下、回到 64 以下視為放開，支援長按。`ccToggle` 為 true 時每次數值改變都算按下（鎖定式踏板）。
- 連續控制（軌道音量、master、monitor level）只接受 CC，值經 `Fader.gain` 曲線轉換（最高 +3 dB）。
- learn：`ControlRouter` 持有 learn 目標（鎖保護），下一個合格輸入產生 `ControlBinding`，main thread 取代相同 trigger 與 gesture 的舊對應。
- 鍵盤監聽用 `NSEvent.addLocalMonitorForEvents`；第一回應者是文字欄位時不攔截。
- 滑鼠 `PressPad` 在 mouse down 觸發；`pressFires: false` 的破壞性按鈕（CLR、CLEAR ALL）只在長按時執行。

## UI

- `AppModel` 是 `@Observable @MainActor`。`tick()` 60 Hz 讀 `EngineStatus`，只在值改變時賦值。波形概覽在內容版本改變後最多每 150 ms 重算一次，180 個 bin，每 bin 取樣最多約 64 點。
- 主題色與字型集中在 `Theme`。狀態色：錄音紅、疊錄橘、播放綠、閒置灰、選取與 learn 藍。

## 設定

`~/Library/Application Support/Looper/settings.json`。載入時把存檔 JSON 合併到預設值上再解碼，新增欄位不會讓舊設定失效。裝置與 buffer 變更立即存檔，其他變更延遲 1 秒存檔，結束 app 時再存一次。

## 測試

`Tests/main.swift` 的 `Sim` 模擬整個 I/O：

- `engine.ticksPerSecond = sampleRate`，1 host tick 等於 1 frame。
- `press(kind, track, at: t)`：表演者在 transport t 按下；指令在 `t + outputLatency` 之後的第一個 callback 送入，engine 換算回剛好是 t。
- `press(..., holdFiredAt:)`：模擬長按，時間戳記仍是按下時間。
- `played[t] = amp`：表演者在 transport t 演奏一個脈衝，模擬輸入會在 frame `t + D` 出現。
- 驗證方式是檢查 `out[t]`（左聲道輸出）在預期位置是否等於脈衝振幅。

情境涵蓋：自由長度第一軌、同步軌 quantize、晚按回補、疊錄對齊與 undo/redo、長按 undo、停止後 quantize 播放、ALL START/STOP、clear、fixed tempo 與 count-in、REC→DUB 與 replace、隨機壓力測試（ASan 下約 20 分鐘的模擬音訊）。

新增情境時沿用同一個 `Sim`，挑選不會與其他軌脈衝重疊的時間點。

## 待辦想法

- 效果器（input FX、track FX）
- Session 存檔與載入（WAV 加 JSON）
- Reverse、半速、one-shot
- 整場演出錄成單一檔案（ring buffer 加寫檔執行緒）
- 用 loopback 自動量測 round-trip latency
- 跟隨系統預設裝置變更
