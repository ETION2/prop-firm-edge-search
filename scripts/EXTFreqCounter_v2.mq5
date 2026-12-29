//+------------------------------------------------------------------+
//|  S1_FreqCounter.mq5                                              |
//|  Multi-symbol Bollinger Band outside-close counter               |
//|  (SCRIPT, no trading)                                            |
//|                                                                  |
//|  v2.00: generalised from the chart symbol to a list of symbols,  |
//|         one at a time; grid is now all 8 timeframes (enable      |
//|         flags); per-symbol data_start_ok; timestamp-only CSV     |
//|         name; "info only" timeframes removed.                    |
//|                                                                  |
//|  PURPOSE                                                         |
//|    Count how often a bar CLOSES outside a Bollinger Band that is |
//|    computed on the SAME timeframe, for a grid of                 |
//|    symbol x timeframe x BB_LEN x BB_MULT, over two date windows. |
//|    The counts measure how many opportunities exist. They say     |
//|    nothing about what price does next.                           |
//|    Nothing is traded. Results go to the Experts tab and a CSV    |
//|    file in MQL5/Files.                                           |
//|                                                                  |
//|  HOW TO RUN                                                      |
//|    Compile in MetaEditor, drag the script onto any chart, press  |
//|    OK in the inputs dialog. It does not wait for ticks.          |
//|                                                                  |
//|  DEFINITIONS (closed bars only, bid closes)                      |
//|    SMA   = mean of the last LEN closes (bar i and LEN-1 before)  |
//|    SD    = POPULATION standard deviation (divisor N), same as    |
//|            the built-in MT5 Bands indicator                      |
//|    upper = SMA + MULT*SD,  lower = SMA - MULT*SD                 |
//|    outside_up(i) = close[i] > upper(i)   (strict)                |
//|    outside_dn(i) = close[i] < lower(i)   (strict)                |
//|    ALL count   = bars where outside_up (or outside_dn) is true   |
//|    FRESH count = outside_up(i) true AND outside_up(i-1) false    |
//|                  (likewise for down). A bar right after a bar    |
//|                  outside on the OPPOSITE side is still fresh.    |
//|    First evaluable bar is index LEN-1; its "previous bar" is     |
//|    treated as not outside. For later bars (including the first   |
//|    bar of a window) the previous bar's REAL status is used.      |
//|                                                                  |
//|  WINDOWS                                                         |
//|    Bands use ALL history before the window (warm-up is never     |
//|    lost). A bar is counted only if its OPEN time is inside the   |
//|    window. Times are broker server time.                         |
//|      A: InpWinAStart .. InpWinAEnd   (default 2015.01.01 ..      |
//|                                       2024.12.31)                |
//|      B: earliest available bar .. InpWinBEnd                     |
//|                                                                  |
//|  data_start_ok (per symbol and timeframe)                        |
//|    true if the earliest loaded bar is on or before the start of  |
//|    window A. If false, the rows only cover PART of window A.     |
//|                                                                  |
//|  OOS SEAL                                                        |
//|    Every window end is hard-clamped to 2024.12.31 23:59:59 in    |
//|    code. History is requested only up to that time, so no bar    |
//|    opened after it is ever read or counted.                      |
//|                                                                  |
//|  OUTPUT (MQL5/Files): S1_counter_<YYYYMMDD_HHMM>.csv             |
//|    One file per run, all symbols; rows are appended after each   |
//|    symbol finishes.                                              |
//+------------------------------------------------------------------+
#property copyright "FX Bollinger Band outside-close counter"
#property version   "2.00"
#property description "Counts closes outside same-timeframe Bollinger Bands across symbols. No trading."
#property script_show_inputs

//--- Hard OOS limit. Nothing opened after this time may be read or counted.
const datetime OOS_LAST_ALLOWED = D'2024.12.31 23:59:59';

//--- Earliest time requested from the terminal ("earliest available bar").
const datetime LOAD_FROM_TIME   = D'1980.01.01 00:00';

//--- Number of timeframes in the grid (M15, M30, H1, H4, H6, H8, H12, D1)
#define TF_COUNT 8


//=== Inputs ==========================================================
input group "=== Symbols (comma separated, exact broker names) ==="
input string   InpSymbolList = "AUDUSD,EURUSD,USDJPY";  // Symbol list

input group "=== Timeframes in the grid (1 = include) ==="
input bool     InpUseM15 = true;    // M15
input bool     InpUseM30 = true;    // M30
input bool     InpUseH1  = true;    // H1
input bool     InpUseH4  = true;    // H4
input bool     InpUseH6  = true;    // H6
input bool     InpUseH8  = true;    // H8
input bool     InpUseH12 = true;    // H12
input bool     InpUseD1  = true;    // D1

input group "=== BB_LEN list (bars) ==="
input int      InpLenStart = 10;    // BB_LEN start
input int      InpLenEnd   = 60;    // BB_LEN end
input int      InpLenStep  = 5;     // BB_LEN step

input group "=== BB_MULT list ==="
input double   InpMultStart = 1.0;  // BB_MULT start
input double   InpMultEnd   = 3.0;  // BB_MULT end
input double   InpMultStep  = 0.1;  // BB_MULT step (resolution is 0.1)

input group "=== Windows (ends are clamped to 2024.12.31 23:59:59) ==="
input datetime InpWinAStart = D'2015.01.01 00:00';  // Window A start
input datetime InpWinAEnd   = D'2024.12.31 23:59:59'; // Window A end
input datetime InpWinBEnd   = D'2024.12.31 23:59:59'; // Window B end (B starts at earliest bar)

input group "=== Housekeeping ==="
input int      InpLoadTimeoutSec = 60;   // Max seconds to wait for history per timeframe
input bool     InpRunSelfTest    = true; // Cross-check H12 / LEN 20 / MULT 2.0 against iBands (first symbol that loads)


//=== Data structures =================================================

