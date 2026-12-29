//+------------------------------------------------------------------+
//|  PersistenceTest.mq5                                             |
//|  AUDUSD trend-following research - Step 1 (SCRIPT, no trading)  |
//|                                                                  |
//|  QUESTION                                                        |
//|    On timeframe Y, if the last N bars closed net higher (lower)  |
//|    than where they started, did the NEXT N bars also close net   |
//|    higher (lower)?                                               |
//|                                                                  |
//|  TEST at bar index t (indexing oldest -> newest, closed bars):   |
//|    before = close[t]   - close[t-N]                              |
//|    after  = close[t+N] - close[t]                                |
//|    Direction = sign of before / after. Either exactly 0 = TIE    |
//|    (ties are counted but excluded from rates).                   |
//|    Continuation = sign(before) == sign(after).                   |
//|    Ties are detected on whole-POINT differences (price / _Point  |
//|    rounded to an integer) so floating-point noise cannot create  |
//|    a false non-zero difference.                                  |
//|                                                                  |
//|  NON-OVERLAPPING WINDOWS                                         |
//|    Tests are spaced 2N bars apart:  t = t0 + k*2N                |
//|      t0 = (first bar opening on/after range start) + N - 1      |
//|           + offset            (offset = 0 or N)                  |
//|    Offset 0 is the headline row; offset N is a robustness check.|
//|    The two offsets are NEVER pooled.                             |
//|                                                                  |
//|  IN-RANGE RULE                                                   |
//|    First bar of the before window (t-N+1) must open on/after the |
//|    range start; last bar of the after window (t+N) must open on/ |
//|    before the (clamped) range end. close[t-N] (the reference     |
//|    close) may therefore come from just before the range start.   |
//|                                                                  |
//|  OOS SEAL                                                        |
//|    The range end is hard-clamped to 2024.12.31 23:59:59 in code. |
//|    History is only ever requested up to that time.               |
//|                                                                  |
//|  OUTPUT (MQL5/Files)                                             |
//|    persist_summary_<SYMBOL>_<YYYYMMDD_HHMM>.csv  (64 rows)       |
//|    persist_byyear_<SYMBOL>_<YYYYMMDD_HHMM>.csv                   |
//+------------------------------------------------------------------+
#property copyright "AUDUSD trend-following research - persistence test"
#property version   "1.00"
#property description "Measures return persistence across timeframes. No trading."
#property script_show_inputs

//--- Hard OOS limit: no bar opened after this time may be read or counted.
const datetime OOS_LAST_ALLOWED = D'2024.12.31 23:59:59';

//--- History is requested from here so ATR warm-up and the reference
//--- close close[t-N] exist for the first tests of the range.
const datetime WARMUP_FROM      = D'2014.01.01 00:00';

#define TF_COUNT      8     // M15, M30, H1, H4, H6, H8, H12, D1
#define MAX_YEARS     40    // maximum number of calendar years in the range
#define MAX_N_VALUES  8     // maximum entries in the N list
#define ATR_PERIOD    14    // ATR(14), simple average of true range


//=== Inputs ==========================================================
input group "=== Look-back list N (bars), comma separated ==="
input string   InpNList = "1,3,5,10";                  // N values

input group "=== Data range (end is clamped to 2024.12.31 23:59:59) ==="
input datetime InpRangeStart = D'2015.01.01 00:00';    // Range start
input datetime InpRangeEnd   = D'2024.12.31 23:59:59'; // Range end

input group "=== Housekeeping ==="
input int      InpLoadTimeoutSec = 60;     // Max seconds to wait for history per timeframe
input bool     InpRunSelfTest    = true;   // Random-walk self-test
input int      InpRandomSeed     = 12345;  // Seed for the random-walk self-test


//=== Data structures =================================================

// Result of one cell = one (timeframe, N, offset) combination.
struct CellResult
{
   int    tfIndex;
   int    nBars;             // N
   int    offset;            // 0 or N (in bars)
   long   barsInRange;       // bars inside the range (for the event-count check)
   long   nTests;            // every test evaluated (events + ties)
   long   nTies;
   long   nEvents;           // tests that are not ties
   long   nBeforeUp;
   long   nBeforeDn;
   long   nCont;             // continuation events
   long   nRev;              // reversal events
   long   nUpAfterUp;        // before up AND after up
   long   nUpAfterDn;        // before down AND after up
   long   nWeekendSpan;      // tests spanning a weekend / rollover gap (informational)
   long   nAtrEvents;        // events that had a valid ATR
   double sumFollowPips;
   double sumFollowAtr;
   double sumAbsAfterPips;
   // Per-year tallies (index = year - g_yearBase)
   long   yrEvents[MAX_YEARS];
   long   yrCont[MAX_YEARS];
   long   yrAtrEvents[MAX_YEARS];
   double yrFollowAtr[MAX_YEARS];
};

// History and settings for one timeframe.
struct TfData
{
   ENUM_TIMEFRAMES tf;
   string          label;
   bool            isD1;          // D1 uses a different weekend-gap threshold
   bool            loaded;        // history loaded
   bool            syncOk;        // SERIES_SYNCHRONIZED was true at the end of loading
   bool            startOk;       // earliest loaded bar is on/before range start
   int             n;             // bars loaded
   long            barsInRange;   // bars inside the range
   int             gaps;          // gaps larger than 5 days between consecutive bars
   datetime        serverFirst;   // first bar date on the server (diagnostic)
   datetime        time[];        // bar open times, ascending
   double          high[];
   double          low[];
   double          close[];       // bid closes
};


//=== Global state (g_ prefix) ========================================
TfData      g_data[];                    // 8 timeframes
CellResult  g_cells[];                   // real-data results
int         g_cellCount = 0;

