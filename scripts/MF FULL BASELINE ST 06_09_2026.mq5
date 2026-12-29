//+------------------------------------------------------------------+
//|                                                  MF_Module5.mq5  |
//|            Momentum Following EA — M5: Filters + Polish           |
//|  V5.00: M4 base + optional filters + consolidation bug fix        |
//|                                                                  |
//|  ADDS ON TOP OF M4:                                              |
//|    - CalcPercentile: replaced with value-at-Nth-percentile       |
//|      (linear interpolation, matches TradingView). M4 version     |
//|      returned percentile rank — wrong for consolidation logic.   |
//|    - UpdateH1Filters: replaces UpdateH1Data. Now additionally    |
//|      sets g_isConsolidating flag on each H1 bar close.           |
//|    - UpdateD1Filter: replaces UpdateD1Data. Now tracks           |
//|      g_dFilterValid to gate SMA filter during indicator warmup.  |
//|    - Consolidation filter: fixed backwards condition. M4 blocked  |
//|      when BW rank was HIGH (wide market). Now blocks when BW     |
//|      is in bottom N percentile = narrow/tight = no momentum.     |
//|    - Daily SMA filter: direction already correct in M4 for MF    |
//|      (long ok when close > SMA). Refactored with g_dFilterValid  |
//|      guard and dedicated UpdateD1Filter() call.                  |
//|    - g_isConsolidating flag: set once per H1 bar close.          |
//|      ProcessFSM reads the flag — no per-bar BW calculation.      |
//|    - [SIG] raw signal prints removed (were not gated by          |
//|      VERBOSE_BAR, cluttered journal unconditionally).            |
//|    - VERBOSE_BAR default: false.                                 |
//|    - OnTester: STAT_WINS_TRADES → STAT_PROFIT_TRADES fix.        |
//|                                                                  |
//|  FILTERS (MF — 2 only, no band-walk):                            |
//|    SMA:   close > D1_SMA → LONG ok  | close < D1_SMA → SHORT ok  |
//|    Consol: current H1 BW ≤ Nth-percentile of history → block all |
//|                                                                  |
//|  FSM UNCHANGED FROM M4:                                          |
//|    5 states, 14 transitions, same priority ordering.             |
//|    ARMED2, all CMO/VD/ADX/DI logic identical.                    |
//|                                                                  |
//|  VALIDATION STEPS (Strategy Tester):                             |
//|    1. Expert: MF_Module5  Symbol: AUDUSD  TF: M5                 |
//|    2. Model: Open Prices Only  Deposit: 10000 USD                |
//|    3. Run with filters OFF → must match M4 trade pattern         |
//|    4. Enable SMA only → trade count should drop                  |
//|    5. Enable Consol filter → further reduction in tight markets  |
//|    6. Check Journal: [ENTRY],[EXIT],[BE] still fire correctly     |
//|    7. Check Journal: no [SIG] lines, [H1 FILTER]/[D1 UPDATE]    |
//|       lines appear on bar events                                  |
//+------------------------------------------------------------------+
#property copyright "ETION2"
#property link      ""
#property version   "5.00"
#property strict

#include <Trade\Trade.mqh>

//+------------------------------------------------------------------+
//| FSM State Constants                                              |
//+------------------------------------------------------------------+
#define STATE_IDLE    0   // No qualifying trend
#define STATE_ARMED   1   // Trend live — awaiting CMO pullback dip
#define STATE_ARMED2  2   // CMO dipped — awaiting VD absorption
#define STATE_PRIMED  3   // Absorption confirmed — awaiting CMO resume
#define STATE_LOCKED  4   // Trade live (pending or active)

//+------------------------------------------------------------------+
//| Inputs                                                           |
//+------------------------------------------------------------------+

//+------------------------------------------------------------------+
//| Inputs                                                           |
//+------------------------------------------------------------------+

input group "=== ADX / DI Gate (Fixed — never optimised) ==="
input int    ADX_LEN              = 14;
input double ADX_MIN              = 25.0;
input double DI_GAP_MIN           = 5.0;

input group "=== Stage 1: CMO Settings ==="
input int    CMO_LEN              = 6;
input double CMO_PULLBACK_ABS     = 30.0;   // CMO dip threshold  (ARMED→ARMED2)

input group "=== Stage 2: Absorption Gate ==="
input double VD_FLOOR             = 15.0;
input int    ARMED2_EXPIRY        = 10;

input group "=== Stage 3: Resumption Gate ==="
input double CMO_RESUME_ABS       = 30.0;   // CMO resume threshold (PRIMED→LOCKED)
input int    PRIMED_EXPIRY        = 8;

input group "=== Stage 4: SL Buffer ==="
input int    ATR_LEN              = 14;
input double ATR_MULT             = 0.15;
input double SL_PIP_FLOOR         = 1.0;    // Minimum SL distance (pips)

input group "=== Stage 5: Exit Engine ==="
input double TP_R_MULT            = 1.1;    // Take-profit (× 1R from entry)
input double BE_R_MULT            = 10.0;   // Breakeven trigger (× 1R); >TP_R_MULT = disabled

input group "=== Stage 6: Filter Toggles ==="
input bool   USE_D_SMA_FILTER     = false;
input bool   USE_CONSOL_FILTER    = false;

input group "=== Stage 7a: SMA Tuning ==="
input int    D_SMA_LENGTH         = 26;

input group "=== Stage 7b: Consolidation Tuning ==="
input double CONSOL_BW_PERCENTILE = 15.0;
input int    CONSOL_BW_LOOKBACK   = 120;
input int    BB_LEN               = 20;
input double BB_MULT              = 2.0;

input group "=== Risk & Sizing ==="
input double RISK_USD             = 100.0;  // Risk per trade (account currency)
input double MAX_LOT_CAP          = 2.75;   // Hard lot cap
input int    MAGIC                = 42101;  // Unique per traded symbol

input group "=== System ==="
input bool   VERBOSE_BAR          = false;
input int    SCAN_LOOKBACK_BARS   = 288;    // 288 = 24 hrs @ M5

input group "=== Optimisation ==="
input double PF_GATE              = 1.3;    // OnTester: min profit factor
// Minimum trade count for valid OnTester result: 30 (hardcoded)

//+------------------------------------------------------------------+
//| Indicator Handles                                                |
//+------------------------------------------------------------------+
int g_bbHandle   = INVALID_HANDLE;
int g_atrHandle  = INVALID_HANDLE;
int g_adxHandle  = INVALID_HANDLE;
int g_smaHandle  = INVALID_HANDLE;

//+------------------------------------------------------------------+
//| H1 Cached Values                                                 |
//+------------------------------------------------------------------+
double g_h1ADX     = 0.0;
double g_h1DIPlus  = 0.0;
double g_h1DIMinus = 0.0;
double g_h1Upper   = 0.0;
double g_h1Lower   = 0.0;
double g_h1Basis   = 0.0;
double g_h1ATR     = 0.0;

//+------------------------------------------------------------------+
//| D1 Cached Values                                                 |
//+------------------------------------------------------------------+
double g_dSMA         = 0.0;
bool   g_dFilterValid = false;   // true once D1 SMA is populated and > 0

//+------------------------------------------------------------------+
//| BW History + Consolidation Flag (M5 NEW)                         |
//+------------------------------------------------------------------+
double g_h1BwHistory[];          // rolling H1 normalised bandwidth (ratio, not %)
int    g_h1BwCount    = 0;       // filled entry count (0 → CONSOL_BW_LOOKBACK)
double g_currentH1BW  = 0.0;    // last computed H1 BW ratio
bool   g_isConsolidating = false; // set once per H1 bar close by UpdateH1Filters

//+------------------------------------------------------------------+
//| M2 Signal Cached Values                                          |
//+------------------------------------------------------------------+
double g_currCMO = 0.0;
double g_prevCMO = 0.0;
double g_currVD  = 0.0;

//+------------------------------------------------------------------+
//| Bar-Close Detection Timestamps                                   |
//+------------------------------------------------------------------+
datetime g_lastM5Time = 0;
datetime g_lastH1Time = 0;
datetime g_lastD1Time = 0;

//+------------------------------------------------------------------+
//| FSM State (live)                                                 |
//+------------------------------------------------------------------+
int    g_state     = STATE_IDLE;
int    g_direction = 0;      //  1 = LONG,  -1 = SHORT
double g_slAnchor  = 0.0;    // Pullback extreme used as SL reference
int    g_barCount  = 0;      // Bar counter for ARMED2/PRIMED expiry timers

//+------------------------------------------------------------------+
//| Trade Management                                                 |
//+------------------------------------------------------------------+
bool   g_tradeActive    = false;
int    g_tradeDirection = 0;
double g_entryPrice     = 0.0;
double g_slPrice        = 0.0;
double g_tpPrice        = 0.0;
double g_rDist          = 0.0;
bool   g_beActive       = false;
ulong  g_ticket         = 0;

//+------------------------------------------------------------------+
//| Misc                                                             |
//+------------------------------------------------------------------+
CTrade g_trade;
bool   g_scanDone = false;
double g_pipSize  = 0.0;

//+------------------------------------------------------------------+
//| StateName                                                        |
//+------------------------------------------------------------------+
string StateName(int s)
{
   switch(s)
   {
      case STATE_IDLE:   return "IDLE";
      case STATE_ARMED:  return "ARMED";
      case STATE_ARMED2: return "ARMED2";
      case STATE_PRIMED: return "PRIMED";
      case STATE_LOCKED: return "LOCKED";
      default:           return "???";
   }
}

