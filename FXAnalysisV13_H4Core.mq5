//+------------------------------------------------------------------+
//|                                       FXAnalysisV13_H4Core.mq5   |
//|  Clean-Slate v1.3 H4 3-Engine Core Native MT5 EA (ECC CP-09)     |
//|  Engines:                                                        |
//|    1. XBR/USD H4 Donchian(20/10) Long-Only  (Priority 1, +Swap)  |
//|    2. BTC/USD H4 Donchian(20/10) Long/Short (Priority 2, 24/7)   |
//|    3. XBR/USD H4 EMA(20/50) Pullback Long   (Priority 3, +Swap)  |
//|  Risk & Governance (Frozen CP-02 + CP-08):                       |
//|    - 0.5% target risk, 0.01-lot tolerance up to 1.0%             |
//|    - Brent shared 1.0% bucket (incl. spread+comm), Portfolio 2%  |
//|    - 3.0% daily loss breaker, 15.0% persisted M2M DD halt        |
//|    - Friday 20:55 UTC flat for Brent, Spread > 15% SL skip       |
//|    - Demo-only protection ON by default for 30-trade Demo gate   |
//+------------------------------------------------------------------+
#property copyright "FX-Analysis ECC v1.3"
#property link      "https://timsam8888-lab.github.io/fx-analysis-web/replay.html"
#property version   "1.30"
#property strict

#include <Trade/Trade.mqh>

//+------------------------------------------------------------------+
//| Input Parameters                                                 |
//+------------------------------------------------------------------+
input group "=== 1. 安全與模擬倉保護 (Safety & Demo Gate) ==="
input bool   InpDemoOnly             = true;      // 僅允許模擬倉執行（Pro Demo 跑滿 30 筆驗收後再改 false）
input ulong  InpMagicBase            = 20261210;  // 基礎 Magic（+1=XBR_DC20, +2=BTC_DC20, +3=XBR_EMA）
input int    InpBrokerUtcOffsetHours = 2;         // 券商伺服器 UTC 時差（冬令 2 / 夏令 3）
input bool   InpReset15PctHaltFlag   = false;     // 設 true 一次可手動解除 15% 停機鎖（檢討後使用）

input group "=== 2. 商品名稱與引擎開關 (Symbols & Roster) ==="
input string InpBrentSymbol          = "XBRUSD";  // 布蘭特原油 MT5 代碼（若券商為 UKOIL/BRUSD 請自行修改）
input string InpBtcSymbol            = "BTCUSD";  // 比特幣 MT5 代碼
input bool   InpEnableBrentDC20      = true;      // 引擎 1：XBR H4 Donchian20 正息多（主力，優先權 1）
input bool   InpEnableBtcDC20        = true;      // 引擎 2：BTC H4 Donchian20 雙向（分散主力，優先權 2）
input bool   InpEnableBrentEma       = true;      // 引擎 3：XBR H4 EMA20/50 回踩多（輔助，共用 Brent 1% 額度）

input group "=== 3. 資金、同桶額度與熔斷 (Risk & Circuit Breakers) ==="
input double InpTargetRiskPct        = 0.5;       // 單筆目標風險（%）
input double InpMaxSwingRiskPct      = 1.0;       // 0.01 手最小單位放寬上限（%）
input double InpBrentBucketCapPct    = 1.0;       // Brent 共用風險桶上限（%，含預估點差與佣金）
input double InpPortfolioCapPct      = 2.0;       // 組合同時總風險上限（%）
input double InpDailyLossPct         = 3.0;       // 單日盯市虧損熔斷（%）
input double InpMaxGlobalDdPct       = 15.0;      // 組合盯市最大回撤停機（%，觸發後鎖新單不自動解鎖）
input double InpCommissionPerLotUsd  = 6.0;       // 每標準手來回佣金預估（USD）
input double InpMaxSpreadToSlRatio   = 0.15;      // 點差超過停損距離此比例則跳過（0.15 = 15%）
input double InpMaxLotCap            = 0.50;      // 單筆最大手數硬上限
input int    InpDeviationPoints      = 40;        // 市價單最大允許滑價（Points）

input group "=== 4. 週末避跳空設定 (Weekend Flat) ==="
input bool   InpFridayFlatBrent      = true;      // 原油週五強制空手避跳空（BTC 維持 24/7）
input int    InpFridayFlatUtcHour    = 20;        // 週五平倉 UTC 小時
input int    InpFridayFlatUtcMin     = 55;        // 週五平倉 UTC 分鐘

