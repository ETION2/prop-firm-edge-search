//+------------------------------------------------------------------+
//|                                                  MF_Module3.mq5  |
//|            Momentum Following EA — M3: FSM State Machine         |
//|    V3.00: 5-state FSM (ProcessFSM), ScanSignalHistory 24-hr      |
//|    replay seeding live state, CheckPositionStatus stub (M4).     |
//+------------------------------------------------------------------+
#property copyright "ETION2"
#property link      ""
#property version   "3.00"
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
input double CMO_PULLBACK_ABS     = 30.0;   // CMO dip threshold (ARMED→ARMED2)
input double CMO_RESUME_ABS       = 30.0;   // CMO resume threshold (PRIMED→LOCKED)

input group "=== VD / Absorption ==="
input double VD_FLOOR             = 15.0;

input group "=== State Timers ==="
input int    ARMED2_EXPIRY        = 10;     // ARMED2 max bars before abort
input int    PRIMED_EXPIRY        = 8;      // PRIMED max bars before abort

input group "=== Risk & Sizing ==="
input double RISK_USD             = 100.0;

input group "=== Exit Engine ==="
input double TP_R_MULT            = 1.1;
input double BE_R_MULT            = 10.0;

input group "=== SL Buffer ==="
input int    ATR_LEN              = 14;
input double ATR_MULT             = 0.15;
input double SL_PIP_FLOOR         = 3.0;

input group "=== Consolidation Filter ==="
input bool   USE_CONSOL_FILTER    = false;
input double CONSOL_BW_PERCENTILE = 40.0;
input int    CONSOL_BW_LOOKBACK   = 50;

input group "=== Daily SMA Filter ==="
input bool   USE_D_SMA_FILTER     = true;
input int    D_SMA_LENGTH         = 26;

input group "=== System ==="
input bool   VERBOSE_BAR          = true;
input int    SCAN_LOOKBACK_BARS   = 288;    // 288 = 24 hrs @ M5

input group "=== Optimisation ==="
input double PF_GATE              = 1.3;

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
//| FSM State (live)                                                 |
//+------------------------------------------------------------------+
int    g_state     = STATE_IDLE;
int    g_direction = 0;      //  1 = LONG,  -1 = SHORT
double g_slAnchor  = 0.0;    // Pullback extreme used as SL reference
int    g_barCount  = 0;      // Bar counter for ARMED2/PRIMED expiry timers
ulong  g_ticket    = 0;      // Open trade ticket (M4)

//+------------------------------------------------------------------+
//| Misc                                                             |
//+------------------------------------------------------------------+
CTrade g_trade;
bool   g_scanDone = false;
double g_pipSize  = 0.0;

//+------------------------------------------------------------------+
//| StateName — readable label for print output                      |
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
//| CMO = 100 × (sumUp − sumDown) / (sumUp + sumDown)               |
//| Used for LIVE bar. Scan computes CMO inline from pre-copied array.|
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
//| CopyRates datetime range — works for live and historical bars.   |
//| VD > 0 = net buying.  VD < 0 = net selling.                      |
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
//| CheckPositionStatus                                              |
//| M4 STUB — returns false (position never closes in M3).           |
//| M4 will query MT5 position for g_ticket and return true when     |
//| the position is fully closed (TP/SL/manual), then seed exit data.|
//+------------------------------------------------------------------+
bool CheckPositionStatus()
{
   return false;   // M4 implements position query here
}