//+------------------------------------------------------------------+
//| CalcPercentile                                                   |
//| Returns the VALUE at the Nth percentile of arr[0..count-1].     |
//| Linear interpolation — matches TradingView's                    |
//| array.percentile_linear_interpolation().                         |
//| (M4 version returned the percentile RANK of a given value —     |
//|  wrong for consolidation: we need to compare current BW against |
//|  the Nth-percentile BW value, not compute current BW's rank.)   |
//+------------------------------------------------------------------+
double CalcPercentile(double &arr[], int count, double pct)
{
   if(count <= 0) return 0.0;
   if(count == 1) return arr[0];

   double sorted[];
   ArrayResize(sorted, count);
   ArrayCopy(sorted, arr, 0, 0, count);
   ArraySort(sorted);   // ascending: index 0 = minimum

   double rank = (pct / 100.0) * (count - 1);
   int lo = (int)MathFloor(rank);
   int hi = (int)MathCeil(rank);
   if(lo >= count - 1) return sorted[count - 1];
   if(lo == hi)        return sorted[lo];
   double frac = rank - (double)lo;
   return sorted[lo] + frac * (sorted[hi] - sorted[lo]);
}

//+------------------------------------------------------------------+
//| UpdateH1Filters                                                  |
//| Called on each H1 bar close (and on first-run seed).            |
//| Reads BB, ATR, ADX from the last closed H1 bar (position 1).    |
//| Appends normalised BW ratio to rolling history.                  |
//| Recomputes g_isConsolidating flag (requires ≥20 H1 bars).       |
//+------------------------------------------------------------------+
void UpdateH1Filters()
{
   double buf[1];

   if(CopyBuffer(g_bbHandle, 0, 1, 1, buf) < 1) { Print("ERR UpdateH1Filters: BB basis"); return; }
   g_h1Basis = buf[0];
   if(CopyBuffer(g_bbHandle, 1, 1, 1, buf) < 1) { Print("ERR UpdateH1Filters: BB upper"); return; }
   g_h1Upper = buf[0];
   if(CopyBuffer(g_bbHandle, 2, 1, 1, buf) < 1) { Print("ERR UpdateH1Filters: BB lower"); return; }
   g_h1Lower = buf[0];

   if(CopyBuffer(g_atrHandle, 0, 1, 1, buf) < 1) { Print("ERR UpdateH1Filters: ATR"); return; }
   g_h1ATR = buf[0];

   if(CopyBuffer(g_adxHandle, 0, 1, 1, buf) < 1) { Print("ERR UpdateH1Filters: ADX"); return; }
   g_h1ADX = buf[0];
   if(CopyBuffer(g_adxHandle, 1, 1, 1, buf) < 1) { Print("ERR UpdateH1Filters: +DI"); return; }
   g_h1DIPlus = buf[0];
   if(CopyBuffer(g_adxHandle, 2, 1, 1, buf) < 1) { Print("ERR UpdateH1Filters: -DI"); return; }
   g_h1DIMinus = buf[0];

   // ── Consolidation BW history ───────────────────────────────────────
   // Normalised bandwidth = (upper − lower) / basis (ratio, matches TV)
   g_currentH1BW = (g_h1Basis > 0.0) ? (g_h1Upper - g_h1Lower) / g_h1Basis : 0.0;

   if(USE_CONSOL_FILTER && g_currentH1BW > 0.0)
   {
      int maxLen = CONSOL_BW_LOOKBACK;
      if(g_h1BwCount < maxLen)
      {
         g_h1BwHistory[g_h1BwCount] = g_currentH1BW;
         g_h1BwCount++;
      }
      else
      {
         for(int i = 0; i < maxLen - 1; i++)
            g_h1BwHistory[i] = g_h1BwHistory[i + 1];
         g_h1BwHistory[maxLen - 1] = g_currentH1BW;
      }

      // Require at least 20 H1 bars before the flag can trigger
      int minRequired = (int)MathMin(20, CONSOL_BW_LOOKBACK);
      if(g_h1BwCount >= minRequired)
      {
         double bwFloor = CalcPercentile(g_h1BwHistory, g_h1BwCount, CONSOL_BW_PERCENTILE);
         g_isConsolidating = (g_currentH1BW <= bwFloor);
      }
      else
      {
         g_isConsolidating = false;   // not enough history yet — conservative
      }
   }
   else if(!USE_CONSOL_FILTER)
   {
      g_isConsolidating = false;
   }

   if(VERBOSE_BAR)
      PrintFormat("[H1 FILTER]  ADX=%.2f +DI=%.2f -DI=%.2f  ATR=%.5f  BW=%.4f%%  CONSOL=%s",
                  g_h1ADX, g_h1DIPlus, g_h1DIMinus, g_h1ATR,
                  g_currentH1BW * 100.0,
                  g_isConsolidating ? "YES" : "NO");
}

//+------------------------------------------------------------------+
//| UpdateD1Filter                                                   |
//| Called on each D1 bar close (and on first-run seed).            |
//| Reads D1 SMA from the last closed D1 bar (position 1).          |
//| Sets g_dFilterValid — gates SMA filter during indicator warmup.  |
//+------------------------------------------------------------------+
void UpdateD1Filter()
{
   double buf[1];
   if(CopyBuffer(g_smaHandle, 0, 1, 1, buf) < 1)
   {
      Print("ERR UpdateD1Filter: SMA copy failed — filter not updated");
      return;
   }
   g_dSMA         = buf[0];
   g_dFilterValid = (g_dSMA > 0.0);

   if(VERBOSE_BAR || !MQLInfoInteger(MQL_TESTER))
      PrintFormat("[D1 UPDATE]  D1_SMA=%.5f  LONG_OK=%s  SHORT_OK=%s",
                  g_dSMA,
                  (g_dFilterValid ? "depends on m5Close" : "INVALID (warmup)"),
                  (g_dFilterValid ? "depends on m5Close" : "INVALID (warmup)"));
}

//+------------------------------------------------------------------+
//| CalcCMO                                                          |
//| Returns CMO at barPos. Sets outPrevCMO = CMO at barPos+1.        |
//+------------------------------------------------------------------+
double CalcCMO(int barPos, double &outPrevCMO)
{
   int    needed = CMO_LEN + 2;
   double closes[];
   ArraySetAsSeries(closes, true);

   if(CopyClose(_Symbol, PERIOD_M5, barPos, needed, closes) < needed)
   {
      Print("ERR CalcCMO: need ", needed, " bars from pos ", barPos);
      outPrevCMO = 0.0;
      return 0.0;
   }

   double sup_c = 0.0, sdn_c = 0.0;
   for(int i = 0; i < CMO_LEN; i++)
   {
      double d = closes[i] - closes[i + 1];
      if(d > 0.0) sup_c += d; else sdn_c += -d;
   }
   double cmo_curr = (sup_c + sdn_c > 0.0) ? 100.0 * (sup_c - sdn_c) / (sup_c + sdn_c) : 0.0;

   double sup_p = 0.0, sdn_p = 0.0;
   for(int i = 1; i <= CMO_LEN; i++)
   {
      double d = closes[i] - closes[i + 1];
      if(d > 0.0) sup_p += d; else sdn_p += -d;
   }
   outPrevCMO = (sup_p + sdn_p > 0.0) ? 100.0 * (sup_p - sdn_p) / (sup_p + sdn_p) : 0.0;

   return cmo_curr;
}

//+------------------------------------------------------------------+
//| CalcVD                                                           |
//| VD for M5 bar bounded by [m5OpenTime .. m5NextOpenTime).         |
//| CopyRates datetime range — correct for live and historical bars. |
//+------------------------------------------------------------------+
double CalcVD(datetime m5OpenTime, datetime m5NextOpenTime)
{
   datetime m1RangeEnd = m5NextOpenTime - 60;
   MqlRates m1Rates[];
   int m1Count = CopyRates(_Symbol, PERIOD_M1, m5OpenTime, m1RangeEnd, m1Rates);
   if(m1Count <= 0)
   {
      Print("ERR CalcVD: CopyRates=", m1Count, " @ ", TimeToString(m5OpenTime));
      return 0.0;
   }
   double totalDelta = 0.0;
   long   totalVol   = 0;
   for(int k = 0; k < m1Count; k++)
   {
      double dir = (m1Rates[k].close > m1Rates[k].open) ?  1.0 :
                   (m1Rates[k].close < m1Rates[k].open) ? -1.0 : 0.0;
      totalDelta += dir * (double)m1Rates[k].tick_volume;
      totalVol   += m1Rates[k].tick_volume;
   }
   if(totalVol <= 0) return 0.0;
   return totalDelta / (double)totalVol * 100.0;
}

//+------------------------------------------------------------------+
//| CalcLots                                                         |
//| Dollar-risk sizing using MT5 tick value API.                     |
//| Formula: lots = RISK_USD / (sl_points × point_value)            |
//| Works correctly for all forex pairs including JPY crosses.       |
//+------------------------------------------------------------------+
double CalcLots(double entryPrice, double slPrice)
{
   double slDist     = MathAbs(entryPrice - slPrice);
   double point      = SymbolInfoDouble(_Symbol, SYMBOL_POINT);
   double tickSize   = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);
   double tickValue  = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_VALUE);
   double pointValue = tickValue * (point / tickSize);

   double slPoints   = slDist / point;

   if(slPoints <= 0.0 || pointValue <= 0.0)
   {
      Print("ERR CalcLots: slPoints=", slPoints, " pointValue=", pointValue);
      return 0.0;
   }

   double rawLots   = RISK_USD / (slPoints * pointValue);
   double lots      = MathFloor(rawLots * 100.0) / 100.0;
   lots             = MathMin(lots, MAX_LOT_CAP);
   lots             = MathMax(lots, SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN));
   return lots;
}