//+------------------------------------------------------------------+
//| Constants & Globals                                              |
//+------------------------------------------------------------------+
#define MAGIC_XBR_DC20  (InpMagicBase + 1)
#define MAGIC_BTC_DC20  (InpMagicBase + 2)
#define MAGIC_XBR_EMA   (InpMagicBase + 3)

CTrade   g_trade;
int      g_hAtrXbr   = INVALID_HANDLE;
int      g_hEma20Xbr = INVALID_HANDLE;
int      g_hEma50Xbr = INVALID_HANDLE;
int      g_hAtrBtc   = INVALID_HANDLE;

datetime g_lastH4Xbr = 0;
datetime g_lastH4Btc = 0;

int      g_lastUtcDayId     = -1;
double   g_dayStartEquity   = 0.0;
bool     g_dailyHalted      = false;

string   g_gvPeakKey        = "";
string   g_gvHaltKey        = "";
double   g_testerPeak       = 0.0;
bool     g_testerHalted     = false;
string   g_auditCsvName     = "fx_v13_h4core_audit.csv";

//+------------------------------------------------------------------+
//| Helpers: Time & GlobalVariables                                  |
//+------------------------------------------------------------------+
datetime GetUtcTime()
{
   return TimeCurrent() - (InpBrokerUtcOffsetHours * 3600);
}

bool IsFridayFlatWindowUtc(datetime utcNow)
{
   MqlDateTime dt;
   TimeToStruct(utcNow, dt);
   if(dt.day_of_week != 5) return false;
   int mins = dt.hour * 60 + dt.min;
   return (mins >= InpFridayFlatUtcHour * 60 + InpFridayFlatUtcMin);
}

bool IsGlobalHalted()
{
   if(MQLInfoInteger(MQL_TESTER)) return g_testerHalted;
   return (GlobalVariableCheck(g_gvHaltKey) && GlobalVariableGet(g_gvHaltKey) >= 0.5);
}

void UpdateEquityGovernance()
{
   double eq = AccountInfoDouble(ACCOUNT_EQUITY);
   if(eq <= 0.0) return;

   bool isTester = (bool)MQLInfoInteger(MQL_TESTER);
   // Persisted Peak Equity & 15% M2M DD Halt (no auto-unlock on rebound!)
   double peak = isTester
                 ? (g_testerPeak > 0.0 ? g_testerPeak : eq)
                 : (GlobalVariableCheck(g_gvPeakKey) ? GlobalVariableGet(g_gvPeakKey) : eq);
   if(eq > peak)
   {
      peak = eq;
      if(isTester) g_testerPeak = peak;
      else GlobalVariableSet(g_gvPeakKey, peak);
   }
   double ddPct = (peak > 0.0) ? ((peak - eq) / peak) * 100.0 : 0.0;
   if(ddPct >= InpMaxGlobalDdPct - 1e-9 && !IsGlobalHalted())
   {
      if(isTester) g_testerHalted = true;
      else GlobalVariableSet(g_gvHaltKey, 1.0);
      PrintFormat("[HALT-15%%] M2M Equity=%.2f Peak=%.2f DD=%.2f%% >= %.2f%% -> LOCKED ALL NEW ENTRIES!",
                  eq, peak, ddPct, InpMaxGlobalDdPct);
      WriteAuditCsv("HALT_15PCT", "ALL", "-", 0.0, 0.0, 0.0, 0.0, 0.0, 0, 0,
                    StringFormat("M2M_DD=%.2f%% Peak=%.2f", ddPct, peak));
   }

   // Daily UTC Loss Circuit Breaker (3.0%)
   int utcDayId = (int)(GetUtcTime() / 86400);
   if(utcDayId != g_lastUtcDayId)
   {
      g_lastUtcDayId   = utcDayId;
      g_dayStartEquity = eq;
      g_dailyHalted    = false;
   }
   if(g_dayStartEquity > 0.0 && !g_dailyHalted)
   {
      double dayLossPct = ((g_dayStartEquity - eq) / g_dayStartEquity) * 100.0;
      if(dayLossPct >= InpDailyLossPct - 1e-9)
      {
         g_dailyHalted = true;
         PrintFormat("[DAILY-HALT] UTC Day Loss=%.2f%% >= %.2f%% -> Pausing new entries until next UTC day.",
                     dayLossPct, InpDailyLossPct);
         WriteAuditCsv("HALT_DAILY", "ALL", "-", 0.0, 0.0, 0.0, 0.0, 0.0, 0, 0,
                       StringFormat("DayLoss=%.2f%%", dayLossPct));
      }
   }
}

