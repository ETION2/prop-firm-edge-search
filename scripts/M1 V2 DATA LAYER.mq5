//+------------------------------------------------------------------+
//|                                                  MF_Module1.mq5  |
//|                     Momentum Following EA — M1: Data Layer       |
//|                                   Converted from Pine Script MF  |
//+------------------------------------------------------------------+
#property copyright "ETION2"
#property link      ""
#property version   "1.00"
#property strict

#include <Trade\Trade.mqh>

//+------------------------------------------------------------------+
//| FSM State Constants                                              |
//+------------------------------------------------------------------+
#define STATE_IDLE    0   // Waiting for ADX trend gate
#define STATE_ARMED   1   // ADX/DI valid — awaiting CMO pullback dip
#define STATE_ARMED2  2   // CMO dipped — awaiting VD absorption
#define STATE_PRIMED  3   // Absorption confirmed — entry pending
#define STATE_LOCKED  4   // In trade

//+------------------------------------------------------------------+
//| Inputs                                                           |
//+------------------------------------------------------------------+

// ── Bollinger Bands (Consolidation Filter Only) ────────────────────
input group "=== Bollinger Bands (Consolidation Filter) ==="
input int    BB_LEN              = 20;       // BB period
input double BB_MULT             = 2.0;      // BB standard deviations

// ── ADX / DI Gate (Core FSM — Always Active) ──────────────────────
input group "=== ADX / DI Gate ==="
input int    ADX_LEN             = 14;       // ADX period
input double ADX_MIN             = 20.0;     // Minimum ADX for trend validity
input double DI_GAP_MIN          = 5.0;      // Minimum |+DI - -DI| gap

// ── CMO Settings (Stage 1 Optimization) ───────────────────────────
input group "=== CMO Settings ==="
input int    CMO_LEN             = 6;        // CMO period (opt default: 6)
input double CMO_PULLBACK_ABS    = 30.0;     // CMO dip threshold (ARMED→ARMED2)
input double CMO_RESUME_ABS      = 30.0;     // CMO resume threshold (PRIMED→LOCKED)

// ── VD / Absorption Settings ───────────────────────────────────────
input group "=== VD / Absorption ==="
input double VD_FLOOR            = 15.0;     // Minimum volume delta floor (%)

// ── State Timers ───────────────────────────────────────────────────
input group "=== State Timers ==="
input int    ARMED2_EXPIRY       = 10;       // ARMED2 → ARMED expiry (M5 bars)
input int    PRIMED_EXPIRY       = 8;        // PRIMED → ARMED expiry (M5 bars)

// ── Risk & Sizing ──────────────────────────────────────────────────
input group "=== Risk & Sizing ==="
input double RISK_USD            = 100.0;    // Risk per trade (USD)

// ── Exit Engine ────────────────────────────────────────────────────
input group "=== Exit Engine ==="
input double TP_R_MULT           = 1.1;      // TP = SL * TP_R_MULT
input double BE_R_MULT           = 10.0;     // Break-even trigger (× initial R)

// ── SL Buffer ─────────────────────────────────────────────────────
input group "=== SL Buffer ==="
input int    ATR_LEN             = 14;       // ATR period (H1)
input double ATR_MULT            = 0.15;     // SL = anchor ± (ATR * ATR_MULT)
input double SL_PIP_FLOOR        = 3.0;      // Minimum SL distance (pips)

// ── Consolidation Filter (Optional) ───────────────────────────────
input group "=== Consolidation Filter ==="
input bool   USE_CONSOL_FILTER   = false;    // Enable consolidation BW filter
input double CONSOL_BW_PERCENTILE = 40.0;   // Max BW percentile to allow entry
input int    CONSOL_BW_LOOKBACK  = 50;       // BW history bars for percentile

// ── Daily SMA Filter (Optional) ───────────────────────────────────
input group "=== Daily SMA Filter ==="
input bool   USE_D_SMA_FILTER    = true;     // Enable D1 SMA positional filter
input int    D_SMA_LENGTH        = 26;       // D1 SMA period

// ── System ─────────────────────────────────────────────────────────
input group "=== System ==="
input bool   VERBOSE_BAR         = true;     // Print diagnostics on each M5 close

// ── Optimisation ───────────────────────────────────────────────────
input group "=== Optimisation ==="
input double PF_GATE             = 1.3;      // Minimum profit factor for OnTester

//+------------------------------------------------------------------+
//| Indicator Handles                                                |
//+------------------------------------------------------------------+
int g_bbHandle   = INVALID_HANDLE;  // Bollinger Bands — H1
int g_atrHandle  = INVALID_HANDLE;  // ATR — H1
int g_adxHandle  = INVALID_HANDLE;  // ADX/DI — H1
int g_smaHandle  = INVALID_HANDLE;  // SMA — D1