int         g_nList[];                   // parsed N values
datetime    g_rangeStart = 0;            // effective range
datetime    g_rangeEnd   = 0;            // effective (clamped) range end
int         g_yearBase   = 0;            // calendar year of range start
double      g_pip        = 0.0;          // pip size in price units

//--- Working arrays: the timeframe currently being tested (real or synthetic)
datetime    g_wTime[];
double      g_wHigh[];
double      g_wLow[];
double      g_wClose[];
double      g_wAtr[];                    // 0.0 = ATR not available yet
double      g_wTr[];
int         g_wN = 0;
bool        g_wIsD1 = false;

datetime    g_maxTimeRead = 0;           // latest bar open time loaded
datetime    g_maxTimeUsed = 0;           // latest bar open time referenced by any test


//+------------------------------------------------------------------+
//| Small helpers                                                    |
//+------------------------------------------------------------------+
string FormatTime(const datetime t)
{
   return TimeToString(t, TIME_DATE | TIME_MINUTES);
}

string SignText(const long v)
{
   if(v > 0) return "+";
   if(v < 0) return "-";
   return "0";
}

// Number as text, or "nan" when the statistic is undefined.
string NumOrNan(const bool ok, const double v, const int digits)
{
   if(!ok) return "nan";
   return DoubleToString(v, digits);
}

// Weekend / rollover gap test between two consecutive bar open times.
//   Intraday timeframes: gap more than 1 day.
//   D1: gap of 3 days or more (so a normal Friday->Monday gap is flagged).
bool IsGapSpan(const long gapSeconds, const bool isD1)
{
   if(isD1)
      return (gapSeconds >= 3 * 86400);
   return (gapSeconds > 86400);
}

// Standard normal random number (Box-Muller). Uses two MathRand() calls per
// uniform draw to get finer resolution than 15 bits.
double RandUniform()
{
   const double hi = (double)MathRand();
   const double lo = (double)MathRand();
   return (hi * 32768.0 + lo + 0.5) / 1073741824.0;   // strictly inside (0,1)
}

double RandNormal()
{
   const double u1 = RandUniform();
   const double u2 = RandUniform();
   return MathSqrt(-2.0 * MathLog(u1)) * MathCos(2.0 * M_PI * u2);
}


//+------------------------------------------------------------------+
//| Cell helpers                                                     |
//+------------------------------------------------------------------+
void InitCell(CellResult &c, const int tfIndex, const int nBars, const int offset)
{
   c.tfIndex         = tfIndex;
   c.nBars           = nBars;
   c.offset          = offset;
   c.barsInRange     = 0;
   c.nTests          = 0;
   c.nTies           = 0;
   c.nEvents         = 0;
   c.nBeforeUp       = 0;
   c.nBeforeDn       = 0;
   c.nCont           = 0;
   c.nRev            = 0;
   c.nUpAfterUp      = 0;
   c.nUpAfterDn      = 0;
   c.nWeekendSpan    = 0;
   c.nAtrEvents      = 0;
   c.sumFollowPips   = 0.0;
   c.sumFollowAtr    = 0.0;
   c.sumAbsAfterPips = 0.0;
   for(int y = 0; y < MAX_YEARS; y++)
   {
      c.yrEvents[y]    = 0;
      c.yrCont[y]      = 0;
      c.yrAtrEvents[y] = 0;
      c.yrFollowAtr[y] = 0.0;
   }
}

// Continuation rate. false if there are no events.
bool CalcContRate(const CellResult &c, double &rate)
{
   if(c.nEvents <= 0) return false;
   rate = (double)c.nCont / (double)c.nEvents;
   return true;
}

// z_cont = (cont_rate - 0.5) / (0.5 / sqrt(n_events))
bool CalcZCont(const CellResult &c, double &z)
{
   double rate = 0.0;
   if(!CalcContRate(c, rate)) return false;
   const double se = 0.5 / MathSqrt((double)c.nEvents);
   z = (rate - 0.5) / se;
   return true;
}

// P(after up | before up)
bool CalcPUpAfterUp(const CellResult &c, double &p)
{
   if(c.nBeforeUp <= 0) return false;
   p = (double)c.nUpAfterUp / (double)c.nBeforeUp;
   return true;
}

// P(after up | before down)
bool CalcPUpAfterDn(const CellResult &c, double &p)
{
   if(c.nBeforeDn <= 0) return false;
   p = (double)c.nUpAfterDn / (double)c.nBeforeDn;
   return true;
}

// gap = p1 - p2, z_gap = gap / sqrt(p1(1-p1)/n1 + p2(1-p2)/n2)
bool CalcGap(const CellResult &c, double &gap, bool &zOk, double &zGap)
{
   zOk = false;
   double p1 = 0.0;
   double p2 = 0.0;
   if(!CalcPUpAfterUp(c, p1) || !CalcPUpAfterDn(c, p2)) return false;
   gap = p1 - p2;

   const double variance = p1 * (1.0 - p1) / (double)c.nBeforeUp +
                           p2 * (1.0 - p2) / (double)c.nBeforeDn;
   if(variance > 0.0)
   {
      zGap = gap / MathSqrt(variance);
      zOk  = true;
   }
   return true;
}

// Years with at least 5 events, and how many of them have cont_rate > 0.5.
void CountYears(const CellResult &c, int &yearsGt50, int &yearsCounted)
{
   yearsGt50    = 0;
   yearsCounted = 0;
   for(int y = 0; y < MAX_YEARS; y++)
   {
      if(c.yrEvents[y] >= 5)
      {
         yearsCounted++;
         if((double)c.yrCont[y] / (double)c.yrEvents[y] > 0.5)
            yearsGt50++;
      }
   }
}