//+------------------------------------------------------------------+
//| ProcessFSM                                                       |
//|                                                                  |
//| Runs one closed M5 bar through the 5-state machine.             |
//| Called from OnTick AFTER M2 signal detection (sections 6a–6f).  |
//| Reads live globals (g_h1ADX, g_dSMA, g_currCMO, etc.) directly. |
//|                                                                  |
//| 14 Transitions:                                                  |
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
//|  LOCKED → ARMED   : position closes, trend still valid (M4)     |
//|  LOCKED → IDLE    : position closes, no trend (M4)              |
//+------------------------------------------------------------------+
void ProcessFSM(string ts,
                double m5High, double m5Low, double m5Open, double m5Close,
                bool cmo_dip_long,     bool cmo_dip_short,
                bool cmo_recover_long, bool cmo_recover_short,
                bool cmo_resume_long,  bool cmo_resume_short,
                bool vd_absorb_long,   bool vd_absorb_short,
                double currBwPct)
{
   //── Gate evaluation ─────────────────────────────────────────────────
   bool adxGate   = (g_h1ADX >= ADX_MIN) &&
                    (MathAbs(g_h1DIPlus - g_h1DIMinus) >= DI_GAP_MIN);
   bool longBias  = (g_h1DIPlus  > g_h1DIMinus);
   bool shortBias = (g_h1DIMinus > g_h1DIPlus);

   bool smaOkLong  = !USE_D_SMA_FILTER || (m5Close > g_dSMA);
   bool smaOkShort = !USE_D_SMA_FILTER || (m5Close < g_dSMA);

   // Consolidation filter: only relevant in ARMED (causes ARMED→IDLE).
   // Default OFF. Scan replay skips this — it requires BW history replay.
   bool consolFail = USE_CONSOL_FILTER && (g_h1BwCount > 0) &&
                     (currBwPct > CONSOL_BW_PERCENTILE);

   //=================================================================
   // LOCKED
   //=================================================================
   if(g_state == STATE_LOCKED)
   {
      if(CheckPositionStatus())  // M4 stub: always false for now
      {
         // Position has closed — re-arm or reset based on current trend
         if(adxGate && longBias  && smaOkLong)
         {
            g_state = STATE_ARMED; g_direction = 1;
            g_slAnchor = m5Low; g_barCount = 0;
            PrintFormat("[FSM] %s LOCKED→ARMED  | LONG  re-arm after close ADX=%.2f", ts, g_h1ADX);
         }
         else if(adxGate && shortBias && smaOkShort)
         {
            g_state = STATE_ARMED; g_direction = -1;
            g_slAnchor = m5High; g_barCount = 0;
            PrintFormat("[FSM] %s LOCKED→ARMED  | SHORT re-arm after close ADX=%.2f", ts, g_h1ADX);
         }
         else
         {
            g_state = STATE_IDLE; g_direction = 0;
            g_slAnchor = 0.0; g_barCount = 0; g_ticket = 0;
            PrintFormat("[FSM] %s LOCKED→IDLE   | Trade closed, no qualifying trend", ts);
         }
      }
      return;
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
      return;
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
         return;
      }

      // Priority 2: Consolidation filter (optional) → IDLE
      if(consolFail)
      {
         PrintFormat("[FSM] %s ARMED→IDLE    | Consolidation filter: BW_pct=%.1f%% > %.1f%%",
                     ts, currBwPct, CONSOL_BW_PERCENTILE);
         g_state = STATE_IDLE; g_direction = 0; g_slAnchor = 0.0; g_barCount = 0;
         return;
      }

      // Priority 3: DI flip → re-arm in new direction (self-transition)
      if(g_direction == 1 && shortBias)
      {
         g_direction = -1; g_slAnchor = m5High; g_barCount = 0;
         PrintFormat("[FSM] %s ARMED→ARMED   | DI flip → re-arm SHORT SL_anch=%.5f",
                     ts, g_slAnchor);
         return;
      }
      if(g_direction == -1 && longBias)
      {
         g_direction = 1; g_slAnchor = m5Low; g_barCount = 0;
         PrintFormat("[FSM] %s ARMED→ARMED   | DI flip → re-arm LONG  SL_anch=%.5f",
                     ts, g_slAnchor);
         return;
      }

      // Priority 4: CMO dip in direction → ARMED2
      if(g_direction == 1 && cmo_dip_long)
      {
         g_slAnchor = m5Low; g_barCount = 0; g_state = STATE_ARMED2;
         PrintFormat("[FSM] %s ARMED→ARMED2  | CMO dip LONG  CMO=%.2f SL_anch=%.5f",
                     ts, g_currCMO, g_slAnchor);
         return;
      }
      if(g_direction == -1 && cmo_dip_short)
      {
         g_slAnchor = m5High; g_barCount = 0; g_state = STATE_ARMED2;
         PrintFormat("[FSM] %s ARMED→ARMED2  | CMO dip SHORT CMO=%.2f SL_anch=%.5f",
                     ts, g_currCMO, g_slAnchor);
         return;
      }

      // No transition: increment wait counter (ARMED has no expiry timer)
      g_barCount++;
      return;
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
         return;
      }

      // Priority 2: DI flip → re-arm in new direction, back to ARMED
      if(g_direction == 1 && shortBias)
      {
         g_direction = -1; g_slAnchor = m5High;
         g_barCount = 0; g_state = STATE_ARMED;
         PrintFormat("[FSM] %s ARMED2→ARMED  | DI flip → re-arm SHORT SL_anch=%.5f", ts, g_slAnchor);
         return;
      }
      if(g_direction == -1 && longBias)
      {
         g_direction = 1; g_slAnchor = m5Low;
         g_barCount = 0; g_state = STATE_ARMED;
         PrintFormat("[FSM] %s ARMED2→ARMED  | DI flip → re-arm LONG  SL_anch=%.5f", ts, g_slAnchor);
         return;
      }

      // Priority 3: CMO recovers back through 0 → pullback ended without absorption → ARMED
      if(g_direction == 1 && cmo_recover_long)
      {
         g_barCount = 0; g_state = STATE_ARMED;
         PrintFormat("[FSM] %s ARMED2→ARMED  | CMO recovered > 0 (no absorption), bar=%d", ts, g_barCount);
         return;
      }
      if(g_direction == -1 && cmo_recover_short)
      {
         g_barCount = 0; g_state = STATE_ARMED;
         PrintFormat("[FSM] %s ARMED2→ARMED  | CMO recovered < 0 (no absorption), bar=%d", ts, g_barCount);
         return;
      }

      // Priority 4: Timer expiry → ARMED
      if(g_barCount >= ARMED2_EXPIRY)
      {
         PrintFormat("[FSM] %s ARMED2→ARMED  | Timer expired (%d/%d bars)",
                     ts, g_barCount, ARMED2_EXPIRY);
         g_barCount = 0; g_state = STATE_ARMED;
         return;
      }

      // Priority 5: New pullback extreme → ARMED2 self-transition (anchor update + timer reset)
      bool newExtreme = (g_direction ==  1 && m5Low  < g_slAnchor) ||
                        (g_direction == -1 && m5High > g_slAnchor);
      if(newExtreme)
      {
         double newAnch = (g_direction == 1) ? m5Low : m5High;
         PrintFormat("[FSM] %s ARMED2→ARMED2 | New extreme: SL_anch %.5f→%.5f timer reset",
                     ts, g_slAnchor, newAnch);
         g_slAnchor = newAnch;
         g_barCount = 0;   // timer resets on new pullback extreme
         return;
      }

      // Priority 6: VD absorption → PRIMED
      if(g_direction == 1 && vd_absorb_long)
      {
         g_barCount = 0; g_state = STATE_PRIMED;
         PrintFormat("[FSM] %s ARMED2→PRIMED | VD absorb LONG  VD=%.2f%% SL_anch=%.5f",
                     ts, g_currVD, g_slAnchor);
         return;
      }
      if(g_direction == -1 && vd_absorb_short)
      {
         g_barCount = 0; g_state = STATE_PRIMED;
         PrintFormat("[FSM] %s ARMED2→PRIMED | VD absorb SHORT VD=%.2f%% SL_anch=%.5f",
                     ts, g_currVD, g_slAnchor);
         return;
      }

      // No transition: increment bar counter toward expiry
      g_barCount++;
      return;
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
         return;
      }

      // Priority 2: Wick through anchor → regression back to ARMED2 (false positive absorption)
      // Uses wick (m5Low/m5High) not close — any penetration of the anchor invalidates
      bool wickThrough = (g_direction ==  1 && m5Low  < g_slAnchor) ||
                         (g_direction == -1 && m5High > g_slAnchor);
      if(wickThrough)
      {
         double newAnch = (g_direction == 1) ? m5Low : m5High;
         PrintFormat("[FSM] %s PRIMED→ARMED2 | Wick through anchor: %.5f→%.5f (false positive)",
                     ts, g_slAnchor, newAnch);
         g_slAnchor = newAnch;
         g_barCount = 0;
         g_state    = STATE_ARMED2;
         return;
      }

      // Priority 3: DI flip → re-arm in new direction, back to ARMED
      if(g_direction == 1 && shortBias)
      {
         g_direction = -1; g_slAnchor = m5High;
         g_barCount = 0; g_state = STATE_ARMED;
         PrintFormat("[FSM] %s PRIMED→ARMED  | DI flip → re-arm SHORT SL_anch=%.5f", ts, g_slAnchor);
         return;
      }
      if(g_direction == -1 && longBias)
      {
         g_direction = 1; g_slAnchor = m5Low;
         g_barCount = 0; g_state = STATE_ARMED;
         PrintFormat("[FSM] %s PRIMED→ARMED  | DI flip → re-arm LONG  SL_anch=%.5f", ts, g_slAnchor);
         return;
      }

      // Priority 4: Timer expiry → ARMED (absorption stale)
      if(g_barCount >= PRIMED_EXPIRY)
      {
         PrintFormat("[FSM] %s PRIMED→ARMED  | Timer expired (%d/%d bars)",
                     ts, g_barCount, PRIMED_EXPIRY);
         g_barCount = 0; g_state = STATE_ARMED;
         return;
      }

      // Priority 5: CMO resume in direction + SMA re-checked → LOCKED (ENTRY)
      bool resumeOk = (g_direction ==  1 && cmo_resume_long  && smaOkLong) ||
                      (g_direction == -1 && cmo_resume_short && smaOkShort);
      if(resumeOk)
      {
         g_state = STATE_LOCKED;
         string dirStr = (g_direction == 1) ? "LONG" : "SHORT";
         PrintFormat("[FSM] %s PRIMED→LOCKED | *** ENTRY %s ***  CMO=%.2f SL_anch=%.5f",
                     ts, dirStr, g_currCMO, g_slAnchor);
         double slBuf   = g_h1ATR * ATR_MULT;
         double slPrice = (g_direction == 1) ? g_slAnchor - slBuf : g_slAnchor + slBuf;
         double pipFloor = SL_PIP_FLOOR * g_pipSize;
         if(MathAbs(g_slAnchor - slPrice) < pipFloor)
            slPrice = (g_direction == 1) ? g_slAnchor - pipFloor : g_slAnchor + pipFloor;
         PrintFormat("[FSM]     SL_ref=%.5f  ATR_buf=%.5f  SL_price≈%.5f  >>> M4 places order <<<",
                     g_slAnchor, slBuf, slPrice);
         return;
      }

      // No transition: increment bar counter toward expiry
      g_barCount++;
      return;
   }
}