//+------------------------------------------------------------------+
//| H1 Cached Values                                                 |
//+------------------------------------------------------------------+
double g_h1ADX     = 0.0;    // ADX value (H1, last closed bar)
double g_h1DIPlus  = 0.0;    // +DI value (H1)
double g_h1DIMinus = 0.0;    // -DI value (H1)
double g_h1Upper   = 0.0;    // BB upper band (H1)
double g_h1Lower   = 0.0;    // BB lower band (H1)
double g_h1Basis   = 0.0;    // BB middle / basis (H1)
double g_h1ATR     = 0.0;    // ATR value (H1)

//+------------------------------------------------------------------+
//| D1 Cached Values                                                 |
//+------------------------------------------------------------------+
double g_dSMA = 0.0;          // D1 SMA value

//+------------------------------------------------------------------+
//| Bollinger Band Bandwidth History (for Consolidation Percentile)  |
//+------------------------------------------------------------------+
double g_h1BwHistory[];       // Rolling BW history array
int    g_h1BwCount = 0;       // Number of valid BW values stored so far

//+------------------------------------------------------------------+
//| Bar-Close Detection Timestamps                                   |
//+------------------------------------------------------------------+
datetime g_lastM5Time = 0;    // Time of last processed M5 bar
datetime g_lastH1Time = 0;    // Time of last processed H1 bar
datetime g_lastD1Time = 0;    // Time of last processed D1 bar

//+------------------------------------------------------------------+
//| FSM State (declared here; logic implemented in M3)               |
//+------------------------------------------------------------------+
int    g_state     = STATE_IDLE;  // Current FSM state
int    g_direction = 0;           // 1 = long, -1 = short
double g_slAnchor  = 0.0;         // ARMED2 SL anchor price (low for long, high for short)
int    g_barCount  = 0;           // Bar counter for expiry timers
ulong  g_ticket    = 0;           // Open trade ticket

//+------------------------------------------------------------------+
//| Misc                                                             |
//+------------------------------------------------------------------+
CTrade g_trade;                   // MQL5 trade object
bool   g_scanDone  = false;       // ScanHistory complete flag (M3 will use)
double g_pipSize   = 0.0;         // Pip size for current symbol

//+------------------------------------------------------------------+
//| UpdateH1Data — called on every H1 bar close                      |
//| Fetches: BB upper/lower/basis, ATR, ADX/+DI/-DI (all position 1) |
//| Updates BW history array for consolidation percentile.           |
//+------------------------------------------------------------------+
void UpdateH1Data()
{
   double buf[1];

   //--- Bollinger Bands (H1, last closed bar = position 1)
   // Buffer 0 = BASE_LINE, 1 = UPPER_BAND, 2 = LOWER_BAND
   if(CopyBuffer(g_bbHandle, 0, 1, 1, buf) < 1) { Print("ERR UpdateH1Data: BB basis copy failed"); return; }
   g_h1Basis = buf[0];

   if(CopyBuffer(g_bbHandle, 1, 1, 1, buf) < 1) { Print("ERR UpdateH1Data: BB upper copy failed"); return; }
   g_h1Upper = buf[0];

   if(CopyBuffer(g_bbHandle, 2, 1, 1, buf) < 1) { Print("ERR UpdateH1Data: BB lower copy failed"); return; }
   g_h1Lower = buf[0];

   //--- ATR (H1, position 1)
   if(CopyBuffer(g_atrHandle, 0, 1, 1, buf) < 1) { Print("ERR UpdateH1Data: ATR copy failed"); return; }
   g_h1ATR = buf[0];

   //--- ADX / DI (H1, position 1)
   // Buffer 0 = ADX line, 1 = +DI, 2 = -DI
   if(CopyBuffer(g_adxHandle, 0, 1, 1, buf) < 1) { Print("ERR UpdateH1Data: ADX copy failed"); return; }
   g_h1ADX = buf[0];

   if(CopyBuffer(g_adxHandle, 1, 1, 1, buf) < 1) { Print("ERR UpdateH1Data: +DI copy failed"); return; }
   g_h1DIPlus = buf[0];

   if(CopyBuffer(g_adxHandle, 2, 1, 1, buf) < 1) { Print("ERR UpdateH1Data: -DI copy failed"); return; }
   g_h1DIMinus = buf[0];

   //--- Bandwidth (BW) = (upper - lower) / basis * 100
   //    Append to rolling history for consolidation percentile (M2 will call CalcPercentile)
   if(g_h1Basis > 0.0)
   {
      double bw = (g_h1Upper - g_h1Lower) / g_h1Basis * 100.0;

      int maxLen = CONSOL_BW_LOOKBACK;
      if(g_h1BwCount < maxLen)
      {
         // Array still filling: write to next slot
         g_h1BwHistory[g_h1BwCount] = bw;
         g_h1BwCount++;
      }
      else
      {
         // Array full: shift left by 1, append new value at end
         for(int i = 0; i < maxLen - 1; i++)
            g_h1BwHistory[i] = g_h1BwHistory[i + 1];
         g_h1BwHistory[maxLen - 1] = bw;
      }
   }
}

