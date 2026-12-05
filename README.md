# FX-analysis MT5 全自動交易 EA（純 MQL5）

獨立存放的純 MQL5 Expert Advisor（[`FXAnalysisAutoTrader.mq5`](FXAnalysisAutoTrader.mq5)），直接對接 [fx-analysis-web](https://timsam8888-lab.github.io/fx-analysis-web/) **「今日最優配對 ＆ 自動掃描」** 的主力策略（涵蓋全部 40 組商品 × 方案 1～12 掛單與市價策略、72h 勝率門檻、精準進場價 / SL / TP 與重大財經事件前後 30 分鐘自動暫停）。

- **直接下載 EA 檔（右鍵另存新檔）**：https://raw.githubusercontent.com/timsam8888-lab/fx-mt5-autotrader/main/FXAnalysisAutoTrader.mq5

## 架構說明

1. **雲端訊號來源（由 `fx-analysis-web` GitHub Actions 免費提供）**：
   - `timsam8888-lab/fx-analysis-web` 的排程每分鐘掃描「今日最優配對」主力方案（72h 勝率 ≥ 75%、零負區間），將即時可執行訊號發佈到 `strategy-data` 分支的 `mt5-signals.json`。
   - 訊號檔內含每一筆訊號的精準 `entry`、`sl`、`tp`、`rr`、`orderType`（`limit` / `market`）、`expiresAt` 與 `newsPaused` 狀態。
2. **本機 / VPS 端（純 MT5，不需額外跑 Python 或 Node）**：
   - 只要在 MT5 載入單一 EA [`FXAnalysisAutoTrader.mq5`](FXAnalysisAutoTrader.mq5)，掛在**任意一張圖表**（例如 `EURUSD M5`），即可自動輪詢並替全部 40 組商品下單。
   - 內建 `ETag (If-None-Match)` 快取機制，無新訊號時回傳 `304 Not Modified`，不浪費 GitHub API 額度且零 CDN 延遲。

---

## 安裝與啟動步驟（先跑模擬倉）

### 步驟 1：允許 MT5 連線 GitHub 訊號網址
1. 開啟 MT5，上方選單點 **工具（Tools）→ 選項（Options）→ EA 交易（Expert Advisors）**。
2. 勾選：
   - ✅ **允許演算法交易（Allow Algorithmic Trading）**
   - ✅ **允許列出 URL 的 WebRequest（Allow WebRequest for listed URL）**
3. 新增以下兩個網址：
   - `https://api.github.com`
   - `https://raw.githubusercontent.com`
4. 點「確定」。

### 步驟 2：編譯 EA
1. 在 MT5 點 **檔案（File）→ 開啟資料夾（Open Data Folder）**。
2. 進入 `MQL5\Experts\`，將 [`FXAnalysisAutoTrader.mq5`](FXAnalysisAutoTrader.mq5) 複製進去。
3. 在 MT5 按 `F4` 開啟 MetaEditor，打開 `FXAnalysisAutoTrader.mq5`，按 `F7`（編譯）確認 `0 errors`。

### 步驟 3：掛到模擬倉圖表啟動
1. 確認 MT5 已登入**模擬帳戶（Demo）**，且工具列的 **「演算法交易（Algo Trading）」** 按鈕為綠色開啟狀態。
2. 打開任意一張圖表（例如 `EURUSD M5`），從左側導航器把 `FXAnalysisAutoTrader` 拖曳到圖表上。
3. 在「常見（Common）」分頁勾選 **允許演算法交易**；在「輸入（Inputs）」分頁確認參數（預設已開啟 `InpDemoOnly = true` 模擬倉安全鎖）。
4. 圖表左上角會立即顯示狀態面板（HUD），看到 `Status: OK (200)` 即代表連線成功！

---

## 建議參數設定

| 參數 | 模擬倉測試（預設） | 100u 實盤（標準倉） | 100u 實盤（美分倉 Cent） |
| :--- | :--- | :--- | :--- |
| `InpDemoOnly` | `true`（鎖定模擬倉） | 確認穩定後改 `false` | 確認穩定後改 `false` |
| `InpSizingMode` | `SIZING_RISK_PERCENT` | `SIZING_RISK_PERCENT` | `SIZING_RISK_PERCENT` |
| `InpRiskPercent` | `5.0%` | `5.0%`（與網站一致） | `5.0%` |
| `InpSkipIfMinLotOverRisk` | `true` | `true`（防黃金/大點距超額虧損） | `true` |
| `InpMaxLotSize` | `0.10` | `0.05` | `0.50`（美分倉相當於標準 0.005） |
| `InpMaxOpenPositions` | `5` | `3` | `5` |
| `InpDailyLossLimitPct` | `15.0%` | `15.0%` | `15.0%` |

> **100u 實盤提示**：如果使用標準倉（最小 `0.01 手`），當黃金（`XAUUSD`）或高波動外匯的停損距離較寬、導致 `0.01 手` 虧損超過你設定的風險上限 × `1.5` 倍時，`InpSkipIfMinLotOverRisk = true` 會自動跳過該筆交易並在左上角顯示原因，避免單筆就重傷本金。若券商支援 **美分倉（Cent）**，100u = 10,000 美分，倉位切分會精準得多。

---

## 內建風控與防呆機制
- **模擬倉安全鎖**：預設 `InpDemoOnly = true`，不小心掛到實盤也不會下單。
- **伺服器端硬停損 / 停利**：每張市價單與掛單送出時皆附帶策略精準 SL / TP，就算電腦關機或斷網依然受保護。
- **掛單自動過期**：方案 1～6 掛單自動帶入伺服器時間對應的 `expiresAt`，過期自動撤單。
- **新聞避險**：自動同步網站 `economic-calendar.json`，重大高影響事件前後 30 分鐘自動跳過受影響貨幣對。
- **點差與滑價保護**：點差超過停損距離 25% 不進場；市價單偏離原進場位超過 `0.45R` 不追價。
- **重啟防重複下單**：已處理訊號 ID 會寫入 `MQL5/Files/FXAnalysis_SeenSignals.txt`，重開 MT5 或 VPS 不會重複開倉。
- **Magic Number 隔離**：預設 `20260501`，完全不干擾你的手動單。

---

## 進階加速：本機 10 秒極速掃描（方案一）

如果不希望受到 GitHub Actions 免費排程偶發延遲影響，可以直接在你跑 MT5 的同一台 Windows 電腦啟動 `local-scanner/`，達成 **每 10 秒掃描一次、5 分 K 收盤秒進場**：

1. 確認電腦已安裝 [Node.js LTS](https://nodejs.org/)（免 `npm install`，零外部套件）。
2. 下載本專案，雙擊 `local-scanner\start-scanner.bat`（小黑窗縮小即可，會自動從 `fx-analysis-web` 同步最新策略）。
3. 在 MT5 按 `Ctrl + O` → `EA 交易` → WebRequest 白名單新增 `http://127.0.0.1:8787`。
4. 在 MT5 圖表按 `F7` → 輸入（Inputs）：
   - `InpPollSeconds` 改成 `10`
   - `InpApiUrl` 改成 `http://127.0.0.1:8787/mt5-signals.json`
   - 按「確定」即完成！

