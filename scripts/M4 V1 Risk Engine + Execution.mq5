//+------------------------------------------------------------------+
//|                                                  MF_Module4.mq5  |
//|            Momentum Following EA — M4: Risk Engine + Execution   |
//|  V4.00: 5-state FSM (M3) + real order placement & management     |
//|                                                                  |
//|  ADDS ON TOP OF M3:                                              |
//|    - CalcLots: dollar-risk / (SL_distance × point_value)         |
//|    - PlaceOrder: CTrade market order at bar N+1 open             |
//|    - SL: sl_anchor ± (H1 ATR × ATR_MULT), floored at SL_PIP_FLOOR|
//|    - TP: entry ± TP_R_MULT × 1R                                  |
//|    - Breakeven: SL → entry when bar high/low hits BE level       |
//|    - CheckPositionStatus: real exit detection + R-multiple log   |
//|    - LOCKED→ARMED / LOCKED→IDLE on trade close                   |
//|    - OnTester(): WR×PF, gated by PF_GATE + 30-trade minimum      |
//|    - Strategy Tester compatible (scan skipped, IDLE start)       |
//|                                                                  |
//|  FSM UNCHANGED FROM M3:                                          |
//|    5 states, 14 transitions, same priority ordering.             |
//|    ARMED2, all CMO/VD/ADX/DI/SMA logic identical.               |
//|                                                                  |
//|  ENTRY TIMING:                                                   |
//|    CMO resume cross fires on bar N (PRIMED→LOCKED).              |
//|    PlaceOrder() called on same tick = bar N+1 open.              |
//|    In Open Prices Only tester = exact bar N+1 open price.        |
//|                                                                  |
//|  BE NOTE:                                                        |
//|    BE_R_MULT > TP_R_MULT disables BE (TP fires first).           |
//|    Default: BE=10R, TP=1.1R → BE dormant.                        |
//|                                                                  |
//|  VALIDATION STEPS (Strategy Tester):                             |
//|    1. Expert: MF_Module4  Symbol: AUDUSD  TF: M5                 |
//|    2. Model: Open Prices Only  Deposit: 10000 USD                |
//|    3. Date: 2025.01.01 → 2025.03.31 (short sanity window)        |
//|    4. Check Trades tab: direction, SL at anchor, TP at 1.1R      |
//|    5. Check Journal: [ENTRY], [EXIT], [BE] messages               |
//+------------------------------------------------------------------+
#property copyright "ETION2"
#property link      ""
#property version   "4.00"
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

input group "=== Bollinger Bands (Consolidation Filter) ==="
input int    BB_LEN               = 20;
input double BB_MULT              = 2.0;

input group "=== ADX / DI Gate ==="
input int    ADX_LEN              = 14;
input double ADX_MIN              = 20.0;
input double DI_GAP_MIN           = 5.0;

input group "=== CMO Settings ==="
input int    CMO_LEN              = 6;
input double CMO_PULLBACK_ABS     = 30.0;   // CMO dip threshold  (ARMED→ARMED2)
input double CMO_RESUME_ABS       = 30.0;   // CMO resume threshold (PRIMED→LOCKED)

input group "=== VD / Absorption ==="
input double VD_FLOOR             = 15.0;

input group "=== State Timers ==="
input int    ARMED2_EXPIRY        = 10;
input int    PRIMED_EXPIRY        = 8;

input group "=== Risk & Sizing ==="
input double RISK_USD             = 100.0;   // Risk per trade (account currency)
input double MAX_LOT_CAP          = 2.75;    // Hard lot cap
input int    MAGIC                = 42101;   // Unique per traded symbol

input group "=== Exit Engine ==="
input double TP_R_MULT            = 1.1;     // Take-profit (× 1R from entry)
input double BE_R_MULT            = 10.0;    // Breakeven trigger (× 1R); >TP_R_MULT = disabled

input group "=== SL Buffer ==="
input int    ATR_LEN              = 14;
input double ATR_MULT             = 0.15;    // SL buffer = H1 ATR × ATR_MULT
input double SL_PIP_FLOOR         = 3.0;     // Minimum SL distance (pips)