// Counts for one window of one combination.
struct WindowCounts
{
   long bars;      // bars evaluated (index >= LEN-1 and open time inside window)
   long allUp;     // every close above the upper band
   long allDn;     // every close below the lower band
   long freshUp;   // first close above the upper band (previous bar not above)
   long freshDn;   // first close below the lower band (previous bar not below)
};

// One CSV row = one (symbol, timeframe, LEN, MULT) combination, both windows.
struct ResultRow
{
   int          symIndex;    // index into g_symList
   int          tfIndex;     // index into g_data
   int          bbLen;
   int          multTenths;  // MULT * 10 as an integer (20 = 2.0)
   bool         startOk;     // data_start_ok for this symbol and timeframe
   WindowCounts a;           // window A
   WindowCounts b;           // window B
};

// Price history for one timeframe of the current symbol, oldest bar first.
struct TfData
{
   ENUM_TIMEFRAMES tf;
   string          label;
   int             barsPerDay;   // nominal bars per trading day
   bool            enabled;      // grid flag from inputs
   bool            loaded;       // history loaded OK
   bool            syncOk;       // SERIES_SYNCHRONIZED was true at the end of loading
   bool            startOk;      // earliest loaded bar is on/before window A start
   int             n;            // number of closed bars loaded
   datetime        time[];       // bar OPEN times, ascending
   double          close[];      // bar closes, ascending
};


//=== Global state (g_ prefix) ========================================
string      g_symbol = "";            // current symbol (used instead of _Symbol)
string      g_symList[];              // parsed symbol list
int         g_symIndex = 0;           // index of the current symbol in g_symList

TfData      g_data[];                 // 8 timeframes (current symbol)
ResultRow   g_rows[];                 // all grid results, all symbols
int         g_rowCount     = 0;
int         g_rowsSymStart = 0;       // first row of the current symbol

datetime    g_winAStart    = 0;       // effective (clamped) windows
datetime    g_winAEnd      = 0;
datetime    g_winBEnd      = 0;
datetime    g_loadEnd      = 0;       // latest time requested from the terminal

double      g_pre1[];                 // prefix sums of (close - g_c0)
double      g_pre2[];                 // prefix sums of (close - g_c0)^2
double      g_c0           = 0.0;     // constant subtracted to avoid cancellation

//--- OOS bookkeeping: per symbol, and for the whole run
datetime    g_symMaxRead     = 0;     // latest bar open time loaded (this symbol)
datetime    g_symMaxCounted  = 0;     // latest bar open time counted (this symbol)
datetime    g_maxTimeRead    = 0;     // same, whole run
datetime    g_maxTimeCounted = 0;
bool        g_oosAllPass     = true;

//--- Run control
bool        g_selfTestDone = false;   // iBands cross-check run once
string      g_issues[];               // problems to repeat at the end of the run

//--- Output file (opened once, appended after each symbol)
int         g_hCsv = INVALID_HANDLE;


//+------------------------------------------------------------------+
//| Small helpers                                                    |
//+------------------------------------------------------------------+
string FormatTime(const datetime t)
{
   return TimeToString(t, TIME_DATE | TIME_MINUTES);
}

void ResetCounts(WindowCounts &w)
{
   w.bars    = 0;
   w.allUp   = 0;
   w.allDn   = 0;
   w.freshUp = 0;
   w.freshDn = 0;
}

// Remember a problem so it is repeated at the end of the run.
void AddIssue(const string text)
{
   const int size = ArraySize(g_issues);
   ArrayResize(g_issues, size + 1);
   g_issues[size] = text;
}

// Clamp a window end to the OOS limit and warn if the clamp fires.
datetime ClampWindowEnd(const datetime requested, const string name)
{
   if(requested > OOS_LAST_ALLOWED)
   {
      Print("WARNING: ", name, " end ", FormatTime(requested),
            " is beyond the sealed OOS limit. Clamped to ",
            TimeToString(OOS_LAST_ALLOWED, TIME_DATE | TIME_SECONDS), ".");
      return OOS_LAST_ALLOWED;
   }
   return requested;
}

// Index of a timeframe in g_data, or -1 if it is not in the list.
int FindTfIndex(const ENUM_TIMEFRAMES tf)
{
   for(int k = 0; k < ArraySize(g_data); k++)
   {
      if(g_data[k].tf == tf)
         return k;
   }
   return -1;
}

// Fill g_data with the 8 timeframes and their settings. Called once per symbol.
void InitTfList()
{
   ArrayResize(g_data, TF_COUNT);

   g_data[0].tf = PERIOD_M15; g_data[0].label = "M15"; g_data[0].barsPerDay = 96; g_data[0].enabled = InpUseM15;
   g_data[1].tf = PERIOD_M30; g_data[1].label = "M30"; g_data[1].barsPerDay = 48; g_data[1].enabled = InpUseM30;
   g_data[2].tf = PERIOD_H1;  g_data[2].label = "H1";  g_data[2].barsPerDay = 24; g_data[2].enabled = InpUseH1;
   g_data[3].tf = PERIOD_H4;  g_data[3].label = "H4";  g_data[3].barsPerDay = 6;  g_data[3].enabled = InpUseH4;
   g_data[4].tf = PERIOD_H6;  g_data[4].label = "H6";  g_data[4].barsPerDay = 4;  g_data[4].enabled = InpUseH6;
   g_data[5].tf = PERIOD_H8;  g_data[5].label = "H8";  g_data[5].barsPerDay = 3;  g_data[5].enabled = InpUseH8;
   g_data[6].tf = PERIOD_H12; g_data[6].label = "H12"; g_data[6].barsPerDay = 2;  g_data[6].enabled = InpUseH12;
   g_data[7].tf = PERIOD_D1;  g_data[7].label = "D1";  g_data[7].barsPerDay = 1;  g_data[7].enabled = InpUseD1;

   for(int k = 0; k < TF_COUNT; k++)
   {
      g_data[k].loaded  = false;
      g_data[k].syncOk  = false;
      g_data[k].startOk = false;
      g_data[k].n       = 0;
   }
}