//+------------------------------------------------------------------+
//| InitTfList - the 8 timeframes in the spec                        |
//+------------------------------------------------------------------+
void InitTfList()
{
   ArrayResize(g_data, TF_COUNT);

   g_data[0].tf = PERIOD_M15; g_data[0].label = "M15"; g_data[0].isD1 = false;
   g_data[1].tf = PERIOD_M30; g_data[1].label = "M30"; g_data[1].isD1 = false;
   g_data[2].tf = PERIOD_H1;  g_data[2].label = "H1";  g_data[2].isD1 = false;
   g_data[3].tf = PERIOD_H4;  g_data[3].label = "H4";  g_data[3].isD1 = false;
   g_data[4].tf = PERIOD_H6;  g_data[4].label = "H6";  g_data[4].isD1 = false;
   g_data[5].tf = PERIOD_H8;  g_data[5].label = "H8";  g_data[5].isD1 = false;
   g_data[6].tf = PERIOD_H12; g_data[6].label = "H12"; g_data[6].isD1 = false;
   g_data[7].tf = PERIOD_D1;  g_data[7].label = "D1";  g_data[7].isD1 = true;

   for(int k = 0; k < TF_COUNT; k++)
   {
      g_data[k].loaded      = false;
      g_data[k].syncOk      = false;
      g_data[k].startOk     = false;
      g_data[k].n           = 0;
      g_data[k].barsInRange = 0;
      g_data[k].gaps        = 0;
      g_data[k].serverFirst = 0;
   }
}


//+------------------------------------------------------------------+
//| ParseNList - turn the "1,3,5,10" input into g_nList              |
//+------------------------------------------------------------------+
bool ParseNList()
{
   string parts[];
   const int count = StringSplit(InpNList, ',', parts);
   if(count <= 0)
   {
      Print("ERROR: N list is empty.");
      return false;
   }
   if(count > MAX_N_VALUES)
   {
      Print("ERROR: too many N values (max ", MAX_N_VALUES, ").");
      return false;
   }

   ArrayResize(g_nList, count);
   for(int i = 0; i < count; i++)
   {
      string s = parts[i];
      StringTrimLeft(s);
      StringTrimRight(s);
      const int v = (int)StringToInteger(s);
      if(v < 1)
      {
         Print("ERROR: invalid N value '", s, "' in the N list.");
         return false;
      }
      g_nList[i] = v;
   }
   return true;
}


//+------------------------------------------------------------------+
//| LoadTf - load closed bars for timeframe k, oldest first.         |
//|                                                                  |
//| Step A of the data-depth plan: request history explicitly with a |
//| time-range CopyRates (it can only ever return bars up to the     |
//| clamped range end), then repeat until the bar count has stopped  |
//| growing AND SERIES_SYNCHRONIZED is true, or the timeout is hit.  |
//+------------------------------------------------------------------+
bool LoadTf(const int k)
{
   MqlRates rates[];
   ArraySetAsSeries(rates, false);               // oldest bar at index 0

   const ENUM_TIMEFRAMES tf = g_data[k].tf;
   const ulong limitMs      = (ulong)InpLoadTimeoutSec * 1000;
   const ulong startTick    = GetTickCount64();

   // Touching the series makes the terminal build / download it.
   iTime(_Symbol, tf, 0);

   int  copied      = 0;
   int  prevCount   = -1;
   int  stableReads = 0;
   bool synced      = false;
   bool timedOut    = false;

   while(!IsStopped())
   {
      ResetLastError();
      copied = CopyRates(_Symbol, tf, WARMUP_FROM, g_rangeEnd, rates);
      synced = (SeriesInfoInteger(_Symbol, tf, SERIES_SYNCHRONIZED) != 0);

      if(copied > 0 && copied == prevCount)
         stableReads++;
      else
         stableReads = 0;
      prevCount = copied;

      if(stableReads >= 2 && synced)
         break;                                   // stable and synchronized

      if(GetTickCount64() - startTick > limitMs)
      {
         timedOut = true;
         break;
      }
      Sleep(500);
   }

   g_data[k].syncOk = synced;
   g_data[k].serverFirst = (datetime)SeriesInfoInteger(_Symbol, tf, SERIES_SERVER_FIRSTDATE);

   if(copied <= 0)
   {
      Print("ERROR: ", g_data[k].label, " - no bars loaded (CopyRates returned ", copied,
            ", error ", GetLastError(), "). Rows for this timeframe will be empty.");
      return false;
   }
   if(timedOut)
      Print("WARNING: ", g_data[k].label, " - timeout after ", InpLoadTimeoutSec,
            "s (bars=", copied, ", synchronized=", (synced ? "true" : "false"),
            "). History may be incomplete.");

   ArrayResize(g_data[k].time,  copied);
   ArrayResize(g_data[k].high,  copied);
   ArrayResize(g_data[k].low,   copied);
   ArrayResize(g_data[k].close, copied);
   for(int i = 0; i < copied; i++)
   {
      g_data[k].time[i]  = rates[i].time;
      g_data[k].high[i]  = rates[i].high;
      g_data[k].low[i]   = rates[i].low;
      g_data[k].close[i] = rates[i].close;
   }
   g_data[k].n = copied;

   // OOS safety net
   const datetime lastTime = g_data[k].time[copied - 1];
   if(lastTime > OOS_LAST_ALLOWED)
   {
      Print("FATAL: ", g_data[k].label, " loaded a bar opened at ", FormatTime(lastTime),
            " which is after the OOS limit. Discarding this timeframe.");
      g_data[k].n = 0;
      return false;
   }
   if(lastTime > g_maxTimeRead)
      g_maxTimeRead = lastTime;

   // Depth statistics
   const long gapLimit = 5 * 86400;
   int  gaps  = 0;
   long inRng = 0;
   for(int i = 0; i < copied; i++)
   {
      const datetime t = g_data[k].time[i];
      if(t >= g_rangeStart && t <= g_rangeEnd)
         inRng++;
      if(i > 0 && (long)(t - g_data[k].time[i - 1]) > gapLimit)
         gaps++;
   }
   g_data[k].gaps        = gaps;
   g_data[k].barsInRange = inRng;
   g_data[k].startOk     = (g_data[k].time[0] <= g_rangeStart);
   g_data[k].loaded      = true;
   return true;
}