//+------------------------------------------------------------------+
//| ScanSignalHistory                                                |
//|                                                                  |
//| One-shot startup scan. Replays the full FSM over the last        |
//| SCAN_LOOKBACK_BARS M5 bars (default 288 = 24 hrs), printing only |
//| on state transitions. At completion, seeds live globals from the  |
//| final scan state so live processing continues seamlessly.         |
//|                                                                  |
//| Data pre-copied once:                                            |
//|   m5Rates[]     — M5 OHLC (scan_bars + CMO_LEN + 5)            |
//|   histH1ADX/DI+ /DI-  — 200 H1 bars                            |
//|   histD1SMA[]   — 10 D1 bars                                    |
//|                                                                  |
//| H1/D1 index mapping: iBarShift(m5BarTime) + 1 = last closed bar  |
//| (same convention used in MR+ME Module 3 for BB bands).           |
//|                                                                  |
//| Consolidation filter NOT replayed — requires BW history rebuild; |
//| USE_CONSOL_FILTER defaults OFF. Not expected to affect M3 scan.  |
//|                                                                  |
//| Never runs in tester (MQLInfoInteger(MQL_TESTER) guard).         |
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
   // Extra CMO_LEN+5 bars ensure CMO computable at oldest scan bar.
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
   // start_pos=0 includes the current forming H1 bar so iBarShift+1
   // always lands within [0..h1Count-1] for historical M5 times.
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
   // These mirror the live globals but stay local so the scan never
   // corrupts live state mid-loop. At loop end they seed the live globals.
   int    sc_state      = STATE_IDLE;
   int    sc_direction  = 0;
   double sc_slAnchor   = 0.0;
   int    sc_barCount   = 0;
   double sc_prevCMO    = 0.0;
   bool   sc_prevCMOValid = false;
   int    entryCount    = 0;

   //─── Scan loop: oldest → newest ─────────────────────────────────
   // m5Rates[0]          = bar at MT5 position 1 (newest)
   // m5Rates[scan_bars-1] = bar at MT5 position scan_bars (oldest)
   for(int i = scan_bars - 1; i >= 0; i--)
   {
      datetime m5BarTime     = m5Rates[i].time;
      datetime m5NextBarTime = (i > 0) ? m5Rates[i - 1].time
                                       : (m5Rates[i].time + 300);
      string   ts = "[SCAN] " + TimeToString(m5BarTime, TIME_DATE|TIME_MINUTES);

      //── CMO inline (from pre-copied m5Rates) ─────────────────────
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
      // iBarShift returns the H1 bar that was FORMING at m5BarTime.
      // +1 gives the last CLOSED H1 bar (lookahead-off equivalent).
      int    h1Pos    = iBarShift(_Symbol, PERIOD_H1, m5BarTime, false);
      double sc_adx   = (h1Pos >= 0 && (h1Pos + 1) < h1Count) ? histH1ADX    [h1Pos + 1] : 0.0;
      double sc_diP   = (h1Pos >= 0 && (h1Pos + 1) < h1Count) ? histH1DIPlus [h1Pos + 1] : 0.0;
      double sc_diM   = (h1Pos >= 0 && (h1Pos + 1) < h1Count) ? histH1DIMinus[h1Pos + 1] : 0.0;

      //── D1 SMA at this M5 bar's time ─────────────────────────────
      int    d1Pos    = iBarShift(_Symbol, PERIOD_D1, m5BarTime, false);
      double sc_sma   = (d1Pos >= 0 && (d1Pos + 1) < d1Count) ? histD1SMA[d1Pos + 1] : 0.0;

      //── Derived gate booleans ─────────────────────────────────────
      bool sc_adxGate   = (sc_adx >= ADX_MIN) &&
                          (MathAbs(sc_diP - sc_diM) >= DI_GAP_MIN);
      bool sc_longBias  = (sc_diP  > sc_diM);
      bool sc_shortBias = (sc_diM  > sc_diP);

      bool sc_smaOkL = !USE_D_SMA_FILTER || (sc_sma > 0.0 && m5Rates[i].close > sc_sma);
      bool sc_smaOkS = !USE_D_SMA_FILTER || (sc_sma > 0.0 && m5Rates[i].close < sc_sma);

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

      //── M5 direction ─────────────────────────────────────────────
      bool sc_bull = (m5Rates[i].close > m5Rates[i].open);
      bool sc_bear = (m5Rates[i].close < m5Rates[i].open);

      //── CMO crossover booleans (require prevCMOValid) ────────────
      bool sc_dip_long     = sc_prevCMOValid && (sc_prevCMO >= -CMO_PULLBACK_ABS) && (cmo <  -CMO_PULLBACK_ABS);
      bool sc_dip_short    = sc_prevCMOValid && (sc_prevCMO <=  CMO_PULLBACK_ABS) && (cmo >   CMO_PULLBACK_ABS);
      bool sc_recov_long   = sc_prevCMOValid && (sc_prevCMO <= 0.0)               && (cmo >   0.0);
      bool sc_recov_short  = sc_prevCMOValid && (sc_prevCMO >= 0.0)               && (cmo <   0.0);
      bool sc_resume_long  = sc_prevCMOValid && (sc_prevCMO <=  CMO_RESUME_ABS)   && (cmo >   CMO_RESUME_ABS);
      bool sc_resume_short = sc_prevCMOValid && (sc_prevCMO >= -CMO_RESUME_ABS)   && (cmo <  -CMO_RESUME_ABS);

      //── VD absorption booleans ───────────────────────────────────
      bool sc_abs_long  = sc_bull && (sc_vd < -VD_FLOOR);
      bool sc_abs_short = sc_bear && (sc_vd > +VD_FLOOR);

      //── FSM logic (mirrors ProcessFSM, uses sc_* local state) ────

      if(sc_state == STATE_LOCKED)
      {
         // M4 stub: position never closes in scan — skip until IDLE reset
         // (In real replay, LOCKED persists until an exit condition fires.)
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
         else if((sc_direction == 1 && m5Rates[i].low  < sc_slAnchor) ||
                 (sc_direction ==-1 && m5Rates[i].high > sc_slAnchor))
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
      // LOCKED: position-close logic is M4 stub — state holds until manual reset

      // Advance running prevCMO for next bar's crossover detection
      sc_prevCMO      = cmo;
      sc_prevCMOValid = true;

   } // end scan loop

   //─── Seed live globals from final scan state ─────────────────────
   // The next M5 bar that closes in OnTick will continue from here.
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

   g_trade.SetDeviationInPoints(10);
   g_trade.SetTypeFilling(ORDER_FILLING_RETURN);

   g_lastM5Time = 0; g_lastH1Time = 0; g_lastD1Time = 0;
   g_state = STATE_IDLE; g_direction = 0;
   g_slAnchor = 0.0; g_barCount = 0; g_ticket = 0;
   g_scanDone = false;
   g_currCMO = 0.0; g_prevCMO = 0.0; g_currVD = 0.0;

   PrintFormat(
      "╔══════════════════════════════════════════════════════╗\n"
      "║  MF EA — M3 FSM State Machine  (v3.00)              ║\n"
      "║  Symbol : %-10s   PipSize : %.5f            ║\n"
      "║  ADX(%d/%.0f) DI_GAP=%.0f  BB(%d/%.1f) ATR(%d)   ║\n"
      "║  CMO_LEN=%d  PULLBACK=%.0f  RESUME=%.0f             ║\n"
      "║  VD_FLOOR=%.1f  ARMED2_EXP=%d  PRIMED_EXP=%d       ║\n"
      "║  USE_D_SMA=%s  SMA_D1(%d)  SCAN=%d bars (%.0fh)   ║\n"
      "╚══════════════════════════════════════════════════════╝",
      _Symbol, g_pipSize,
      ADX_LEN, ADX_MIN, DI_GAP_MIN, BB_LEN, BB_MULT, ATR_LEN,
      CMO_LEN, CMO_PULLBACK_ABS, CMO_RESUME_ABS,
      VD_FLOOR, ARMED2_EXPIRY, PRIMED_EXPIRY,
      USE_D_SMA_FILTER ? "ON" : "OFF", D_SMA_LENGTH,
      SCAN_LOOKBACK_BARS, SCAN_LOOKBACK_BARS * 5.0 / 60.0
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
   Print("MF EA — M3 Deinitialised. Reason=", reason);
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
   //    After scan: live globals seeded from scan's final state.
   //    Return immediately — the scanned bar is already processed;
   //    live FSM picks up from the NEXT bar close.
   //=================================================================
   if(!g_scanDone && !MQLInfoInteger(MQL_TESTER))
   {
      ScanSignalHistory();
      g_scanDone = true;
      return;
   }

   //=================================================================
   // 6. M2 SIGNAL DETECTION
   //=================================================================

   // 6a. CMO
   g_currCMO = CalcCMO(1, g_prevCMO);

   // 6b. VD
   g_currVD = CalcVD(iTime(_Symbol, PERIOD_M5, 1), curM5Time);

   // 6c. M5 bar direction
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
   bool consol_ok = !USE_CONSOL_FILTER || (g_h1BwCount > 0 && currBwPct <= CONSOL_BW_PERCENTILE);

   //=================================================================
   // 7. VERBOSE_BAR DIAGNOSTICS
   //=================================================================
   if(VERBOSE_BAR)
   {
      double m5Volume = (double)iVolume(_Symbol, PERIOD_M5, 1);
      PrintFormat(
         "[MF M3 | %s | %s] "
         "M5: O=%.5f C=%.5f H=%.5f L=%.5f Vol=%.0f | "
         "ADX=%.2f +DI=%.2f -DI=%.2f | "
         "BB_U=%.5f BB_B=%.5f BB_L=%.5f | "
         "ATR_H1=%.5f | D1_SMA=%.5f | "
         "BW=%.2f%% BW_pct=%.1f%% (Hist:%d) | "
         "CMO=%.2f (prev=%.2f) | VD=%.2f%% [%s] | "
         "State=%s Dir=%s Bar=%d SL=%.5f",
         TimeToString(TimeCurrent(), TIME_DATE|TIME_MINUTES), _Symbol,
         m5Open, m5Close, m5High, m5Low, m5Volume,
         g_h1ADX, g_h1DIPlus, g_h1DIMinus,
         g_h1Upper, g_h1Basis, g_h1Lower,
         g_h1ATR, g_dSMA,
         currBw, currBwPct, g_h1BwCount,
         g_currCMO, g_prevCMO, g_currVD,
         m5Bull ? "BULL" : (m5Bear ? "BEAR" : "DOJI"),
         StateName(g_state),
         (g_direction == 1 ? "L" : (g_direction == -1 ? "S" : "-")),
         g_barCount, g_slAnchor
      );
   }

   //=================================================================
   // 8. M2 SIGNAL EVENT LOG (live)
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
   // 9. FSM UPDATE — ProcessFSM called once per confirmed M5 close
   //=================================================================
   ProcessFSM(ts,
               m5High, m5Low, m5Open, m5Close,
               cmo_dip_long,    cmo_dip_short,
               cmo_recover_long, cmo_recover_short,
               cmo_resume_long,  cmo_resume_short,
               vd_absorb_long,  vd_absorb_short,
               currBwPct);
}

//+------------------------------------------------------------------+
//| OnTester                                                         |
//+------------------------------------------------------------------+
double OnTester()
{
   return 0.0;  // Implemented fully in M4
}
//+------------------------------------------------------------------+