input group "=== Consolidation Filter ==="
input bool   USE_CONSOL_FILTER    = false;
input double CONSOL_BW_PERCENTILE = 40.0;
input int    CONSOL_BW_LOOKBACK   = 50;

input group "=== Daily SMA Filter ==="
input bool   USE_D_SMA_FILTER     = true;
input int    D_SMA_LENGTH         = 26;

input group "=== System ==="
input bool   VERBOSE_BAR          = true;
input int    SCAN_LOOKBACK_BARS   = 288;     // 288 = 24 hrs @ M5

input group "=== Optimisation ==="
input double PF_GATE              = 1.3;     // OnTester: min profit factor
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
double g_dSMA = 0.0;

//+------------------------------------------------------------------+
//| BW History (Consolidation Percentile)                            |
//+------------------------------------------------------------------+
double g_h1BwHistory[];
int    g_h1BwCount = 0;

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
//| Trade Management (NEW in M4)                                     |
//+------------------------------------------------------------------+
bool   g_tradeActive    = false;
int    g_tradeDirection = 0;       // Direction of the open trade
double g_entryPrice     = 0.0;     // Actual fill price
double g_slPrice        = 0.0;     // Current SL (moves on BE)
double g_tpPrice        = 0.0;     // Take-profit price (fixed at entry)
double g_rDist          = 0.0;     // 1R in price units |entry - initial SL|
bool   g_beActive       = false;   // true once SL has moved to entry
ulong  g_ticket         = 0;       // Position ticket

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
//| UpdateH1Data                                                     |
//+------------------------------------------------------------------+
void UpdateH1Data()
{
   double buf[1];

   if(CopyBuffer(g_bbHandle, 0, 1, 1, buf) < 1) { Print("ERR UpdateH1Data: BB basis"); return; }
   g_h1Basis = buf[0];
   if(CopyBuffer(g_bbHandle, 1, 1, 1, buf) < 1) { Print("ERR UpdateH1Data: BB upper"); return; }
   g_h1Upper = buf[0];
   if(CopyBuffer(g_bbHandle, 2, 1, 1, buf) < 1) { Print("ERR UpdateH1Data: BB lower"); return; }
   g_h1Lower = buf[0];

   if(CopyBuffer(g_atrHandle, 0, 1, 1, buf) < 1) { Print("ERR UpdateH1Data: ATR"); return; }
   g_h1ATR = buf[0];

   if(CopyBuffer(g_adxHandle, 0, 1, 1, buf) < 1) { Print("ERR UpdateH1Data: ADX"); return; }
   g_h1ADX = buf[0];
   if(CopyBuffer(g_adxHandle, 1, 1, 1, buf) < 1) { Print("ERR UpdateH1Data: +DI"); return; }
   g_h1DIPlus = buf[0];
   if(CopyBuffer(g_adxHandle, 2, 1, 1, buf) < 1) { Print("ERR UpdateH1Data: -DI"); return; }
   g_h1DIMinus = buf[0];

   if(g_h1Basis > 0.0)
   {
      double bw    = (g_h1Upper - g_h1Lower) / g_h1Basis * 100.0;
      int    maxLen = CONSOL_BW_LOOKBACK;
      if(g_h1BwCount < maxLen)
      {
         g_h1BwHistory[g_h1BwCount] = bw;
         g_h1BwCount++;
      }
      else
      {
         for(int i = 0; i < maxLen - 1; i++)
            g_h1BwHistory[i] = g_h1BwHistory[i + 1];
         g_h1BwHistory[maxLen - 1] = bw;
      }
   }
}

