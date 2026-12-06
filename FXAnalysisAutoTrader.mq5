//+------------------------------------------------------------------+
//|                                        FXAnalysisAutoTrader.mq5  |
//|        FX-analysis 五分盤 5 商品策略組合全自動 MT5 EA (v2.0)       |
//|         https://timsam8888-lab.github.io/fx-analysis-web/        |
//+------------------------------------------------------------------+
#property copyright "FX-analysis"
#property link      "https://timsam8888-lab.github.io/fx-analysis-web/"
#property version   "2.00"
#property description "Pure MQL5 EA executing FX-analysis 5-product top 5m combo strategies (XAU/XAG/BR/XNG/BTC) with exact SL/TP, 4h max-hold exit, and strict risk limits."

#include <Trade\Trade.mqh>

//+------------------------------------------------------------------+
//| Enumerations                                                     |
//+------------------------------------------------------------------+
enum ENUM_SIZING_MODE
{
   SIZING_RISK_PERCENT  = 0, // 以損定倉：淨值風險百分比 (%)
   SIZING_FIXED_USD     = 1, // 以損定倉：固定每筆風險金額 (帳戶幣別)
   SIZING_FIXED_LOT     = 2  // 固定手數 (Fixed Lot)
};

//+------------------------------------------------------------------+
//| Input Parameters (Aligned with user's exact 5-product setup)     |
//+------------------------------------------------------------------+
input group "=== 1. 安全與模擬倉保護 (Safety) ==="
input bool   InpDemoOnly             = true;    // 僅允許模擬倉執行（測試確認沒問題後再改為 false）
input ulong  InpMagicNumber          = 20260501;// EA 專屬 Magic Number（不影響手動單）
input int    InpPollSeconds          = 10;      // 訊號輪詢間隔（秒，建議 10）
input int    InpMaxFeedAgeSec        = 1800;    // 訊號檔超過幾秒未更新則暫停開新倉（防過期）

input group "=== 2. 訊號來源 (Local 10s Combo Scanner) ==="
input string InpApiUrl               = "http://127.0.0.1:8787/mt5-signals.json";
input string InpFallbackRawUrl       = "";      // 備援訊號網址（留空避免誤讀舊版策略）

input group "=== 3. 策略與下單過濾 (Strategy Filter) ==="
input bool   InpAllowLimitOrders     = true;    // 啟用掛單策略（如 FVG 限價）
input bool   InpAllowMarketOrders    = true;    // 啟用市價策略（5 商品組合主力）
input bool   InpSkipNewsPaused       = true;    // 重大財經事件前後 30 分鐘自動暫停
input double InpMinWinRate72         = 75.0;    // 最低綜合分數門檻（%）
input bool   InpAllowLimitMktFallback= false;   // 掛單價已剛觸及時是否改市價進場（預設嚴格掛單）
input double InpMaxMarketDriftR      = 0.15;    // 市價單允許偏離原進場價上限（以 R 倍數計）
input double InpMaxSpreadToRisk      = 0.15;    // 點差超過停損距離的此比例則放棄進場（0.15 = 15%）

input group "=== 4. 資金與倉位控管 (Position Sizing & Risk) ==="
input ENUM_SIZING_MODE InpSizingMode = SIZING_RISK_PERCENT; // 倉位計算模式
input double InpRiskPercent          = 1.0;     // 單筆風險百分比（%）
input double InpFixedRiskUSD         = 30.0;    // 固定風險金額（SIZING_FIXED_USD 時生效）
input double InpFixedLot             = 0.01;    // 固定手數（SIZING_FIXED_LOT 時生效）
input bool   InpSkipIfMinLotOverRisk = true;    // 最小手數(0.01)風險超標時跳過（保護帳戶）
input double InpMinLotRiskTolerance  = 1.0;     // 最小手數風險容忍倍數（1.0 = 嚴格不超標）
input double InpMaxLotSize           = 0.10;    // 單筆最大手數硬上限

input group "=== 5. 帳戶風控上限 (Risk Limits) ==="
input int    InpMaxOpenPositions     = 2;       // 同時最大持倉數
input int    InpMaxPendingOrders     = 2;       // 同時最大掛單數
input int    InpMaxPerSymbol         = 1;       // 單一商品最大持倉＋掛單數
input double InpDailyLossLimitPct    = 5.0;     // 單日最大虧損熔斷（%，達標後當日停開新倉）
input int    InpMaxHoldMinutes       = 240;     // 單筆最大持倉時間（分鐘，240=4小時與回測一致，0=不限）
input int    InpDeviationPoints      = 30;      // 市價單最大允許滑價（Points）

input group "=== 6. 券商商品代碼對應 (Broker Symbol Mapping) ==="
input string InpSymbolPrefix         = "";      // 券商商品代碼前綴（例如空字串）
input string InpSymbolSuffix         = "";      // 券商商品代碼後綴（例如 m / .raw / c，留空會自動偵測）

//+------------------------------------------------------------------+
//| Data Structures                                                  |
//+------------------------------------------------------------------+
struct Mt5Signal
{
   string id;
   string pair;
   string side;       // "buy" or "sell"
   string orderType;  // "limit" or "market"
   int    stratId;
   string stratKey;
   string stratLabel;
   double rr;
   double entry;
   double sl;
   double tp;
   long   formedAt;
   long   expiresAt;
   double wr72;
   double netR72;
   bool   newsPaused;
   string newsReason;
};

