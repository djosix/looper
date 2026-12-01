# Looper

給現場疊錄表演用的 macOS 多軌 looper。工作流參考 Boss RC-505 這類硬體 looper：每軌一顆 REC/DUB/PLAY、按住 STOP 清除、按住 REC 鍵 undo/redo、ALL START/STOP、Loop Sync 與 Quantize。可以用鍵盤、滑鼠或 MIDI 踏板操作，所有控制都能 learn。

原生 Swift + CoreAudio + CoreMIDI，零第三方相依。

## 建置與執行

需求：macOS 15 以上、Xcode（Swift 6）。

```sh
./build.sh          # 產生 build/Looper.app（release）
open build/Looper.app
./test.sh           # engine 離線測試（AddressSanitizer + 最佳化兩種組態）
./tools.sh smoke     # CoreAudio 實機 smoke test
./tools.sh preview   # 離線渲染 UI 截圖
```

建置只用 Apple 的 `swiftc` 編譯本專案原始碼並連結系統 framework，沒有任何套件管理器或第三方程式碼。

第一次啟動會詢問麥克風權限（錄音介面的輸入也算麥克風）。`build.sh` 使用 ad-hoc 簽章，每次重新編譯後簽章會變，macOS 可能會再問一次權限；若想避免，可以把 `codesign --sign -` 換成自己的 Developer ID。

## 裝置設定

在 Settings 選輸入與輸出裝置。同一台錄音介面直接使用；輸入與輸出是不同裝置時（例如內建麥克風 + 外接喇叭），程式會自動建立私有的 aggregate device 並開啟 drift compensation。

- Buffer size 建議 64 或 128。
- Main out 與 Click out 可以分開，把 click 送到耳機那組輸出，觀眾就聽不到節拍器。
- 每軌的 MON 是軟體監聽。錄音介面若有硬體 direct monitoring，可以把 MON 關掉避免聽到兩次。
- 偵測到輸出是筆電內建喇叭時會自動關閉監聽，避免回授。

## 工作流

| 狀態 | 按 REC/DUB/PLAY | 按 STOP |
|---|---|---|
| 空軌 | 開始錄音 | 無 |
| 錄音中 | 結束錄音，接著 DUB 或 PLAY（看 After REC 設定） | 結束錄音並停止 |
| 播放中 | 開始疊錄（DUB） | 停止（依 Stop mode） |
| 疊錄中 | 回到播放 | 停止 |
| 停止 | 播放 | 無 |
| 等待中 | 取消 | 取消 |

長按 REC/DUB/PLAY 是 undo/redo，長按 STOP 是清除該軌，和 RC-505 一樣。播放中長按 REC/DUB/PLAY 時，按下那一瞬間開始的短暫疊錄會被丟掉，再 undo 上一層，行為與硬體一致。錄音中長按不會取消錄音，避免踩住踏板就丟掉整段。

### Loop Sync

- 第一軌錄完決定循環長度（cycle），BPM 依「Beats per bar × Bars per cycle」推算顯示。
- 之後的軌在下一個 cycle（或 beat，看 Quantize 設定）開始錄，結束時長度取 cycle 的整數倍。
- Late-press tolerance（預設 120 ms）：在小節線之後這段時間內才按，仍視為從小節線開始。錄音內容會從輸入緩衝回補，所以按晚一點也不會掉拍頭。結束錄音時同理。
- 所有軌都停止後，再按播放或 ALL START 會立即開始，並以按下的時間重新對齊格線。

### Fixed BPM 與 count-in

Tempo 切到 Fixed 後設定 BPM，第一次錄音前會有一小節 count-in。Click 可設為 Off、Count-in only、On。已有 loop 時無法改 tempo。

### 延遲補償

錄進去的聲音會依裝置回報的 round-trip latency 自動往前對齊，所以疊錄會落在你聽到的拍點上。如果實際聽起來疊錄還是偏晚，到 Settings 調大 Latency calibration；偏早則調小。按鍵與踏板的時間點也會扣掉輸出延遲，以「你聽到的那一刻」為準。