//+------------------------------------------------------------------+
//| Data-depth report for all 8 timeframes                           |
//+------------------------------------------------------------------+
void PrintDataDepthReport()
{
   Print("---------------- DATA-DEPTH REPORT ----------------");
   Print("Range: ", FormatTime(g_rangeStart), " -> ", FormatTime(g_rangeEnd),
         "   history requested from ", FormatTime(WARMUP_FROM));
   Print("Terminal 'Max bars in chart' (TERMINAL_MAXBARS) = ", TerminalInfoInteger(TERMINAL_MAXBARS));

   for(int k = 0; k < TF_COUNT; k++)
   {
      if(!g_data[k].loaded)
      {
         Print(g_data[k].label, ": NO DATA LOADED");
         continue;
      }
      const int n = g_data[k].n;
      Print(g_data[k].label, ": bars=", n,
            "  earliest=", FormatTime(g_data[k].time[0]),
            "  latest=", FormatTime(g_data[k].time[n - 1]),
            "  barsInRange=", g_data[k].barsInRange,
            "  gaps>5d=", g_data[k].gaps,
            "  synchronized=", (g_data[k].syncOk ? "true" : "false"),
            "  data_start_ok=", (g_data[k].startOk ? "true" : "false"));

      if(!g_data[k].startOk)
         Print("   *** WARNING: ", g_data[k].label, " earliest bar (", FormatTime(g_data[k].time[0]),
               ") is AFTER the range start (", FormatTime(g_rangeStart),
               "). Its rows cover only PART of the range and are flagged data_start_ok=false.");

      // Hint: the terminal holds fewer bars than the server has
      const datetime expectedFirst = (g_data[k].serverFirst > WARMUP_FROM) ? g_data[k].serverFirst
                                                                           : WARMUP_FROM;
      if(g_data[k].serverFirst > 0 && g_data[k].time[0] > expectedFirst + 10 * 86400)
         Print("   HINT: server history for ", g_data[k].label, " starts ", FormatTime(g_data[k].serverFirst),
               " but the terminal returned bars only from ", FormatTime(g_data[k].time[0]),
               ". This looks like a local cap (Tools > Options > Charts > 'Max bars in chart' / ",
               "'Max bars in history'); raise it and restart MT5. (Unverified explanation.)");
   }
   Print("---------------------------------------------------");
}


//+------------------------------------------------------------------+
//| Print the Step B guidance if any timeframe starts too late.      |
//+------------------------------------------------------------------+
void PrintStepBNotice()
{
   bool anyShort = false;
   for(int k = 0; k < TF_COUNT; k++)
      if(g_data[k].loaded && !g_data[k].startOk)
         anyShort = true;
   for(int k = 0; k < TF_COUNT; k++)
      if(!g_data[k].loaded)
         anyShort = true;

   if(!anyShort)
      return;

   Print("================ STEP B NEEDED ================");
   Print("At least one timeframe does not reach back to the range start (or failed to load).");
   Print("Those rows are written with data_start_ok=false and must NOT be trusted as full-range.");
   Print("Option 1: raise 'Max bars in chart' / 'Max bars in history' (Tools > Options > Charts), restart MT5, re-run.");
   Print("Option 2: run the same calculation in the Strategy Tester (no-trade EA, 2015.01.01-2024.12.31, fast model).");
   Print("   UNVERIFIED: during OnTick the tester only exposes bars up to the simulated time, so t+N bars are not ");
   Print("   available there. Whether CopyRates inside OnTester() can read the full 2015-2024 series is untested.");
   Print("===============================================");
}


//+------------------------------------------------------------------+
//| ATR(14) on the working arrays.                                   |
//| TR[i] = max(H-L, |H-prevClose|, |L-prevClose|), i >= 1.         |
//| ATR[i] = simple average of TR[i-13..i], valid from i = 14.       |
//| g_wAtr[i] = 0.0 means "not available".                           |
//+------------------------------------------------------------------+
void ComputeWorkingAtr()
{
   ArrayResize(g_wTr,  g_wN);
   ArrayResize(g_wAtr, g_wN);

   double sumTr = 0.0;
   for(int i = 0; i < g_wN; i++)
   {
      if(i == 0)
      {
         g_wTr[i]  = g_wHigh[i] - g_wLow[i];
         g_wAtr[i] = 0.0;
         continue;
      }

      const double prevClose = g_wClose[i - 1];
      double tr = g_wHigh[i] - g_wLow[i];
      tr = MathMax(tr, MathAbs(g_wHigh[i] - prevClose));
      tr = MathMax(tr, MathAbs(g_wLow[i]  - prevClose));
      g_wTr[i] = tr;

      sumTr += tr;
      if(i > ATR_PERIOD)
         sumTr -= g_wTr[i - ATR_PERIOD];          // drop the bar that left the window

      if(i >= ATR_PERIOD)
         g_wAtr[i] = sumTr / ATR_PERIOD;
      else
         g_wAtr[i] = 0.0;
   }
}


//+------------------------------------------------------------------+
//| PrepareWorkingReal - copy real data of timeframe k into the      |
//| working arrays and compute its ATR.                              |
//+------------------------------------------------------------------+
void PrepareWorkingReal(const int k)
{
   g_wN    = g_data[k].n;
   g_wIsD1 = g_data[k].isD1;

   ArrayResize(g_wTime,  g_wN);
   ArrayResize(g_wHigh,  g_wN);
   ArrayResize(g_wLow,   g_wN);
   ArrayResize(g_wClose, g_wN);

   for(int i = 0; i < g_wN; i++)
   {
      g_wTime[i]  = g_data[k].time[i];
      g_wHigh[i]  = g_data[k].high[i];
      g_wLow[i]   = g_data[k].low[i];
      g_wClose[i] = g_data[k].close[i];
   }
   ComputeWorkingAtr();
}