//+------------------------------------------------------------------+
//| Audit CSV & Broker Spec Logger                                   |
//+------------------------------------------------------------------+
void WriteAuditCsv(const string evType, const string sym, const string sideStr,
                   double lots, double reqPx, double fillPx, double sl, double tp,
                   ulong ticket, uint retcode, const string note)
{
   bool exists = FileIsExist(g_auditCsvName);
   int fh = FileOpen(g_auditCsvName, FILE_READ | FILE_WRITE | FILE_CSV | FILE_ANSI, ',');
   if(fh == INVALID_HANDLE) return;
   FileSeek(fh, 0, SEEK_END);
   if(!exists)
   {
      FileWrite(fh, "utc_time", "event", "symbol", "side", "lots", "req_px", "fill_px",
                "sl", "tp", "spread_pts", "ticket", "retcode", "equity", "note");
   }
   long sp = (sym == "ALL") ? 0 : SymbolInfoInteger(sym, SYMBOL_SPREAD);
   int  dg = (sym == "ALL") ? 2 : (int)SymbolInfoInteger(sym, SYMBOL_DIGITS);
   FileWrite(
      fh,
      TimeToString(GetUtcTime(), TIME_DATE | TIME_SECONDS),
      evType, sym, sideStr,
      DoubleToString(lots, 2),
      DoubleToString(reqPx, dg),
      DoubleToString(fillPx, dg),
      DoubleToString(sl, dg),
      DoubleToString(tp, dg),
      IntegerToString(sp),
      IntegerToString((long)ticket),
      IntegerToString(retcode),
      DoubleToString(AccountInfoDouble(ACCOUNT_EQUITY), 2),
      note
   );
   FileClose(fh);
}

void LogSymbolSpecAudit(const string sym)
{
   if(!SymbolSelect(sym, true))
   {
      PrintFormat("[SPEC-AUDIT] %s NOT FOUND in MarketWatch!", sym);
      return;
   }
   int    digits   = (int)SymbolInfoInteger(sym, SYMBOL_DIGITS);
   double contract = SymbolInfoDouble(sym, SYMBOL_TRADE_CONTRACT_SIZE);
   double minLot   = SymbolInfoDouble(sym, SYMBOL_VOLUME_MIN);
   double stepLot  = SymbolInfoDouble(sym, SYMBOL_VOLUME_STEP);
   long   stopLvl  = SymbolInfoInteger(sym, SYMBOL_TRADE_STOPS_LEVEL);
   double swLong   = SymbolInfoDouble(sym, SYMBOL_SWAP_LONG);
   double swShort  = SymbolInfoDouble(sym, SYMBOL_SWAP_SHORT);
   double ask      = SymbolInfoDouble(sym, SYMBOL_ASK);
   double p1       = 0.0;
   bool   okCalc   = (ask > 0.0) && OrderCalcProfit(ORDER_TYPE_BUY, sym, 0.01, ask, ask + 1.0, p1);

   PrintFormat(
      "[SPEC-AUDIT] %s | digits=%d contract=%.1f minLot=%.2f step=%.2f stopLvl=%d swapL=%.3f swapS=%.3f | 0.01lot +1.0=%s (%.4f USD)",
      sym, digits, contract, minLot, stepLot, stopLvl, swLong, swShort,
      okCalc ? "OK" : "FAIL", p1
   );
}

//+------------------------------------------------------------------+
//| Risk & Position Sizing Helpers (Exact Cost-Inclusive Risk)       |
//+------------------------------------------------------------------+
double CalcRiskPerLotWithCostUsd(const string sym, bool isBuy, double entryPx, double slPx)
{
   double slLoss = 0.0;
   ENUM_ORDER_TYPE otype = isBuy ? ORDER_TYPE_BUY : ORDER_TYPE_SELL;
   if(OrderCalcProfit(otype, sym, 1.0, entryPx, slPx, slLoss))
   {
      slLoss = MathAbs(slLoss);
   }
   else
   {
      double contract = SymbolInfoDouble(sym, SYMBOL_TRADE_CONTRACT_SIZE);
      slLoss = MathAbs(entryPx - slPx) * contract;
   }
   double ask = SymbolInfoDouble(sym, SYMBOL_ASK);
   double bid = SymbolInfoDouble(sym, SYMBOL_BID);
   double spreadCost = 0.0;
   if(ask > bid && OrderCalcProfit(ORDER_TYPE_BUY, sym, 1.0, bid, ask, spreadCost))
      spreadCost = MathAbs(spreadCost);
   else
      spreadCost = MathAbs(ask - bid) * SymbolInfoDouble(sym, SYMBOL_TRADE_CONTRACT_SIZE);

   return slLoss + spreadCost + InpCommissionPerLotUsd;
}