## 預設鍵盤對應

| 按鍵 | 按一下 | 長按 |
|---|---|---|
| `1` 到 `8` | 第 N 軌 REC/DUB/PLAY | 第 N 軌 UNDO/REDO |
| `Q W E R T Y U I` | 第 N 軌 STOP | 第 N 軌 CLEAR |
| `A S D F G H J K` | 第 N 軌 MUTE | |
| `Z X C V B N M ,` | 選擇第 N 軌 | |
| `Space` | 選取軌 REC/DUB/PLAY | 選取軌 UNDO/REDO |
| `Tab` | 選取軌 STOP | 選取軌 CLEAR |
| `Delete` | 選取軌 UNDO/REDO | |
| `Return` | ALL START/STOP | |
| `←` `→` | 切換選取軌 | |
| `` ` `` | Click 開關 | |
| `⌘L` | Learn 模式 | |
| `⌘E` | 匯出所有 loop 為 WAV | |

滑鼠按鈕在按下（mouse down）時就觸發，不等放開，時間點和鍵盤一樣準。CLR 與 CLEAR ALL 必須按住才會執行，避免誤觸。

## MIDI 踏板與 Learn

1. 按上方 LEARN（或 `⌘L`），可對應的控制項會出現虛線框。
2. 點選要對應的按鈕或推桿，它會變成實線框。
3. 踩踏板、按 MIDI 鍵或轉 CC，就完成對應。也可以按鍵盤按鍵重新指定快捷鍵。
4. 右鍵控制項選「Learn hold」可對應長按動作。
5. `Esc` 取消目前的 learn 目標，再按一次離開 learn 模式。

支援 Note、CC、Program Change。CC 預設為 momentary（值越過 64 視為踩下，回到 64 以下視為放開，支援長按）。如果你的踏板是鎖定式（每踩一次在 127 與 0 之間切換），到 Mappings 把該對應的 CC toggle 打開，每次數值改變都算一次按下。音量推桿可以對應 CC 做連續控制。

MIDI 裝置熱插拔會自動重新連線，所有 MIDI 來源都會被接收。

## 其他

- 每軌最長 240 秒（Settings 可改），記憶體只在實際錄音時才占用。
- Undo 深度每軌 3 層。
- 匯出 WAV 為 32-bit float 立體聲，檔名含時間戳記。
- 設定與對應存在 `~/Library/Application Support/Looper/settings.json`。
- 換到不同取樣率的裝置時，現有 loop 會被清除。

## 架構

詳細設計見 [DEVELOP.md](DEVELOP.md)，開發規則與已知陷阱見 [AGENTS.md](AGENTS.md)。

| 檔案 | 內容 |
|---|---|
| `Sources/Core/LoopEngine.swift` | 即時音訊核心：狀態機、quantize、延遲補償錄音、undo、混音、click |
| `Sources/Core/LoopTrack.swift` | 每軌緩衝、writer segment、undo 堆疊 |
| `Sources/Core/EngineShared.swift` | UI 與音訊執行緒之間的 lock-free 參數、狀態與指令佇列 |
| `Sources/App/AudioIO.swift` | AUHAL 全雙工 I/O |
| `Sources/App/AudioDevices.swift` | 裝置列舉、延遲查詢、aggregate device |
| `Sources/App/MIDIInput.swift` | CoreMIDI（UMP）輸入 |
| `Sources/App/ControlRouter.swift` | 鍵盤、MIDI、滑鼠轉動作；長按判定；learn |
| `Sources/App/AppModel.swift` | UI 狀態、設定、裝置管理 |
| `Tests/main.swift` | engine 離線測試 |

音訊執行緒內不配置記憶體、不上鎖。錄音不是直接寫入當下的輸入，而是由每軌的 writer 落後 round-trip latency 從輸入歷史緩衝讀取，因此延遲補償、晚按回補、quantize 都用同一套機制處理，且精確到 sample。

## 尚未實作

- 效果器（input FX / track FX）
- Session 存檔與載入
- Reverse、半速、one-shot
- 整場演出錄成單一檔案