//+------------------------------------------------------------------+
//| PrepareWorkingSynthetic - same timestamps as timeframe k, but    |
//| closes are a random walk. Step size = standard deviation of the  |
//| real bar-to-bar close change, so tie rates and ATR scale look    |
//| realistic. High/low are the max/min of the current and previous  |
//| close (enough to define an ATR).                                 |
//+------------------------------------------------------------------+
void PrepareWorkingSynthetic(const int k)
{
   g_wN    = g_data[k].n;
   g_wIsD1 = g_data[k].isD1;

   // Standard deviation of real close-to-close changes
   double sum  = 0.0;
   double sum2 = 0.0;
   for(int i = 1; i < g_wN; i++)
   {
      const double d = g_data[k].close[i] - g_data[k].close[i - 1];
      sum  += d;
      sum2 += d * d;
   }
   const double count = (double)(g_wN - 1);
   double variance = (count > 0.0) ? (sum2 / count - (sum / count) * (sum / count)) : 0.0;
   if(variance < 0.0) variance = 0.0;
   const double sigma = MathSqrt(variance);

   ArrayResize(g_wTime,  g_wN);
   ArrayResize(g_wHigh,  g_wN);
   ArrayResize(g_wLow,   g_wN);
   ArrayResize(g_wClose, g_wN);

   for(int i = 0; i < g_wN; i++)
   {
      g_wTime[i] = g_data[k].time[i];
      if(i == 0)
      {
         g_wClose[i] = g_data[k].close[0];
         g_wHigh[i]  = g_wClose[i];
         g_wLow[i]   = g_wClose[i];
      }
      else
      {
         g_wClose[i] = NormalizeDouble(g_wClose[i - 1] + sigma * RandNormal(), _Digits);
         g_wHigh[i]  = MathMax(g_wClose[i], g_wClose[i - 1]);
         g_wLow[i]   = MathMin(g_wClose[i], g_wClose[i - 1]);
      }
   }
   ComputeWorkingAtr();
}


//+------------------------------------------------------------------+
//| RunCell - evaluate one (N, offset) cell on the working arrays.   |
//| handCheckLimit > 0 prints the first tests for eyeballing.        |
//+------------------------------------------------------------------+
void RunCell(const int tfIndex, const int nBars, const int offset,
             CellResult &res, const int handCheckLimit)
{
   InitCell(res, tfIndex, nBars, offset);

   // First bar opening on/after the range start, last bar opening on/before the range end
   int firstIdx = -1;
   for(int i = 0; i < g_wN; i++)
   {
      if(g_wTime[i] >= g_rangeStart) { firstIdx = i; break; }
   }
   int lastIdx = -1;
   for(int i = g_wN - 1; i >= 0; i--)
   {
      if(g_wTime[i] <= g_rangeEnd) { lastIdx = i; break; }
   }
   if(firstIdx < 0 || lastIdx < 0 || lastIdx < firstIdx)
      return;                                      // nothing inside the range

   res.barsInRange = (long)(lastIdx - firstIdx + 1);

   // First test index: before window = bars firstIdx .. firstIdx+N-1 (+ offset)
   const int t0 = firstIdx + nBars - 1 + offset;

   for(int t = t0; t + nBars <= lastIdx; t += 2 * nBars)
   {
      if(t - nBars < 0)
         continue;                                 // no reference close available

      res.nTests++;

      // Differences in whole points (robust tie detection)
      const long beforePts = (long)MathRound((g_wClose[t]         - g_wClose[t - nBars]) / _Point);
      const long afterPts  = (long)MathRound((g_wClose[t + nBars] - g_wClose[t])         / _Point);

      // OOS bookkeeping: latest bar open time referenced by a test
      if(g_wTime[t + nBars] > g_maxTimeUsed)
         g_maxTimeUsed = g_wTime[t + nBars];

      // Weekend / rollover span: any consecutive pair from t-N .. t+N
      bool spans = false;
      for(int j = t - nBars + 1; j <= t + nBars; j++)
      {
         if(IsGapSpan((long)(g_wTime[j] - g_wTime[j - 1]), g_wIsD1))
         {
            spans = true;
            break;
         }
      }
      if(spans)
         res.nWeekendSpan++;

      const bool isTie    = (beforePts == 0 || afterPts == 0);
      const bool beforeUp = (beforePts > 0);
      const bool afterUp  = (afterPts > 0);
      const bool isCont   = (beforeUp == afterUp);

      // Hand-check printout (first few tests)
      if(handCheckLimit > 0 && res.nTests <= handCheckLimit)
      {
         Print("  test#", res.nTests, "  idx t=", t,
               "  ref(t-N): ", FormatTime(g_wTime[t - nBars]), " close=", DoubleToString(g_wClose[t - nBars], _Digits),
               "  | t: ", FormatTime(g_wTime[t]), " close=", DoubleToString(g_wClose[t], _Digits),
               "  | t+N: ", FormatTime(g_wTime[t + nBars]), " close=", DoubleToString(g_wClose[t + nBars], _Digits),
               "  | before=", DoubleToString(beforePts * _Point / g_pip, 1), "p (", SignText(beforePts), ")",
               "  after=",    DoubleToString(afterPts  * _Point / g_pip, 1), "p (", SignText(afterPts),  ")",
               "  -> ", (isTie ? "TIE" : (isCont ? "CONTINUATION" : "REVERSAL")));
      }

      if(isTie)
      {
         res.nTies++;
         continue;
      }

      res.nEvents++;
      if(beforeUp)
      {
         res.nBeforeUp++;
         if(afterUp) res.nUpAfterUp++;
      }
      else
      {
         res.nBeforeDn++;
         if(afterUp) res.nUpAfterDn++;
      }
      if(isCont) res.nCont++;
      else       res.nRev++;

      // Follow-through = sign(before) * after, in price units
      const double afterPrice = g_wClose[t + nBars] - g_wClose[t];
      const double follow     = (beforeUp ? 1.0 : -1.0) * afterPrice;
      res.sumFollowPips   += follow / g_pip;
      res.sumAbsAfterPips += MathAbs(afterPrice) / g_pip;

      const double atr = g_wAtr[t];
      const bool   atrOk = (atr > 0.0);
      if(atrOk)
      {
         res.sumFollowAtr += follow / atr;
         res.nAtrEvents++;
      }

      // Per-year tallies: calendar year of the open time of bar t
      MqlDateTime dt;
      TimeToStruct(g_wTime[t], dt);
      const int yi = dt.year - g_yearBase;
      if(yi >= 0 && yi < MAX_YEARS)
      {
         res.yrEvents[yi]++;
         if(isCont) res.yrCont[yi]++;
         if(atrOk)
         {
            res.yrAtrEvents[yi]++;
            res.yrFollowAtr[yi] += follow / atr;
         }
      }
   }
}