//+------------------------------------------------------------------+
//| PlaceOrder                                                       |
//| Called at bar N+1 open immediately after ProcessFSM returns true.|
//| Fill price = Ask (buy) or Bid (sell) at that moment.            |
//| SL = sl_anchor ± slBuffer, floored at SL_PIP_FLOOR pips.        |
//| TP = entry ± TP_R_MULT × 1R.                                    |
//+------------------------------------------------------------------+
void PlaceOrder(string ts, double slBuffer)
{
   if(g_tradeActive)
   {
      Print(ts, "  [ORDER BLOCKED] trade already active — skipping");
      return;
   }

   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);

   double entryEst = (g_direction == 1) ? ask : bid;

   double sl      = (g_direction == 1) ? g_slAnchor - slBuffer
                                       : g_slAnchor + slBuffer;
   double pipFloor = SL_PIP_FLOOR * g_pipSize;
   if(MathAbs(entryEst - sl) < pipFloor)
      sl = (g_direction == 1) ? entryEst - pipFloor
                               : entryEst + pipFloor;

   double rDist = MathAbs(entryEst - sl);
   if(rDist < _Point)
   {
      Print(ts, "  [ORDER ERROR] rDist too small (", DoubleToString(rDist, 5), ") — skipping");
      return;
   }

   double tp = (g_direction == 1) ? entryEst + TP_R_MULT * rDist
                                  : entryEst - TP_R_MULT * rDist;

   double lots = CalcLots(entryEst, sl);
   if(lots <= 0.0)
   {
      Print(ts, "  [ORDER ERROR] lot size 0 — skipping");
      return;
   }

   bool ok = (g_direction == 1) ? g_trade.Buy (lots, _Symbol, ask, sl, tp, "MF Long")
                                 : g_trade.Sell(lots, _Symbol, bid, sl, tp, "MF Short");

   if(ok)
   {
      g_tradeActive    = true;
      g_tradeDirection = g_direction;
      g_ticket         = g_trade.ResultOrder();
      g_entryPrice     = g_trade.ResultPrice();
      g_slPrice        = sl;

      g_rDist   = MathAbs(g_entryPrice - g_slPrice);
      g_tpPrice = (g_direction == 1) ? g_entryPrice + TP_R_MULT * g_rDist
                                      : g_entryPrice - TP_R_MULT * g_rDist;
      g_beActive = false;

      if(MathAbs(g_tpPrice - tp) > _Point)
         g_trade.PositionModify(g_ticket, g_slPrice, g_tpPrice);

      double slPips = g_rDist / g_pipSize;
      PrintFormat("%s  [ENTRY %s]  fill=%.5f  SL=%.5f  TP=%.5f  1R=%.5f  SL_pips=%.1f  lots=%.2f  ticket=%I64u",
                  ts, (g_direction == 1 ? "LONG" : "SHORT"),
                  g_entryPrice, g_slPrice, g_tpPrice, g_rDist, slPips, lots, g_ticket);
   }
   else
   {
      PrintFormat("%s  [ORDER FAILED]  retcode=%d  %s",
                  ts, g_trade.ResultRetcode(), g_trade.ResultComment());
   }
}

//+------------------------------------------------------------------+
//| ModifySL — updates open position's SL (used for breakeven)      |
//+------------------------------------------------------------------+
bool ModifySL(double newSL)
{
   if(!g_tradeActive) return false;
   bool ok = g_trade.PositionModify(g_ticket, newSL, g_tpPrice);
   if(!ok)
      Print("  [BE ERROR] PositionModify failed: ", g_trade.ResultRetcode());
   return ok;
}

//+------------------------------------------------------------------+
//| FindExitPrice                                                    |
//| Searches deal history for the closing deal of position g_ticket. |
//| Returns 0.0 if not found.                                        |
//+------------------------------------------------------------------+
double FindExitPrice()
{
   if(!HistorySelect(0, TimeCurrent())) return 0.0;
   for(int i = HistoryDealsTotal() - 1; i >= 0; i--)
   {
      ulong deal = HistoryDealGetTicket(i);
      if(HistoryDealGetInteger(deal, DEAL_POSITION_ID) == (long)g_ticket &&
         (ENUM_DEAL_ENTRY)HistoryDealGetInteger(deal, DEAL_ENTRY) == DEAL_ENTRY_OUT)
      {
         return HistoryDealGetDouble(deal, DEAL_PRICE);
      }
   }
   return 0.0;
}

//+------------------------------------------------------------------+
//| CheckPositionStatus                                              |
//| Called every M5 bar close while g_tradeActive = true.           |
//| 1) Breakeven check: if bar high/low reached BE level, move SL.  |
//| 2) Exit detection: if position ticket gone → trade closed.       |
//|    Logs R-multiple. Resets all trade globals.                    |
//| Called BEFORE ProcessFSM in OnTick so exit is detected first.   |
//+------------------------------------------------------------------+
void CheckPositionStatus(string ts, double barHigh, double barLow)
{
   if(!g_tradeActive) return;

   //── Breakeven check ──────────────────────────────────────────────
   if(!g_beActive && BE_R_MULT < TP_R_MULT)
   {
      double beLevel = (g_tradeDirection == 1) ? g_entryPrice + BE_R_MULT * g_rDist
                                               : g_entryPrice - BE_R_MULT * g_rDist;
      bool beTrigger = (g_tradeDirection == 1) ? barHigh >= beLevel
                                               : barLow  <= beLevel;
      if(beTrigger)
      {
         if(ModifySL(g_entryPrice))
         {
            g_slPrice  = g_entryPrice;
            g_beActive = true;
            PrintFormat("%s  [BE]  SL moved to entry @ %.5f  (triggered at %.1fR)",
                        ts, g_entryPrice, BE_R_MULT);
         }
      }
   }

   //── Exit detection ────────────────────────────────────────────────
   if(!PositionSelectByTicket(g_ticket))
   {
      double exitPrice = FindExitPrice();
      if(exitPrice > 0.0)
      {
         double exitR = (g_rDist > 0.0) ?
                        (exitPrice - g_entryPrice) * (double)g_tradeDirection / g_rDist : 0.0;
         bool   isTP  = (g_tradeDirection == 1) ? exitPrice >= g_tpPrice - _Point * 2
                                                 : exitPrice <= g_tpPrice + _Point * 2;
         string reason;
         if(g_beActive && !isTP) reason = "BE/SL";
         else if(isTP)           reason = "TP   ";
         else                    reason = "SL   ";

         PrintFormat("%s  [EXIT %s]  @ %.5f  R=%.2f  (%+.0f%% of 1R)",
                     ts, reason, exitPrice, exitR, exitR * 100.0);
      }
      else
      {
         Print(ts, "  [EXIT] position closed (exit price not found in history)");
      }

      g_tradeActive    = false;
      g_beActive       = false;
      g_ticket         = 0;
      g_tradeDirection = 0;
      g_entryPrice     = 0.0;
      g_slPrice        = 0.0;
      g_tpPrice        = 0.0;
      g_rDist          = 0.0;
   }
}