// Release the history of the current symbol before moving to the next one.
void FreeSymbolData()
{
   for(int k = 0; k < ArraySize(g_data); k++)
   {
      ArrayFree(g_data[k].time);
      ArrayFree(g_data[k].close);
      g_data[k].n = 0;
   }
   ArrayFree(g_pre1);
   ArrayFree(g_pre2);
}


//+------------------------------------------------------------------+
//| ParseSymbolList - turn "AUDUSD,EURUSD,USDJPY" into g_symList.    |
//| Names are used exactly as typed (broker names are case-          |
//| sensitive and may carry a suffix). Empty entries and duplicates  |
//| are dropped with a message.                                      |
//+------------------------------------------------------------------+
bool ParseSymbolList()
{
   string parts[];
   const int count = StringSplit(InpSymbolList, ',', parts);
   if(count <= 0)
   {
      Print("ERROR: symbol list is empty.");
      return false;
   }

   ArrayResize(g_symList, 0);
   for(int i = 0; i < count; i++)
   {
      string s = parts[i];
      StringTrimLeft(s);
      StringTrimRight(s);
      if(StringLen(s) == 0)
      {
         Print("WARNING: empty entry in the symbol list ignored.");
         continue;
      }

      bool duplicate = false;
      for(int j = 0; j < ArraySize(g_symList); j++)
      {
         if(g_symList[j] == s)
            duplicate = true;
      }
      if(duplicate)
      {
         Print("WARNING: symbol '", s, "' is listed twice; the duplicate is ignored.");
         continue;
      }

      const int size = ArraySize(g_symList);
      ArrayResize(g_symList, size + 1);
      g_symList[size] = s;
   }

   if(ArraySize(g_symList) == 0)
   {
      Print("ERROR: no usable symbol in the symbol list.");
      return false;
   }
   return true;
}


//+------------------------------------------------------------------+
//| SelectSymbol - make a symbol available. Returns false (after a   |
//| clear message) if it cannot be found or selected.                |
//+------------------------------------------------------------------+
bool SelectSymbol(const string name)
{
   ResetLastError();
   if(!SymbolSelect(name, true))
   {
      Print("SKIP: symbol '", name, "' could not be found or selected (error ", GetLastError(),
            "). Check the exact broker name, including any suffix.");
      return false;
   }
   g_symbol = name;
   Print("Symbol ", g_symbol, ": digits=", SymbolInfoInteger(name, SYMBOL_DIGITS),
         "  point=", DoubleToString(SymbolInfoDouble(name, SYMBOL_POINT), (int)SymbolInfoInteger(name, SYMBOL_DIGITS)));
   return true;
}


//+------------------------------------------------------------------+
//| LoadTf - load closed bars of the current symbol, timeframe k.    |
//|                                                                  |
//| Uses a TIME-RANGE CopyRates call that stops at g_loadEnd (which  |
//| is never later than the OOS limit), so later bars are never      |
//| requested. The call is repeated until the bar count has stopped  |
//| growing AND SERIES_SYNCHRONIZED is true, or the timeout is hit.  |
//| History is requested from 1980 (not 2014) because window B       |
//| starts at the earliest available bar.                            |
//+------------------------------------------------------------------+
bool LoadTf(const int k)
{
   MqlRates rates[];
   ArraySetAsSeries(rates, false);          // oldest bar at index 0

   const ENUM_TIMEFRAMES tf = g_data[k].tf;
   const ulong limitMs      = (ulong)InpLoadTimeoutSec * 1000;
   const ulong startTick    = GetTickCount64();

   // Touching the series makes the terminal build / download it.
   iTime(g_symbol, tf, 0);

   int  copied      = 0;
   int  prevCount   = -1;
   int  stableReads = 0;
   bool synced      = false;
   bool timedOut    = false;

   while(!IsStopped())
   {
      ResetLastError();
      copied = CopyRates(g_symbol, tf, LOAD_FROM_TIME, g_loadEnd, rates);
      synced = (SeriesInfoInteger(g_symbol, tf, SERIES_SYNCHRONIZED) != 0);

      if(copied > 0 && copied == prevCount)
         stableReads++;
      else
         stableReads = 0;
      prevCount = copied;

      if(stableReads >= 2 && synced)
         break;                               // stable and synchronized

      if(GetTickCount64() - startTick > limitMs)
      {
         timedOut = true;
         break;
      }
      Sleep(500);
   }

   g_data[k].syncOk = synced;

   if(copied <= 0)
   {
      Print("ERROR: ", g_symbol, " ", g_data[k].label, " - no bars loaded. CopyRates returned ",
            copied, ", error ", GetLastError(),
            ". No rows will be written for this timeframe.");
      AddIssue(g_symbol + " " + g_data[k].label + ": no history loaded, no rows written");
      return false;
   }
   if(timedOut)
   {
      Print("WARNING: ", g_symbol, " ", g_data[k].label, " - timeout after ", InpLoadTimeoutSec,
            "s (", copied, " bars, synchronized=", (synced ? "true" : "false"),
            "). Results for this timeframe may use incomplete history.");
      AddIssue(g_symbol + " " + g_data[k].label + ": load timed out, history may be incomplete");
   }

   // Copy into plain arrays
   ArrayResize(g_data[k].time,  copied);
   ArrayResize(g_data[k].close, copied);
   for(int i = 0; i < copied; i++)
   {
      g_data[k].time[i]  = rates[i].time;
      g_data[k].close[i] = rates[i].close;
   }
   g_data[k].n = copied;

   // OOS safety net: refuse the data if anything after the limit slipped in.
   const datetime lastTime = g_data[k].time[copied - 1];
   if(lastTime > OOS_LAST_ALLOWED)
   {
      Print("FATAL: ", g_symbol, " ", g_data[k].label, " loaded a bar opened at ", FormatTime(lastTime),
            " which is after the OOS limit. Discarding this timeframe.");
      AddIssue(g_symbol + " " + g_data[k].label + ": bar after OOS limit seen, timeframe discarded");
      g_data[k].n = 0;
      return false;
   }
   if(lastTime > g_symMaxRead)
      g_symMaxRead = lastTime;

   g_data[k].startOk = (g_data[k].time[0] <= g_winAStart);
   g_data[k].loaded  = true;

   if(!g_data[k].startOk)
      AddIssue(g_symbol + " " + g_data[k].label + ": earliest bar " + FormatTime(g_data[k].time[0]) +
               " is after window A start (data_start_ok=false)");
   return true;
}