struct SeenRecord
{
   string id;
   long   ts;
};

//+------------------------------------------------------------------+
//| Global State                                                     |
//+------------------------------------------------------------------+
CTrade     g_trade;
SeenRecord g_seen[];
string     g_lastEtag          = "";
long       g_lastFeedGenAt     = 0;
long       g_lastSyncUtc       = 0;
int        g_lastSignalCount   = 0;
int        g_lastEligibleCount = 0;
string     g_lastStatusMsg     = "Initializing...";
string     g_lastActionMsg     = "Waiting for first sync";
int        g_dayKey            = 0;
double     g_dayStartEquity    = 0.0;
bool       g_dailyHalted       = false;
bool       g_demoBlocked       = false;
string     g_seenFileName      = "FXAnalysis_SeenSignals.txt";

//+------------------------------------------------------------------+
//| Expert initialization function                                   |
//+------------------------------------------------------------------+
int OnInit()
{
   if(InpDemoOnly && AccountInfoInteger(ACCOUNT_TRADE_MODE) != ACCOUNT_TRADE_MODE_DEMO)
   {
      g_demoBlocked = true;
      g_lastStatusMsg = "BLOCKED: InpDemoOnly=true on non-Demo account!";
      Print("[FXAnalysis] ", g_lastStatusMsg);
      UpdateDashboard();
      return(INIT_SUCCEEDED);
   }

   g_trade.SetExpertMagicNumber(InpMagicNumber);
   g_trade.SetDeviationInPoints(InpDeviationPoints);
   g_trade.SetAsyncMode(false);

   LoadSeenSignals();
   ResetDailyTrackerIfNeeded();

   int pollSec = MathMax(5, InpPollSeconds);
   EventSetTimer(pollSec);

   g_lastStatusMsg = "Started (Polling every " + IntegerToString(pollSec) + "s)";
   Print("[FXAnalysis v2.0] EA initialized. Magic=", InpMagicNumber,
         " Mode=", (AccountInfoInteger(ACCOUNT_TRADE_MODE) == ACCOUNT_TRADE_MODE_DEMO ? "DEMO" : "LIVE"),
         " Poll=", pollSec, "s MaxHold=", InpMaxHoldMinutes, "m");

   PollAndExecute();
   return(INIT_SUCCEEDED);
}

//+------------------------------------------------------------------+
//| Expert deinitialization function                                 |
//+------------------------------------------------------------------+
void OnDeinit(const int reason)
{
   EventKillTimer();
   SaveSeenSignals();
   Comment("");
}

//+------------------------------------------------------------------+
//| Expert tick function                                             |
//+------------------------------------------------------------------+
void OnTick()
{
   ResetDailyTrackerIfNeeded();
}

//+------------------------------------------------------------------+
//| Timer function: main polling & max-hold exit loop                |
//+------------------------------------------------------------------+
void OnTimer()
{
   if(g_demoBlocked)
   {
      UpdateDashboard();
      return;
   }
   ResetDailyTrackerIfNeeded();
   CheckMaxHoldPositions();
   PollAndExecute();
}

//+------------------------------------------------------------------+
//| Auto-Close Positions Exceeding Max Hold Time (4h = 48 M5 bars)   |
//+------------------------------------------------------------------+
void CheckMaxHoldPositions()
{
   if(InpMaxHoldMinutes <= 0) return;
   if(!TerminalInfoInteger(TERMINAL_TRADE_ALLOWED) || !MQLInfoInteger(MQL_TRADE_ALLOWED)) return;

   long maxHoldSec = (long)InpMaxHoldMinutes * 60;
   datetime nowSrv = TimeCurrent();

   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong ticket = PositionGetTicket(i);
      if(ticket == 0) continue;
      if((ulong)PositionGetInteger(POSITION_MAGIC) != InpMagicNumber) continue;

      datetime openTime = (datetime)PositionGetInteger(POSITION_TIME);
      long heldSec = (long)(nowSrv - openTime);
      if(heldSec >= maxHoldSec)
      {
         string sym = PositionGetString(POSITION_SYMBOL);
         g_trade.SetTypeFillingBySymbol(sym);
         if(g_trade.PositionClose(ticket, InpDeviationPoints))
         {
            g_lastActionMsg = StringFormat("MAX-HOLD CLOSE %s #%I64u (%dm)", sym, ticket, (int)(heldSec / 60));
            Print("[FXAnalysis] ", g_lastActionMsg);
         }
         else
         {
            Print("[FXAnalysis] Max-hold close failed for ", sym, " #", ticket, " Code=", g_trade.ResultRetcode());
         }
      }
   }
}