//+------------------------------------------------------------------+
//| ProcessFSM                                                       |
//|                                                                  |
//| Runs one closed M5 bar through the 5-state machine.             |
//| Returns true ONLY on PRIMED→LOCKED (entry signal).              |
//| Called from OnTick AFTER CheckPositionStatus.                   |
//|                                                                  |
//| FILTER CHANGES FROM M4:                                          |
//|   - consolFail now reads g_isConsolidating (set by              |
//|     UpdateH1Filters on H1 bar close) — no per-bar BW calc.      |
//|   - currBwPct parameter removed.                                 |
//|   - smaOk guards now include g_dFilterValid.                    |
//|                                                                  |
//| 14 Transitions (unchanged from M3/M4):                          |
//|  IDLE   → ARMED   : adxGate + DI bias + SMA filter              |
//|  ARMED  → IDLE    : adxGate fails or consolidation filter       |
//|  ARMED  → ARMED   : DI flips direction (re-arm, reset barCount) |
//|  ARMED  → ARMED2  : CMO dip in direction                        |
//|  ARMED2 → IDLE    : adxGate fails                               |
//|  ARMED2 → ARMED   : DI flip, CMO recovery, or timer expiry      |
//|  ARMED2 → ARMED2  : new pullback extreme (anchor+timer reset)   |
//|  ARMED2 → PRIMED  : VD absorption in direction                  |
//|  PRIMED → IDLE    : adxGate fails                               |
//|  PRIMED → ARMED2  : wick through anchor (regression)            |
//|  PRIMED → ARMED   : DI flip or timer expiry                     |
//|  PRIMED → LOCKED  : CMO resume in direction + SMA re-checked    |
//|  LOCKED → ARMED   : trade closed + trend still valid (M4 LIVE)  |
//|  LOCKED → IDLE    : trade closed + no qualifying trend (M4 LIVE)|
//+------------------------------------------------------------------+
bool ProcessFSM(string ts,
                double m5High, double m5Low, double m5Open, double m5Close,
                bool cmo_dip_long,     bool cmo_dip_short,
                bool cmo_recover_long, bool cmo_recover_short,
                bool cmo_resume_long,  bool cmo_resume_short,
                bool vd_absorb_long,   bool vd_absorb_short)
{
   //── Gate evaluation ─────────────────────────────────────────────
   bool adxGate   = (g_h1ADX >= ADX_MIN) &&
                    (MathAbs(g_h1DIPlus - g_h1DIMinus) >= DI_GAP_MIN);
   bool longBias  = (g_h1DIPlus  > g_h1DIMinus);
   bool shortBias = (g_h1DIMinus > g_h1DIPlus);

   // SMA filter: LONG ok when close > D1 SMA (price in bullish territory)
   //             SHORT ok when close < D1 SMA (price in bearish territory)
   // g_dFilterValid ensures we don't pass filter during indicator warmup.
   bool smaOkLong  = !USE_D_SMA_FILTER || (g_dFilterValid && m5Close > g_dSMA);
   bool smaOkShort = !USE_D_SMA_FILTER || (g_dFilterValid && m5Close < g_dSMA);

   // Consolidation filter: block when market is in tight/narrow state.
   // g_isConsolidating is set by UpdateH1Filters once per H1 bar close.
   bool consolFail = USE_CONSOL_FILTER && g_isConsolidating;

   //=================================================================
   // LOCKED
   //=================================================================
   if(g_state == STATE_LOCKED)
   {
      if(!g_tradeActive)
      {
         if(adxGate && longBias && smaOkLong)
         {
            g_direction = 1; g_slAnchor = m5Low; g_barCount = 0;
            g_state = STATE_ARMED;
            PrintFormat("[FSM] %s LOCKED→ARMED  | LONG  re-arm  ADX=%.2f +DI=%.2f -DI=%.2f SL_anch=%.5f",
                        ts, g_h1ADX, g_h1DIPlus, g_h1DIMinus, g_slAnchor);
         }
         else if(adxGate && shortBias && smaOkShort)
         {
            g_direction = -1; g_slAnchor = m5High; g_barCount = 0;
            g_state = STATE_ARMED;
            PrintFormat("[FSM] %s LOCKED→ARMED  | SHORT re-arm  ADX=%.2f +DI=%.2f -DI=%.2f SL_anch=%.5f",
                        ts, g_h1ADX, g_h1DIPlus, g_h1DIMinus, g_slAnchor);
         }
         else
         {
            g_state = STATE_IDLE; g_direction = 0;
            g_slAnchor = 0.0; g_barCount = 0;
            PrintFormat("[FSM] %s LOCKED→IDLE   | Trade closed, no qualifying trend (ADX=%.2f)",
                        ts, g_h1ADX);
         }
      }
      return false;
   }

   //=================================================================
   // IDLE
   //=================================================================
   if(g_state == STATE_IDLE)
   {
      if(adxGate)
      {
         if(longBias && smaOkLong)
         {
            g_direction = 1;  g_slAnchor = m5Low;
            g_barCount  = 0;  g_state    = STATE_ARMED;
            PrintFormat("[FSM] %s IDLE→ARMED    | LONG  ADX=%.2f +DI=%.2f -DI=%.2f SL_anch=%.5f",
                        ts, g_h1ADX, g_h1DIPlus, g_h1DIMinus, g_slAnchor);
         }
      else if(shortBias && smaOkShort)
      {
         g_direction = -1; g_slAnchor = m5High;
         g_barCount  = 0;  g_state    = STATE_ARMED;
         PrintFormat("[FSM] %s IDLE→ARMED    | SHORT ADX=%.2f +DI=%.2f -DI=%.2f SL_anch=%.5f",
                     ts, g_h1ADX, g_h1DIPlus, g_h1DIMinus, g_slAnchor);
      }
      else if(VERBOSE_BAR && USE_D_SMA_FILTER)
      {
         if(longBias && !smaOkLong)
            PrintFormat("[FSM] %s IDLE (SMA BLOCK LONG)  | close=%.5f < D1_SMA=%.5f",
                        ts, m5Close, g_dSMA);
         else if(shortBias && !smaOkShort)
            PrintFormat("[FSM] %s IDLE (SMA BLOCK SHORT) | close=%.5f > D1_SMA=%.5f",
                        ts, m5Close, g_dSMA);
      }
   }
   return false;
   }

   //=================================================================
   // ARMED
   //=================================================================
   if(g_state == STATE_ARMED)
   {
      // Priority 1: ADX gate fails → IDLE
      if(!adxGate)
      {
         PrintFormat("[FSM] %s ARMED→IDLE    | ADX=%.2f DI_gap=%.2f gate closed",
                     ts, g_h1ADX, MathAbs(g_h1DIPlus - g_h1DIMinus));
         g_state = STATE_IDLE; g_direction = 0; g_slAnchor = 0.0; g_barCount = 0;
         return false;
      }

      // Priority 2: Consolidation filter → IDLE
      if(consolFail)
      {
         PrintFormat("[FSM] %s ARMED→IDLE    | Consolidation filter: BW=%.4f%% (narrow, blocking)",
                     ts, g_currentH1BW * 100.0);
         g_state = STATE_IDLE; g_direction = 0; g_slAnchor = 0.0; g_barCount = 0;
         return false;
      }

      // Priority 3: DI flip → re-arm in new direction (self-transition)
      if(g_direction == 1 && shortBias)
      {
         g_direction = -1; g_slAnchor = m5High; g_barCount = 0;
         PrintFormat("[FSM] %s ARMED→ARMED   | DI flip → re-arm SHORT SL_anch=%.5f",
                     ts, g_slAnchor);
         return false;
      }
      if(g_direction == -1 && longBias)
      {
         g_direction = 1; g_slAnchor = m5Low; g_barCount = 0;
         PrintFormat("[FSM] %s ARMED→ARMED   | DI flip → re-arm LONG  SL_anch=%.5f",
                     ts, g_slAnchor);
         return false;
      }

      // Priority 4: CMO dip in direction → ARMED2
      if(g_direction == 1 && cmo_dip_long)
      {
         g_slAnchor = m5Low; g_barCount = 0; g_state = STATE_ARMED2;
         PrintFormat("[FSM] %s ARMED→ARMED2  | CMO dip LONG  CMO=%.2f SL_anch=%.5f",
                     ts, g_currCMO, g_slAnchor);
         return false;
      }
      if(g_direction == -1 && cmo_dip_short)
      {
         g_slAnchor = m5High; g_barCount = 0; g_state = STATE_ARMED2;
         PrintFormat("[FSM] %s ARMED→ARMED2  | CMO dip SHORT CMO=%.2f SL_anch=%.5f",
                     ts, g_currCMO, g_slAnchor);
         return false;
      }

      g_barCount++;
      return false;
   }

   //=================================================================
   // ARMED2
   //=================================================================
   if(g_state == STATE_ARMED2)
   {
      // Priority 1: ADX gate fails → IDLE
      if(!adxGate)
      {
         PrintFormat("[FSM] %s ARMED2→IDLE   | ADX gate closed (%.2f)", ts, g_h1ADX);
         g_state = STATE_IDLE; g_direction = 0; g_slAnchor = 0.0; g_barCount = 0;
         return false;
      }

      // Priority 2: DI flip → re-arm in new direction, back to ARMED
      if(g_direction == 1 && shortBias)
      {
         g_direction = -1; g_slAnchor = m5High;
         g_barCount = 0; g_state = STATE_ARMED;
         PrintFormat("[FSM] %s ARMED2→ARMED  | DI flip → re-arm SHORT SL_anch=%.5f",
                     ts, g_slAnchor);
         return false;
      }
      if(g_direction == -1 && longBias)
      {
         g_direction = 1; g_slAnchor = m5Low;
         g_barCount = 0; g_state = STATE_ARMED;
         PrintFormat("[FSM] %s ARMED2→ARMED  | DI flip → re-arm LONG  SL_anch=%.5f",
                     ts, g_slAnchor);
         return false;
      }

      // Priority 3: CMO recovers through 0 → pullback ended without absorption → ARMED
      if(g_direction == 1 && cmo_recover_long)
      {
         g_barCount = 0; g_state = STATE_ARMED;
         PrintFormat("[FSM] %s ARMED2→ARMED  | CMO recovered > 0 (no absorption)", ts);
         return false;
      }
      if(g_direction == -1 && cmo_recover_short)
      {
         g_barCount = 0; g_state = STATE_ARMED;
         PrintFormat("[FSM] %s ARMED2→ARMED  | CMO recovered < 0 (no absorption)", ts);
         return false;
      }

      // Priority 4: Timer expiry → ARMED
      if(g_barCount >= ARMED2_EXPIRY)
      {
         PrintFormat("[FSM] %s ARMED2→ARMED  | Timer expired (%d/%d bars)",
                     ts, g_barCount, ARMED2_EXPIRY);
         g_barCount = 0; g_state = STATE_ARMED;
         return false;
      }

      // Priority 5: New pullback extreme → ARMED2 self-transition (anchor + timer reset)
      bool newExtreme = (g_direction ==  1 && m5Low  < g_slAnchor) ||
                        (g_direction == -1 && m5High > g_slAnchor);
      if(newExtreme)
      {
         double newAnch = (g_direction == 1) ? m5Low : m5High;
         PrintFormat("[FSM] %s ARMED2→ARMED2 | New extreme: SL_anch %.5f→%.5f timer reset",
                     ts, g_slAnchor, newAnch);
         g_slAnchor = newAnch;
         g_barCount = 0;
         return false;
      }

      // Priority 6: VD absorption → PRIMED
      if(g_direction == 1 && vd_absorb_long)
      {
         g_barCount = 0; g_state = STATE_PRIMED;
         PrintFormat("[FSM] %s ARMED2→PRIMED | VD absorb LONG  VD=%.2f%% SL_anch=%.5f",
                     ts, g_currVD, g_slAnchor);
         return false;
      }
      if(g_direction == -1 && vd_absorb_short)
      {
         g_barCount = 0; g_state = STATE_PRIMED;
         PrintFormat("[FSM] %s ARMED2→PRIMED | VD absorb SHORT VD=%.2f%% SL_anch=%.5f",
                     ts, g_currVD, g_slAnchor);
         return false;
      }

      g_barCount++;
      return false;
   }

   //=================================================================
   // PRIMED
   //=================================================================
   if(g_state == STATE_PRIMED)
   {
      // Priority 1: ADX gate fails → IDLE
      if(!adxGate)
      {
         PrintFormat("[FSM] %s PRIMED→IDLE   | ADX gate closed (%.2f)", ts, g_h1ADX);
         g_state = STATE_IDLE; g_direction = 0; g_slAnchor = 0.0; g_barCount = 0;
         return false;
      }

      // Priority 2: Wick through anchor → regression back to ARMED2
      bool wickThrough = (g_direction ==  1 && m5Low  < g_slAnchor) ||
                         (g_direction == -1 && m5High > g_slAnchor);
      if(wickThrough)
      {
         double newAnch = (g_direction == 1) ? m5Low : m5High;
         PrintFormat("[FSM] %s PRIMED→ARMED2 | Wick through anchor %.5f→%.5f (false positive)",
                     ts, g_slAnchor, newAnch);
         g_slAnchor = newAnch;
         g_barCount = 0;
         g_state    = STATE_ARMED2;
         return false;
      }

      // Priority 3: DI flip → re-arm in new direction, back to ARMED
      if(g_direction == 1 && shortBias)
      {
         g_direction = -1; g_slAnchor = m5High;
         g_barCount = 0; g_state = STATE_ARMED;
         PrintFormat("[FSM] %s PRIMED→ARMED  | DI flip → re-arm SHORT SL_anch=%.5f",
                     ts, g_slAnchor);
         return false;
      }
      if(g_direction == -1 && longBias)
      {
         g_direction = 1; g_slAnchor = m5Low;
         g_barCount = 0; g_state = STATE_ARMED;
         PrintFormat("[FSM] %s PRIMED→ARMED  | DI flip → re-arm LONG  SL_anch=%.5f",
                     ts, g_slAnchor);
         return false;
      }

      // Priority 4: Timer expiry → ARMED
      if(g_barCount >= PRIMED_EXPIRY)
      {
         PrintFormat("[FSM] %s PRIMED→ARMED  | Timer expired (%d/%d bars)",
                     ts, g_barCount, PRIMED_EXPIRY);
         g_barCount = 0; g_state = STATE_ARMED;
         return false;
      }

      // Priority 5: CMO resume in direction + SMA re-checked → LOCKED (ENTRY)
      bool resumeOk = (g_direction ==  1 && cmo_resume_long  && smaOkLong) ||
                      (g_direction == -1 && cmo_resume_short && smaOkShort);
      if(resumeOk)
      {
         g_state = STATE_LOCKED;
         string dirStr = (g_direction == 1) ? "LONG" : "SHORT";
         PrintFormat("[FSM] %s PRIMED→LOCKED | *** ENTRY %s ***  CMO=%.2f SL_anch=%.5f  bar=%d/%d",
                     ts, dirStr, g_currCMO, g_slAnchor, g_barCount, PRIMED_EXPIRY);
         return true;
      }

      // ↓ INSERT THIS BLOCK HERE ↓
      else if(USE_D_SMA_FILTER)
      {
         if(g_direction == 1 && cmo_resume_long && !smaOkLong)
            PrintFormat("[FSM] %s PRIMED (SMA BLOCK LONG)  | CMO resume ready, ENTRY BLOCKED  close=%.5f vs D1_SMA=%.5f",
                        ts, m5Close, g_dSMA);
         else if(g_direction == -1 && cmo_resume_short && !smaOkShort)
            PrintFormat("[FSM] %s PRIMED (SMA BLOCK SHORT) | CMO resume ready, ENTRY BLOCKED  close=%.5f vs D1_SMA=%.5f",
                        ts, m5Close, g_dSMA);
      }
      // ↑ END OF INSERT ↑

      g_barCount++;
      return false;
   }
   return false;
}