//+------------------------------------------------------------------+
//| Prefix sums for timeframe k.                                     |
//| g_pre1[i+1] = sum of (close[0..i] - c0)                          |
//| g_pre2[i+1] = sum of (close[0..i] - c0)^2                        |
//| Subtracting c0 (the first close) keeps the numbers small so the  |
//| variance calculation does not lose precision.                    |
//+------------------------------------------------------------------+
void BuildPrefixSums(const int k)
{
   const int n = g_data[k].n;
   ArrayResize(g_pre1, n + 1);
   ArrayResize(g_pre2, n + 1);

   g_c0      = g_data[k].close[0];
   g_pre1[0] = 0.0;
   g_pre2[0] = 0.0;

   for(int i = 0; i < n; i++)
   {
      const double d = g_data[k].close[i] - g_c0;
      g_pre1[i + 1] = g_pre1[i] + d;
      g_pre2[i + 1] = g_pre2[i] + d * d;
   }
}


//+------------------------------------------------------------------+
//| ComputeBands - upper/lower band at bar i using the prefix sums.  |
//| Requires i >= len-1. Population SD (divisor len).                |
//+------------------------------------------------------------------+
void ComputeBands(const int i, const int len, const double mult,
                  double &upper, double &lower)
{
   const double sum1 = g_pre1[i + 1] - g_pre1[i + 1 - len];   // sum of shifted closes
   const double sum2 = g_pre2[i + 1] - g_pre2[i + 1 - len];   // sum of squared shifted closes

   const double meanShifted = sum1 / len;
   double variance = sum2 / len - meanShifted * meanShifted;
   if(variance < 0.0)
      variance = 0.0;                 // guard against tiny negative rounding error

   const double sd  = MathSqrt(variance);
   const double sma = g_c0 + meanShifted;

   upper = sma + mult * sd;
   lower = sma - mult * sd;
}


//+------------------------------------------------------------------+
//| Add one evaluated bar to a window's counts.                      |
//+------------------------------------------------------------------+
void AddBar(WindowCounts &w, const bool outUp, const bool outDn,
            const bool freshUp, const bool freshDn)
{
   w.bars++;
   if(outUp)   w.allUp++;
   if(outDn)   w.allDn++;
   if(freshUp) w.freshUp++;
   if(freshDn) w.freshDn++;
}


//+------------------------------------------------------------------+
//| CountEvents - main counter for one combination (O(bars)).        |
//| Walks every bar from index len-1 so "previous bar" status is     |
//| always real, even for the first bar inside a window.             |
//+------------------------------------------------------------------+
void CountEvents(const int k, const int len, const int multTenths,
                 WindowCounts &a, WindowCounts &b)
{
   ResetCounts(a);
   ResetCounts(b);

   const int    n    = g_data[k].n;
   const double mult = multTenths / 10.0;

   bool     prevUp      = false;   // previous bar outside upper? (false before first evaluable bar)
   bool     prevDn      = false;
   datetime lastCounted = 0;

   for(int i = len - 1; i < n; i++)
   {
      double upper = 0.0;
      double lower = 0.0;
      ComputeBands(i, len, mult, upper, lower);

      const double c = g_data[k].close[i];
      const bool outUp   = (c > upper);
      const bool outDn   = (c < lower);
      const bool freshUp = (outUp && !prevUp);
      const bool freshDn = (outDn && !prevDn);

      const datetime t = g_data[k].time[i];

      if(t <= g_winBEnd)                              // window B: earliest bar .. B end
      {
         AddBar(b, outUp, outDn, freshUp, freshDn);
         lastCounted = t;
      }
      if(t >= g_winAStart && t <= g_winAEnd)          // window A
         AddBar(a, outUp, outDn, freshUp, freshDn);

      prevUp = outUp;
      prevDn = outDn;
   }

   if(lastCounted > g_symMaxCounted)
      g_symMaxCounted = lastCounted;
}


//+------------------------------------------------------------------+
//| CountEventsFromBandArrays - SAME counting rules, but the bands   |
//| come from arrays (used only for the iBands self-test).           |
//+------------------------------------------------------------------+
void CountEventsFromBandArrays(const int k, const int len,
                               const double &up[], const double &lo[],
                               WindowCounts &a, WindowCounts &b)
{
   ResetCounts(a);
   ResetCounts(b);

   const int n = g_data[k].n;
   bool prevUp = false;
   bool prevDn = false;

   for(int i = len - 1; i < n; i++)
   {
      const double c = g_data[k].close[i];
      const bool outUp   = (c > up[i]);
      const bool outDn   = (c < lo[i]);
      const bool freshUp = (outUp && !prevUp);
      const bool freshDn = (outDn && !prevDn);
      const datetime t   = g_data[k].time[i];

      if(t <= g_winBEnd)
         AddBar(b, outUp, outDn, freshUp, freshDn);
      if(t >= g_winAStart && t <= g_winAEnd)
         AddBar(a, outUp, outDn, freshUp, freshDn);

      prevUp = outUp;
      prevDn = outDn;
   }
}