//+------------------------------------------------------------------+
//| UpdateD1Data — called on every D1 bar close                      |
//| Fetches: D1 SMA at position 1 (last fully-closed D1 bar)         |
//+------------------------------------------------------------------+
void UpdateD1Data()
{
   double buf[1];

   if(CopyBuffer(g_smaHandle, 0, 1, 1, buf) < 1)
   {
      Print("ERR UpdateD1Data: D1 SMA copy failed");
      return;
   }
   g_dSMA = buf[0];
}

//+------------------------------------------------------------------+
//| OnInit                                                           |
//+------------------------------------------------------------------+
int OnInit()
{
   //--- Derive pip size (works for both JPY and non-JPY pairs)
   g_pipSize = SymbolInfoDouble(_Symbol, SYMBOL_POINT) * 10.0;

   //--- Create Bollinger Bands handle (H1)
   g_bbHandle = iBands(_Symbol, PERIOD_H1, BB_LEN, 0, BB_MULT, PRICE_CLOSE);
   if(g_bbHandle == INVALID_HANDLE)
   {
      Print("FATAL OnInit: iBands handle creation failed. Error=", GetLastError());
      return INIT_FAILED;
   }

   //--- Create ATR handle (H1)
   g_atrHandle = iATR(_Symbol, PERIOD_H1, ATR_LEN);
   if(g_atrHandle == INVALID_HANDLE)
   {
      Print("FATAL OnInit: iATR handle creation failed. Error=", GetLastError());
      return INIT_FAILED;
   }

   //--- Create ADX handle (H1)
   g_adxHandle = iADX(_Symbol, PERIOD_H1, ADX_LEN);
   if(g_adxHandle == INVALID_HANDLE)
   {
      Print("FATAL OnInit: iADX handle creation failed. Error=", GetLastError());
      return INIT_FAILED;
   }

   //--- Create D1 SMA handle
   g_smaHandle = iMA(_Symbol, PERIOD_D1, D_SMA_LENGTH, 0, MODE_SMA, PRICE_CLOSE);
   if(g_smaHandle == INVALID_HANDLE)
   {
      Print("FATAL OnInit: iMA (D1 SMA) handle creation failed. Error=", GetLastError());
      return INIT_FAILED;
   }

   //--- Allocate BW history array to CONSOL_BW_LOOKBACK size
   ArrayResize(g_h1BwHistory, CONSOL_BW_LOOKBACK);
   ArrayInitialize(g_h1BwHistory, 0.0);
   g_h1BwCount = 0;

   //--- Initialise trade object (OANDA requires ORDER_FILLING_RETURN)
   g_trade.SetDeviationInPoints(10);
   g_trade.SetTypeFilling(ORDER_FILLING_RETURN);

   //--- Reset bar detection timestamps
   g_lastM5Time = 0;
   g_lastH1Time = 0;
   g_lastD1Time = 0;

   //--- Reset FSM
   g_state     = STATE_IDLE;
   g_direction = 0;
   g_slAnchor  = 0.0;
   g_barCount  = 0;
   g_ticket    = 0;
   g_scanDone  = false;   // M3 ScanHistory() will set this true

   //--- Init banner
   PrintFormat(
      "╔══════════════════════════════════════════════════════╗\n"
      "║  MF EA — M1 Data Layer Initialised                  ║\n"
      "║  Symbol : %-10s   PipSize : %.5f            ║\n"
      "║  ADX(%d) BB(%d/%.1f) ATR(%d) SMA_D1(%d)          ║\n"
      "║  CMO_LEN=%d  PULLBACK=%.0f  RESUME=%.0f             ║\n"
      "║  VD_FLOOR=%.1f  ARMED2_EXP=%d  PRIMED_EXP=%d       ║\n"
      "║  RISK=$%.0f  TP_R=%.2f  BE_R=%.1f                  ║\n"
      "║  USE_D_SMA=%s  USE_CONSOL=%s                        ║\n"
      "╚══════════════════════════════════════════════════════╝",
      _Symbol, g_pipSize,
      ADX_LEN, BB_LEN, BB_MULT, ATR_LEN, D_SMA_LENGTH,
      CMO_LEN, CMO_PULLBACK_ABS, CMO_RESUME_ABS,
      VD_FLOOR, ARMED2_EXPIRY, PRIMED_EXPIRY,
      RISK_USD, TP_R_MULT, BE_R_MULT,
      USE_D_SMA_FILTER ? "ON" : "OFF",
      USE_CONSOL_FILTER ? "ON" : "OFF"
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

   Print("MF EA — M1 Deinitialised. Reason=", reason);
}

//+------------------------------------------------------------------+
//| OnTick                                                           |
//+------------------------------------------------------------------+
void OnTick()
{
   //=================================================================
   // 0. INDICATOR WARMUP GUARD
   //    iADX/iBands/iATR/iMA calculate asynchronously after OnInit.
   //    BarsCalculated() returns 0 until the indicator has processed
   //    enough history. CopyBuffer returns zeros until then — so we
   //    return silently and wait. This resolves on the next tick.
   //=================================================================
   if(BarsCalculated(g_adxHandle) < ADX_LEN     + 2) return;
   if(BarsCalculated(g_bbHandle)  < BB_LEN       + 2) return;
   if(BarsCalculated(g_atrHandle) < ATR_LEN      + 2) return;
   if(BarsCalculated(g_smaHandle) < D_SMA_LENGTH + 2) return;

   //=================================================================
   // 1. M5 BAR-CLOSE GATE
   //    All logic below fires exactly once per confirmed M5 bar.
   //=================================================================
   datetime curM5Time = iTime(_Symbol, PERIOD_M5, 0);
   if(curM5Time == g_lastM5Time) return;

   //=================================================================
   // 2. FIRST-RUN SEED
   //    On the very first M5 bar after warmup passes, populate all
   //    HTF data from the last fully-closed H1 and D1 bars (pos 1).
   //    Then anchor g_lastH1Time / g_lastD1Time so the normal close-
   //    detection below fires correctly on future closes.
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
   // 5. (M3 PLACEHOLDER) ScanHistory on first tick after live attach
   //=================================================================
   // M3 will implement ScanHistory() here:
   //   if(!g_scanDone && !MQL_TESTER)
   //   {
   //      ScanHistory();
   //      g_scanDone = true;
   //   }

   //=================================================================
   // 6. VERBOSE_BAR DIAGNOSTICS — printed once per M5 close
   //=================================================================
   if(VERBOSE_BAR)
   {
      double m5Close  = iClose(_Symbol, PERIOD_M5, 1);
      double m5High   = iHigh(_Symbol,  PERIOD_M5, 1);
      double m5Low    = iLow(_Symbol,   PERIOD_M5, 1);
      double m5Volume = (double)iVolume(_Symbol, PERIOD_M5, 1);

      double liveBw = 0.0;
      if(g_h1Basis > 0.0)
         liveBw = (g_h1Upper - g_h1Lower) / g_h1Basis * 100.0;

      PrintFormat(
         "[MF M1 | %s | %s] "
         "M5: C=%.5f H=%.5f L=%.5f Vol=%.0f | "
         "ADX=%.2f +DI=%.2f -DI=%.2f | "
         "BB_U=%.5f BB_B=%.5f BB_L=%.5f | "
         "ATR_H1=%.5f | "
         "D1_SMA=%.5f | "
         "BW=%.2f%% (Hist:%d)",
         TimeToString(TimeCurrent(), TIME_DATE|TIME_MINUTES),
         _Symbol,
         m5Close, m5High, m5Low, m5Volume,
         g_h1ADX, g_h1DIPlus, g_h1DIMinus,
         g_h1Upper, g_h1Basis, g_h1Lower,
         g_h1ATR,
         g_dSMA,
         liveBw, g_h1BwCount
      );
   }

   //=================================================================
   // 7. (M2 PLACEHOLDER) Signal Detection
   //=================================================================
   // M2 will add CalcVD(), CalcCMO(), CMO crossover booleans here.

   //=================================================================
   // 8. (M3 PLACEHOLDER) FSM Update
   //=================================================================
   // M3 will call ProcessFSM() here.
}

//+------------------------------------------------------------------+
//| OnTester — called by MT5 at end of backtest                      |
//| Returns: WR × PF (gated by PF_GATE and 30-trade minimum)        |
//| M4 will add full trade-stat collection; placeholder here.        |
//+------------------------------------------------------------------+
double OnTester()
{
   return 0.0;  // Placeholder — implemented fully in M4
}
//+------------------------------------------------------------------+