//+------------------------------------------------------------------+
//| Daily Equity & Drawdown Tracker (UTC Day)                        |
//+------------------------------------------------------------------+
void ResetDailyTrackerIfNeeded()
{
   MqlDateTime dt;
   TimeToStruct(TimeGMT(), dt);
   int today = dt.year * 10000 + dt.mon * 100 + dt.day;
   double equity  = AccountInfoDouble(ACCOUNT_EQUITY);
   double balance = AccountInfoDouble(ACCOUNT_BALANCE);

   if(today != g_dayKey || g_dayStartEquity <= 0.0)
   {
      g_dayKey = today;
      g_dayStartEquity = MathMax(balance, equity);
      g_dailyHalted = false;
   }

   if(g_dayStartEquity > 0.0 && InpDailyLossLimitPct > 0.0)
   {
      double ddPct = (g_dayStartEquity - equity) / g_dayStartEquity * 100.0;
      if(ddPct >= InpDailyLossLimitPct && !g_dailyHalted)
      {
         g_dailyHalted = true;
         g_lastActionMsg = StringFormat("DAILY LOSS LIMIT HIT (-%.2f%%). New entries halted today.", ddPct);
         Print("[FXAnalysis] ", g_lastActionMsg);
      }
   }
}

//+------------------------------------------------------------------+
//| Fetch Signal Feed & Process Signals                              |
//+------------------------------------------------------------------+
void PollAndExecute()
{
   if(!TerminalInfoInteger(TERMINAL_TRADE_ALLOWED) || !MQLInfoInteger(MQL_TRADE_ALLOWED))
   {
      g_lastStatusMsg = "Algo Trading disabled in MT5 toolbar/EA settings";
      UpdateDashboard();
      return;
   }

   string jsonBody = "";
   int httpCode = FetchSignalFeed(jsonBody);
   g_lastSyncUtc = (long)TimeGMT();

   if(httpCode == 304)
   {
      g_lastStatusMsg = "OK (304 Not Modified)";
      UpdateDashboard();
      return;
   }
   if(httpCode != 200 || StringLen(jsonBody) < 10)
   {
      g_lastStatusMsg = "Fetch failed (HTTP " + IntegerToString(httpCode) + ") - check local scanner & WebRequest";
      UpdateDashboard();
      return;
   }

   long genAt = JsonGetLong(jsonBody, "generatedAt");
   g_lastFeedGenAt = genAt;
   g_lastEligibleCount = (int)JsonGetLong(jsonBody, "eligibleCount");

   long nowUtc = (long)TimeGMT();
   if(genAt > 0 && (nowUtc - genAt) > InpMaxFeedAgeSec)
   {
      g_lastStatusMsg = StringFormat("Feed stale (%ds old > %ds limit)", (int)(nowUtc - genAt), InpMaxFeedAgeSec);
      UpdateDashboard();
      return;
   }

   string objStrings[];
   int count = ExtractJsonArrayObjects(jsonBody, "signals", objStrings);
   g_lastSignalCount = count;
   g_lastStatusMsg = StringFormat("OK (200) | Combos: %d | Signals: %d", g_lastEligibleCount, count);

   if(g_dailyHalted)
   {
      UpdateDashboard();
      return;
   }

   bool seenDirty = false;
   for(int i = 0; i < count; i++)
   {
      Mt5Signal sig;
      if(!ParseSignalObject(objStrings[i], sig))
         continue;

      if(IsSignalSeen(sig.id))
         continue;

      ProcessSignal(sig, seenDirty);
   }

   if(seenDirty)
      SaveSeenSignals();

   UpdateDashboard();
}

//+------------------------------------------------------------------+
//| HTTP Fetch with ETag + Optional Fallback                         |
//+------------------------------------------------------------------+
int FetchSignalFeed(string &outBody)
{
   char postData[];
   ArrayResize(postData, 0);
   char result[];
   string respHeaders = "";

   string headers = "User-Agent: FXAnalysis-MT5-EA/2.0\r\n"
                  + "Accept: application/vnd.github.raw, application/json\r\n";
   if(StringLen(g_lastEtag) > 0)
      headers += "If-None-Match: " + g_lastEtag + "\r\n";

   ResetLastError();
   int code = WebRequest("GET", InpApiUrl, headers, 10000, postData, result, respHeaders);
   if(code == -1)
   {
      int err = GetLastError();
      Print("[FXAnalysis] WebRequest error ", err, ". Ensure ", InpApiUrl, " is in MT5 Allow WebRequest list and local scanner is running.");
      return(-1);
   }

   if(code == 304)
      return(304);

   if(code == 200)
   {
      string etag = ExtractHeaderValue(respHeaders, "etag");
      if(StringLen(etag) > 0)
         g_lastEtag = etag;
      outBody = CharArrayToString(result, 0, WHOLE_ARRAY, CP_UTF8);
      return(200);
   }

   if(StringLen(InpFallbackRawUrl) > 0)
   {
      ArrayResize(result, 0);
      respHeaders = "";
      string rawHeaders = "User-Agent: FXAnalysis-MT5-EA/2.0\r\n";
      int rawCode = WebRequest("GET", InpFallbackRawUrl, rawHeaders, 10000, postData, result, respHeaders);
      if(rawCode == 200)
      {
         outBody = CharArrayToString(result, 0, WHOLE_ARRAY, CP_UTF8);
         return(200);
      }
      return(rawCode);
   }
   return(code);
}