double GetOpenRiskUsd(const string filterSym = "")
{
   double totalRisk = 0.0;
   int total = PositionsTotal();
   for(int i = 0; i < total; i++)
   {
      ulong ticket = PositionGetTicket(i);
      if(ticket == 0) continue;
      ulong magic = (ulong)PositionGetInteger(POSITION_MAGIC);
      if(magic != MAGIC_XBR_DC20 && magic != MAGIC_BTC_DC20 && magic != MAGIC_XBR_EMA) continue;
      string sym = PositionGetString(POSITION_SYMBOL);
      if(filterSym != "" && sym != filterSym) continue;

      double lots  = PositionGetDouble(POSITION_VOLUME);
      double openP = PositionGetDouble(POSITION_PRICE_OPEN);
      double sl    = PositionGetDouble(POSITION_SL);
      bool   isBuy = (PositionGetInteger(POSITION_TYPE) == POSITION_TYPE_BUY);
      if(sl <= 0.0) continue;

      double rpl = CalcRiskPerLotWithCostUsd(sym, isBuy, openP, sl);
      totalRisk += rpl * lots;
   }
   return totalRisk;
}

bool HasOpenPositionForMagic(ulong magic)
{
   int total = PositionsTotal();
   for(int i = 0; i < total; i++)
   {
      ulong ticket = PositionGetTicket(i);
      if(ticket == 0) continue;
      if((ulong)PositionGetInteger(POSITION_MAGIC) == magic) return true;
   }
   return false;
}

double FloorToStep(double val, double step)
{
   if(step <= 0.0) return val;
   return MathFloor((val + 1e-9) / step) * step;
}

//+------------------------------------------------------------------+
//| Indicator Read Helpers                                           |
//+------------------------------------------------------------------+
bool GetBufferVal(int handle, int shift, double &val)
{
   double buf[];
   ArraySetAsSeries(buf, true);
   if(CopyBuffer(handle, 0, shift, 1, buf) != 1) return false;
   if(!MathIsValidNumber(buf[0]) || buf[0] == EMPTY_VALUE) return false;
   val = buf[0];
   return true;
}

bool GetDonchianChannel(const string sym, int startShift, int count, double &hiOut, double &loOut)
{
   double highs[], lows[];
   ArraySetAsSeries(highs, true);
   ArraySetAsSeries(lows, true);
   if(CopyHigh(sym, PERIOD_H4, startShift, count, highs) != count) return false;
   if(CopyLow(sym, PERIOD_H4, startShift, count, lows) != count) return false;
   hiOut = highs[ArrayMaximum(highs, 0, count)];
   loOut = lows[ArrayMinimum(lows, 0, count)];
   return true;
}