//+------------------------------------------------------------------+
//| Sanity: continuation + reversal + ties == tests                  |
//+------------------------------------------------------------------+
int CheckCellSanity()
{
   int failures = 0;
   for(int c = 0; c < g_cellCount; c++)
   {
      const long total = g_cells[c].nCont + g_cells[c].nRev + g_cells[c].nTies;
      if(total != g_cells[c].nTests ||
         g_cells[c].nEvents != g_cells[c].nCont + g_cells[c].nRev ||
         g_cells[c].nEvents != g_cells[c].nBeforeUp + g_cells[c].nBeforeDn)
      {
         failures++;
         Print("  SANITY FAIL: ", g_data[g_cells[c].tfIndex].label, " N=", g_cells[c].nBars,
               " offset=", g_cells[c].offset, "  cont+rev+ties=", total, " tests=", g_cells[c].nTests);
      }
   }
   return failures;
}


//+------------------------------------------------------------------+
//| Random-walk self-test: same code, synthetic closes.              |
//| Expect cont_rate near 0.5 and z near 0, with only an occasional  |
//| |z| above 2 (about 1 cell in 20 by chance).                     |
//+------------------------------------------------------------------+
void RunRandomWalkSelfTest()
{
   Print("---------------- RANDOM-WALK SELF-TEST (seed ", InpRandomSeed, ") ----------------");
   MathSrand((uint)InpRandomSeed);

   int cellsTotal   = 0;
   int cellsAbsZgt2 = 0;
   const int nCount = ArraySize(g_nList);

   for(int k = 0; k < TF_COUNT; k++)
   {
      if(!g_data[k].loaded)
         continue;

      PrepareWorkingSynthetic(k);

      for(int ni = 0; ni < nCount; ni++)
      {
         const int nBars = g_nList[ni];
         for(int o = 0; o < 2; o++)
         {
            const int offset = (o == 0) ? 0 : nBars;
            CellResult res;
            RunCell(k, nBars, offset, res, 0);

            double rate = 0.0;
            double z    = 0.0;
            const bool ok = CalcContRate(res, rate) && CalcZCont(res, z);
            if(!ok)
               continue;

            cellsTotal++;
            if(MathAbs(z) > 2.0)
               cellsAbsZgt2++;

            if(offset == 0)
               Print("  RW ", g_data[k].label, " N=", nBars, " offset=0",
                     "  events=", res.nEvents,
                     "  cont_rate=", DoubleToString(rate, 4),
                     "  z_cont=", DoubleToString(z, 2));
         }
      }
   }

   Print("Random-walk cells with |z| > 2: ", cellsAbsZgt2, " of ", cellsTotal,
         "  (about ", DoubleToString(cellsTotal * 0.05, 1), " expected by chance; offset-N cells overlap offset-0 cells)");
   Print("-----------------------------------------------------------------------");
}


//+------------------------------------------------------------------+
//| Compact table (offset 0) and event-count check                   |
//+------------------------------------------------------------------+
void PrintCompactTable()
{
   Print("---------------- OFFSET 0 SUMMARY (tf | N | n_events | cont_rate | z_cont) ----------------");
   for(int c = 0; c < g_cellCount; c++)
   {
      if(g_cells[c].offset != 0)
         continue;

      double rate = 0.0;
      double z    = 0.0;
      const bool okRate = CalcContRate(g_cells[c], rate);
      const bool okZ    = CalcZCont(g_cells[c], z);
      const int  k      = g_cells[c].tfIndex;

      Print(g_data[k].label, " | N=", g_cells[c].nBars,
            " | ", g_cells[c].nEvents,
            " | ", NumOrNan(okRate, rate, 4),
            " | ", NumOrNan(okZ, z, 2),
            (g_data[k].startOk ? "" : "   [PARTIAL HISTORY: data_start_ok=false]"));
   }
   Print("-----------------------------------------------------------------------------------------");

   Print("---------------- EVENT-COUNT CHECK (offset 0): tests vs bars_in_range/(2N) ----------------");
   for(int c = 0; c < g_cellCount; c++)
   {
      if(g_cells[c].offset != 0)
         continue;
      const double expected = (double)g_cells[c].barsInRange / (2.0 * g_cells[c].nBars);
      Print(g_data[g_cells[c].tfIndex].label, " | N=", g_cells[c].nBars,
            " | n_events+n_ties=", g_cells[c].nTests,
            " | bars_in_range/(2N)=", DoubleToString(expected, 1));
   }
   Print("-------------------------------------------------------------------------------------------");
}