//+------------------------------------------------------------------+
//| ScanSignalHistory                                                |
//|                                                                  |
//| One-shot startup scan. Replays full FSM over last                |
//| SCAN_LOOKBACK_BARS M5 bars (default 288 = 24 hrs).              |
//| Prints only state transitions. Seeds live globals at end.        |
//| Never runs in Strategy Tester.                                   |
//|                                                                  |
//| Consolidation note: scan uses live g_isConsolidating flag        |
//| (set by UpdateH1Filters on first-run seed). This is an          |
//| approximation — the flag reflects current market conditions,     |
//| not historical bar-by-bar state. Conservative and acceptable.   |
//|                                                                  |
//| Post-scan LOCKED check:                                          |
//|   If scan seeds LOCKED but no real position found → reset IDLE. |
//+------------------------------------------------------------------+
void ScanSignalHistory()
{
   int scan_bars = MathMin(SCAN_LOOKBACK_BARS, iBars(_Symbol, PERIOD_M5) - CMO_LEN - 5);
   if(scan_bars < 2)
   {
      Print("ScanSignalHistory: insufficient M5 history");
      return;
   }

   Print("════════════════════════════════════════════════════════");
   PrintFormat("MF EA — FSM Scan | %s M5 | last %d bars (%.1f hrs)",
               _Symbol, scan_bars, scan_bars * 5.0 / 60.0);
   PrintFormat("ADX_MIN=%.1f  DI_GAP=%.1f  PULLBACK=%.0f  RESUME=%.0f  VD=%.1f%%",
               ADX_MIN, DI_GAP_MIN, CMO_PULLBACK_ABS, CMO_RESUME_ABS, VD_FLOOR);
   PrintFormat("ARMED2_EXP=%d  PRIMED_EXP=%d  SMA_FILTER=%s  CONSOL_FILTER=%s",
               ARMED2_EXPIRY, PRIMED_EXPIRY,
               USE_D_SMA_FILTER ? "ON" : "OFF",
               USE_CONSOL_FILTER ? "ON" : "OFF");
   Print("════════════════════════════════════════════════════════");

   //─── Pre-copy M5 OHLC ────────────────────────────────────────────
   MqlRates m5Rates[];
   ArraySetAsSeries(m5Rates, true);
   int totalNeeded = scan_bars + CMO_LEN + 5;
   int copied = CopyRates(_Symbol, PERIOD_M5, 1, totalNeeded, m5Rates);
   if(copied < CMO_LEN + 5)
   {
      Print("ScanSignalHistory: CopyRates M5 insufficient (got ", copied, ")");
      return;
   }
   if(copied < totalNeeded)
   {
      Print("ScanSignalHistory: only ", copied, " M5 bars — reducing scan window");
      scan_bars = MathMax(0, copied - CMO_LEN - 5);
   }

   //─── Pre-copy H1 ADX / +DI / -DI (200 bars) ─────────────────────
   int    h1Count = 200;
   double histH1ADX[], histH1DIPlus[], histH1DIMinus[];
   ArraySetAsSeries(histH1ADX,     true);
   ArraySetAsSeries(histH1DIPlus,  true);
   ArraySetAsSeries(histH1DIMinus, true);
   if(CopyBuffer(g_adxHandle, 0, 0, h1Count, histH1ADX)     < h1Count ||
      CopyBuffer(g_adxHandle, 1, 0, h1Count, histH1DIPlus)  < h1Count ||
      CopyBuffer(g_adxHandle, 2, 0, h1Count, histH1DIMinus) < h1Count)
   {
      Print("ScanSignalHistory: H1 ADX/DI copy failed — still warming up?");
      return;
   }

   //─── Pre-copy D1 SMA (10 bars) ───────────────────────────────────
   int    d1Count = 10;
   double histD1SMA[];
   ArraySetAsSeries(histD1SMA, true);
   if(CopyBuffer(g_smaHandle, 0, 0, d1Count, histD1SMA) < d1Count)
   {
      Print("ScanSignalHistory: D1 SMA copy failed — still warming up?");
      return;
   }

   //─── Local FSM state for scan (sc_*) ────────────────────────────
   int    sc_state        = STATE_IDLE;
   int    sc_direction    = 0;
   double sc_slAnchor     = 0.0;
   int    sc_barCount     = 0;
   double sc_prevCMO      = 0.0;
   bool   sc_prevCMOValid = false;
   int    entryCount      = 0;

   //─── Scan loop: oldest → newest ─────────────────────────────────
   for(int i = scan_bars - 1; i >= 0; i--)
   {
      datetime m5BarTime     = m5Rates[i].time;
      datetime m5NextBarTime = (i > 0) ? m5Rates[i - 1].time
                                       : (m5Rates[i].time + 300);
      string   ts = "[SCAN] " + TimeToString(m5BarTime, TIME_DATE|TIME_MINUTES);

      //── CMO inline from pre-copied m5Rates ───────────────────────
      double sumUp = 0.0, sumDown = 0.0;
      for(int j = 0; j < CMO_LEN; j++)
      {
         int idx = i + j;
         if(idx + 1 >= copied) break;
         double chg = m5Rates[idx].close - m5Rates[idx + 1].close;
         if(chg > 0.0) sumUp += chg; else sumDown += -chg;
      }
      double total = sumUp + sumDown;
      double cmo   = (total > 0.0) ? 100.0 * (sumUp - sumDown) / total : 0.0;

      //── H1 ADX/DI at this M5 bar's time ─────────────────────────
      int    h1Pos  = iBarShift(_Symbol, PERIOD_H1, m5BarTime, false);
      double sc_adx = (h1Pos >= 0 && (h1Pos + 1) < h1Count) ? histH1ADX    [h1Pos + 1] : 0.0;
      double sc_diP = (h1Pos >= 0 && (h1Pos + 1) < h1Count) ? histH1DIPlus [h1Pos + 1] : 0.0;
      double sc_diM = (h1Pos >= 0 && (h1Pos + 1) < h1Count) ? histH1DIMinus[h1Pos + 1] : 0.0;

      //── D1 SMA at this M5 bar's time ─────────────────────────────
      int    d1Pos  = iBarShift(_Symbol, PERIOD_D1, m5BarTime, false);
      double sc_sma = (d1Pos >= 0 && (d1Pos + 1) < d1Count) ? histD1SMA[d1Pos + 1] : 0.0;

      //── Gate booleans ────────────────────────────────────────────
      bool sc_adxGate   = (sc_adx >= ADX_MIN) &&
                          (MathAbs(sc_diP - sc_diM) >= DI_GAP_MIN);
      bool sc_longBias  = (sc_diP  > sc_diM);
      bool sc_shortBias = (sc_diM  > sc_diP);
      bool sc_smaOkL    = !USE_D_SMA_FILTER || (sc_sma > 0.0 && m5Rates[i].close > sc_sma);
      bool sc_smaOkS    = !USE_D_SMA_FILTER || (sc_sma > 0.0 && m5Rates[i].close < sc_sma);

      // Consolidation: use live g_isConsolidating (set by UpdateH1Filters on first-run seed)
      bool sc_consolFail = USE_CONSOL_FILTER && g_isConsolidating;

      //── VD for this bar ──────────────────────────────────────────
      datetime m1End = m5NextBarTime - 60;
      MqlRates m1R[];
      double   sc_totalDelta = 0.0;
      long     sc_totalVol   = 0;
      int m1C = CopyRates(_Symbol, PERIOD_M1, m5BarTime, m1End, m1R);
      if(m1C > 0)
      {
         for(int k = 0; k < m1C; k++)
         {
            double dir = (m1R[k].close > m1R[k].open) ?  1.0 :
                         (m1R[k].close < m1R[k].open) ? -1.0 : 0.0;
            sc_totalDelta += dir * (double)m1R[k].tick_volume;
            sc_totalVol   += m1R[k].tick_volume;
         }
      }
      double sc_vd = (sc_totalVol > 0) ? sc_totalDelta / (double)sc_totalVol * 100.0 : 0.0;

      //── M5 bar direction ─────────────────────────────────────────
      bool sc_bull = (m5Rates[i].close > m5Rates[i].open);
      bool sc_bear = (m5Rates[i].close < m5Rates[i].open);

      //── CMO crossover booleans ────────────────────────────────────
      bool sc_dip_long     = sc_prevCMOValid && (sc_prevCMO >= -CMO_PULLBACK_ABS) && (cmo <  -CMO_PULLBACK_ABS);
      bool sc_dip_short    = sc_prevCMOValid && (sc_prevCMO <=  CMO_PULLBACK_ABS) && (cmo >   CMO_PULLBACK_ABS);
      bool sc_recov_long   = sc_prevCMOValid && (sc_prevCMO <= 0.0)               && (cmo >   0.0);
      bool sc_recov_short  = sc_prevCMOValid && (sc_prevCMO >= 0.0)               && (cmo <   0.0);
      bool sc_resume_long  = sc_prevCMOValid && (sc_prevCMO <=  CMO_RESUME_ABS)   && (cmo >   CMO_RESUME_ABS);
      bool sc_resume_short = sc_prevCMOValid && (sc_prevCMO >= -CMO_RESUME_ABS)   && (cmo <  -CMO_RESUME_ABS);

      //── VD absorption booleans ───────────────────────────────────
      bool sc_abs_long  = sc_bull && (sc_vd < -VD_FLOOR);
      bool sc_abs_short = sc_bear && (sc_vd > +VD_FLOOR);

      //── FSM replay (mirrors ProcessFSM, uses sc_* local state) ──

      if(sc_state == STATE_LOCKED)
      {
         // Scan holds LOCKED until scan ends.
      }
      else if(sc_state == STATE_IDLE)
      {
         if(sc_adxGate)
         {
            if(sc_longBias && sc_smaOkL)
            {
               sc_direction = 1; sc_slAnchor = m5Rates[i].low; sc_barCount = 0;
               sc_state = STATE_ARMED;
               PrintFormat("%s IDLE→ARMED    | LONG  ADX=%.2f +DI=%.2f -DI=%.2f SL_anch=%.5f",
                           ts, sc_adx, sc_diP, sc_diM, sc_slAnchor);
            }
            else if(sc_shortBias && sc_smaOkS)
            {
               sc_direction = -1; sc_slAnchor = m5Rates[i].high; sc_barCount = 0;
               sc_state = STATE_ARMED;
               PrintFormat("%s IDLE→ARMED    | SHORT ADX=%.2f +DI=%.2f -DI=%.2f SL_anch=%.5f",
                           ts, sc_adx, sc_diP, sc_diM, sc_slAnchor);
            }
         }
      }
      else if(sc_state == STATE_ARMED)
      {
         if(!sc_adxGate)
         {
            PrintFormat("%s ARMED→IDLE    | ADX=%.2f DI_gap=%.2f gate closed",
                        ts, sc_adx, MathAbs(sc_diP - sc_diM));
            sc_state = STATE_IDLE; sc_direction = 0; sc_slAnchor = 0.0; sc_barCount = 0;
         }
         else if(sc_consolFail)
         {
            PrintFormat("%s ARMED→IDLE    | Consolidation filter: BW=%.4f%% (narrow, blocking)",
                        ts, g_currentH1BW * 100.0);
            sc_state = STATE_IDLE; sc_direction = 0; sc_slAnchor = 0.0; sc_barCount = 0;
         }
         else if(sc_direction == 1 && sc_shortBias)
         {
            sc_direction = -1; sc_slAnchor = m5Rates[i].high; sc_barCount = 0;
            PrintFormat("%s ARMED→ARMED   | DI flip → re-arm SHORT SL_anch=%.5f", ts, sc_slAnchor);
         }
         else if(sc_direction == -1 && sc_longBias)
         {
            sc_direction = 1; sc_slAnchor = m5Rates[i].low; sc_barCount = 0;
            PrintFormat("%s ARMED→ARMED   | DI flip → re-arm LONG  SL_anch=%.5f", ts, sc_slAnchor);
         }
         else if(sc_direction == 1 && sc_dip_long)
         {
            sc_slAnchor = m5Rates[i].low; sc_barCount = 0; sc_state = STATE_ARMED2;
            PrintFormat("%s ARMED→ARMED2  | CMO dip LONG  CMO=%.2f SL_anch=%.5f",
                        ts, cmo, sc_slAnchor);
         }
         else if(sc_direction == -1 && sc_dip_short)
         {
            sc_slAnchor = m5Rates[i].high; sc_barCount = 0; sc_state = STATE_ARMED2;
            PrintFormat("%s ARMED→ARMED2  | CMO dip SHORT CMO=%.2f SL_anch=%.5f",
                        ts, cmo, sc_slAnchor);
         }
         else
         {
            sc_barCount++;
         }
      }
      else if(sc_state == STATE_ARMED2)
      {
         if(!sc_adxGate)
         {
            PrintFormat("%s ARMED2→IDLE   | ADX gate closed (%.2f)", ts, sc_adx);
            sc_state = STATE_IDLE; sc_direction = 0; sc_slAnchor = 0.0; sc_barCount = 0;
         }
         else if(sc_direction == 1 && sc_shortBias)
         {
            sc_direction = -1; sc_slAnchor = m5Rates[i].high;
            sc_barCount = 0; sc_state = STATE_ARMED;
            PrintFormat("%s ARMED2→ARMED  | DI flip → re-arm SHORT SL_anch=%.5f", ts, sc_slAnchor);
         }
         else if(sc_direction == -1 && sc_longBias)
         {
            sc_direction = 1; sc_slAnchor = m5Rates[i].low;
            sc_barCount = 0; sc_state = STATE_ARMED;
            PrintFormat("%s ARMED2→ARMED  | DI flip → re-arm LONG  SL_anch=%.5f", ts, sc_slAnchor);
         }
         else if(sc_direction == 1 && sc_recov_long)
         {
            sc_barCount = 0; sc_state = STATE_ARMED;
            PrintFormat("%s ARMED2→ARMED  | CMO recovered > 0 (no absorption)", ts);
         }
         else if(sc_direction == -1 && sc_recov_short)
         {
            sc_barCount = 0; sc_state = STATE_ARMED;
            PrintFormat("%s ARMED2→ARMED  | CMO recovered < 0 (no absorption)", ts);
         }
         else if(sc_barCount >= ARMED2_EXPIRY)
         {
            PrintFormat("%s ARMED2→ARMED  | Timer expired (%d/%d)", ts, sc_barCount, ARMED2_EXPIRY);
            sc_barCount = 0; sc_state = STATE_ARMED;
         }
         else if((sc_direction == 1  && m5Rates[i].low  < sc_slAnchor) ||
                 (sc_direction == -1 && m5Rates[i].high > sc_slAnchor))
         {
            double na = (sc_direction == 1) ? m5Rates[i].low : m5Rates[i].high;
            PrintFormat("%s ARMED2→ARMED2 | New extreme: SL_anch %.5f→%.5f timer reset",
                        ts, sc_slAnchor, na);
            sc_slAnchor = na; sc_barCount = 0;
         }
         else if(sc_direction == 1 && sc_abs_long)
         {
            sc_barCount = 0; sc_state = STATE_PRIMED;
            PrintFormat("%s ARMED2→PRIMED | VD absorb LONG  VD=%.2f%% SL_anch=%.5f",
                        ts, sc_vd, sc_slAnchor);
         }
         else if(sc_direction == -1 && sc_abs_short)
         {
            sc_barCount = 0; sc_state = STATE_PRIMED;
            PrintFormat("%s ARMED2→PRIMED | VD absorb SHORT VD=%.2f%% SL_anch=%.5f",
                        ts, sc_vd, sc_slAnchor);
         }
         else
         {
            sc_barCount++;
         }
      }
      else if(sc_state == STATE_PRIMED)
      {
         if(!sc_adxGate)
         {
            PrintFormat("%s PRIMED→IDLE   | ADX gate closed (%.2f)", ts, sc_adx);
            sc_state = STATE_IDLE; sc_direction = 0; sc_slAnchor = 0.0; sc_barCount = 0;
         }
         else if((sc_direction == 1  && m5Rates[i].low  < sc_slAnchor) ||
                 (sc_direction == -1 && m5Rates[i].high > sc_slAnchor))
         {
            double na = (sc_direction == 1) ? m5Rates[i].low : m5Rates[i].high;
            PrintFormat("%s PRIMED→ARMED2 | Wick through anchor %.5f→%.5f (false positive)",
                        ts, sc_slAnchor, na);
            sc_slAnchor = na; sc_barCount = 0; sc_state = STATE_ARMED2;
         }
         else if(sc_direction == 1 && sc_shortBias)
         {
            sc_direction = -1; sc_slAnchor = m5Rates[i].high;
            sc_barCount = 0; sc_state = STATE_ARMED;
            PrintFormat("%s PRIMED→ARMED  | DI flip → re-arm SHORT SL_anch=%.5f", ts, sc_slAnchor);
         }
         else if(sc_direction == -1 && sc_longBias)
         {
            sc_direction = 1; sc_slAnchor = m5Rates[i].low;
            sc_barCount = 0; sc_state = STATE_ARMED;
            PrintFormat("%s PRIMED→ARMED  | DI flip → re-arm LONG  SL_anch=%.5f", ts, sc_slAnchor);
         }
         else if(sc_barCount >= PRIMED_EXPIRY)
         {
            PrintFormat("%s PRIMED→ARMED  | Timer expired (%d/%d)", ts, sc_barCount, PRIMED_EXPIRY);
            sc_barCount = 0; sc_state = STATE_ARMED;
         }
         else if((sc_direction == 1 && sc_resume_long  && sc_smaOkL) ||
                 (sc_direction ==-1 && sc_resume_short && sc_smaOkS))
         {
            string dirStr = (sc_direction == 1) ? "LONG" : "SHORT";
            PrintFormat("%s PRIMED→LOCKED | *** ENTRY %s *** CMO=%.2f SL_anch=%.5f bar=%d/%d",
                        ts, dirStr, cmo, sc_slAnchor, sc_barCount, PRIMED_EXPIRY);
            sc_state = STATE_LOCKED;
            entryCount++;
         }
         else
         {
            sc_barCount++;
         }
      }

      sc_prevCMO      = cmo;
      sc_prevCMOValid = true;

   } // end scan loop

   //─── Seed live globals from final scan state ─────────────────────
   g_state     = sc_state;
   g_direction = sc_direction;
   g_slAnchor  = sc_slAnchor;
   g_barCount  = sc_barCount;

   Print("════════════════════════════════════════════════════════");
   PrintFormat("SCAN COMPLETE | %d entry signal(s) in window", entryCount);
   PrintFormat("Live FSM seeded: State=%s  Dir=%s  BarCnt=%d  SL_anch=%.5f",
               StateName(g_state),
               (g_direction == 1 ? "LONG" : (g_direction == -1 ? "SHORT" : "NONE")),
               g_barCount, g_slAnchor);

   //─── Post-scan LOCKED check ───────────────────────────────────────
   if(g_state == STATE_LOCKED && !PositionSelect(_Symbol))
   {
      Print("Post-scan: LOCKED seeded but no live position found — resetting to IDLE");
      g_state = STATE_IDLE; g_direction = 0; g_slAnchor = 0.0; g_barCount = 0;
      PrintFormat("Live FSM corrected: State=IDLE");
   }

   Print("════════════════════════════════════════════════════════");
}