//+------------------------------------------------------------------+
//| Validate & Execute a Single Signal                               |
//+------------------------------------------------------------------+
void ProcessSignal(const Mt5Signal &sig, bool &seenDirty)
{
   long nowUtc = (long)TimeGMT();

   // 1. Basic filters
   if(sig.orderType == "limit" && !InpAllowLimitOrders)
   {
      MarkSignalSeen(sig.id, nowUtc); seenDirty = true;
      return;
   }
   if(sig.orderType == "market" && !InpAllowMarketOrders)
   {
      MarkSignalSeen(sig.id, nowUtc); seenDirty = true;
      return;
   }
   if(sig.wr72 < InpMinWinRate72)
   {
      MarkSignalSeen(sig.id, nowUtc); seenDirty = true;
      return;
   }
   if(InpSkipNewsPaused && sig.newsPaused)
   {
      g_lastActionMsg = "Skip " + sig.pair + " (News: " + sig.newsReason + ")";
      Print("[FXAnalysis] ", g_lastActionMsg);
      MarkSignalSeen(sig.id, nowUtc); seenDirty = true;
      return;
   }
   if(sig.expiresAt > 0 && nowUtc >= sig.expiresAt)
   {
      MarkSignalSeen(sig.id, nowUtc); seenDirty = true;
      return;
   }

   // 2. Validate SL/TP geometry
   bool isBuy = (sig.side == "buy");
   if(!isBuy && sig.side != "sell") return;

   double riskDist = MathAbs(sig.entry - sig.sl);
   if(riskDist <= 0.0) return;
   if(isBuy && !(sig.sl < sig.entry && sig.tp > sig.entry)) return;
   if(!isBuy && !(sig.sl > sig.entry && sig.tp < sig.entry)) return;

   // 3. Resolve broker symbol
   string sym = ResolveBrokerSymbol(sig.pair);
   if(StringLen(sym) == 0)
   {
      g_lastActionMsg = "Symbol not found on broker: " + sig.pair;
      Print("[FXAnalysis] ", g_lastActionMsg);
      MarkSignalSeen(sig.id, nowUtc); seenDirty = true;
      return;
   }
   if(!SymbolSelect(sym, true))
   {
      Print("[FXAnalysis] SymbolSelect failed for ", sym);
      return;
   }

   long tradeMode = SymbolInfoInteger(sym, SYMBOL_TRADE_MODE);
   if(tradeMode == SYMBOL_TRADE_MODE_DISABLED || tradeMode == SYMBOL_TRADE_MODE_CLOSEONLY)
   {
      g_lastActionMsg = "Skip " + sym + " (Trading disabled / Close-only)";
      MarkSignalSeen(sig.id, nowUtc); seenDirty = true;
      return;
   }

   // 4. Exposure limits
   int totalPos = CountMyPositions("");
   int totalOrd = CountMyPendingOrders("");
   int symTotal = CountMyPositions(sym) + CountMyPendingOrders(sym);

   if(symTotal >= InpMaxPerSymbol)
   {
      g_lastActionMsg = "Skip " + sym + " (Already has position/pending)";
      MarkSignalSeen(sig.id, nowUtc); seenDirty = true;
      return;
   }
   if(sig.orderType == "market" && totalPos >= InpMaxOpenPositions)
   {
      g_lastActionMsg = "Skip " + sym + " (MaxOpenPositions reached)";
      MarkSignalSeen(sig.id, nowUtc); seenDirty = true;
      return;
   }
   if(sig.orderType == "limit" && totalOrd >= InpMaxPendingOrders)
   {
      g_lastActionMsg = "Skip " + sym + " (MaxPendingOrders reached)";
      MarkSignalSeen(sig.id, nowUtc); seenDirty = true;
      return;
   }

   // 5. Quote & Spread check
   double ask = SymbolInfoDouble(sym, SYMBOL_ASK);
   double bid = SymbolInfoDouble(sym, SYMBOL_BID);
   if(ask <= 0.0 || bid <= 0.0) return;

   double spread = ask - bid;
   if(InpMaxSpreadToRisk > 0.0 && spread > riskDist * InpMaxSpreadToRisk)
   {
      g_lastActionMsg = StringFormat("Skip %s (Spread %.5f > %.0f%% of SL)", sym, spread, InpMaxSpreadToRisk * 100.0);
      Print("[FXAnalysis] ", g_lastActionMsg);
      MarkSignalSeen(sig.id, nowUtc); seenDirty = true;
      return;
   }

   int digits = (int)SymbolInfoInteger(sym, SYMBOL_DIGITS);
   double point = SymbolInfoDouble(sym, SYMBOL_POINT);
   double minStopDist = (double)SymbolInfoInteger(sym, SYMBOL_TRADE_STOPS_LEVEL) * point;

   double entryNorm = NormalizeDouble(sig.entry, digits);
   double slNorm    = NormalizeDouble(sig.sl, digits);
   double tpNorm    = NormalizeDouble(sig.tp, digits);

   double execPrice = isBuy ? ask : bid;
   double calcEntry = (sig.orderType == "market") ? execPrice : entryNorm;

   // For market orders, recalculate exact RR target from real execution price (matches replay-combo-engine.mjs)
   if(sig.orderType == "market" && sig.rr > 0.0)
   {
      double execRisk = isBuy ? (execPrice - slNorm) : (slNorm - execPrice);
      if(execRisk <= MathMax(minStopDist, point))
      {
         g_lastActionMsg = "Skip MKT " + sym + " (Price already beyond SL)";
         MarkSignalSeen(sig.id, nowUtc); seenDirty = true;
         return;
      }
      tpNorm = NormalizeDouble(execPrice + (isBuy ? 1.0 : -1.0) * execRisk * sig.rr, digits);
   }

   // 6. Position sizing
   double lots = CalculateLots(sym, calcEntry, slNorm);
   if(lots <= 0.0)
   {
      MarkSignalSeen(sig.id, nowUtc); seenDirty = true;
      return;
   }

   g_trade.SetTypeFillingBySymbol(sym);
   string tag = (StringLen(sig.stratKey) > 0) ? sig.stratKey : ("S" + IntegerToString(sig.stratId));
   string comment = StringFormat("FXA-%s-1:%.1f", tag, sig.rr);

   bool ok = false;
   if(sig.orderType == "market")
   {
      if(isBuy && (execPrice <= slNorm + minStopDist || execPrice >= tpNorm - minStopDist))
      {
         g_lastActionMsg = "Skip MKT " + sym + " (Price already beyond SL/TP)";
         MarkSignalSeen(sig.id, nowUtc); seenDirty = true;
         return;
      }
      if(!isBuy && (execPrice >= slNorm - minStopDist || execPrice <= tpNorm + minStopDist))
      {
         g_lastActionMsg = "Skip MKT " + sym + " (Price already beyond SL/TP)";
         MarkSignalSeen(sig.id, nowUtc); seenDirty = true;
         return;
      }

      double drift = (isBuy ? (execPrice - entryNorm) : (entryNorm - execPrice)) / riskDist;
      if(drift > InpMaxMarketDriftR)
      {
         g_lastActionMsg = StringFormat("Skip MKT %s (Drifted +%.2fR > %.2fR)", sym, drift, InpMaxMarketDriftR);
         Print("[FXAnalysis] ", g_lastActionMsg);
         MarkSignalSeen(sig.id, nowUtc); seenDirty = true;
         return;
      }

      ok = isBuy
         ? g_trade.Buy(lots, sym, 0.0, slNorm, tpNorm, comment)
         : g_trade.Sell(lots, sym, 0.0, slNorm, tpNorm, comment);
   }
   else
   {
      long serverOffset = (long)(TimeTradeServer() - TimeGMT());
      datetime expiryServer = (sig.expiresAt > 0)
         ? (datetime)(sig.expiresAt + serverOffset)
         : (datetime)(TimeTradeServer() + 3000);

      if(expiryServer <= TimeTradeServer() + 180)
      {
         g_lastActionMsg = "Skip LMT " + sym + " (Expiry too close)";
         MarkSignalSeen(sig.id, nowUtc); seenDirty = true;
         return;
      }

      bool validLimit = isBuy
         ? (entryNorm <= ask - MathMax(minStopDist, point))
         : (entryNorm >= bid + MathMax(minStopDist, point));

      if(validLimit)
      {
         ok = isBuy
            ? g_trade.BuyLimit(lots, entryNorm, sym, slNorm, tpNorm, ORDER_TIME_SPECIFIED, expiryServer, comment)
            : g_trade.SellLimit(lots, entryNorm, sym, slNorm, tpNorm, ORDER_TIME_SPECIFIED, expiryServer, comment);
      }
      else if(InpAllowLimitMktFallback)
      {
         double distFromEntry = MathAbs(execPrice - entryNorm) / riskDist;
         bool safeSide = isBuy ? (execPrice > slNorm + minStopDist && execPrice < tpNorm - minStopDist)
                               : (execPrice < slNorm - minStopDist && execPrice > tpNorm + minStopDist);
         if(safeSide && distFromEntry <= 0.15)
         {
            ok = isBuy
               ? g_trade.Buy(lots, sym, 0.0, slNorm, tpNorm, comment + "-M")
               : g_trade.Sell(lots, sym, 0.0, slNorm, tpNorm, comment + "-M");
         }
         else
         {
            g_lastActionMsg = "Skip LMT " + sym + " (Price already crossed entry)";
            MarkSignalSeen(sig.id, nowUtc); seenDirty = true;
            return;
         }
      }
      else
      {
         g_lastActionMsg = "Skip LMT " + sym + " (Market already past limit price)";
         Print("[FXAnalysis] ", g_lastActionMsg);
         MarkSignalSeen(sig.id, nowUtc); seenDirty = true;
         return;
      }
   }

   if(ok)
   {
      g_lastActionMsg = StringFormat("PLACED %s %s %.2f lots (%s)",
                                     sig.orderType == "market" ? "MKT" : "LMT",
                                     sym + " " + (isBuy ? "BUY" : "SELL"),
                                     lots, comment);
      Print("[FXAnalysis] ", g_lastActionMsg,
            " Entry=", DoubleToString(calcEntry, digits),
            " SL=", DoubleToString(slNorm, digits),
            " TP=", DoubleToString(tpNorm, digits),
            " RetCode=", g_trade.ResultRetcode());
   }
   else
   {
      g_lastActionMsg = StringFormat("ORDER FAILED %s (Code %u: %s)",
                                     sym, g_trade.ResultRetcode(), g_trade.ResultRetcodeDescription());
      Print("[FXAnalysis] ", g_lastActionMsg);
   }

   MarkSignalSeen(sig.id, nowUtc);
   seenDirty = true;
}

