# FX-analysis MT5 全自動交易系統（v2.0 · 五分盤 6 商品策略組合）

直接對接 [fx-analysis-web](https://timsam8888-lab.github.io/fx-analysis-web/) 最新 **「五分盤策略組合回測引擎（`replay-combo-engine.mjs` + `replay-advanced.mjs`）」**，專攻綜合排名第一名的 6 項核心商品，搭配本機 10 秒極速掃描器與純 MQL5 EA 全自動執行。

---

## 目前啟用的 6 商品策略組合（`local-scanner/combos.json`）

| 商品 | 策略組合（M5 收盤觸發） | 停損：停利 | 20 天綜合分 | 執行規則 |
| :--- | :--- | :---: | :---: | :--- |
| **XAU/USD** | `20 根區間突破` + `MACD＋近期高低` + `亞洲箱突破＋趨勢` | **1:3** | `98.9` | 市價進場・4h 最大持倉 |
| **XAG/USD** | `均線趨勢回踩再突破` + `20 根區間突破` + `EMA＋RSI＋隨機指標` + `EMA9/21＋結構止損` | **1:3** | `99.9` | 市價進場・4h 最大持倉 |
| **XBR/USD** | `SMA10/30 交叉` + `逐日更新的機器學習` | **1:2** | `99.3` | 市價進場・4h 最大持倉 |
| **XTI/USD** | `三根同色反轉` + `Z 分數均值回歸` | **1:3** | `99.4` | 市價進場・4h 最大持倉 |
| **XNG/USD** | `RSI30/70 回歸` + `三根同色反轉` + `VWAP 耗竭回歸` + `Z 分數均值回歸` | **1:3** | `99.4` | 市價進場・4h 最大持倉 |
| **BTC/USD** | `布林帶＋RSI＋EMA` + `CofiBit 隨機動能` + `逐日更新的機器學習` | **1:1** | `96.2` | 市價進場・4h 最大持倉 |

> - 單商品同一根 K 棒若遇多空訊號衝突，自動跳過不進場；同方向則依引擎策略順序優先採用。
> - `BR/USD` 與 `BTC/USD` 的「逐日更新的機器學習（`walkMl`）」自動讀取 `strategy-data/replay-m5` 近 16 天歷史 5 分 K 訓練，並即時銜接最新收盤 K 棒，與網頁回測 100% 一致。
> - 隨時修改 `local-scanner/combos.json` 即可調整商品、策略或盈虧比。

---

## EA 預設風控參數（v2.0 已內建對齊）

| 參數 | 預設值 | 說明 |
| :--- | :--- | :--- |
| `InpDemoOnly` | `true` | 模擬倉安全鎖（測穩再改 `false`） |
| `InpPollSeconds` | `10` | 每 10 秒同步本機掃描器 |
| `InpApiUrl` | `http://127.0.0.1:8787/mt5-signals.json` | 本機 10 秒掃描器位址 |
| `InpMaxMarketDriftR` | `0.15` | 市價偏離原進場位 > `0.15R` 放棄進場 |
| `InpMaxSpreadToRisk` | `0.15` | 點差超過停損距離 `15%` 放棄進場 |
| `InpSizingMode` | `SIZING_RISK_PERCENT` | 以損定倉（淨值風險 %） |
| `InpRiskPercent` | `1.0%` | 單筆風險 1%（若改固定金額模式預設 `30.0`） |
| `InpSkipIfMinLotOverRisk` | `true` | 最小手數風險超標時跳過 |
| `InpMinLotRiskTolerance` | `1.0` | 嚴格容忍倍數 `1.0x` |
| `InpMaxLotSize` | `0.10` | 單筆最大手數硬上限 |
| `InpMaxOpenPositions` / `Pending` | `2` / `2` | 同時最大持倉 2 筆、掛單 2 筆、單商品 1 筆 |
| `InpDailyLossLimitPct` | `5.0%` | 單日最大虧損熔斷 `-5%` |
| `InpMaxHoldMinutes` | `240` | 單筆最大持倉 4 小時（48 根 5 分 K）自動市價平倉 |

---

## 更新與啟動步驟

1. 重新下載本專案（`<> Code → Download ZIP`），解壓覆蓋原本資料夾。
2. 雙擊 `local-scanner\start-scanner.bat`，看到印出 5 個商品的 `Scan OK`（約 1 秒完成）後縮小即可。
3. 在 MT5 按 `F4` 開 MetaEditor，將新版 [`FXAnalysisAutoTrader.mq5`](FXAnalysisAutoTrader.mq5) 內容貼上並按 `F7` 編譯（`0 errors`）。
4. 回到 MT5 圖表按 `F7` → 點右下角 **「重置（Reset）」** 套用 v2.0 全部新預設值 → 按 **「確定」**！
