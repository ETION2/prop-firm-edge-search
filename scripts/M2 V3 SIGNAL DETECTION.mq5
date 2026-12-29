//+------------------------------------------------------------------+
//|                                                  MF_Module2.mq5  |
//|               Momentum Following EA — M2: Signal Detection       |
//|    V2.20: fixed MQLInfoInteger tester check, CopyRates VD,       |
//|    pre-copy allCloses + running prevCMO scan (MR+ME pattern).    |
//+------------------------------------------------------------------+
#property copyright "ETION2"
#property link      ""
#property version   "2.20"
#property strict

#include <Trade\Trade.mqh>

//+------------------------------------------------------------------+
//| FSM State Constants                                              |
//+------------------------------------------------------------------+
#define STATE_IDLE    0
#define STATE_ARMED   1
#define STATE_ARMED2  2
#define STATE_PRIMED  3
#define STATE_LOCKED  4

//+------------------------------------------------------------------+
//| Inputs                                                           |
//+------------------------------------------------------------------+

input group "=== Bollinger Bands (Consolidation Filter) ==="
input int    BB_LEN              = 20;
input double BB_MULT             = 2.0;

input group "=== ADX / DI Gate ==="
input int    ADX_LEN             = 14;
input double ADX_MIN             = 20.0;
input double DI_GAP_MIN          = 5.0;

input group "=== CMO Settings ==="
input int    CMO_LEN             = 6;
input double CMO_PULLBACK_ABS    = 30.0;
input double CMO_RESUME_ABS      = 30.0;

input group "=== VD / Absorption ==="
input double VD_FLOOR            = 15.0;

input group "=== State Timers ==="
input int    ARMED2_EXPIRY       = 10;
input int    PRIMED_EXPIRY       = 8;

input group "=== Risk & Sizing ==="
input double RISK_USD            = 100.0;

input group "=== Exit Engine ==="
input double TP_R_MULT           = 1.1;
input double BE_R_MULT           = 10.0;

input group "=== SL Buffer ==="
input int    ATR_LEN             = 14;
input double ATR_MULT            = 0.15;
input double SL_PIP_FLOOR        = 3.0;

input group "=== Consolidation Filter ==="
input bool   USE_CONSOL_FILTER    = false;
input double CONSOL_BW_PERCENTILE = 40.0;
input int    CONSOL_BW_LOOKBACK   = 50;

input group "=== Daily SMA Filter ==="
input bool   USE_D_SMA_FILTER    = true;
input int    D_SMA_LENGTH        = 26;

input group "=== System ==="
input bool   VERBOSE_BAR         = true;
input int    SCAN_LOOKBACK_BARS  = 576;   // Bars to scan on startup (576 = 48 hrs @ M5)

input group "=== Optimisation ==="
input double PF_GATE             = 1.3;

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
//| BW History                                                       |
//+------------------------------------------------------------------+
double g_h1BwHistory[];
int    g_h1BwCount = 0;

//+------------------------------------------------------------------+
//| M2: Signal Cached Values                                         |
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
//| FSM State (declared here; logic in M3)                           |
//+------------------------------------------------------------------+
int    g_state     = STATE_IDLE;
int    g_direction = 0;
double g_slAnchor  = 0.0;
int    g_barCount  = 0;
ulong  g_ticket    = 0;