//+------------------------------------------------------------------+
//| Position Sizing with Strict Min-Lot Risk Guard                   |
//+------------------------------------------------------------------+
double CalculateLots(const string sym, const double entryPrice, const double slPrice)
{
   double volMin  = SymbolInfoDouble(sym, SYMBOL_VOLUME_MIN);
   double volMax  = SymbolInfoDouble(sym, SYMBOL_VOLUME_MAX);
   double volStep = SymbolInfoDouble(sym, SYMBOL_VOLUME_STEP);
   if(volMin <= 0.0 || volStep <= 0.0) return(0.0);

   double maxCap = MathMin(volMax, InpMaxLotSize);
   int volDigits = (volStep < 0.01) ? 3 : ((volStep < 0.1) ? 2 : ((volStep < 1.0) ? 1 : 0));

   if(InpSizingMode == SIZING_FIXED_LOT)
   {
      double lots = MathFloor(InpFixedLot / volStep) * volStep;
      return(NormalizeDouble(MathMax(volMin, MathMin(maxCap, lots)), volDigits));
   }

   double equity = AccountInfoDouble(ACCOUNT_EQUITY);
   double riskMoney = (InpSizingMode == SIZING_RISK_PERCENT)
      ? equity * (InpRiskPercent / 100.0)
      : InpFixedRiskUSD;
   if(riskMoney <= 0.0) return(0.0);

   double tickSize = SymbolInfoDouble(sym, SYMBOL_TRADE_TICK_SIZE);
   double tickVal  = SymbolInfoDouble(sym, SYMBOL_TRADE_TICK_VALUE_LOSS);
   if(tickVal <= 0.0) tickVal = SymbolInfoDouble(sym, SYMBOL_TRADE_TICK_VALUE);
   double slDist = MathAbs(entryPrice - slPrice);
   if(tickSize <= 0.0 || tickVal <= 0.0 || slDist <= 0.0) return(0.0);

   double lossPerLot = (slDist / tickSize) * tickVal;
   if(lossPerLot <= 0.0) return(0.0);

   double rawLots = riskMoney / lossPerLot;
   if(rawLots < volMin)
   {
      double minLotRisk = volMin * lossPerLot;
      if(InpSkipIfMinLotOverRisk && minLotRisk > riskMoney * InpMinLotRiskTolerance)
      {
         g_lastActionMsg = StringFormat("Skip %s (Min lot %.3f risks $%.2f > limit $%.2f)",
                                        sym, volMin, minLotRisk, riskMoney * InpMinLotRiskTolerance);
         Print("[FXAnalysis] ", g_lastActionMsg);
         return(0.0);
      }
      rawLots = volMin;
   }

   double stepped = MathFloor(rawLots / volStep) * volStep;
   double finalLots = MathMax(volMin, MathMin(maxCap, stepped));
   return(NormalizeDouble(finalLots, volDigits));
}