//+------------------------------------------------------------------+
//| Data-depth report for the current symbol, all 8 timeframes       |
//+------------------------------------------------------------------+
void PrintDataDepthReport()
{
   Print("---------------- DATA-DEPTH REPORT: ", g_symbol, " ----------------");
   Print("Window A: ", FormatTime(g_winAStart), " -> ", FormatTime(g_winAEnd));
   Print("Window B: earliest bar -> ", FormatTime(g_winBEnd));

   const long gapLimitSeconds = 5 * 24 * 3600;     // gaps larger than 5 days

   for(int k = 0; k < TF_COUNT; k++)
   {
      const string label = g_data[k].label;

      if(!g_data[k].enabled)
      {
         Print(g_symbol, " ", label, ": disabled (not loaded)");
         continue;
      }
      if(!g_data[k].loaded)
      {
         Print(g_symbol, " ", label, ": NO DATA LOADED");
         continue;
      }

      const int n = g_data[k].n;
      int  barsA = 0;
      int  barsB = 0;
      int  gaps  = 0;

      for(int i = 0; i < n; i++)
      {
         const datetime t = g_data[k].time[i];
         if(t >= g_winAStart && t <= g_winAEnd) barsA++;
         if(t <= g_winBEnd)                     barsB++;
         if(i > 0 && (long)(t - g_data[k].time[i - 1]) > gapLimitSeconds)
            gaps++;
      }

      Print(g_symbol, " ", label, ": bars=", n,
            "  earliest=", FormatTime(g_data[k].time[0]),
            "  latest_used=", FormatTime(g_data[k].time[n - 1]),
            "  barsInA=", barsA, "  barsInB=", barsB,
            "  gaps>5d=", gaps,
            "  synchronized=", (g_data[k].syncOk ? "true" : "false"),
            "  data_start_ok=", (g_data[k].startOk ? "true" : "false"));

      // Warn if the timeframe does not reach back to the start of window A
      if(!g_data[k].startOk)
         Print("   *** WARNING: ", g_symbol, " ", label, " earliest bar (", FormatTime(g_data[k].time[0]),
               ") is AFTER window A start (", FormatTime(g_winAStart),
               "). Window A is truncated for this symbol and timeframe (data_start_ok=false).");
   }
   Print("---------------------------------------------------");
}


//+------------------------------------------------------------------+
//| iBands self-test: H12 (looked up by timeframe), LEN 20, MULT 2.0.|
//| Compares our bands and counts with the built-in indicator.       |
//| Runs once, on the first symbol that has H12 loaded.              |
//+------------------------------------------------------------------+
void RunIBandsSelfTest(const int k)
{
   Print("---------------- iBands SELF-TEST on ", g_symbol, " (H12, LEN 20, MULT 2.0) ----------------");

   const int    len        = 20;
   const int    multTenths = 20;
   const double mult       = 2.0;
   const double tolerance  = 1.0e-7;

   if(k < 0 || !g_data[k].loaded || g_data[k].n <= len)
   {
      Print("SELF-TEST SKIPPED: H12 data not available.");
      return;
   }

   const int handle = iBands(g_symbol, g_data[k].tf, len, 0, mult, PRICE_CLOSE);
   if(handle == INVALID_HANDLE)
   {
      Print("SELF-TEST FAILED: iBands handle could not be created. Error ", GetLastError());
      return;
   }

   // Wait until the indicator has calculated at least as many bars as we loaded
   const ulong limitMs   = (ulong)InpLoadTimeoutSec * 1000;
   const ulong startTick = GetTickCount64();
   while(BarsCalculated(handle) < g_data[k].n && !IsStopped())
   {
      if(GetTickCount64() - startTick > limitMs)
         break;
      Sleep(500);
   }

   double up[];
   double lo[];
   ArraySetAsSeries(up, false);
   ArraySetAsSeries(lo, false);

   // Buffer 1 = upper band, buffer 2 = lower band. Same time range as our data.
   const int copiedUp = CopyBuffer(handle, 1, LOAD_FROM_TIME, g_loadEnd, up);
   const int copiedLo = CopyBuffer(handle, 2, LOAD_FROM_TIME, g_loadEnd, lo);

   if(copiedUp != g_data[k].n || copiedLo != g_data[k].n)
   {
      Print("SELF-TEST FAILED: iBands returned ", copiedUp, "/", copiedLo,
            " values but we loaded ", g_data[k].n, " H12 bars. Cannot compare.");
      IndicatorRelease(handle);
      return;
   }

   // Compare band values bar by bar, and count outside-status disagreements
   BuildPrefixSums(k);
   double maxDiffUp   = 0.0;
   double maxDiffLo   = 0.0;
   int    statusDiffs = 0;

   for(int i = len - 1; i < g_data[k].n; i++)
   {
      double myUpper = 0.0;
      double myLower = 0.0;
      ComputeBands(i, len, mult, myUpper, myLower);

      const double dU = MathAbs(myUpper - up[i]);
      const double dL = MathAbs(myLower - lo[i]);
      if(dU > maxDiffUp) maxDiffUp = dU;
      if(dL > maxDiffLo) maxDiffLo = dL;

      const double c = g_data[k].close[i];
      if(((c > myUpper) != (c > up[i])) || ((c < myLower) != (c < lo[i])))
         statusDiffs++;
   }

   Print("Max |upper diff| = ", DoubleToString(maxDiffUp, 12),
         "   Max |lower diff| = ", DoubleToString(maxDiffLo, 12),
         "   tolerance = ", DoubleToString(tolerance, 9));
   Print("Bars where outside status differs between methods: ", statusDiffs);

   // Compare counts
   WindowCounts myA, myB, ibA, ibB;
   CountEvents(k, len, multTenths, myA, myB);
   CountEventsFromBandArrays(k, len, up, lo, ibA, ibB);

   Print("Window A  ours : bars=", myA.bars, " allUp=", myA.allUp, " allDn=", myA.allDn,
         " freshUp=", myA.freshUp, " freshDn=", myA.freshDn);
   Print("Window A iBands: bars=", ibA.bars, " allUp=", ibA.allUp, " allDn=", ibA.allDn,
         " freshUp=", ibA.freshUp, " freshDn=", ibA.freshDn);
   Print("Window B  ours : bars=", myB.bars, " allUp=", myB.allUp, " allDn=", myB.allDn,
         " freshUp=", myB.freshUp, " freshDn=", myB.freshDn);
   Print("Window B iBands: bars=", ibB.bars, " allUp=", ibB.allUp, " allDn=", ibB.allDn,
         " freshUp=", ibB.freshUp, " freshDn=", ibB.freshDn);

   const bool countsMatch =
      (myA.bars == ibA.bars && myA.allUp == ibA.allUp && myA.allDn == ibA.allDn &&
       myA.freshUp == ibA.freshUp && myA.freshDn == ibA.freshDn &&
       myB.bars == ibB.bars && myB.allUp == ibB.allUp && myB.allDn == ibB.allDn &&
       myB.freshUp == ibB.freshUp && myB.freshDn == ibB.freshDn);
   const bool bandsMatch = (maxDiffUp <= tolerance && maxDiffLo <= tolerance);

   Print("Band values within tolerance: ", (bandsMatch ? "PASS" : "FAIL"));
   Print("Counts identical to iBands  : ", (countsMatch ? "PASS" : "FAIL"));
   if(!bandsMatch || !countsMatch)
      Print("NOTE: a small mismatch can come from a close sitting almost exactly on a band ",
            "(floating-point rounding decides the strict > or <). A large mismatch means a bug - ",
            "do not trust the grid results until it is explained.");

   IndicatorRelease(handle);
   Print("---------------------------------------------------------------------------");
}