//+------------------------------------------------------------------+
//| UpdateD1Data                                                     |
//+------------------------------------------------------------------+
void UpdateD1Data()
{
   double buf[1];
   if(CopyBuffer(g_smaHandle, 0, 1, 1, buf) < 1) { Print("ERR UpdateD1Data: SMA"); return; }
   g_dSMA = buf[0];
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
//| CalcPercentile                                                   |
//+------------------------------------------------------------------+
double CalcPercentile(double value, const double &arr[], int validCount)
{
   if(validCount <= 0) return 50.0;
   int below = 0;
   for(int i = 0; i < validCount; i++)
      if(arr[i] < value) below++;
   return (double)below / (double)validCount * 100.0;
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
   double pointValue = tickValue * (point / tickSize); // value of 1 point per 1 lot

   double slPoints   = slDist / point;

   if(slPoints <= 0.0 || pointValue <= 0.0)
   {
      Print("ERR CalcLots: slPoints=", slPoints, " pointValue=", pointValue);
      return 0.0;
   }

   double rawLots   = RISK_USD / (slPoints * pointValue);
   double lots      = MathFloor(rawLots * 100.0) / 100.0;   // floor to 2dp — never round risk up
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

   // SL beyond sl_anchor by buffer, then pip-floor applied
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
      g_ticket         = g_trade.ResultOrder();  // order ticket = position ID on netting accounts
      g_entryPrice     = g_trade.ResultPrice();  // actual fill price
      g_slPrice        = sl;

      // Recalculate 1R and TP with actual fill (may differ slightly from estimate)
      g_rDist   = MathAbs(g_entryPrice - g_slPrice);
      g_tpPrice = (g_direction == 1) ? g_entryPrice + TP_R_MULT * g_rDist
                                      : g_entryPrice - TP_R_MULT * g_rDist;
      g_beActive = false;

      // Correct TP on broker side if fill differed from estimate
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
   // Only active when BE_R_MULT < TP_R_MULT (i.e., BE triggers before TP).
   // Default BE=10R, TP=1.1R → this block never executes — by design.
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
   // Position is gone if PositionSelectByTicket returns false.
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

      // Reset all trade state — ProcessFSM will see !g_tradeActive and exit LOCKED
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
//| 14 Transitions (unchanged from M3):                              |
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
                bool vd_absorb_long,   bool vd_absorb_short,
                double currBwPct)
{
   //── Gate evaluation ─────────────────────────────────────────────
   bool adxGate   = (g_h1ADX >= ADX_MIN) &&
                    (MathAbs(g_h1DIPlus - g_h1DIMinus) >= DI_GAP_MIN);
   bool longBias  = (g_h1DIPlus  > g_h1DIMinus);
   bool shortBias = (g_h1DIMinus > g_h1DIPlus);

   bool smaOkLong  = !USE_D_SMA_FILTER || (m5Close > g_dSMA);
   bool smaOkShort = !USE_D_SMA_FILTER || (m5Close < g_dSMA);

   bool consolFail = USE_CONSOL_FILTER && (g_h1BwCount > 0) &&
                     (currBwPct > CONSOL_BW_PERCENTILE);

   //=================================================================
   // LOCKED
   //=================================================================
   if(g_state == STATE_LOCKED)
   {
      // CheckPositionStatus() (called before this) clears g_tradeActive when trade closes.
      // When g_tradeActive becomes false, perform LOCKED exit transition.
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

      // Priority 2: Consolidation filter (optional) → IDLE
      if(consolFail)
      {
         PrintFormat("[FSM] %s ARMED→IDLE    | Consolidation filter: BW_pct=%.1f%% > %.1f%%",
                     ts, currBwPct, CONSOL_BW_PERCENTILE);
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

      // No transition: increment wait counter (ARMED has no expiry timer)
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

      // No transition: increment bar counter toward expiry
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

      // Priority 2: Wick through anchor → regression back to ARMED2 (false positive absorption)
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

      // Priority 4: Timer expiry → ARMED (absorption stale)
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
         return true;  // Signal OnTick to call PlaceOrder on bar N+1 open
      }

      // No transition: increment bar counter toward expiry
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
//| Post-scan LOCKED check (M4 addition):                            |
//|   If scan seeds LOCKED but no real position is found on the      |
//|   symbol, the historical trade has already closed — reset IDLE.  |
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
   PrintFormat("ARMED2_EXP=%d  PRIMED_EXP=%d  SMA_FILTER=%s",
               ARMED2_EXPIRY, PRIMED_EXPIRY, USE_D_SMA_FILTER ? "ON" : "OFF");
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

   //─── Pre-copy D1 SMA (10 bars covers any 24-hr scan window) ──────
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
         // In scan, LOCKED holds until scan ends.
         // No real trade to monitor — M4 post-scan check handles reset if needed.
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
      // LOCKED: scan holds state — no trade management in scan replay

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

   //─── M4 post-scan LOCKED check ───────────────────────────────────
   // If scan ends in LOCKED it means a historical signal fired.
   // Check if a real position is open on this symbol.
   // If not (the normal case), the trade has already closed — reset to IDLE.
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
   g_h1BwCount = 0;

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

   string beNote = (BE_R_MULT > TP_R_MULT) ? "DISABLED (TP fires first)" : "ENABLED";

   PrintFormat(
      "╔══════════════════════════════════════════════════════╗\n"
      "║  MF EA — M4 Risk + Execution  (v4.00)               ║\n"
      "║  Symbol : %-10s   PipSize : %.5f            ║\n"
      "║  ADX(%d/%.0f) DI_GAP=%.0f  BB(%d/%.1f) ATR(%d)   ║\n"
      "║  CMO_LEN=%d  PULLBACK=%.0f  RESUME=%.0f             ║\n"
      "║  VD_FLOOR=%.1f  ARMED2_EXP=%d  PRIMED_EXP=%d       ║\n"
      "║  USE_D_SMA=%s  SMA_D1(%d)  SCAN=%d bars (%.0fh)   ║\n"
      "║  RISK=$%.0f  MAX_LOT=%.2f  TP=%.2fR  BE=%s  ║\n"
      "║  ATR_MULT=%.2f  SL_FLOOR=%.1f pips  MAGIC=%d       ║\n"
      "╚══════════════════════════════════════════════════════╝",
      _Symbol, g_pipSize,
      ADX_LEN, ADX_MIN, DI_GAP_MIN, BB_LEN, BB_MULT, ATR_LEN,
      CMO_LEN, CMO_PULLBACK_ABS, CMO_RESUME_ABS,
      VD_FLOOR, ARMED2_EXPIRY, PRIMED_EXPIRY,
      USE_D_SMA_FILTER ? "ON" : "OFF", D_SMA_LENGTH,
      SCAN_LOOKBACK_BARS, SCAN_LOOKBACK_BARS * 5.0 / 60.0,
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
   Print("MF EA — M4 Deinitialised. Reason=", reason);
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
      UpdateH1Data();
      UpdateD1Data();
      g_lastH1Time = iTime(_Symbol, PERIOD_H1, 0);
      g_lastD1Time = iTime(_Symbol, PERIOD_D1, 0);
   }
   g_lastM5Time = curM5Time;

   //=================================================================
   // 3. D1 BAR CLOSE DETECTION
   //=================================================================
   datetime curD1Time = iTime(_Symbol, PERIOD_D1, 0);
   if(curD1Time != g_lastD1Time) { UpdateD1Data(); g_lastD1Time = curD1Time; }

   //=================================================================
   // 4. H1 BAR CLOSE DETECTION
   //=================================================================
   datetime curH1Time = iTime(_Symbol, PERIOD_H1, 0);
   if(curH1Time != g_lastH1Time) { UpdateH1Data(); g_lastH1Time = curH1Time; }

   //=================================================================
   // 5. ONE-SHOT SIGNAL HISTORY + FSM SCAN (live only)
   //=================================================================
   if(!g_scanDone)
   {
      if(!MQLInfoInteger(MQL_TESTER))
      {
         ScanSignalHistory();
         g_scanDone = true;
         return;   // scan already processed bar 1; live continues from next close
      }
      g_scanDone = true;  // Tester: skip scan, FSM starts IDLE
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

   // 6f. Consolidation BW
   double currBw    = 0.0;
   double currBwPct = 50.0;
   if(g_h1Basis > 0.0)
   {
      currBw    = (g_h1Upper - g_h1Lower) / g_h1Basis * 100.0;
      currBwPct = CalcPercentile(currBw, g_h1BwHistory, g_h1BwCount);
   }

   string ts = TimeToString(iTime(_Symbol, PERIOD_M5, 1), TIME_DATE|TIME_MINUTES);

   //=================================================================
   // 7. VERBOSE_BAR DIAGNOSTICS
   //=================================================================
   if(VERBOSE_BAR)
   {
      double m5Volume = (double)iVolume(_Symbol, PERIOD_M5, 1);
      PrintFormat(
         "[MF M4 | %s | %s] "
         "M5: O=%.5f C=%.5f H=%.5f L=%.5f Vol=%.0f | "
         "ADX=%.2f +DI=%.2f -DI=%.2f | "
         "BB_U=%.5f BB_B=%.5f BB_L=%.5f | "
         "ATR_H1=%.5f | D1_SMA=%.5f | "
         "BW=%.2f%% BW_pct=%.1f%% | "
         "CMO=%.2f (prev=%.2f) | VD=%.2f%% [%s] | "
         "State=%s Dir=%s Bar=%d SL=%.5f | "
         "Trade=%s Lots=%.2f",
         TimeToString(TimeCurrent(), TIME_DATE|TIME_MINUTES), _Symbol,
         m5Open, m5Close, m5High, m5Low, m5Volume,
         g_h1ADX, g_h1DIPlus, g_h1DIMinus,
         g_h1Upper, g_h1Basis, g_h1Lower,
         g_h1ATR, g_dSMA,
         currBw, currBwPct,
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
   // 8. M2 SIGNAL EVENT LOG (live)
   //=================================================================
   if(cmo_dip_long)
      PrintFormat("[SIG] CMO DIP  LONG  @ %s | CMO=%.2f crossed under -%.0f (prev=%.2f)",
                  ts, g_currCMO, CMO_PULLBACK_ABS, g_prevCMO);
   if(cmo_dip_short)
      PrintFormat("[SIG] CMO DIP  SHORT @ %s | CMO=%.2f crossed over  +%.0f (prev=%.2f)",
                  ts, g_currCMO, CMO_PULLBACK_ABS, g_prevCMO);
   if(cmo_recover_long)
      PrintFormat("[SIG] CMO RECOV LONG  @ %s | CMO=%.2f crossed over  0 (prev=%.2f)",
                  ts, g_currCMO, g_prevCMO);
   if(cmo_recover_short)
      PrintFormat("[SIG] CMO RECOV SHORT @ %s | CMO=%.2f crossed under 0 (prev=%.2f)",
                  ts, g_currCMO, g_prevCMO);
   if(cmo_resume_long)
      PrintFormat("[SIG] CMO RESM LONG  @ %s | CMO=%.2f crossed over  +%.0f (prev=%.2f)",
                  ts, g_currCMO, CMO_RESUME_ABS, g_prevCMO);
   if(cmo_resume_short)
      PrintFormat("[SIG] CMO RESM SHORT @ %s | CMO=%.2f crossed under -%.0f (prev=%.2f)",
                  ts, g_currCMO, CMO_RESUME_ABS, g_prevCMO);
   if(vd_absorb_long)
      PrintFormat("[SIG] VD ABSORB LONG  @ %s | M5 bullish, VD=%.2f%% (net selling absorbed)",
                  ts, g_currVD);
   if(vd_absorb_short)
      PrintFormat("[SIG] VD ABSORB SHORT @ %s | M5 bearish, VD=%.2f%% (net buying absorbed)",
                  ts, g_currVD);

   //=================================================================
   // 9. TRADE MANAGEMENT — BE + exit check BEFORE FSM
   //    If a trade just closed, CheckPositionStatus sets g_tradeActive=false
   //    so ProcessFSM sees the cleared flag and fires LOCKED→ARMED/IDLE.
   //=================================================================
   if(g_state == STATE_LOCKED)
      CheckPositionStatus(ts, m5High, m5Low);

   //=================================================================
   // 10. FSM UPDATE
   //=================================================================
   bool entryFired = ProcessFSM(ts,
                                 m5High, m5Low, m5Open, m5Close,
                                 cmo_dip_long,    cmo_dip_short,
                                 cmo_recover_long, cmo_recover_short,
                                 cmo_resume_long,  cmo_resume_short,
                                 vd_absorb_long,  vd_absorb_short,
                                 currBwPct);

   //=================================================================
   // 11. PLACE ORDER (bar N+1 open)
   //    entryFired=true means PRIMED→LOCKED just fired on bar N.
   //    We are now at the first tick of bar N+1 — fill = current Ask/Bid.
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
//| (penalises thin or unprofitable samples).                        |
//| Otherwise returns WinRate × ProfitFactor (smooth gradient).     |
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