//+------------------------------------------------------------------+
//| Broker Symbol Resolver (Handles Suffixes & Commodity Aliases)    |
//+------------------------------------------------------------------+
string ResolveBrokerSymbol(const string pair)
{
   string clean = pair;
   StringReplace(clean, "/", "");
   StringToUpper(clean);

   string candidates[];
   int n = 0;

   AddCandidate(candidates, n, InpSymbolPrefix + clean + InpSymbolSuffix);
   if(StringLen(InpSymbolPrefix) > 0 || StringLen(InpSymbolSuffix) > 0)
      AddCandidate(candidates, n, clean);

   // Aliases for the 5 target products across EBC & major MT5 brokers
   if(clean == "XAUUSD") { AddCandidate(candidates, n, "GOLD"); }
   else if(clean == "XAGUSD") { AddCandidate(candidates, n, "SILVER"); }
   else if(clean == "XBRUSD" || clean == "BRUSD") { AddCandidate(candidates, n, "XBRUSD"); AddCandidate(candidates, n, "UKOIL"); AddCandidate(candidates, n, "BRENT"); AddCandidate(candidates, n, "BCOUSD"); AddCandidate(candidates, n, "UKOUSD"); }
   else if(clean == "XNGUSD") { AddCandidate(candidates, n, "NATGAS"); AddCandidate(candidates, n, "NATGASUSD"); AddCandidate(candidates, n, "NGAS"); AddCandidate(candidates, n, "NG"); }
   else if(clean == "BTCUSD") { AddCandidate(candidates, n, "BTCUSDT"); AddCandidate(candidates, n, "BITCOIN"); }
   else if(clean == "XTIUSD") { AddCandidate(candidates, n, "USOIL"); AddCandidate(candidates, n, "XTIUSD"); AddCandidate(candidates, n, "WTI"); AddCandidate(candidates, n, "WTICOUSD"); }

   for(int i = 0; i < n; i++)
   {
      if(SymbolExistsExact(candidates[i]))
         return(candidates[i]);
   }

   int total = SymbolsTotal(false);
   for(int c = 0; c < n; c++)
   {
      string target = candidates[c];
      int tLen = StringLen(target);
      for(int i = 0; i < total; i++)
      {
         string s = SymbolName(i, false);
         string su = s;
         StringToUpper(su);
         if(StringFind(su, target) == 0 && StringLen(su) <= tLen + 5)
            return(s);
      }
   }
   return("");
}

void AddCandidate(string &arr[], int &count, const string val)
{
   if(StringLen(val) == 0) return;
   ArrayResize(arr, count + 1);
   arr[count] = val;
   count++;
}