//+------------------------------------------------------------------+
//| Order Execution with Full Governance & StopLevel Checks          |
//+------------------------------------------------------------------+
void TryOpenEnginePosition(const string sym, ulong magic, const string engName,
                           bool isBuy, double slDist, double tpMult)
{
   if(HasOpenPositionForMagic(magic)) return;
   if(IsGlobalHalted())
   {
      WriteAuditCsv("SKIP_HALT15", sym, isBuy ? "BUY" : "SELL", 0, 0, 0, 0, 0, 0, 0, engName);
      return;
   }
   if(g_dailyHalted)
   {
      WriteAuditCsv("SKIP_DAILY3", sym, isBuy ? "BUY" : "SELL", 0, 0, 0, 0, 0, 0, 0, engName);
      return;
   }
   if(sym == InpBrentSymbol && InpFridayFlatBrent && IsFridayFlatWindowUtc(GetUtcTime()))
   {
      return;
   }

   double ask = SymbolInfoDouble(sym, SYMBOL_ASK);
   double bid = SymbolInfoDouble(sym, SYMBOL_BID);
   if(ask <= 0.0 || bid <= 0.0 || slDist <= 0.0) return;

   // Spread > 15% SL distance filter
   double spreadPx = ask - bid;
   if(spreadPx / slDist > InpMaxSpreadToSlRatio)
   {
      WriteAuditCsv("SKIP_SPREAD", sym, isBuy ? "BUY" : "SELL", 0, isBuy ? ask : bid, 0, 0, 0, 0, 0,
                    StringFormat("%s spRatio=%.3f", engName, spreadPx / slDist));
      return;
   }

   int    digits   = (int)SymbolInfoInteger(sym, SYMBOL_DIGITS);
   double point    = SymbolInfoDouble(sym, SYMBOL_POINT);
   double stopDist = (double)SymbolInfoInteger(sym, SYMBOL_TRADE_STOPS_LEVEL) * point;
   if(slDist <= stopDist)
   {
      WriteAuditCsv("SKIP_STOPLVL", sym, isBuy ? "BUY" : "SELL", 0, isBuy ? ask : bid, 0, 0, 0, 0, 0, engName);
      return;
   }

   double entryPx = isBuy ? ask : bid;
   double slPx    = NormalizeDouble(isBuy ? (entryPx - slDist) : (entryPx + slDist), digits);
   double tpPx    = (tpMult > 0.0)
                    ? NormalizeDouble(isBuy ? (entryPx + slDist * tpMult) : (entryPx - slDist * tpMult), digits)
                    : 0.0;

   double eq             = AccountInfoDouble(ACCOUNT_EQUITY);
   double rplWithCost    = CalcRiskPerLotWithCostUsd(sym, isBuy, entryPx, slPx);
   if(rplWithCost <= 0.0) return;

   double minLot         = SymbolInfoDouble(sym, SYMBOL_VOLUME_MIN);
   double stepLot        = SymbolInfoDouble(sym, SYMBOL_VOLUME_STEP);
   double maxBrokerLot   = SymbolInfoDouble(sym, SYMBOL_VOLUME_MAX);

   // Target 0.5% sizing, with 0.01-lot tolerance up to 1.0%
   double targetRiskUsd  = eq * (InpTargetRiskPct / 100.0);
   double maxSingleUsd   = eq * (InpMaxSwingRiskPct / 100.0);
   double lots           = FloorToStep(targetRiskUsd / rplWithCost, stepLot);
   if(lots < minLot)
   {
      if(minLot * rplWithCost <= maxSingleUsd + 1e-9) lots = minLot;
      else
      {
         WriteAuditCsv("SKIP_MINLOT", sym, isBuy ? "BUY" : "SELL", 0, entryPx, 0, slPx, tpPx, 0, 0,
                       StringFormat("%s minLotRisk=%.2f > %.2f", engName, minLot * rplWithCost, maxSingleUsd));
         return;
      }
   }
   lots = MathMin(lots, MathMin(InpMaxLotCap, maxBrokerLot));

   // Q5: Shared Brent 1.0% Risk Bucket + 2.0% Portfolio Cap (Dynamic Shrinking)
   double openPortRisk  = GetOpenRiskUsd("");
   double portCapUsd    = eq * (InpPortfolioCapPct / 100.0);
   double availRiskUsd  = MathMax(0.0, portCapUsd - openPortRisk);
   string capReason     = "SKIP_PORT2PCT";

   if(sym == InpBrentSymbol)
   {
      double openBrentRisk = GetOpenRiskUsd(InpBrentSymbol);
      double brentCapUsd   = eq * (InpBrentBucketCapPct / 100.0);
      double remBrentUsd   = MathMax(0.0, brentCapUsd - openBrentRisk);
      if(remBrentUsd < availRiskUsd)
      {
         availRiskUsd = remBrentUsd;
         capReason    = "SKIP_BRENT1PCT";
      }
   }

   if(lots * rplWithCost > availRiskUsd + 1e-9)
   {
      double shrunk = FloorToStep(availRiskUsd / rplWithCost, stepLot);
      if(shrunk >= minLot)
      {
         lots = shrunk;
      }
      else
      {
         WriteAuditCsv(capReason, sym, isBuy ? "BUY" : "SELL", 0, entryPx, 0, slPx, tpPx, 0, 0,
                       StringFormat("%s avail=%.2f minNeed=%.2f", engName, availRiskUsd, minLot * rplWithCost));
         return;
      }
   }

   g_trade.SetExpertMagicNumber(magic);
   g_trade.SetDeviationInPoints(InpDeviationPoints);
   bool ok = isBuy
             ? g_trade.Buy(lots, sym, entryPx, slPx, tpPx, engName)
             : g_trade.Sell(lots, sym, entryPx, slPx, tpPx, engName);

   uint   rc     = g_trade.ResultRetcode();
   double fillPx = g_trade.ResultPrice();
   ulong  ticket = g_trade.ResultOrder();
   WriteAuditCsv(ok ? "ENTRY_OK" : "ENTRY_ERR", sym, isBuy ? "BUY" : "SELL",
                 lots, entryPx, fillPx, slPx, tpPx, ticket, rc,
                 StringFormat("%s risk=%.2f", engName, lots * rplWithCost));
}