//+------------------------------------------------------------------+
//| Sanity checks on the finished grid (all symbols)                 |
//|   ERROR : fresh > all for any side, or an ALL count that rises   |
//|           as MULT rises (this cannot happen with correct code)   |
//|   INFO  : a FRESH total that rises with MULT (can legitimately   |
//|           happen because a higher MULT can push a bar back       |
//|           inside, making the next bar fresh)                     |
//| A row is only compared with the previous row when symbol,        |
//| timeframe and BB_LEN all match (MULT ascending within a group).  |
//+------------------------------------------------------------------+
void RunSanityChecks()
{
   int freshAboveAll  = 0;
   int allNotMonotone = 0;
   int freshRises     = 0;
   int printed        = 0;

   for(int r = 0; r < g_rowCount; r++)
   {
      // fresh <= all, per side, both windows
      if(g_rows[r].a.freshUp > g_rows[r].a.allUp || g_rows[r].a.freshDn > g_rows[r].a.allDn ||
         g_rows[r].b.freshUp > g_rows[r].b.allUp || g_rows[r].b.freshDn > g_rows[r].b.allDn)
         freshAboveAll++;

      // Compare with the previous row when it is the same symbol, timeframe and LEN
      if(r > 0 &&
         g_rows[r].symIndex == g_rows[r - 1].symIndex &&
         g_rows[r].tfIndex  == g_rows[r - 1].tfIndex &&
         g_rows[r].bbLen    == g_rows[r - 1].bbLen)
      {
         const long allA  = g_rows[r].a.allUp + g_rows[r].a.allDn;
         const long allAp = g_rows[r - 1].a.allUp + g_rows[r - 1].a.allDn;
         const long allB  = g_rows[r].b.allUp + g_rows[r].b.allDn;
         const long allBp = g_rows[r - 1].b.allUp + g_rows[r - 1].b.allDn;

         if(allA > allAp || allB > allBp ||
            g_rows[r].a.allUp > g_rows[r - 1].a.allUp || g_rows[r].a.allDn > g_rows[r - 1].a.allDn ||
            g_rows[r].b.allUp > g_rows[r - 1].b.allUp || g_rows[r].b.allDn > g_rows[r - 1].b.allDn)
         {
            allNotMonotone++;
            if(printed < 5)
            {
               Print("  ERROR all-count rose with MULT: ", g_symList[g_rows[r].symIndex], " ",
                     g_data[g_rows[r].tfIndex].label,
                     " LEN=", g_rows[r].bbLen, " MULT=", DoubleToString(g_rows[r].multTenths / 10.0, 1));
               printed++;
            }
         }

         const long frA  = g_rows[r].a.freshUp + g_rows[r].a.freshDn;
         const long frAp = g_rows[r - 1].a.freshUp + g_rows[r - 1].a.freshDn;
         const long frB  = g_rows[r].b.freshUp + g_rows[r].b.freshDn;
         const long frBp = g_rows[r - 1].b.freshUp + g_rows[r - 1].b.freshDn;
         if(frA > frAp || frB > frBp)
            freshRises++;
      }
   }

   Print("---------------- SANITY CHECKS (", g_rowCount, " rows, all symbols) ----------------");
   Print("fresh <= all for every row/side/window : ",
         (freshAboveAll == 0 ? "PASS" : "FAIL (" + IntegerToString(freshAboveAll) + " rows)"));
   Print("all-outside counts non-increasing in MULT: ",
         (allNotMonotone == 0 ? "PASS" : "FAIL (" + IntegerToString(allNotMonotone) + " steps)"));
   Print("INFO: fresh-total rose when MULT rose in ", freshRises,
         " steps (informational, not an error).");
   Print("-----------------------------------------------");
}


//+------------------------------------------------------------------+
//| CSV helpers                                                      |
//+------------------------------------------------------------------+
// Seven columns for one window: bars, all_up, all_dn, all_total, fresh_up, fresh_dn, fresh_total
string WindowToCsv(const WindowCounts &w)
{
   const long allTotal   = w.allUp + w.allDn;
   const long freshTotal = w.freshUp + w.freshDn;
   return IntegerToString(w.bars) + "," +
          IntegerToString(w.allUp) + "," + IntegerToString(w.allDn) + "," + IntegerToString(allTotal) + "," +
          IntegerToString(w.freshUp) + "," + IntegerToString(w.freshDn) + "," + IntegerToString(freshTotal);
}

// File name carries a timestamp only (not a symbol): one file per run.
string BuildCsvFileName()
{
   string stamp = TimeToString(TimeLocal(), TIME_DATE | TIME_MINUTES);   // "2026.11.27 11:29"
   StringReplace(stamp, ".", "");
   StringReplace(stamp, ":", "");
   StringReplace(stamp, " ", "_");                                       // "20261127_1129"
   return "S1_counter_" + stamp + ".csv";
}