bool SymbolExistsExact(const string sym)
{
   bool custom = false;
   return(SymbolExist(sym, custom));
}

//+------------------------------------------------------------------+
//| Position & Pending Order Counters (Magic-isolated)               |
//+------------------------------------------------------------------+
int CountMyPositions(const string symFilter)
{
   int count = 0;
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong ticket = PositionGetTicket(i);
      if(ticket == 0) continue;
      if((ulong)PositionGetInteger(POSITION_MAGIC) != InpMagicNumber) continue;
      if(StringLen(symFilter) > 0 && PositionGetString(POSITION_SYMBOL) != symFilter) continue;
      count++;
   }
   return(count);
}

int CountMyPendingOrders(const string symFilter)
{
   int count = 0;
   for(int i = OrdersTotal() - 1; i >= 0; i--)
   {
      ulong ticket = OrderGetTicket(i);
      if(ticket == 0) continue;
      if((ulong)OrderGetInteger(ORDER_MAGIC) != InpMagicNumber) continue;
      if(StringLen(symFilter) > 0 && OrderGetString(ORDER_SYMBOL) != symFilter) continue;
      count++;
   }
   return(count);
}

//+------------------------------------------------------------------+
//| Persistent Seen-Signal Deduplication                             |
//+------------------------------------------------------------------+
bool IsSignalSeen(const string id)
{
   int n = ArraySize(g_seen);
   for(int i = 0; i < n; i++)
   {
      if(g_seen[i].id == id)
         return(true);
   }
   return(false);
}

void MarkSignalSeen(const string id, const long ts)
{
   if(IsSignalSeen(id)) return;
   int n = ArraySize(g_seen);
   ArrayResize(g_seen, n + 1);
   g_seen[n].id = id;
   g_seen[n].ts = ts;
}

void LoadSeenSignals()
{
   ArrayResize(g_seen, 0);
   int h = FileOpen(g_seenFileName, FILE_READ | FILE_TXT | FILE_ANSI);
   if(h == INVALID_HANDLE) return;

   long cutoff = (long)TimeGMT() - 48 * 3600;
   while(!FileIsEnding(h))
   {
      string line = FileReadString(h);
      if(StringLen(line) == 0) continue;
      string parts[];
      if(StringSplit(line, '\t', parts) >= 2)
      {
         long ts = StringToInteger(parts[1]);
         if(ts >= cutoff)
            MarkSignalSeen(parts[0], ts);
      }
   }
   FileClose(h);
}

void SaveSeenSignals()
{
   int h = FileOpen(g_seenFileName, FILE_WRITE | FILE_TXT | FILE_ANSI);
   if(h == INVALID_HANDLE) return;

   long cutoff = (long)TimeGMT() - 48 * 3600;
   int n = ArraySize(g_seen);
   for(int i = 0; i < n; i++)
   {
      if(g_seen[i].ts >= cutoff)
         FileWriteString(h, g_seen[i].id + "\t" + IntegerToString(g_seen[i].ts) + "\n");
   }
   FileClose(h);
}

//+------------------------------------------------------------------+
//| Lightweight Flat JSON Parser (Zero External Dependencies)        |
//+------------------------------------------------------------------+
int ExtractJsonArrayObjects(const string json, const string arrayKey, string &outObjs[])
{
   ArrayResize(outObjs, 0);
   string needle = "\"" + arrayKey + "\"";
   int keyPos = StringFind(json, needle);
   if(keyPos < 0) return(0);

   int arrStart = StringFind(json, "[", keyPos + StringLen(needle));
   if(arrStart < 0) return(0);

   int len = StringLen(json);
   bool inString = false;
   bool escaped = false;
   int depth = 0;
   int objStart = -1;
   int count = 0;

   for(int i = arrStart + 1; i < len; i++)
   {
      ushort ch = StringGetCharacter(json, i);
      if(escaped) { escaped = false; continue; }
      if(ch == '\\' && inString) { escaped = true; continue; }
      if(ch == '"') { inString = !inString; continue; }
      if(inString) continue;

      if(ch == '{')
      {
         if(depth == 0) objStart = i;
         depth++;
      }
      else if(ch == '}')
      {
         depth--;
         if(depth == 0 && objStart >= 0)
         {
            ArrayResize(outObjs, count + 1);
            outObjs[count] = StringSubstr(json, objStart, i - objStart + 1);
            count++;
            objStart = -1;
         }
      }
      else if(ch == ']' && depth == 0)
      {
         break;
      }
   }
   return(count);
}

bool ParseSignalObject(const string obj, Mt5Signal &sig)
{
   sig.id         = JsonGetString(obj, "id");
   sig.pair       = JsonGetString(obj, "pair");
   sig.side       = JsonGetString(obj, "side");
   sig.orderType  = JsonGetString(obj, "orderType");
   sig.stratId    = (int)JsonGetLong(obj, "stratId");
   sig.stratKey   = JsonGetString(obj, "stratKey");
   sig.stratLabel = JsonGetString(obj, "stratLabel");
   sig.rr         = JsonGetDouble(obj, "rr");
   sig.entry      = JsonGetDouble(obj, "entry");
   sig.sl         = JsonGetDouble(obj, "sl");
   sig.tp         = JsonGetDouble(obj, "tp");
   sig.formedAt   = JsonGetLong(obj, "formedAt");
   sig.expiresAt  = JsonGetLong(obj, "expiresAt");
   sig.wr72       = JsonGetDouble(obj, "wr72");
   sig.netR72     = JsonGetDouble(obj, "netR72");
   sig.newsPaused = JsonGetBool(obj, "newsPaused");
   sig.newsReason = JsonGetString(obj, "newsReason");
   return(StringLen(sig.id) > 0 && StringLen(sig.pair) > 0 && sig.entry > 0.0 && sig.sl > 0.0 && sig.tp > 0.0);
}