//+------------------------------------------------------------------+
//| Misc                                                             |
//+------------------------------------------------------------------+
CTrade g_trade;
bool   g_scanDone = false;
double g_pipSize  = 0.0;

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
      double bw = (g_h1Upper - g_h1Lower) / g_h1Basis * 100.0;
      int maxLen = CONSOL_BW_LOOKBACK;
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
//| Computes CMO at bar position 'barPos' (1 = last confirmed bar).  |
//| Also sets outPrevCMO = CMO at barPos+1 for crossover detection.  |
//|                                                                  |
//| Formula per bar: sum up-moves and down-moves over CMO_LEN diffs. |
//|   CMO = 100 × (sum_up − sum_down) / (sum_up + sum_down)         |
//|                                                                  |
//| Single CopyClose fetches CMO_LEN+2 bars starting at barPos so    |
//| both current and previous CMO come from one call.               |
//|                                                                  |
//| Used for LIVE bar only. Scan uses inline CMO (pre-copied array). |
//+------------------------------------------------------------------+
double CalcCMO(int barPos, double &outPrevCMO)
{
   int needed = CMO_LEN + 2;
   double closes[];
   ArraySetAsSeries(closes, true);

   if(CopyClose(_Symbol, PERIOD_M5, barPos, needed, closes) < needed)
   {
      Print("ERR CalcCMO: need ", needed, " M5 bars from pos ", barPos);
      outPrevCMO = 0.0;
      return 0.0;
   }

   // Current CMO (at barPos): differences closes[0..CMO_LEN-1] → closes[1..CMO_LEN]
   double sup_c = 0.0, sdn_c = 0.0;
   for(int i = 0; i < CMO_LEN; i++)
   {
      double d = closes[i] - closes[i + 1];  // newer minus older
      if(d > 0.0) sup_c += d; else sdn_c += -d;
   }
   double cmo_curr = (sup_c + sdn_c > 0.0) ? 100.0 * (sup_c - sdn_c) / (sup_c + sdn_c) : 0.0;

   // Previous CMO (at barPos+1): differences closes[1..CMO_LEN] → closes[2..CMO_LEN+1]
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
//| Computes Volume Delta for the M5 bar bounded by                  |
//|   [m5OpenTime .. m5NextOpenTime).                                 |
//|                                                                  |
//| Method (matching MR+ME V1.1):                                    |
//|   Uses CopyRates on PERIOD_M1 with a datetime range so that the  |
//|   correct sub-bars are fetched for ANY bar (live or historical).  |
//|                                                                  |
//|   m1RangeEnd = m5NextOpenTime − 60 seconds (last M1 sub-bar).    |
//|                                                                  |
//|   For each M1 sub-bar:                                           |
//|     Bullish (close > open)  → +tick_volume                       |
//|     Bearish (close < open)  → −tick_volume                       |
//|     Doji   (close == open)  →  0                                 |
//|   VD = Σ signed_volume / Σ total_volume × 100                   |
//|                                                                  |
//| VD > 0 = net buying.   VD < 0 = net selling.                     |
//|                                                                  |
//| Absorption semantics (evaluated OUTSIDE this function):          |
//|   LONG  absorption: M5 bullish AND VD < −VD_FLOOR               |
//|     (sellers had more M1 volume but buyers won the M5 bar)       |
//|   SHORT absorption: M5 bearish AND VD >  +VD_FLOOR              |
//|     (buyers had more M1 volume but sellers won the M5 bar)       |
//|                                                                  |
//| LIVE call:   CalcVD(iTime(_Symbol,PERIOD_M5,1), curM5Time)       |
//| SCAN call:   CalcVD(iTime(_Symbol,PERIOD_M5,i+1), iTime(_Symbol,PERIOD_M5,i))
//+------------------------------------------------------------------+
double CalcVD(datetime m5OpenTime, datetime m5NextOpenTime)
{
   // Last M1 sub-bar ends one minute before the next M5 opens
   datetime m1RangeEnd = m5NextOpenTime - 60;

   MqlRates m1Rates[];
   int m1Count = CopyRates(_Symbol, PERIOD_M1, m5OpenTime, m1RangeEnd, m1Rates);
   if(m1Count <= 0)
   {
      Print("ERR CalcVD: CopyRates returned ", m1Count,
            " for M5 bar at ", TimeToString(m5OpenTime));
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
//| Returns % of arr[0..validCount-1] values that are below 'value'. |
//| Low result = tight market relative to history.                   |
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
//| ScanSignalHistory                                                |
//| One-shot startup scan over the last SCAN_LOOKBACK_BARS M5 bars.  |
//| Prints [HIST] lines for every CMO crossover or VD absorption     |
//| signal found — one line per event, not per bar.                  |
//|                                                                  |
//| CMO approach (matching MR+ME):                                   |
//|   Pre-copies all closes in one CopyClose call.                   |
//|   Computes CMO inline in the loop (no per-bar CopyClose).        |
//|   Maintains a running prevCMO state variable.                    |
//|   prevCMOValid flag suppresses crossover checks on first bar     |
//|   (no prior CMO to compare against).                             |
//|                                                                  |
//| VD approach (matching MR+ME):                                    |
//|   CalcVD called per bar with datetime range (correct for history).|
//|                                                                  |
//| Never runs in tester (MQLInfoInteger(MQL_TESTER) guard).         |
//+------------------------------------------------------------------+
void ScanSignalHistory()
{
   int lookback = MathMin(SCAN_LOOKBACK_BARS, iBars(_Symbol, PERIOD_M5) - CMO_LEN - 3);
   if(lookback < 2)
   {
      Print("ScanSignalHistory: insufficient M5 history (need CMO_LEN+3 bars minimum)");
      return;
   }

   PrintFormat("╔══════════════════════════════════════════════════════╗");
   PrintFormat("║  SIGNAL HISTORY SCAN — last %d M5 bars (%.1f hrs)   ",
               lookback, lookback * 5.0 / 60.0);
   PrintFormat("╚══════════════════════════════════════════════════════╝");

   //-------------------------------------------------------------------
   // Pre-copy all closes in a single call.
   //
   // With ArraySetAsSeries(true):
   //   allCloses[0]          = close of bar at MT5 position 1 (newest)
   //   allCloses[k]          = close of bar at MT5 position k+1
   //   allCloses[lookback-1] = close of bar at MT5 position lookback (oldest scan bar)
   //
   // Need closes up to index (lookback-1) + CMO_LEN = lookback + CMO_LEN - 1,
   // so allocate lookback + CMO_LEN + 1 for safety (1 extra historical close).
   //-------------------------------------------------------------------
   int closeCount = lookback + CMO_LEN + 1;
   double allCloses[];
   ArraySetAsSeries(allCloses, true);

   if(CopyClose(_Symbol, PERIOD_M5, 1, closeCount, allCloses) < closeCount)
   {
      Print("ScanSignalHistory: CopyClose failed, requested ", closeCount, " bars");
      return;
   }

   //-------------------------------------------------------------------
   // Scan from oldest bar to newest: i = lookback-1 down to i = 0
   //
   //   Bar position in MT5: i + 1   (position 1 = most recent confirmed)
   //   allCloses[i]  = close at MT5 position i+1
   //
   //   CMO at bar i uses allCloses[i+j] − allCloses[i+j+1] for j=0..CMO_LEN-1
   //     = close(pos i+j+1) − close(pos i+j+2)  [newer minus older → up if positive]
   //
   //   VD: CalcVD(open of bar i+1, open of bar i)
   //     = CalcVD(iTime(PERIOD_M5, i+1), iTime(PERIOD_M5, i))
   //-------------------------------------------------------------------
   double prevCMO      = 0.0;
   bool   prevCMOValid = false;
   int    sigCount     = 0;

   for(int i = lookback - 1; i >= 0; i--)
   {
      // ── CMO inline calculation ─────────────────────────────────────
      double sumUp = 0.0, sumDown = 0.0;
      for(int j = 0; j < CMO_LEN; j++)
      {
         double chg = allCloses[i + j] - allCloses[i + j + 1];
         if(chg > 0.0) sumUp   += chg;
         else          sumDown  += -chg;
      }
      double cmo = (sumUp + sumDown > 0.0)
                   ? 100.0 * (sumUp - sumDown) / (sumUp + sumDown)
                   : 0.0;

      // ── Bar metadata ───────────────────────────────────────────────
      datetime m5BarTime     = iTime(_Symbol, PERIOD_M5, i + 1);
      datetime m5NextBarTime = iTime(_Symbol, PERIOD_M5, i);    // open of next bar = close boundary
      string   ts            = TimeToString(m5BarTime, TIME_DATE|TIME_MINUTES);

      // ── M5 bar direction ───────────────────────────────────────────
      double m5O = iOpen (_Symbol, PERIOD_M5, i + 1);
      double m5C = iClose(_Symbol, PERIOD_M5, i + 1);
      bool   m5Bull = (m5C > m5O);
      bool   m5Bear = (m5C < m5O);

      // ── VD for this bar (datetime range, correct for any position) ─
      double vd = CalcVD(m5BarTime, m5NextBarTime);

      // ── CMO crossover signals (only when prevCMO is valid) ─────────
      if(prevCMOValid)
      {
         // ARMED → ARMED2: CMO dips into pullback zone
         if((prevCMO >= -CMO_PULLBACK_ABS) && (cmo < -CMO_PULLBACK_ABS))
         {
            PrintFormat("[HIST] CMO DIP  LONG  @ %s | CMO=%.2f crossed under -%.0f (prev=%.2f)",
                        ts, cmo, CMO_PULLBACK_ABS, prevCMO);
            sigCount++;
         }
         if((prevCMO <= +CMO_PULLBACK_ABS) && (cmo > +CMO_PULLBACK_ABS))
         {
            PrintFormat("[HIST] CMO DIP  SHORT @ %s | CMO=%.2f crossed over  +%.0f (prev=%.2f)",
                        ts, cmo, CMO_PULLBACK_ABS, prevCMO);
            sigCount++;
         }

         // ARMED2 → ARMED abort: CMO recovers through zero
         if((prevCMO <= 0.0) && (cmo > 0.0))
         {
            PrintFormat("[HIST] CMO RECOV LONG  @ %s | CMO=%.2f crossed over  0 (prev=%.2f)",
                        ts, cmo, prevCMO);
            sigCount++;
         }
         if((prevCMO >= 0.0) && (cmo < 0.0))
         {
            PrintFormat("[HIST] CMO RECOV SHORT @ %s | CMO=%.2f crossed under 0 (prev=%.2f)",
                        ts, cmo, prevCMO);
            sigCount++;
         }

         // PRIMED → LOCKED: CMO resumes past resume threshold
         if((prevCMO <= +CMO_RESUME_ABS) && (cmo > +CMO_RESUME_ABS))
         {
            PrintFormat("[HIST] CMO RESM LONG  @ %s | CMO=%.2f crossed over  +%.0f (prev=%.2f)",
                        ts, cmo, CMO_RESUME_ABS, prevCMO);
            sigCount++;
         }
         if((prevCMO >= -CMO_RESUME_ABS) && (cmo < -CMO_RESUME_ABS))
         {
            PrintFormat("[HIST] CMO RESM SHORT @ %s | CMO=%.2f crossed under -%.0f (prev=%.2f)",
                        ts, cmo, CMO_RESUME_ABS, prevCMO);
            sigCount++;
         }
      }

      // ── VD Absorption signals ──────────────────────────────────────
      // LONG:  M5 bullish + net selling M1 delta → sellers absorbed
      if(m5Bull && (vd < -VD_FLOOR))
      {
         PrintFormat("[HIST] VD ABSORB LONG  @ %s | M5 bullish, VD=%.2f%% (net selling absorbed)",
                     ts, vd);
         sigCount++;
      }
      // SHORT: M5 bearish + net buying M1 delta → buyers absorbed
      if(m5Bear && (vd > +VD_FLOOR))
      {
         PrintFormat("[HIST] VD ABSORB SHORT @ %s | M5 bearish, VD=%.2f%% (net buying absorbed)",
                     ts, vd);
         sigCount++;
      }

      // ── Advance running prevCMO state ──────────────────────────────
      prevCMO      = cmo;
      prevCMOValid = true;
   }

   PrintFormat("═══ SCAN COMPLETE: %d signals in last %d bars (%.1f hrs) ═══",
               sigCount, lookback, lookback * 5.0 / 60.0);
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

   g_trade.SetDeviationInPoints(10);
   g_trade.SetTypeFilling(ORDER_FILLING_RETURN);

   g_lastM5Time = 0;
   g_lastH1Time = 0;
   g_lastD1Time = 0;

   g_state     = STATE_IDLE;
   g_direction = 0;
   g_slAnchor  = 0.0;
   g_barCount  = 0;
   g_ticket    = 0;
   g_scanDone  = false;

   g_currCMO = 0.0;
   g_prevCMO = 0.0;
   g_currVD  = 0.0;

   PrintFormat(
      "╔══════════════════════════════════════════════════════╗\n"
      "║  MF EA — M2 Signal Detection Initialised  (v2.20)   ║\n"
      "║  Symbol : %-10s   PipSize : %.5f            ║\n"
      "║  ADX(%d) BB(%d/%.1f) ATR(%d) SMA_D1(%d)          ║\n"
      "║  CMO_LEN=%d  PULLBACK=%.0f  RESUME=%.0f             ║\n"
      "║  VD_FLOOR=%.1f  ARMED2_EXP=%d  PRIMED_EXP=%d       ║\n"
      "║  USE_D_SMA=%s  USE_CONSOL=%s  SCAN=%d bars          ║\n"
      "╚══════════════════════════════════════════════════════╝",
      _Symbol, g_pipSize,
      ADX_LEN, BB_LEN, BB_MULT, ATR_LEN, D_SMA_LENGTH,
      CMO_LEN, CMO_PULLBACK_ABS, CMO_RESUME_ABS,
      VD_FLOOR, ARMED2_EXPIRY, PRIMED_EXPIRY,
      USE_D_SMA_FILTER ? "ON" : "OFF",
      USE_CONSOL_FILTER ? "ON" : "OFF",
      SCAN_LOOKBACK_BARS
   );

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

   Print("MF EA — M2 Deinitialised. Reason=", reason);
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
   //    On the very first M5 bar seen after attach, immediately fetch
   //    H1 and D1 data so diagnostics are populated from bar 1.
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
   if(curD1Time != g_lastD1Time)
   {
      UpdateD1Data();
      g_lastD1Time = curD1Time;
   }

   //=================================================================
   // 4. H1 BAR CLOSE DETECTION
   //=================================================================
   datetime curH1Time = iTime(_Symbol, PERIOD_H1, 0);
   if(curH1Time != g_lastH1Time)
   {
      UpdateH1Data();
      g_lastH1Time = curH1Time;
   }

   //=================================================================
   // 5. ONE-SHOT SIGNAL HISTORY SCAN (live only, first M5 bar)
   //    FIX v2.20: MQL_TESTER is an integer constant (value=8), NOT
   //    a bool.  !MQL_TESTER = !8 = false — scan never fired in v2.10.
   //    Correct check: !MQLInfoInteger(MQL_TESTER)
   //=================================================================
   if(!g_scanDone && !MQLInfoInteger(MQL_TESTER))
   {
      ScanSignalHistory();
      g_scanDone = true;
   }

   //=================================================================
   // 6. M2: SIGNAL DETECTION (live, every M5 bar)
   //=================================================================

   // ── 6a. CMO ──────────────────────────────────────────────────────
   g_currCMO = CalcCMO(1, g_prevCMO);

   // ── 6b. VD ───────────────────────────────────────────────────────
   // FIX v2.20: Pass both m5OpenTime (bar 1) and m5NextOpenTime
   // (curM5Time = current bar 0 open) so CalcVD can use the correct
   // CopyRates datetime range.
   g_currVD = CalcVD(iTime(_Symbol, PERIOD_M5, 1), curM5Time);

   // ── 6c. M5 bar direction ─────────────────────────────────────────
   double m5Open  = iOpen (_Symbol, PERIOD_M5, 1);
   double m5Close = iClose(_Symbol, PERIOD_M5, 1);
   bool   m5Bull  = (m5Close > m5Open);
   bool   m5Bear  = (m5Close < m5Open);

   // ── 6d. CMO Crossover Booleans ───────────────────────────────────
   // crossunder(A, B): prev_A >= B && curr_A <  B
   // crossover (A, B): prev_A <= B && curr_A >  B

   bool cmo_dip_long    = (g_prevCMO >= -CMO_PULLBACK_ABS) && (g_currCMO  < -CMO_PULLBACK_ABS);
   bool cmo_dip_short   = (g_prevCMO <= +CMO_PULLBACK_ABS) && (g_currCMO  > +CMO_PULLBACK_ABS);

   bool cmo_recover_long  = (g_prevCMO <= 0.0) && (g_currCMO > 0.0);
   bool cmo_recover_short = (g_prevCMO >= 0.0) && (g_currCMO < 0.0);

   bool cmo_resume_long   = (g_prevCMO <= +CMO_RESUME_ABS) && (g_currCMO  > +CMO_RESUME_ABS);
   bool cmo_resume_short  = (g_prevCMO >= -CMO_RESUME_ABS) && (g_currCMO  < -CMO_RESUME_ABS);

   // ── 6e. VD Absorption Booleans ───────────────────────────────────
   // LONG  absorption: M5 bullish AND net selling M1 delta
   //   Sellers had more M1 volume but buyers won the M5 bar.
   bool vd_absorb_long  = m5Bull && (g_currVD < -VD_FLOOR);

   // SHORT absorption: M5 bearish AND net buying M1 delta
   //   Buyers had more M1 volume but sellers won the M5 bar.
   bool vd_absorb_short = m5Bear && (g_currVD > +VD_FLOOR);

   // ── 6f. Consolidation BW ─────────────────────────────────────────
   double currBw    = 0.0;
   double currBwPct = 50.0;
   if(g_h1Basis > 0.0)
   {
      currBw    = (g_h1Upper - g_h1Lower) / g_h1Basis * 100.0;
      currBwPct = CalcPercentile(currBw, g_h1BwHistory, g_h1BwCount);
   }
   bool consol_ok = !USE_CONSOL_FILTER || (g_h1BwCount > 0 && currBwPct <= CONSOL_BW_PERCENTILE);

   //=================================================================
   // 7. VERBOSE_BAR DIAGNOSTICS
   //=================================================================
   if(VERBOSE_BAR)
   {
      double m5High   = iHigh  (_Symbol, PERIOD_M5, 1);
      double m5Low    = iLow   (_Symbol, PERIOD_M5, 1);
      double m5Volume = (double)iVolume(_Symbol, PERIOD_M5, 1);

      PrintFormat(
         "[MF M2 | %s | %s] "
         "M5: O=%.5f C=%.5f H=%.5f L=%.5f Vol=%.0f | "
         "ADX=%.2f +DI=%.2f -DI=%.2f | "
         "BB_U=%.5f BB_B=%.5f BB_L=%.5f | "
         "ATR_H1=%.5f | D1_SMA=%.5f | "
         "BW=%.2f%% BW_pct=%.1f%% (Hist:%d) | "
         "CMO=%.2f (prev=%.2f) | VD=%.2f%% [%s]",
         TimeToString(TimeCurrent(), TIME_DATE|TIME_MINUTES),
         _Symbol,
         m5Open, m5Close, m5High, m5Low, m5Volume,
         g_h1ADX, g_h1DIPlus, g_h1DIMinus,
         g_h1Upper, g_h1Basis, g_h1Lower,
         g_h1ATR, g_dSMA,
         currBw, currBwPct, g_h1BwCount,
         g_currCMO, g_prevCMO,
         g_currVD,
         m5Bull ? "BULL" : (m5Bear ? "BEAR" : "DOJI")
      );
   }

   //=================================================================
   // 8. SIGNAL EVENT LOG (live)
   //=================================================================
   string ts = TimeToString(iTime(_Symbol, PERIOD_M5, 1), TIME_DATE|TIME_MINUTES);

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
   // 9. (M3 PLACEHOLDER) FSM Update
   //=================================================================
   // M3 will call ProcessFSM() here, passing the signal booleans.
}

//+------------------------------------------------------------------+
//| OnTester                                                         |
//+------------------------------------------------------------------+
double OnTester()
{
   return 0.0;  // Implemented fully in M4
}
//+------------------------------------------------------------------+