bool OpenCsv(const string fileName)
{
   g_hCsv = FileOpen(fileName, FILE_WRITE | FILE_TXT | FILE_ANSI);
   if(g_hCsv == INVALID_HANDLE)
   {
      Print("ERROR: could not open ", fileName, " for writing. Error ", GetLastError());
      return false;
   }

   string header = "symbol,tf,bb_len,bb_mult,len_trading_days,data_start_ok,"
                   "A_bars,A_all_up,A_all_dn,A_all_total,A_fresh_up,A_fresh_dn,A_fresh_total,"
                   "B_bars,B_all_up,B_all_dn,B_all_total,B_fresh_up,B_fresh_dn,B_fresh_total";
   FileWriteString(g_hCsv, header + "\r\n");
   FileFlush(g_hCsv);
   return true;
}

// Append the rows of the current symbol (g_rowsSymStart .. g_rowCount-1).
void AppendSymbolRows()
{
   for(int r = g_rowsSymStart; r < g_rowCount; r++)
   {
      const int k = g_rows[r].tfIndex;
      const double lenDays = (double)g_rows[r].bbLen / (double)g_data[k].barsPerDay;

      string line = g_symList[g_rows[r].symIndex] + "," +
                    g_data[k].label + "," +
                    IntegerToString(g_rows[r].bbLen) + "," +
                    DoubleToString(g_rows[r].multTenths / 10.0, 1) + "," +
                    DoubleToString(lenDays, 2) + "," +
                    (g_rows[r].startOk ? "true" : "false") + "," +
                    WindowToCsv(g_rows[r].a) + "," +
                    WindowToCsv(g_rows[r].b);
      FileWriteString(g_hCsv, line + "\r\n");
   }
   FileFlush(g_hCsv);
}


//+------------------------------------------------------------------+
//| ProcessSymbol - everything for one symbol (history is loaded,    |
//| used, then freed). Returns true if rows were produced.           |
//+------------------------------------------------------------------+
bool ProcessSymbol(const int multStartT, const int multEndT, const int multStepT)
{
   g_symMaxRead    = 0;
   g_symMaxCounted = 0;

   //--- Load every enabled timeframe of this symbol
   InitTfList();
   int loadedCount = 0;
   for(int k = 0; k < TF_COUNT; k++)
   {
      if(IsStopped()) return false;
      if(!g_data[k].enabled)
         continue;
      if(LoadTf(k))
         loadedCount++;
   }

   if(loadedCount == 0)
   {
      Print("SKIP: ", g_symbol, " - no enabled timeframe could be loaded. No rows written.");
      AddIssue(g_symbol + ": skipped, no enabled timeframe could be loaded");
      FreeSymbolData();
      return false;
   }

   PrintDataDepthReport();

   //--- iBands cross-check: once, on the first symbol that has H12 loaded
   if(InpRunSelfTest && !g_selfTestDone)
   {
      const int h12 = FindTfIndex(PERIOD_H12);
      if(h12 >= 0 && g_data[h12].enabled && g_data[h12].loaded)
      {
         RunIBandsSelfTest(h12);
         g_selfTestDone = true;
      }
   }

   //--- Grid: timeframe, then LEN, then MULT (symbol is the outer loop in OnStart)
   g_rowsSymStart = g_rowCount;

   for(int k = 0; k < TF_COUNT; k++)
   {
      if(IsStopped()) return false;
      if(!g_data[k].enabled || !g_data[k].loaded)
         continue;

      const ulong tfStart = GetTickCount64();
      BuildPrefixSums(k);

      for(int len = InpLenStart; len <= InpLenEnd; len += InpLenStep)
      {
         for(int mt = multStartT; mt <= multEndT; mt += multStepT)   // integer tenths, no float drift
         {
            g_rows[g_rowCount].symIndex   = g_symIndex;
            g_rows[g_rowCount].tfIndex    = k;
            g_rows[g_rowCount].bbLen      = len;
            g_rows[g_rowCount].multTenths = mt;
            g_rows[g_rowCount].startOk    = g_data[k].startOk;
            CountEvents(k, len, mt, g_rows[g_rowCount].a, g_rows[g_rowCount].b);
            g_rowCount++;
         }
      }
      Print("  ", g_symbol, " ", g_data[k].label, " done in ", (long)(GetTickCount64() - tfStart), " ms");
   }

   //--- Append this symbol's rows to the CSV file
   AppendSymbolRows();

   //--- Summary: LEN 20, MULT 2.0, window A fresh total per timeframe
   Print("---------------- ", g_symbol, " SUMMARY: BB_LEN=20, BB_MULT=2.0, window A fresh total ----------------");
   for(int k = 0; k < TF_COUNT; k++)
   {
      if(!g_data[k].enabled || !g_data[k].loaded)
         continue;
      bool found = false;
      for(int r = g_rowsSymStart; r < g_rowCount; r++)
      {
         if(g_rows[r].tfIndex == k && g_rows[r].bbLen == 20 && g_rows[r].multTenths == 20)
         {
            Print(g_symbol, " ", g_data[k].label, ": A_fresh_total = ", g_rows[r].a.freshUp + g_rows[r].a.freshDn,
                  "  (up ", g_rows[r].a.freshUp, ", dn ", g_rows[r].a.freshDn,
                  ")  A_bars = ", g_rows[r].a.bars,
                  (g_data[k].startOk ? "" : "   [PARTIAL HISTORY: data_start_ok=false]"));
            found = true;
            break;
         }
      }
      if(!found)
         Print(g_symbol, " ", g_data[k].label, ": LEN 20 / MULT 2.0 is not in the current input grid.");
   }

   //--- OOS seal for this symbol
   const bool oosPass = (g_symMaxRead <= OOS_LAST_ALLOWED && g_symMaxCounted <= OOS_LAST_ALLOWED);
   Print(g_symbol, " OOS seal: max bar time READ = ", FormatTime(g_symMaxRead),
         "  max bar time COUNTED = ", FormatTime(g_symMaxCounted),
         "  limit = ", TimeToString(OOS_LAST_ALLOWED, TIME_DATE | TIME_SECONDS),
         "  -> ", (oosPass ? "PASS" : "FAIL"));
   if(!oosPass)
      g_oosAllPass = false;
   if(g_symMaxRead > g_maxTimeRead)       g_maxTimeRead = g_symMaxRead;
   if(g_symMaxCounted > g_maxTimeCounted) g_maxTimeCounted = g_symMaxCounted;

   FreeSymbolData();
   return true;
}