int JsonFindValueStart(const string json, const string key)
{
   string needle = "\"" + key + "\"";
   int pos = StringFind(json, needle);
   if(pos < 0) return(-1);
   int colon = StringFind(json, ":", pos + StringLen(needle));
   if(colon < 0) return(-1);
   int len = StringLen(json);
   int i = colon + 1;
   while(i < len)
   {
      ushort ch = StringGetCharacter(json, i);
      if(ch != ' ' && ch != '\t' && ch != '\r' && ch != '\n')
         return(i);
      i++;
   }
   return(-1);
}

string JsonGetString(const string json, const string key)
{
   int i = JsonFindValueStart(json, key);
   if(i < 0 || StringGetCharacter(json, i) != '"') return("");
   i++;
   int len = StringLen(json);
   string out = "";
   bool escaped = false;
   while(i < len)
   {
      ushort ch = StringGetCharacter(json, i);
      if(escaped)
      {
         out += ShortToString(ch);
         escaped = false;
      }
      else if(ch == '\\')
      {
         escaped = true;
      }
      else if(ch == '"')
      {
         break;
      }
      else
      {
         out += ShortToString(ch);
      }
      i++;
   }
   return(out);
}

string JsonGetRawToken(const string json, const string key)
{
   int i = JsonFindValueStart(json, key);
   if(i < 0) return("");
   int len = StringLen(json);
   int start = i;
   while(i < len)
   {
      ushort ch = StringGetCharacter(json, i);
      if(ch == ',' || ch == '}' || ch == ']' || ch == ' ' || ch == '\t' || ch == '\r' || ch == '\n')
         break;
      i++;
   }
   return(StringSubstr(json, start, i - start));
}

double JsonGetDouble(const string json, const string key)
{
   string tok = JsonGetRawToken(json, key);
   if(StringLen(tok) == 0 || tok == "null") return(0.0);
   return(StringToDouble(tok));
}

long JsonGetLong(const string json, const string key)
{
   string tok = JsonGetRawToken(json, key);
   if(StringLen(tok) == 0 || tok == "null") return(0);
   return(StringToInteger(tok));
}

bool JsonGetBool(const string json, const string key)
{
   return(JsonGetRawToken(json, key) == "true");
}

string ExtractHeaderValue(const string headers, const string headerNameLower)
{
   string lines[];
   int n = StringSplit(headers, '\n', lines);
   for(int i = 0; i < n; i++)
   {
      string line = lines[i];
      StringReplace(line, "\r", "");
      int colon = StringFind(line, ":");
      if(colon <= 0) continue;
      string name = StringSubstr(line, 0, colon);
      StringToLower(name);
      StringTrimLeft(name);
      StringTrimRight(name);
      if(name == headerNameLower)
      {
         string val = StringSubstr(line, colon + 1);
         StringTrimLeft(val);
         StringTrimRight(val);
         return(val);
      }
   }
   return("");
}

//+------------------------------------------------------------------+
//| On-Chart Status HUD                                              |
//+------------------------------------------------------------------+
void UpdateDashboard()
{
   double equity = AccountInfoDouble(ACCOUNT_EQUITY);
   double ddPct  = (g_dayStartEquity > 0.0) ? ((equity - g_dayStartEquity) / g_dayStartEquity * 100.0) : 0.0;
   string mode   = (AccountInfoInteger(ACCOUNT_TRADE_MODE) == ACCOUNT_TRADE_MODE_DEMO) ? "DEMO" : "LIVE";
   string syncStr = (g_lastSyncUtc > 0) ? TimeToString((datetime)g_lastSyncUtc, TIME_DATE | TIME_SECONDS) + " UTC" : "N/A";
   string feedStr = (g_lastFeedGenAt > 0) ? TimeToString((datetime)g_lastFeedGenAt, TIME_DATE | TIME_SECONDS) + " UTC" : "N/A";

   string text = "";
   text += "=== FX-analysis AutoTrader (MT5 EA v2.0 · 5 Combos) ===\n";
   text += "Account: " + mode + " | Equity: $" + DoubleToString(equity, 2)
         + StringFormat(" | Today: %+.2f%%", ddPct) + (g_dailyHalted ? " [HALTED]" : "") + "\n";
   text += "Status: " + g_lastStatusMsg + "\n";
   text += "Last Sync: " + syncStr + " | Feed Time: " + feedStr + "\n";
   text += StringFormat("Open Pos: %d/%d | Pending: %d/%d | MaxHold: %dm | Seen: %d\n",
                        CountMyPositions(""), InpMaxOpenPositions,
                        CountMyPendingOrders(""), InpMaxPendingOrders,
                        InpMaxHoldMinutes, ArraySize(g_seen));
   text += "Last Action: " + g_lastActionMsg + "\n";
   Comment(text);
}
//+------------------------------------------------------------------+