//+------------------------------------------------------------------+
//| OnInit                                                           |
//+------------------------------------------------------------------+
int OnInit()
{
   g_pipSize = SymbolInfoDouble(_Symbol, SYMBOL_POINT) * 10.0;

   g_bbHandle  = iBands(_Symbol, PERIOD_H1, BB_LEN,       0, BB_MULT, PRICE_CLOSE);
   g_atrHandle = iATR  (_Symbol, PERIOD_H1, ATR_LEN);
   g_adxHandle = iADX  (_Symbol, PERIOD_H1, ADX_LEN);
   g_smaHandle = iMA   (_Symbol, PERIOD_D1, D_SMA_LENGTH, 0, MODE_SMA, PRICE_CLOSE);

   if(g_bbHandle  == INVALID_HANDLE) { Print("FATAL: iBands failed");  return INIT_FAILED; }
   if(g_atrHandle == INVALID_HANDLE) { Print("FATAL: iATR failed");    return INIT_FAILED; }
   if(g_adxHandle == INVALID_HANDLE) { Print("FATAL: iADX failed");    return INIT_FAILED; }
   if(g_smaHandle == INVALID_HANDLE) { Print("FATAL: iMA D1 failed");  return INIT_FAILED; }

   ArrayResize(g_h1BwHistory, CONSOL_BW_LOOKBACK);
   ArrayInitialize(g_h1BwHistory, 0.0);
   g_h1BwCount      = 0;
   g_currentH1BW    = 0.0;
   g_isConsolidating = false;
   g_dFilterValid   = false;

   g_trade.SetExpertMagicNumber(MAGIC);
   g_trade.SetDeviationInPoints(10);
   g_trade.SetTypeFilling(ORDER_FILLING_RETURN);   // Required for OANDA

   // Reset all state
   g_lastM5Time = 0; g_lastH1Time = 0; g_lastD1Time = 0;
   g_state = STATE_IDLE; g_direction = 0;
   g_slAnchor = 0.0; g_barCount = 0;
   g_scanDone = false;
   g_currCMO = 0.0; g_prevCMO = 0.0; g_currVD = 0.0;
   g_tradeActive = false; g_beActive = false;
   g_ticket = 0; g_tradeDirection = 0;
   g_entryPrice = 0.0; g_slPrice = 0.0; g_tpPrice = 0.0; g_rDist = 0.0;
   g_dSMA = 0.0;

   string beNote = (BE_R_MULT > TP_R_MULT) ? "DISABLED (TP fires first)" : "ENABLED";

   PrintFormat(
      "╔══════════════════════════════════════════════════════╗\n"
      "║  MF EA — M5 Filters + Polish  (v5.00)               ║\n"
      "║  Symbol : %-10s   PipSize : %.5f            ║\n"
      "║  ADX(%d/%.0f) DI_GAP=%.0f  BB(%d/%.1f) ATR(%d)   ║\n"
      "║  CMO_LEN=%d  PULLBACK=%.0f  RESUME=%.0f             ║\n"
      "║  VD_FLOOR=%.1f  ARMED2_EXP=%d  PRIMED_EXP=%d       ║\n"
      "║  USE_D_SMA=%s  SMA_D1(%d)                         ║\n"
      "║  USE_CONSOL=%s  BW_PCT=%.0f%%  BW_LB=%d bars      ║\n"
      "║  RISK=$%.0f  MAX_LOT=%.2f  TP=%.2fR  BE=%s  ║\n"
      "║  ATR_MULT=%.2f  SL_FLOOR=%.1f pips  MAGIC=%d       ║\n"
      "╚══════════════════════════════════════════════════════╝",
      _Symbol, g_pipSize,
      ADX_LEN, ADX_MIN, DI_GAP_MIN, BB_LEN, BB_MULT, ATR_LEN,
      CMO_LEN, CMO_PULLBACK_ABS, CMO_RESUME_ABS,
      VD_FLOOR, ARMED2_EXPIRY, PRIMED_EXPIRY,
      USE_D_SMA_FILTER ? "ON " : "OFF", D_SMA_LENGTH,
      USE_CONSOL_FILTER ? "ON " : "OFF", CONSOL_BW_PERCENTILE, CONSOL_BW_LOOKBACK,
      RISK_USD, MAX_LOT_CAP, TP_R_MULT, beNote,
      ATR_MULT, SL_PIP_FLOOR, MAGIC
   );

   if(MQLInfoInteger(MQL_TESTER))
      Print("MODE: Strategy Tester — scan skipped, FSM starts IDLE");
   else
      Print("MODE: Live/Demo — scan fires on first M5 bar close");

   return INIT_SUCCEEDED;
}