//+------------------------------------------------------------------+
//| OnStart - script entry point                                     |
//+------------------------------------------------------------------+
void OnStart()
{
   const ulong scriptStart = GetTickCount64();

   Print("==================================================================");
   Print("S1 Frequency Counter v2.00 | multi-symbol | NO TRADING");

   //--- Windows: clamp every end to the OOS limit
   g_winAStart = InpWinAStart;
   g_winAEnd   = ClampWindowEnd(InpWinAEnd, "Window A");
   g_winBEnd   = ClampWindowEnd(InpWinBEnd, "Window B");
   g_loadEnd   = (g_winAEnd > g_winBEnd) ? g_winAEnd : g_winBEnd;

   //--- Validate inputs
   if(g_winAStart >= g_winAEnd)
   {
      Print("ERROR: Window A start must be before Window A end. Aborting.");
      return;
   }
   if(InpLenStart < 2 || InpLenStep < 1 || InpLenEnd < InpLenStart)
   {
      Print("ERROR: BB_LEN list invalid (start>=2, step>=1, end>=start). Aborting.");
      return;
   }
   const int multStartT = (int)MathRound(InpMultStart * 10.0);
   const int multEndT   = (int)MathRound(InpMultEnd   * 10.0);
   const int multStepT  = (int)MathRound(InpMultStep  * 10.0);
   if(multStartT < 0 || multStepT < 1 || multEndT < multStartT)
   {
      Print("ERROR: BB_MULT list invalid (start>=0, step>=0.1, end>=start). Aborting.");
      return;
   }

   InitTfList();
   int enabledCount = 0;
   for(int k = 0; k < TF_COUNT; k++)
      if(g_data[k].enabled) enabledCount++;
   if(enabledCount == 0)
   {
      Print("ERROR: no grid timeframe is enabled. Aborting.");
      return;
   }

   if(!ParseSymbolList())
      return;
   const int symCount = ArraySize(g_symList);
   Print("Symbols (", symCount, "): ", InpSymbolList);

   //--- Result rows for all symbols; CSV opened once, appended per symbol
   const int numLen  = (InpLenEnd - InpLenStart) / InpLenStep + 1;
   const int numMult = (multEndT - multStartT) / multStepT + 1;
   const int rowsPerSymbol = enabledCount * numLen * numMult;
   ArrayResize(g_rows, symCount * rowsPerSymbol);
   g_rowCount = 0;

   const string fileName = BuildCsvFileName();
   if(!OpenCsv(fileName))
      return;

   Print("Grid per symbol: ", enabledCount, " timeframe(s) x ", numLen, " LEN x ",
         numMult, " MULT = ", rowsPerSymbol, " combinations");

   //--- One symbol at a time (loop order: symbol, timeframe, LEN, MULT)
   int symbolsDone = 0;
   for(int s = 0; s < symCount; s++)
   {
      if(IsStopped())
      {
         Print("Script stopped by the user. Finished symbols are already in the CSV file.");
         break;
      }

      const ulong symStart = GetTickCount64();
      Print("======== [", s + 1, "/", symCount, "] ", g_symList[s], "  (elapsed ",
            (long)(GetTickCount64() - scriptStart) / 1000, " s) ========");

      if(!SelectSymbol(g_symList[s]))
      {
         AddIssue(g_symList[s] + ": skipped, symbol not found or could not be selected");
         continue;
      }

      g_symIndex = s;
      if(ProcessSymbol(multStartT, multEndT, multStepT))
         symbolsDone++;

      Print("======== ", g_symList[s], " finished in ", (long)(GetTickCount64() - symStart) / 1000,
            " s  (run total ", (long)(GetTickCount64() - scriptStart) / 1000, " s) ========");
   }

   if(g_hCsv != INVALID_HANDLE)
      FileClose(g_hCsv);
   g_hCsv = INVALID_HANDLE;

   //--- Sanity checks across all rows (compares symbol, timeframe and LEN)
   RunSanityChecks();

   //--- End-of-run report
   Print("---------------- RUN SUMMARY ----------------");
   Print("Symbols processed: ", symbolsDone, " of ", symCount, "   rows written: ", g_rowCount);
   Print("OOS seal (all symbols): max bar time READ = ", FormatTime(g_maxTimeRead),
         "  max bar time COUNTED = ", FormatTime(g_maxTimeCounted),
         "  limit = ", TimeToString(OOS_LAST_ALLOWED, TIME_DATE | TIME_SECONDS),
         "  -> ", ((g_oosAllPass && g_maxTimeRead <= OOS_LAST_ALLOWED && g_maxTimeCounted <= OOS_LAST_ALLOWED) ? "PASS" : "FAIL"));
   if(InpRunSelfTest && !g_selfTestDone)
      Print("NOTE: the iBands self-test did not run (H12 was disabled or never loaded).");

   const int issueCount = ArraySize(g_issues);
   if(issueCount > 0)
   {
      Print("ISSUES TO REVIEW (", issueCount, "):");
      for(int i = 0; i < issueCount; i++)
         Print("  - ", g_issues[i]);
   }
   else
      Print("No load problems or skipped symbols.");

   Print("CSV written: ", fileName);
   Print("Location: ", TerminalInfoString(TERMINAL_DATA_PATH), "\\MQL5\\Files\\", fileName);
   Print("Total run time: ", (long)(GetTickCount64() - scriptStart) / 1000, " s");
   Print("==================================================================");
}
//+------------------------------------------------------------------+