void ClosePositionsByMagic(ulong magic, const string reason)
{
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong ticket = PositionGetTicket(i);
      if(ticket == 0) continue;
      if((ulong)PositionGetInteger(POSITION_MAGIC) != magic) continue;
      string sym   = PositionGetString(POSITION_SYMBOL);
      double lots  = PositionGetDouble(POSITION_VOLUME);
      bool   isBuy = (PositionGetInteger(POSITION_TYPE) == POSITION_TYPE_BUY);
      double reqPx = isBuy ? SymbolInfoDouble(sym, SYMBOL_BID) : SymbolInfoDouble(sym, SYMBOL_ASK);

      g_trade.SetExpertMagicNumber(magic);
      g_trade.SetDeviationInPoints(InpDeviationPoints);
      bool ok = g_trade.PositionClose(ticket);
      WriteAuditCsv(ok ? "EXIT_OK" : "EXIT_ERR", sym, isBuy ? "LONG" : "SHORT",
                    lots, reqPx, g_trade.ResultPrice(), 0, 0, ticket, g_trade.ResultRetcode(), reason);
   }
}

//+------------------------------------------------------------------+
//| Manage Open Positions (DC10 Exits & EMA ATR Trail)               |
//+------------------------------------------------------------------+
void ManageDonchian10Exit(const string sym, ulong magic, const string engName)
{
   if(!HasOpenPositionForMagic(magic)) return;
   double hi10 = 0.0, lo10 = 0.0;
   // Closed bar[1] compared against prior 10 bars [2..11]
   if(!GetDonchianChannel(sym, 2, 10, hi10, lo10)) return;
   double c1 = iClose(sym, PERIOD_H4, 1);

   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong ticket = PositionGetTicket(i);
      if(ticket == 0) continue;
      if((ulong)PositionGetInteger(POSITION_MAGIC) != magic) continue;
      bool isBuy = (PositionGetInteger(POSITION_TYPE) == POSITION_TYPE_BUY);
      if((isBuy && c1 < lo10) || (!isBuy && c1 > hi10))
      {
         ClosePositionsByMagic(magic, engName + "_DC10_EXIT");
      }
   }
}

void ManageBrentEmaTrail()
{
   if(!HasOpenPositionForMagic(MAGIC_XBR_EMA)) return;
   double atr1 = 0.0;
   if(!GetBufferVal(g_hAtrXbr, 1, atr1)) return;
   double h1 = iHigh(InpBrentSymbol, PERIOD_H4, 1);
   double c1 = iClose(InpBrentSymbol, PERIOD_H4, 1);
   int    digits   = (int)SymbolInfoInteger(InpBrentSymbol, SYMBOL_DIGITS);
   double point    = SymbolInfoDouble(InpBrentSymbol, SYMBOL_POINT);
   double stopDist = (double)SymbolInfoInteger(InpBrentSymbol, SYMBOL_TRADE_STOPS_LEVEL) * point;
   double bid      = SymbolInfoDouble(InpBrentSymbol, SYMBOL_BID);

   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong ticket = PositionGetTicket(i);
      if(ticket == 0) continue;
      if((ulong)PositionGetInteger(POSITION_MAGIC) != MAGIC_XBR_EMA) continue;
      if(PositionGetInteger(POSITION_TYPE) != POSITION_TYPE_BUY) continue;

      double entry = PositionGetDouble(POSITION_PRICE_OPEN);
      double curSl = PositionGetDouble(POSITION_SL);
      double curTp = PositionGetDouble(POSITION_TP);
      double initR = (curTp > entry) ? (curTp - entry) / 3.0 : (1.5 * atr1);
      if(initR <= 0.0) continue;

      if((h1 - entry) >= initR)
      {
         double newSl = NormalizeDouble(c1 - 1.5 * atr1, digits);
         if(newSl > curSl + point && newSl < bid - stopDist)
         {
            g_trade.SetExpertMagicNumber(MAGIC_XBR_EMA);
            if(g_trade.PositionModify(ticket, newSl, curTp))
            {
               WriteAuditCsv("TRAIL_SL", InpBrentSymbol, "LONG", PositionGetDouble(POSITION_VOLUME),
                             bid, bid, newSl, curTp, ticket, g_trade.ResultRetcode(), "XBR_EMA_Trail");
            }
         }
      }
   }
}