//+------------------------------------------------------------------+
//| CSV output                                                       |
//+------------------------------------------------------------------+
string BuildStamp()
{
   string stamp = TimeToString(TimeLocal(), TIME_DATE | TIME_MINUTES);   // "2026.11.27 11:29"
   StringReplace(stamp, ".", "");
   StringReplace(stamp, ":", "");
   StringReplace(stamp, " ", "_");                                       // "20261127_1129"
   return stamp;
}

bool WriteSummaryCsv(const string fileName)
{
   const int handle = FileOpen(fileName, FILE_WRITE | FILE_TXT | FILE_ANSI);
   if(handle == INVALID_HANDLE)
   {
      Print("ERROR: could not open ", fileName, " for writing. Error ", GetLastError());
      return false;
   }

   FileWriteString(handle,
      "tf,N,offset,data_start_ok,n_events,n_ties,n_before_up,n_before_dn,cont_rate,z_cont,"
      "p_up_after_up,p_up_after_dn,gap,z_gap,mean_follow_pips,mean_follow_atr,"
      "mean_abs_after_pips,years_cont_gt50,years_counted,n_weekend_span\r\n");

   for(int c = 0; c < g_cellCount; c++)
   {
      const int k = g_cells[c].tfIndex;

      double rate = 0.0, z = 0.0, p1 = 0.0, p2 = 0.0, gap = 0.0, zGap = 0.0;
      bool   zGapOk = false;
      const bool okRate = CalcContRate(g_cells[c], rate);
      const bool okZ    = CalcZCont(g_cells[c], z);
      const bool okP1   = CalcPUpAfterUp(g_cells[c], p1);
      const bool okP2   = CalcPUpAfterDn(g_cells[c], p2);
      const bool okGap  = CalcGap(g_cells[c], gap, zGapOk, zGap);

      const bool okMeans = (g_cells[c].nEvents > 0);
      const bool okAtr   = (g_cells[c].nAtrEvents > 0);
      const double meanFollowPips = okMeans ? g_cells[c].sumFollowPips   / (double)g_cells[c].nEvents : 0.0;
      const double meanAbsAfter   = okMeans ? g_cells[c].sumAbsAfterPips / (double)g_cells[c].nEvents : 0.0;
      const double meanFollowAtr  = okAtr   ? g_cells[c].sumFollowAtr    / (double)g_cells[c].nAtrEvents : 0.0;

      int yearsGt50 = 0;
      int yearsCounted = 0;
      CountYears(g_cells[c], yearsGt50, yearsCounted);

      string line = g_data[k].label + "," +
                    IntegerToString(g_cells[c].nBars) + "," +
                    IntegerToString(g_cells[c].offset) + "," +
                    (g_data[k].startOk ? "true" : "false") + "," +
                    IntegerToString(g_cells[c].nEvents) + "," +
                    IntegerToString(g_cells[c].nTies) + "," +
                    IntegerToString(g_cells[c].nBeforeUp) + "," +
                    IntegerToString(g_cells[c].nBeforeDn) + "," +
                    NumOrNan(okRate, rate, 6) + "," +
                    NumOrNan(okZ, z, 4) + "," +
                    NumOrNan(okP1, p1, 6) + "," +
                    NumOrNan(okP2, p2, 6) + "," +
                    NumOrNan(okGap, gap, 6) + "," +
                    NumOrNan(okGap && zGapOk, zGap, 4) + "," +
                    NumOrNan(okMeans, meanFollowPips, 4) + "," +
                    NumOrNan(okAtr, meanFollowAtr, 5) + "," +
                    NumOrNan(okMeans, meanAbsAfter, 4) + "," +
                    IntegerToString(yearsGt50) + "," +
                    IntegerToString(yearsCounted) + "," +
                    IntegerToString(g_cells[c].nWeekendSpan);
      FileWriteString(handle, line + "\r\n");
   }

   FileClose(handle);
   return true;
}

bool WriteByYearCsv(const string fileName)
{
   const int handle = FileOpen(fileName, FILE_WRITE | FILE_TXT | FILE_ANSI);
   if(handle == INVALID_HANDLE)
   {
      Print("ERROR: could not open ", fileName, " for writing. Error ", GetLastError());
      return false;
   }

   FileWriteString(handle, "tf,N,offset,year,n_events,cont_rate,mean_follow_atr\r\n");

   for(int c = 0; c < g_cellCount; c++)
   {
      const int k = g_cells[c].tfIndex;
      for(int y = 0; y < MAX_YEARS; y++)
      {
         if(g_cells[c].yrEvents[y] <= 0)
            continue;                               // only years that have events

         const double rate = (double)g_cells[c].yrCont[y] / (double)g_cells[c].yrEvents[y];
         const bool okAtr  = (g_cells[c].yrAtrEvents[y] > 0);
         const double meanAtr = okAtr ? g_cells[c].yrFollowAtr[y] / (double)g_cells[c].yrAtrEvents[y] : 0.0;

         string line = g_data[k].label + "," +
                       IntegerToString(g_cells[c].nBars) + "," +
                       IntegerToString(g_cells[c].offset) + "," +
                       IntegerToString(g_yearBase + y) + "," +
                       IntegerToString(g_cells[c].yrEvents[y]) + "," +
                       DoubleToString(rate, 6) + "," +
                       NumOrNan(okAtr, meanAtr, 5);
         FileWriteString(handle, line + "\r\n");
      }
   }

   FileClose(handle);
   return true;
}