//+------------------------------------------------------------------+
//| OnDeinit                                                         |
//+------------------------------------------------------------------+
void OnDeinit(const int reason)
{
   if(g_bbHandle  != INVALID_HANDLE) { IndicatorRelease(g_bbHandle);  g_bbHandle  = INVALID_HANDLE; }
   if(g_atrHandle != INVALID_HANDLE) { IndicatorRelease(g_atrHandle); g_atrHandle = INVALID_HANDLE; }
   if(g_adxHandle != INVALID_HANDLE) { IndicatorRelease(g_adxHandle); g_adxHandle = INVALID_HANDLE; }
   if(g_smaHandle != INVALID_HANDLE) { IndicatorRelease(g_smaHandle); g_smaHandle = INVALID_HANDLE; }
   Print("MF EA — M5 Deinitialised. Reason=", reason);
}

//+------------------------------------------------------------------+
//| OnTick                                                           |
//+------------------------------------------------------------------+
void OnTick()
{
   //=================================================================
   // 0. INDICATOR WARMUP GUARD
   //=================================================================
   if(BarsCalculated(g_adxHandle) < ADX_LEN     + 2) return;
   if(BarsCalculated(g_bbHandle)  < BB_LEN       + 2) return;
   if(BarsCalculated(g_atrHandle) < ATR_LEN      + 2) return;
   if(BarsCalculated(g_smaHandle) < D_SMA_LENGTH + 2) return;

   //=================================================================
   // 1. M5 BAR-CLOSE GATE
   //=================================================================
   datetime curM5Time = iTime(_Symbol, PERIOD_M5, 0);
   if(curM5Time == g_lastM5Time) return;

   //=================================================================
   // 2. FIRST-RUN SEED
   //=================================================================
   if(g_lastM5Time == 0)
   {
      UpdateH1Filters();
      UpdateD1Filter();
      g_lastH1Time = iTime(_Symbol, PERIOD_H1, 0);
      g_lastD1Time = iTime(_Symbol, PERIOD_D1, 0);
   }
   g_lastM5Time = curM5Time;

   //=================================================================
   // 3. D1 BAR CLOSE DETECTION
   //=================================================================
   datetime curD1Time = iTime(_Symbol, PERIOD_D1, 0);
   if(curD1Time != g_lastD1Time) { UpdateD1Filter(); g_lastD1Time = curD1Time; }

   //=================================================================
   // 4. H1 BAR CLOSE DETECTION
   //=================================================================
   datetime curH1Time = iTime(_Symbol, PERIOD_H1, 0);
   if(curH1Time != g_lastH1Time) { UpdateH1Filters(); g_lastH1Time = curH1Time; }

   //=================================================================
   // 5. ONE-SHOT SIGNAL HISTORY + FSM SCAN (live only)
   //=================================================================
   if(!g_scanDone)
   {
      if(!MQLInfoInteger(MQL_TESTER))
      {
         ScanSignalHistory();
         g_scanDone = true;
         return;
      }
      g_scanDone = true;
   }

   //=================================================================
   // 6. M2 SIGNAL DETECTION
   //=================================================================

   // 6a. CMO
   g_currCMO = CalcCMO(1, g_prevCMO);

   // 6b. VD
   g_currVD = CalcVD(iTime(_Symbol, PERIOD_M5, 1), curM5Time);

   // 6c. M5 bar OHLC
   double m5Open  = iOpen (_Symbol, PERIOD_M5, 1);
   double m5Close = iClose(_Symbol, PERIOD_M5, 1);
   double m5High  = iHigh (_Symbol, PERIOD_M5, 1);
   double m5Low   = iLow  (_Symbol, PERIOD_M5, 1);
   bool   m5Bull  = (m5Close > m5Open);
   bool   m5Bear  = (m5Close < m5Open);

   // 6d. CMO crossover booleans
   bool cmo_dip_long     = (g_prevCMO >= -CMO_PULLBACK_ABS) && (g_currCMO  < -CMO_PULLBACK_ABS);
   bool cmo_dip_short    = (g_prevCMO <=  CMO_PULLBACK_ABS) && (g_currCMO  >  CMO_PULLBACK_ABS);
   bool cmo_recover_long  = (g_prevCMO <= 0.0) && (g_currCMO  > 0.0);
   bool cmo_recover_short = (g_prevCMO >= 0.0) && (g_currCMO  < 0.0);
   bool cmo_resume_long   = (g_prevCMO <=  CMO_RESUME_ABS)  && (g_currCMO  >  CMO_RESUME_ABS);
   bool cmo_resume_short  = (g_prevCMO >= -CMO_RESUME_ABS)  && (g_currCMO  < -CMO_RESUME_ABS);

   // 6e. VD absorption booleans
   bool vd_absorb_long  = m5Bull && (g_currVD < -VD_FLOOR);
   bool vd_absorb_short = m5Bear && (g_currVD > +VD_FLOOR);

   string ts = TimeToString(iTime(_Symbol, PERIOD_M5, 1), TIME_DATE|TIME_MINUTES);

   //=================================================================
   // 7. VERBOSE_BAR DIAGNOSTICS
   //=================================================================
   if(VERBOSE_BAR)
   {
      double m5Volume = (double)iVolume(_Symbol, PERIOD_M5, 1);
      PrintFormat(
         "[MF M5 | %s | %s] "
         "M5: O=%.5f C=%.5f H=%.5f L=%.5f Vol=%.0f | "
         "ADX=%.2f +DI=%.2f -DI=%.2f | "
         "BB_U=%.5f BB_B=%.5f BB_L=%.5f | "
         "ATR_H1=%.5f | D1_SMA=%.5f (valid=%s) | "
         "BW=%.4f%%  CONSOL=%s | "
         "CMO=%.2f (prev=%.2f) | VD=%.2f%% [%s] | "
         "State=%s Dir=%s Bar=%d SL=%.5f | "
         "Trade=%s Lots=%.2f",
         TimeToString(TimeCurrent(), TIME_DATE|TIME_MINUTES), _Symbol,
         m5Open, m5Close, m5High, m5Low, m5Volume,
         g_h1ADX, g_h1DIPlus, g_h1DIMinus,
         g_h1Upper, g_h1Basis, g_h1Lower,
         g_h1ATR, g_dSMA, g_dFilterValid ? "Y" : "N",
         g_currentH1BW * 100.0, g_isConsolidating ? "YES" : "NO",
         g_currCMO, g_prevCMO, g_currVD,
         m5Bull ? "BULL" : (m5Bear ? "BEAR" : "DOJI"),
         StateName(g_state),
         (g_direction == 1 ? "L" : (g_direction == -1 ? "S" : "-")),
         g_barCount, g_slAnchor,
         g_tradeActive ? "ACTIVE" : "NONE",
         g_tradeActive ? PositionGetDouble(POSITION_VOLUME) : 0.0
      );
   }

   //=================================================================
   // 8. TRADE MANAGEMENT — BE + exit check BEFORE FSM
   //=================================================================
   if(g_state == STATE_LOCKED)
      CheckPositionStatus(ts, m5High, m5Low);

   //=================================================================
   // 9. FSM UPDATE
   //=================================================================
   bool entryFired = ProcessFSM(ts,
                                m5High, m5Low, m5Open, m5Close,
                                cmo_dip_long,    cmo_dip_short,
                                cmo_recover_long, cmo_recover_short,
                                cmo_resume_long,  cmo_resume_short,
                                vd_absorb_long,  vd_absorb_short);

   //=================================================================
   // 10. PLACE ORDER (bar N+1 open)
   //=================================================================
   if(entryFired && !g_tradeActive)
   {
      double slBuffer = g_h1ATR * ATR_MULT;
      PlaceOrder(ts, slBuffer);
   }
}

//+------------------------------------------------------------------+
//| OnTester                                                         |
//| Custom optimisation criterion for Strategy Tester.              |
//| Returns 0 if trade count < 30 or profit factor < PF_GATE        |
//| Otherwise returns WinRate × ProfitFactor.                        |
//+------------------------------------------------------------------+
double OnTester()
{
   double trades = TesterStatistics(STAT_TRADES);
   if(trades < 30) return 0.0;

   double pf = TesterStatistics(STAT_PROFIT_FACTOR);
   if(pf < PF_GATE || pf == DBL_MAX) return 0.0;

   double wins = TesterStatistics(STAT_PROFIT_TRADES);
   double wr   = (trades > 0) ? wins / trades : 0.0;

   return wr * pf;
}
//+------------------------------------------------------------------+