//+------------------------------------------------------------------+
//| H4 New-Bar Signal Evaluators (Strict Global Priority 1 -> 2 -> 3)|
//+------------------------------------------------------------------+
void ProcessAllH4Bars()
{
   bool needBrent = (InpEnableBrentDC20 || InpEnableBrentEma);
   bool needBtc   = InpEnableBtcDC20;

   bool newXbrBar = false;
   bool newBtcBar = false;

   if(needBrent)
   {
      datetime tXbr = iTime(InpBrentSymbol, PERIOD_H4, 0);
      if(tXbr > 0 && tXbr != g_lastH4Xbr)
      {
         g_lastH4Xbr = tXbr;
         newXbrBar   = true;
      }
   }
   if(needBtc)
   {
      datetime tBtc = iTime(InpBtcSymbol, PERIOD_H4, 0);
      if(tBtc > 0 && tBtc != g_lastH4Btc)
      {
         g_lastH4Btc = tBtc;
         newBtcBar   = true;
      }
   }

   // Phase 1: Exits & Trailing Stops first (frees risk budget before new entries)
   if(newXbrBar)
   {
      ManageDonchian10Exit(InpBrentSymbol, MAGIC_XBR_DC20, "XBR_DC20");
      ManageBrentEmaTrail();
   }
   if(newBtcBar)
   {
      ManageDonchian10Exit(InpBtcSymbol, MAGIC_BTC_DC20, "BTC_DC20");
   }

   // Phase 2: Entries in strict global priority order
   double atrXbr = 0.0, ema20Xbr = 0.0, ema50Xbr = 0.0;
   bool   hasXbrAtr = newXbrBar && GetBufferVal(g_hAtrXbr, 1, atrXbr);

   // PRIORITY 1: XBR H4 Donchian20 Long-Only (gets Brent 1% bucket & 2% portfolio cap FIRST)
   if(hasXbrAtr && InpEnableBrentDC20)
   {
      double hi20 = 0.0, lo20 = 0.0;
      if(GetDonchianChannel(InpBrentSymbol, 2, 20, hi20, lo20))
      {
         if(iClose(InpBrentSymbol, PERIOD_H4, 1) > hi20)
            TryOpenEnginePosition(InpBrentSymbol, MAGIC_XBR_DC20, "XBR_H4_DC20", true, 2.0 * atrXbr, 0.0);
      }
   }

   // PRIORITY 2: BTC H4 Donchian20 Long/Short (low-correlation diversifier)
   if(newBtcBar && InpEnableBtcDC20)
   {
      double atrBtc = 0.0, hi20 = 0.0, lo20 = 0.0;
      if(GetBufferVal(g_hAtrBtc, 1, atrBtc) && GetDonchianChannel(InpBtcSymbol, 2, 20, hi20, lo20))
      {
         double c1 = iClose(InpBtcSymbol, PERIOD_H4, 1);
         if(c1 > hi20)
            TryOpenEnginePosition(InpBtcSymbol, MAGIC_BTC_DC20, "BTC_H4_DC20", true, 2.0 * atrBtc, 0.0);
         else if(c1 < lo20)
            TryOpenEnginePosition(InpBtcSymbol, MAGIC_BTC_DC20, "BTC_H4_DC20", false, 2.0 * atrBtc, 0.0);
      }
   }

   // PRIORITY 3: XBR H4 EMA20/50 Pullback Long-Only (uses remaining Brent 1% budget, shrinks or skips)
   if(hasXbrAtr && InpEnableBrentEma &&
      GetBufferVal(g_hEma20Xbr, 1, ema20Xbr) && GetBufferVal(g_hEma50Xbr, 1, ema50Xbr))
   {
      double c1 = iClose(InpBrentSymbol, PERIOD_H4, 1);
      double o1 = iOpen(InpBrentSymbol, PERIOD_H4, 1);
      double l1 = iLow(InpBrentSymbol, PERIOD_H4, 1);
      if(ema20Xbr > ema50Xbr && l1 <= ema20Xbr && c1 > ema20Xbr && c1 > o1)
         TryOpenEnginePosition(InpBrentSymbol, MAGIC_XBR_EMA, "XBR_H4_EMA", true, 1.5 * atrXbr, 3.0);
   }
}