//+------------------------------------------------------------------+
//| OnStart - script entry point                                     |
//+------------------------------------------------------------------+
void OnStart()
{
   const ulong scriptStart = GetTickCount64();

   Print("==================================================================");
   Print("Persistence Test v1.00 | symbol = ", _Symbol, " | NO TRADING");

   // Symbol check (FTMO names may carry a suffix)
   string symUpper = _Symbol;
   StringToUpper(symUpper);
   if(StringFind(symUpper, "AUDUSD") < 0)
      Print("WARNING: chart symbol '", _Symbol, "' does not look like AUDUSD. Results are for this symbol.");

   // Pip size: 10 * _Point for 3/5-digit symbols, otherwise _Point
   g_pip = (_Digits == 3 || _Digits == 5) ? 10.0 * _Point : _Point;
   Print("Digits=", _Digits, "  Point=", DoubleToString(_Point, _Digits),
         "  pip=", DoubleToString(g_pip, _Digits));

   //--- Range: clamp the end to the OOS limit
   g_rangeStart = InpRangeStart;
   g_rangeEnd   = InpRangeEnd;
   if(g_rangeEnd > OOS_LAST_ALLOWED)
   {
      Print("WARNING: range end ", FormatTime(InpRangeEnd), " is beyond the sealed OOS limit. Clamped to ",
            TimeToString(OOS_LAST_ALLOWED, TIME_DATE | TIME_SECONDS), ".");
      g_rangeEnd = OOS_LAST_ALLOWED;
   }
   if(g_rangeStart >= g_rangeEnd)
   {
      Print("ERROR: range start must be before range end. Aborting.");
      return;
   }
   if(g_rangeStart < WARMUP_FROM)
   {
      Print("ERROR: range start is earlier than the history request start (", FormatTime(WARMUP_FROM),
            "). Aborting.");
      return;
   }

   MqlDateTime startDt;
   MqlDateTime endDt;
   TimeToStruct(g_rangeStart, startDt);
   TimeToStruct(g_rangeEnd, endDt);
   g_yearBase = startDt.year;
   if(endDt.year - g_yearBase + 1 > MAX_YEARS)
   {
      Print("ERROR: range spans more than ", MAX_YEARS, " calendar years. Aborting.");
      return;
   }

   if(!ParseNList())
      return;

   //--- Load every timeframe once
   InitTfList();
   Print("Loading history (up to ", FormatTime(g_rangeEnd), ") ...");
   for(int k = 0; k < TF_COUNT; k++)
   {
      if(IsStopped()) return;
      LoadTf(k);
   }

   //--- Data-depth report and Step B guidance
   PrintDataDepthReport();
   PrintStepBNotice();

   //--- Real-data cells: timeframe, N, offset (0 then N)
   const int nCount = ArraySize(g_nList);
   ArrayResize(g_cells, TF_COUNT * nCount * 2);
   g_cellCount = 0;

   for(int k = 0; k < TF_COUNT; k++)
   {
      if(IsStopped()) return;

      if(g_data[k].loaded)
         PrepareWorkingReal(k);

      for(int ni = 0; ni < nCount; ni++)
      {
         const int nBars = g_nList[ni];
         for(int o = 0; o < 2; o++)
         {
            const int offset = (o == 0) ? 0 : nBars;

            if(!g_data[k].loaded)
            {
               // No data: write an empty row (data_start_ok=false) rather than skipping silently
               InitCell(g_cells[g_cellCount], k, nBars, offset);
               g_cellCount++;
               continue;
            }

            // Hand-check: H12, N=3, offset 0 - print the first 5 tests
            int handLimit = 0;
            if(g_data[k].label == "H12" && nBars == 3 && offset == 0)
            {
               handLimit = 5;
               Print("---------------- HAND-CHECK: H12, N=3, offset 0 (first 5 tests) ----------------");
            }

            RunCell(k, nBars, offset, g_cells[g_cellCount], handLimit);
            g_cellCount++;

            if(handLimit > 0)
               Print("--------------------------------------------------------------------------------");
         }
      }
      if(g_data[k].loaded)
         Print("  ", g_data[k].label, " done");
   }

   //--- Random-walk self-test
   if(InpRunSelfTest)
      RunRandomWalkSelfTest();

   //--- Tables and sanity
   PrintCompactTable();
   const int sanityFailures = CheckCellSanity();
   Print("Sanity (continuation + reversal + ties = tests): ",
         (sanityFailures == 0 ? "PASS" : "FAIL (" + IntegerToString(sanityFailures) + " cells)"));

   //--- Files
   const string stamp       = BuildStamp();
   const string summaryName = "persist_summary_" + _Symbol + "_" + stamp + ".csv";
   const string byYearName  = "persist_byyear_"  + _Symbol + "_" + stamp + ".csv";
   const bool okSummary     = WriteSummaryCsv(summaryName);
   const bool okByYear      = WriteByYearCsv(byYearName);

   //--- OOS seal confirmation
   Print("---------------- OOS SEAL CHECK ----------------");
   Print("Latest bar open time READ                : ", FormatTime(g_maxTimeRead));
   Print("Latest bar open time USED by a test      : ", FormatTime(g_maxTimeUsed));
   Print("Limit                                    : ", TimeToString(OOS_LAST_ALLOWED, TIME_DATE | TIME_SECONDS));
   Print("OOS seal: ", ((g_maxTimeRead <= OOS_LAST_ALLOWED && g_maxTimeUsed <= OOS_LAST_ALLOWED) ? "PASS" : "FAIL"));

   if(okSummary)
      Print("Summary CSV written: ", summaryName, "  (", g_cellCount, " rows)");
   if(okByYear)
      Print("By-year CSV written: ", byYearName);
   if(okSummary || okByYear)
      Print("Location: ", TerminalInfoString(TERMINAL_DATA_PATH), "\\MQL5\\Files\\");
   if(!okSummary || !okByYear)
      Print("WARNING: at least one CSV was NOT written - see errors above.");

   Print("Total run time: ", (long)(GetTickCount64() - scriptStart) / 1000, " s");
   Print("==================================================================");
}
//+------------------------------------------------------------------+