void EnforceFridayBrentFlat()
{
   if(!InpFridayFlatBrent) return;
   if(!IsFridayFlatWindowUtc(GetUtcTime())) return;
   if(HasOpenPositionForMagic(MAGIC_XBR_DC20)) ClosePositionsByMagic(MAGIC_XBR_DC20, "FRI_FLAT_2055_UTC");
   if(HasOpenPositionForMagic(MAGIC_XBR_EMA))  ClosePositionsByMagic(MAGIC_XBR_EMA,  "FRI_FLAT_2055_UTC");
}

//+------------------------------------------------------------------+
//| Lifecycle Events                                                 |
//+------------------------------------------------------------------+
int OnInit()
{
   if(InpDemoOnly && !MQLInfoInteger(MQL_TESTER) &&
      AccountInfoInteger(ACCOUNT_TRADE_MODE) != ACCOUNT_TRADE_MODE_DEMO)
   {
      Alert("FXAnalysisV13_H4Core: InpDemoOnly=true, refusing to run on REAL account! Complete 30 Demo trades first.");
      return INIT_FAILED;
   }

   g_gvPeakKey    = StringFormat("FXV13_PEAK_%I64u", InpMagicBase);
   g_gvHaltKey    = StringFormat("FXV13_HALT15_%I64u", InpMagicBase);
   g_testerPeak   = AccountInfoDouble(ACCOUNT_EQUITY);
   g_testerHalted = false;

   if(InpReset15PctHaltFlag && !MQLInfoInteger(MQL_TESTER))
   {
      GlobalVariableSet(g_gvHaltKey, 0.0);
      GlobalVariableSet(g_gvPeakKey, AccountInfoDouble(ACCOUNT_EQUITY));
      Print("[INIT] Manually reset 15% halt flag and peak equity.");
   }

   bool needBrent = (InpEnableBrentDC20 || InpEnableBrentEma);
   bool needBtc   = InpEnableBtcDC20;

   if(needBrent)
   {
      LogSymbolSpecAudit(InpBrentSymbol);
      g_hAtrXbr   = iATR(InpBrentSymbol, PERIOD_H4, 14);
      g_hEma20Xbr = iMA(InpBrentSymbol, PERIOD_H4, 20, 0, MODE_EMA, PRICE_CLOSE);
      g_hEma50Xbr = iMA(InpBrentSymbol, PERIOD_H4, 50, 0, MODE_EMA, PRICE_CLOSE);
      if(g_hAtrXbr == INVALID_HANDLE || g_hEma20Xbr == INVALID_HANDLE || g_hEma50Xbr == INVALID_HANDLE)
      {
         Print("[INIT-ERR] Failed to initialize Brent H4 indicators. Check InpBrentSymbol in MarketWatch!");
         return INIT_FAILED;
      }
      g_lastH4Xbr = iTime(InpBrentSymbol, PERIOD_H4, 0);
   }

   if(needBtc)
   {
      LogSymbolSpecAudit(InpBtcSymbol);
      g_hAtrBtc = iATR(InpBtcSymbol, PERIOD_H4, 14);
      if(g_hAtrBtc == INVALID_HANDLE)
      {
         Print("[INIT-ERR] Failed to initialize BTC H4 indicator. Check InpBtcSymbol in MarketWatch!");
         return INIT_FAILED;
      }
      g_lastH4Btc = iTime(InpBtcSymbol, PERIOD_H4, 0);
   }

   UpdateEquityGovernance();
   EventSetTimer(5);
   PrintFormat("[INIT-OK] FXAnalysisV13_H4Core v1.30 active | Brent=%s BTC=%s | DemoOnly=%s | Halted=%s",
               InpBrentSymbol, InpBtcSymbol, InpDemoOnly ? "true" : "false", IsGlobalHalted() ? "YES" : "NO");
   return INIT_SUCCEEDED;
}

void OnDeinit(const int reason)
{
   EventKillTimer();
   if(g_hAtrXbr   != INVALID_HANDLE) IndicatorRelease(g_hAtrXbr);
   if(g_hEma20Xbr != INVALID_HANDLE) IndicatorRelease(g_hEma20Xbr);
   if(g_hEma50Xbr != INVALID_HANDLE) IndicatorRelease(g_hEma50Xbr);
   if(g_hAtrBtc   != INVALID_HANDLE) IndicatorRelease(g_hAtrBtc);
}

void OnTimer()
{
   UpdateEquityGovernance();
   EnforceFridayBrentFlat();
   ProcessAllH4Bars();
}

void OnTick()
{
   UpdateEquityGovernance();
   EnforceFridayBrentFlat();
   ProcessAllH4Bars();
}
//+------------------------------------------------------------------+
