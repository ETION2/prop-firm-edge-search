//+------------------------------------------------------------------+
//|  PierceFollowThrough.mq5                                         |
//|  Pierce follow-through test (SCRIPT, measures only, no trading)  |
//|                                                                  |
//|  v1.00: first version. Built from the structure of               |
//|         PersistenceTest v2.00 (symbol list, per-symbol pip size, |
//|         history loading, OOS clamp, issues list, random-walk     |
//|         test, timestamp-only CSV names) and the band maths and   |
//|         "fresh" definition of S1_FreqCounter v2.00.              |
//|         Spec: "Pierce Follow-Through Handoff" V1.1.              |
//|                                                                  |
//|  QUESTION                                                        |
//|    After a close finishes outside its Bollinger Band, does price |
//|    move back toward the band centre, and by how many pips, over  |
//|    the next N bars (N = 1 .. InpMaxHorizon)?                     |
//|                                                                  |
//|  BAND (same as S1_FreqCounter and MT5 iBands)                    |
//|    SMA = mean of the last LEN closes (current bar included)      |
//|    SD  = POPULATION standard deviation of the same LEN closes    |
//|    Upper pierce state: close > SMA + MULT * SD   (strict)        |
//|    Lower pierce state: close < SMA - MULT * SD   (strict)        |
//|    This is the same as z > MULT or z < -MULT, z = (close-SMA)/SD |
//|    If SD is 0 there is no pierce.                                |
//|                                                                  |
//|  EVENT CANDIDATE = FRESH PIERCE                                  |
//|    Bar t is a fresh upper pierce if it is in the upper state and |
//|    bar t-1 was not (same for lower). Freshness is judged on the  |
//|    raw bar series BEFORE any lockout or exclusion. Side = +1     |
//|    (upper) or -1 (lower).                                        |
//|                                                                  |
//|  CANDIDATE PROCESSING, in exactly this order, one bucket each    |
//|    (only candidates that open inside the date range are counted) |
//|    1. RANGE   : bar t+Horizon must exist inside the range, else  |
//|                 n_excl_range.                                    |
//|    2. LOCKOUT : t before nextAllowed -> n_locked_out.            |
//|    3. WEEKEND : any two consecutive bars among t .. t+Horizon    |
//|                 more than 86,400 s apart -> n_excl_weekend.      |
//|    4. ACCEPT  : measured; nextAllowed = t + Horizon.             |
//|    A skipped candidate never sets the lockout. The lockout is    |
//|    run once on the combined (up + down) stream.                  |
//|    Identity: n_raw_fresh = n_locked_out + n_excl_range +         |
//|                            n_excl_weekend + n_events             |
//|                                                                  |
//|  MEASURE, for each accepted event at bar t, side s, N = 1..H     |
//|    capture_N = -s * (close[t+N] - close[t]) / pip                |
//|    Positive = price moved back toward the band centre.           |
//|    Negative = price kept going.                                  |
//|    hit = capture > 0, judged on WHOLE-POINT differences so       |
//|    floating-point noise cannot flip a zero.                      |
//|    ATR(14) = simple average of true range, 14 bars ending at t.  |
//|                                                                  |
//|  VIEWS: all, up, dn. All three come from the SAME accepted set.  |
//|                                                                  |
//|  OOS SEAL                                                        |
//|    Range end is hard-clamped to 2024.12.31 23:59:59 in code.     |
//|    History is only ever requested up to that time.               |
//|                                                                  |
//|  OUTPUT (MQL5/Files), one set per run, all symbols:              |
//|    pierce_summary_<YYYYMMDD_HHMM>.csv                            |
//|    pierce_byyear_<YYYYMMDD_HHMM>.csv   (side "all" only)         |
//|  Rows are appended after each symbol finishes.                   |
//|                                                                  |
//|  The script applies NO pass or fail label to any result.         |
//|  The pass bar is applied elsewhere, after the run.               |
//+------------------------------------------------------------------+
#property copyright "FX pierce follow-through scan"
#property version   "1.00"
#property description "Measures follow-through after a Bollinger Band pierce. Measures only. No trading."
#property script_show_inputs

//--- Hard OOS limit: no bar opened after this time may be read or counted.
const datetime OOS_LAST_ALLOWED = D'2024.12.31 23:59:59';

#define VIEW_ALL        0       // all accepted events
#define VIEW_UP         1       // upper pierces only
#define VIEW_DN         2       // lower pierces only
#define VIEW_COUNT      3

#define MAX_YEARS       40      // maximum calendar years in the range
#define MAX_LEN_VALUES  10      // maximum entries in the LEN list
#define MAX_MULT_VALUES 20      // maximum entries in the MULT list
#define MAX_HORIZON     20      // maximum value of InpMaxHorizon
#define ATR_PERIOD      14      // ATR(14), simple average of true range
#define MIN_EVENTS_YEAR 5       // a year needs this many events to be counted
#define GAP_SECONDS     86400   // weekend / gap rule: more than this between consecutive bars


//=== Inputs ==========================================================
input group "=== Symbols (comma separated, exact broker names) ==="
input string          InpSymbolList = "AUDUSD,NZDUSD,GBPUSD,EURUSD";   // Symbol list

input group "=== Timeframe and grid ==="
input ENUM_TIMEFRAMES InpTimeframe  = PERIOD_H1;                       // Timeframe (one per run)
input string          InpLenList    = "10,20,30,40,50";                // Band lengths LEN (bars)
input string          InpMultList   = "1.8,2.0,2.2,2.4,2.6,2.8,3.0";   // Band multiples MULT
input int             InpMaxHorizon = 10;                              // Horizon N = 1..this (also the lockout length, bars)

input group "=== Data range (end is clamped to 2024.12.31 23:59:59) ==="
input datetime        InpRangeStart = D'2015.01.01 00:00';             // Range start
input datetime        InpRangeEnd   = D'2024.12.31 23:59:59';          // Range end
input int             InpWarmupDays = 60;                              // History requested this many days before the range start

input group "=== Housekeeping ==="
input int             InpLoadTimeoutSec = 120;     // Max seconds to wait for history per symbol
input bool            InpRunSelfTest    = true;    // iBands check, sign check, random-walk test (first symbol that loads)
input int             InpRandomSeed     = 12345;   // Seed for the random-walk self-test


//=== Reference: AUDUSD H1, window 2015.01.01 - 2024.12.31 ============
// A_fresh_total from the earlier S1 counter run (side "all").
// Used only for the regression printout when the run matches those conditions.
const int    REF_LEN[5]    = {10, 20, 30, 40, 50};
const double REF_MULT[7]   = {1.8, 2.0, 2.2, 2.4, 2.6, 2.8, 3.0};
const int    REF_FRESH[35] = {
   6354, 4594, 2934, 1672,  732,  197,    0,     // LEN 10
   4754, 3823, 2876, 2094, 1416,  885,  532,     // LEN 20
   3939, 3070, 2371, 1764, 1279,  892,  590,     // LEN 30
   3489, 2805, 2110, 1548, 1172,  822,  550,     // LEN 40
   3113, 2527, 1953, 1498, 1068,  761,  513      // LEN 50
};
const int    REF_LEN20_MULT20_UP   = 1915;
const int    REF_LEN20_MULT20_DN   = 1908;
const int    REF_LEN20_BARS_IN_RNG = 62189;


//=== Data structures =================================================

// Running statistics for ONE (setting, view, N) combination.
// Mean and spread use Welford's method (numerically safe).
struct Agg
{
   long   n;                       // events measured
   double mean;                    // running mean of capture (pips)
   double m2;                      // running sum of squared deviations from the mean
   long   nPos;                    // events with capture > 0 (whole-point test)
   double sumAtr;                  // sum of capture in ATR units
   long   nAtr;                    // events that had a valid ATR
   double sumRoom;                 // sum of room (pips)
   double sumAbs;                  // sum of |move| (pips)
   long   yrN[MAX_YEARS];          // per-year event count
   double yrSum[MAX_YEARS];        // per-year sum of capture (pips)
   long   yrPos[MAX_YEARS];        // per-year count with capture > 0
};

// Counters for ONE setting (one LEN and one MULT). Arrays are indexed by view.
struct SettingResult
{
   int    len;
   double mult;
   long   nRawFresh[VIEW_COUNT];
   long   nLocked[VIEW_COUNT];
   long   nExclRange[VIEW_COUNT];
   long   nExclWeekend[VIEW_COUNT];
   long   nEvents[VIEW_COUNT];
   long   nOutside;                // bars in range outside the band on EITHER side (monotonic check)
   int    minGap;                  // smallest gap (bars) between accepted events; 0 if fewer than 2
};

// Final numbers worked out from one Agg.
struct AggStats
{
   bool   okMean;                  // at least 1 event
   bool   okSpread;                // at least 2 events (sd, se)
   bool   okT;                     // se > 0
   bool   okAtr;                   // at least 1 event with ATR
   double mean;
   double sd;
   double se;
   double t;
   double hitRate;
   double meanAtr;
   double meanRoom;
   double meanAbs;
};


//=== Global state (g_ prefix) ========================================
//--- Current symbol
string      g_symbol = "";
double      g_point  = 0.0;
int         g_digits = 0;
double      g_pip    = 0.0;               // pip size in price units

//--- Parsed inputs
string      g_symList[];
int         g_lenList[];
double      g_multList[];
int         g_horizon = 10;

//--- Effective range
datetime    g_rangeStart = 0;
datetime    g_rangeEnd   = 0;             // clamped
datetime    g_loadFrom   = 0;             // range start minus warm-up
int         g_yearBase   = 0;             // calendar year of range start

//--- Real history of the current symbol (oldest bar first)
datetime    g_rTime[];
double      g_rHigh[];
double      g_rLow[];
double      g_rClose[];
int         g_rN           = 0;
bool        g_rSyncOk      = false;
bool        g_rStartOk     = false;       // earliest bar is on/before the range start
int         g_rGaps        = 0;           // gaps larger than 5 days
long        g_rBarsInRange = 0;
datetime    g_rServerFirst = 0;

//--- Working arrays: the series being tested (real or synthetic)
datetime    g_wTime[];
double      g_wHigh[];
double      g_wLow[];
double      g_wClose[];
double      g_wAtr[];                     // 0.0 = ATR not available yet
double      g_wTr[];
int         g_wN = 0;
datetime    g_wRangeStart = 0;            // range used by RunGrid (real or synthetic)
datetime    g_wRangeEnd   = 0;
bool        g_wTrackOos   = true;         // update OOS bookkeeping (real data only)

//--- Band arrays for the current LEN (index = bar)
double      g_pre1[];                     // prefix sums of (close - c0)
double      g_pre2[];                     // prefix sums of (close - c0)^2
double      g_c0 = 0.0;
double      g_sma[];
double      g_sd[];                       // < 0 means "not evaluable yet"

//--- Grid results for the current symbol (real data)
SettingResult g_res[];
Agg           g_agg[];
//--- Grid results for self-tests
SettingResult g_testRes[];
Agg           g_testAgg[];

//--- Info about the most recent RunGrid
int         g_gFirstIdx    = -1;
int         g_gLastIdx     = -1;
long        g_gBarsInRange = 0;

//--- Event log (first accepted events of one chosen setting)
int         g_evCount = 0;
int         g_evMax   = 0;
int         g_evIdx[];
int         g_evSide[];
datetime    g_evTime[];
double      g_evClose[];
double      g_evSma[];
double      g_evSd[];
double      g_evCap[];                    // flat: event * MAX_HORIZON + (N-1)

//--- OOS bookkeeping: per symbol and for the whole run
datetime    g_symMaxRead  = 0;
datetime    g_symMaxUsed  = 0;
datetime    g_maxTimeRead = 0;
datetime    g_maxTimeUsed = 0;
bool        g_oosAllPass  = true;

//--- Run control
bool        g_selfTestsDone  = false;     // iBands, sign check, random walk: once
bool        g_handCheckDone  = false;     // hand-check printed once
int         g_checkFailures  = 0;         // bucket identity, all-outside monotonic, lockout, self-tests
int         g_freshRises     = 0;         // informational only
string      g_issues[];

//--- Output files
int         g_hSummary = INVALID_HANDLE;
int         g_hByYear  = INVALID_HANDLE;


//+------------------------------------------------------------------+
//| Small helpers                                                    |
//+------------------------------------------------------------------+
string FormatTime(const datetime t)
{
   return TimeToString(t, TIME_DATE | TIME_MINUTES);
}

// "PERIOD_H1" -> "H1"
string TfLabel(const ENUM_TIMEFRAMES tf)
{
   return StringSubstr(EnumToString(tf), 7);
}

// Number as text, or "nan" when the statistic is undefined.
string NumOrNan(const bool ok, const double v, const int digits)
{
   if(!ok) return "nan";
   return DoubleToString(v, digits);
}

// MULT as text without a long tail of zeros: 1.8000 -> "1.8", 2.25 -> "2.25"
string FormatMult(const double m)
{
   string s = DoubleToString(m, 4);
   while(StringLen(s) > 2 &&
         StringGetCharacter(s, StringLen(s) - 1) == '0' &&
         StringGetCharacter(s, StringLen(s) - 2) != '.')
      s = StringSubstr(s, 0, StringLen(s) - 1);
   return s;
}

string ViewName(const int view)
{
   if(view == VIEW_UP) return "up";
   if(view == VIEW_DN) return "dn";
   return "all";
}

// Remember a problem so it is repeated at the end of the run.
void AddIssue(const string text)
{
   const int size = ArraySize(g_issues);
   ArrayResize(g_issues, size + 1);
   g_issues[size] = text;
}

// Standard normal random number (Box-Muller). Two MathRand() calls per
// uniform draw for finer resolution than 15 bits.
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
//| Agg and setting helpers                                          |
//+------------------------------------------------------------------+
void InitAgg(Agg &a)
{
   a.n       = 0;
   a.mean    = 0.0;
   a.m2      = 0.0;
   a.nPos    = 0;
   a.sumAtr  = 0.0;
   a.nAtr    = 0;
   a.sumRoom = 0.0;
   a.sumAbs  = 0.0;
   for(int y = 0; y < MAX_YEARS; y++)
   {
      a.yrN[y]   = 0;
      a.yrSum[y] = 0.0;
      a.yrPos[y] = 0;
   }
}

void InitSetting(SettingResult &r, const int len, const double mult)
{
   r.len      = len;
   r.mult     = mult;
   r.nOutside = 0;
   r.minGap   = 0;
   for(int v = 0; v < VIEW_COUNT; v++)
   {
      r.nRawFresh[v]    = 0;
      r.nLocked[v]      = 0;
      r.nExclRange[v]   = 0;
      r.nExclWeekend[v] = 0;
      r.nEvents[v]      = 0;
   }
}

// Position of (setting, view, N) inside the flat Agg array. N is 1-based.
int AggIndex(const int settingIdx, const int view, const int n, const int horizon)
{
   return (settingIdx * VIEW_COUNT + view) * horizon + (n - 1);
}

// Add one measured event to one Agg. yi < 0 means "year not tracked".
void AddToAgg(Agg &a, const double capture, const bool isPos,
              const bool atrOk, const double captureAtr,
              const double room, const double absMove, const int yi)
{
   a.n++;
   const double delta = capture - a.mean;
   a.mean += delta / (double)a.n;
   a.m2   += delta * (capture - a.mean);

   if(isPos) a.nPos++;
   if(atrOk)
   {
      a.sumAtr += captureAtr;
      a.nAtr++;
   }
   a.sumRoom += room;
   a.sumAbs  += absMove;

   if(yi >= 0 && yi < MAX_YEARS)
   {
      a.yrN[yi]++;
      a.yrSum[yi] += capture;
      if(isPos) a.yrPos[yi]++;
   }
}

// Final statistics for one Agg. Anything undefined is flagged, never faked.
void CalcAggStats(const Agg &a, AggStats &s)
{
   s.okMean   = false;
   s.okSpread = false;
   s.okT      = false;
   s.okAtr    = false;
   s.mean     = 0.0;
   s.sd       = 0.0;
   s.se       = 0.0;
   s.t        = 0.0;
   s.hitRate  = 0.0;
   s.meanAtr  = 0.0;
   s.meanRoom = 0.0;
   s.meanAbs  = 0.0;

   if(a.n <= 0)
      return;

   s.okMean   = true;
   s.mean     = a.mean;
   s.hitRate  = (double)a.nPos / (double)a.n;
   s.meanRoom = a.sumRoom / (double)a.n;
   s.meanAbs  = a.sumAbs  / (double)a.n;

   if(a.nAtr > 0)
   {
      s.okAtr   = true;
      s.meanAtr = a.sumAtr / (double)a.nAtr;
   }

   if(a.n >= 2)
   {
      double variance = a.m2 / (double)(a.n - 1);      // sample divisor (n-1)
      if(variance < 0.0) variance = 0.0;
      s.sd       = MathSqrt(variance);
      s.se       = s.sd / MathSqrt((double)a.n);
      s.okSpread = true;
      if(s.se > 0.0)
      {
         s.t   = s.mean / s.se;
         s.okT = true;
      }
   }
}

// Among years with at least MIN_EVENTS_YEAR events: years with mean capture
// above 0, years below 0, and years counted. (A year at exactly 0 is in neither group.)
void CountYearSigns(const Agg &a, int &yearsPos, int &yearsNeg, int &yearsCounted)
{
   yearsPos     = 0;
   yearsNeg     = 0;
   yearsCounted = 0;
   for(int y = 0; y < MAX_YEARS; y++)
   {
      if(a.yrN[y] >= MIN_EVENTS_YEAR)
      {
         yearsCounted++;
         const double yearMean = a.yrSum[y] / (double)a.yrN[y];
         if(yearMean > 0.0) yearsPos++;
         if(yearMean < 0.0) yearsNeg++;
      }
   }
}


//+------------------------------------------------------------------+
//| Input parsing                                                    |
//+------------------------------------------------------------------+
// "10,20,30" -> int array. Every value must be >= minValue. No duplicates.
bool ParseIntList(const string text, int &values[], const int maxCount,
                  const int minValue, const string what)
{
   string parts[];
   const int count = StringSplit(text, ',', parts);
   if(count <= 0)
   {
      Print("ERROR: ", what, " list is empty.");
      return false;
   }
   if(count > maxCount)
   {
      Print("ERROR: too many values in the ", what, " list (max ", maxCount, ").");
      return false;
   }

   ArrayResize(values, count);
   for(int i = 0; i < count; i++)
   {
      string s = parts[i];
      StringTrimLeft(s);
      StringTrimRight(s);
      const int v = (int)StringToInteger(s);
      if(StringLen(s) == 0 || v < minValue)
      {
         Print("ERROR: invalid value '", s, "' in the ", what, " list (must be a whole number >= ", minValue, ").");
         return false;
      }
      for(int j = 0; j < i; j++)
      {
         if(values[j] == v)
         {
            Print("ERROR: value ", v, " appears twice in the ", what, " list.");
            return false;
         }
      }
      values[i] = v;
   }
   return true;
}

// "1.8,2.0,2.2" -> double array, parsed directly (no repeated addition, so no drift).
bool ParseDoubleList(const string text, double &values[], const int maxCount, const string what)
{
   string parts[];
   const int count = StringSplit(text, ',', parts);
   if(count <= 0)
   {
      Print("ERROR: ", what, " list is empty.");
      return false;
   }
   if(count > maxCount)
   {
      Print("ERROR: too many values in the ", what, " list (max ", maxCount, ").");
      return false;
   }

   ArrayResize(values, count);
   for(int i = 0; i < count; i++)
   {
      string s = parts[i];
      StringTrimLeft(s);
      StringTrimRight(s);
      const double v = StringToDouble(s);
      if(StringLen(s) == 0 || v <= 0.0)
      {
         Print("ERROR: invalid value '", s, "' in the ", what, " list (must be a number > 0).");
         return false;
      }
      for(int j = 0; j < i; j++)
      {
         if(MathAbs(values[j] - v) < 1.0e-9)
         {
            Print("ERROR: value ", DoubleToString(v, 4), " appears twice in the ", what, " list.");
            return false;
         }
      }
      values[i] = v;
   }
   return true;
}

// "AUDUSD,NZDUSD" -> g_symList. Names are used exactly as typed.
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
//| SelectSymbol - make a symbol available and read ITS point,       |
//| digits and pip size (never the chart's _Point / _Digits).        |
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

   const double point  = SymbolInfoDouble(name, SYMBOL_POINT);
   const int    digits = (int)SymbolInfoInteger(name, SYMBOL_DIGITS);
   if(point <= 0.0)
   {
      Print("SKIP: symbol '", name, "' reports an invalid point size (", DoubleToString(point, 10), ").");
      return false;
   }

   g_symbol = name;
   g_point  = point;
   g_digits = digits;
   // Pip size: 10 * point for 3/5-digit symbols, otherwise point (JPY pairs: 0.01)
   g_pip    = (digits == 3 || digits == 5) ? 10.0 * point : point;

   Print("Symbol ", g_symbol, ": digits=", g_digits,
         "  point=", DoubleToString(g_point, g_digits),
         "  pip=", DoubleToString(g_pip, g_digits));
   return true;
}


//+------------------------------------------------------------------+
//| Release everything held for the current symbol                   |
//+------------------------------------------------------------------+
void FreeSymbolData()
{
   ArrayFree(g_rTime);
   ArrayFree(g_rHigh);
   ArrayFree(g_rLow);
   ArrayFree(g_rClose);
   g_rN = 0;

   ArrayFree(g_wTime);
   ArrayFree(g_wHigh);
   ArrayFree(g_wLow);
   ArrayFree(g_wClose);
   ArrayFree(g_wAtr);
   ArrayFree(g_wTr);
   g_wN = 0;

   ArrayFree(g_pre1);
   ArrayFree(g_pre2);
   ArrayFree(g_sma);
   ArrayFree(g_sd);

   ArrayFree(g_res);
   ArrayFree(g_agg);
   ArrayFree(g_testRes);
   ArrayFree(g_testAgg);

   ArrayFree(g_evIdx);
   ArrayFree(g_evSide);
   ArrayFree(g_evTime);
   ArrayFree(g_evClose);
   ArrayFree(g_evSma);
   ArrayFree(g_evSd);
   ArrayFree(g_evCap);
   g_evCount = 0;
}


//+------------------------------------------------------------------+
//| LoadHistory - load closed bars of the current symbol on          |
//| InpTimeframe from (range start - warm-up) to the clamped end.    |
//|                                                                  |
//| Time-range CopyRates can only ever return bars up to the clamped |
//| end. It is repeated until the bar count has stopped growing AND  |
//| SERIES_SYNCHRONIZED is true, or the timeout is hit. It never     |
//| waits for a tick.                                                |
//+------------------------------------------------------------------+
bool LoadHistory()
{
   MqlRates rates[];
   ArraySetAsSeries(rates, false);               // oldest bar at index 0

   const string label     = TfLabel(InpTimeframe);
   const ulong  limitMs   = (ulong)InpLoadTimeoutSec * 1000;
   const ulong  startTick = GetTickCount64();

   // Touching the series makes the terminal build / download it.
   iTime(g_symbol, InpTimeframe, 0);

   int  copied      = 0;
   int  prevCount   = -1;
   int  stableReads = 0;
   bool synced      = false;
   bool timedOut    = false;

   while(!IsStopped())
   {
      ResetLastError();
      copied = CopyRates(g_symbol, InpTimeframe, g_loadFrom, g_rangeEnd, rates);
      synced = (SeriesInfoInteger(g_symbol, InpTimeframe, SERIES_SYNCHRONIZED) != 0);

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

   g_rSyncOk      = synced;
   g_rServerFirst = (datetime)SeriesInfoInteger(g_symbol, InpTimeframe, SERIES_SERVER_FIRSTDATE);

   if(copied <= 0)
   {
      Print("ERROR: ", g_symbol, " ", label, " - no bars loaded (CopyRates returned ", copied,
            ", error ", GetLastError(), ").");
      AddIssue(g_symbol + " " + label + ": no history loaded, symbol skipped");
      return false;
   }
   if(timedOut)
   {
      Print("WARNING: ", g_symbol, " ", label, " - timeout after ", InpLoadTimeoutSec,
            "s (bars=", copied, ", synchronized=", (synced ? "true" : "false"),
            "). History may be incomplete.");
      AddIssue(g_symbol + " " + label + ": load timed out, history may be incomplete");
   }

   ArrayResize(g_rTime,  copied);
   ArrayResize(g_rHigh,  copied);
   ArrayResize(g_rLow,   copied);
   ArrayResize(g_rClose, copied);
   for(int i = 0; i < copied; i++)
   {
      g_rTime[i]  = rates[i].time;
      g_rHigh[i]  = rates[i].high;
      g_rLow[i]   = rates[i].low;
      g_rClose[i] = rates[i].close;
   }
   g_rN = copied;

   // OOS safety net
   const datetime lastTime = g_rTime[copied - 1];
   if(lastTime > OOS_LAST_ALLOWED)
   {
      Print("FATAL: ", g_symbol, " ", label, " loaded a bar opened at ", FormatTime(lastTime),
            " which is after the OOS limit. Discarding this symbol.");
      AddIssue(g_symbol + ": bar after OOS limit seen, symbol discarded");
      g_rN = 0;
      return false;
   }
   if(lastTime > g_symMaxRead)
      g_symMaxRead = lastTime;

   // Depth statistics
   const long gapLimit = 5 * 86400;
   int  gaps  = 0;
   long inRng = 0;
   for(int i = 0; i < copied; i++)
   {
      const datetime t = g_rTime[i];
      if(t >= g_rangeStart && t <= g_rangeEnd)
         inRng++;
      if(i > 0 && (long)(t - g_rTime[i - 1]) > gapLimit)
         gaps++;
   }
   g_rGaps        = gaps;
   g_rBarsInRange = inRng;
   g_rStartOk     = (g_rTime[0] <= g_rangeStart);

   if(!g_rStartOk)
      AddIssue(g_symbol + " " + label + ": earliest bar " + FormatTime(g_rTime[0]) +
               " is after range start (data_start_ok=false)");
   return true;
}


//+------------------------------------------------------------------+
//| Data-depth report for the current symbol                         |
//+------------------------------------------------------------------+
void PrintDataDepthReport()
{
   const string label = TfLabel(InpTimeframe);
   Print("---------------- DATA-DEPTH REPORT: ", g_symbol, " ", label, " ----------------");
   Print("Range: ", FormatTime(g_rangeStart), " -> ", FormatTime(g_rangeEnd),
         "   history requested from ", FormatTime(g_loadFrom));
   Print("Terminal 'Max bars in chart' (TERMINAL_MAXBARS) = ", TerminalInfoInteger(TERMINAL_MAXBARS));
   Print(g_symbol, " ", label, ": bars=", g_rN,
         "  earliest=", FormatTime(g_rTime[0]),
         "  latest=", FormatTime(g_rTime[g_rN - 1]),
         "  barsInRange=", g_rBarsInRange,
         "  gaps>5d=", g_rGaps,
         "  synchronized=", (g_rSyncOk ? "true" : "false"),
         "  data_start_ok=", (g_rStartOk ? "true" : "false"));

   if(!g_rStartOk)
      Print("   *** WARNING: ", g_symbol, " ", label, " earliest bar (", FormatTime(g_rTime[0]),
            ") is AFTER the range start (", FormatTime(g_rangeStart),
            "). Rows cover only PART of the range and are flagged data_start_ok=false.");

   // Hint: the terminal holds fewer bars than the server has
   const datetime expectedFirst = (g_rServerFirst > g_loadFrom) ? g_rServerFirst : g_loadFrom;
   if(g_rServerFirst > 0 && g_rTime[0] > expectedFirst + 10 * 86400)
      Print("   HINT: server history for ", g_symbol, " ", label, " starts ", FormatTime(g_rServerFirst),
            " but the terminal returned bars only from ", FormatTime(g_rTime[0]),
            ". This may be the 'Max bars in chart' / 'Max bars in history' setting (Tools > Options > Charts).");
   Print("---------------------------------------------------");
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
//| PrepareWorkingReal - copy the real history into the working      |
//| arrays and compute its ATR.                                      |
//+------------------------------------------------------------------+
void PrepareWorkingReal()
{
   g_wN = g_rN;
   ArrayResize(g_wTime,  g_wN);
   ArrayResize(g_wHigh,  g_wN);
   ArrayResize(g_wLow,   g_wN);
   ArrayResize(g_wClose, g_wN);
   for(int i = 0; i < g_wN; i++)
   {
      g_wTime[i]  = g_rTime[i];
      g_wHigh[i]  = g_rHigh[i];
      g_wLow[i]   = g_rLow[i];
      g_wClose[i] = g_rClose[i];
   }
   g_wRangeStart = g_rangeStart;
   g_wRangeEnd   = g_rangeEnd;
   g_wTrackOos   = true;
   ComputeWorkingAtr();
}


//+------------------------------------------------------------------+
//| Band arrays                                                      |
//+------------------------------------------------------------------+
// Prefix sums of the working closes.
//   g_pre1[i+1] = sum of (close[0..i] - c0)
//   g_pre2[i+1] = sum of (close[0..i] - c0)^2
// Subtracting c0 (the first close) keeps the numbers small so the
// variance calculation does not lose precision.
void BuildPrefixSums()
{
   ArrayResize(g_pre1, g_wN + 1);
   ArrayResize(g_pre2, g_wN + 1);

   g_c0      = g_wClose[0];
   g_pre1[0] = 0.0;
   g_pre2[0] = 0.0;
   for(int i = 0; i < g_wN; i++)
   {
      const double d = g_wClose[i] - g_c0;
      g_pre1[i + 1] = g_pre1[i] + d;
      g_pre2[i + 1] = g_pre2[i] + d * d;
   }
}

// SMA and population SD for every bar, for one LEN (uses the prefix sums).
// g_sd[i] = -1 for bars before the first full window.
void ComputeBandArrays(const int len)
{
   ArrayResize(g_sma, g_wN);
   ArrayResize(g_sd,  g_wN);

   for(int i = 0; i < g_wN; i++)
   {
      if(i < len - 1)
      {
         g_sma[i] = 0.0;
         g_sd[i]  = -1.0;
         continue;
      }

      const double sum1 = g_pre1[i + 1] - g_pre1[i + 1 - len];   // sum of shifted closes
      const double sum2 = g_pre2[i + 1] - g_pre2[i + 1 - len];   // sum of squared shifted closes

      const double meanShifted = sum1 / len;
      double variance = sum2 / len - meanShifted * meanShifted;
      if(variance < 0.0)
         variance = 0.0;                  // guard against tiny negative rounding error

      g_sma[i] = g_c0 + meanShifted;
      g_sd[i]  = MathSqrt(variance);      // population SD (divisor len)
   }
}


//+------------------------------------------------------------------+
//| ProcessSetting - one (LEN, MULT) on the working arrays.          |
//| Walks every bar from the first full band window, so the status   |
//| of the bar just before the range start is real. Only bars that   |
//| open inside the range are counted.                               |
//+------------------------------------------------------------------+
void ProcessSetting(const int settingIdx, const int len, const double mult,
                    const int horizon, const int firstIdx, const int lastIdx,
                    SettingResult &res, Agg &aggs[],
                    const bool logThis, const int logMax)
{
   InitSetting(res, len, mult);

   bool prevUp       = false;      // previous bar in the upper state?
   bool prevDn       = false;
   int  nextAllowed  = 0;          // first bar index allowed to start a new event
   int  lastAccepted = -1;         // bar index of the previous accepted event

   for(int i = len - 1; i <= lastIdx; i++)
   {
      //--- Pierce state of bar i
      const double c   = g_wClose[i];
      const double sdv = g_sd[i];
      bool outUp = false;
      bool outDn = false;
      if(sdv > 0.0)                                   // SD of 0 means no pierce
      {
         outUp = (c > g_sma[i] + mult * sdv);
         outDn = (c < g_sma[i] - mult * sdv);
      }
      const bool freshUp = (outUp && !prevUp);
      const bool freshDn = (outDn && !prevDn);
      prevUp = outUp;
      prevDn = outDn;

      //--- Bars before the range start only serve to judge freshness
      if(i < firstIdx)
         continue;

      if(outUp || outDn)
         res.nOutside++;

      if(!freshUp && !freshDn)
         continue;

      //--- This bar is an event candidate
      const int side     = freshUp ? 1 : -1;
      const int sideView = freshUp ? VIEW_UP : VIEW_DN;
      res.nRawFresh[VIEW_ALL]++;
      res.nRawFresh[sideView]++;

      // Step 1: RANGE - bar t+Horizon must exist inside the range
      if(i + horizon > lastIdx)
      {
         res.nExclRange[VIEW_ALL]++;
         res.nExclRange[sideView]++;
         continue;
      }

      // Step 2: LOCKOUT - only accepted events set it
      if(i < nextAllowed)
      {
         res.nLocked[VIEW_ALL]++;
         res.nLocked[sideView]++;
         continue;
      }

      // Step 3: WEEKEND / GAP - any two consecutive bars among t .. t+Horizon too far apart
      bool spans = false;
      for(int j = i + 1; j <= i + horizon; j++)
      {
         if((long)(g_wTime[j] - g_wTime[j - 1]) > GAP_SECONDS)
         {
            spans = true;
            break;
         }
      }
      if(spans)
      {
         res.nExclWeekend[VIEW_ALL]++;
         res.nExclWeekend[sideView]++;
         continue;
      }

      //--- Step 4: ACCEPT
      nextAllowed = i + horizon;
      if(lastAccepted >= 0)
      {
         const int gap = i - lastAccepted;
         if(res.minGap == 0 || gap < res.minGap)
            res.minGap = gap;
      }
      lastAccepted = i;
      res.nEvents[VIEW_ALL]++;
      res.nEvents[sideView]++;

      if(g_wTrackOos && g_wTime[i + horizon] > g_symMaxUsed)
         g_symMaxUsed = g_wTime[i + horizon];

      // Quantities that do not depend on N
      const double room  = MathAbs(c - g_sma[i]) / g_pip;
      const double atr   = g_wAtr[i];
      const bool   atrOk = (atr > 0.0);

      // Calendar year of the open time of bar t (for per-year tallies)
      MqlDateTime dt;
      TimeToStruct(g_wTime[i], dt);
      int yi = dt.year - g_yearBase;
      if(yi < 0 || yi >= MAX_YEARS)
         yi = -1;

      // Event log (hand-check and sign check)
      const bool logIt = (logThis && g_evCount < logMax);
      if(logIt)
      {
         g_evIdx[g_evCount]   = i;
         g_evSide[g_evCount]  = side;
         g_evTime[g_evCount]  = g_wTime[i];
         g_evClose[g_evCount] = c;
         g_evSma[g_evCount]   = g_sma[i];
         g_evSd[g_evCount]    = sdv;
      }

      // Measure every horizon
      for(int n = 1; n <= horizon; n++)
      {
         const double diff    = g_wClose[i + n] - c;
         const double capture = -(double)side * diff / g_pip;      // + = back toward the centre
         const long   pts     = (long)MathRound(diff / g_point);   // whole points: no float noise
         const bool   isPos   = (-(long)side * pts > 0);
         const double absMove = MathAbs(diff) / g_pip;
         double captureAtr    = 0.0;
         if(atrOk)
            captureAtr = -(double)side * diff / atr;

         AddToAgg(aggs[AggIndex(settingIdx, VIEW_ALL, n, horizon)],
                  capture, isPos, atrOk, captureAtr, room, absMove, yi);
         AddToAgg(aggs[AggIndex(settingIdx, sideView, n, horizon)],
                  capture, isPos, atrOk, captureAtr, room, absMove, yi);

         if(logIt)
            g_evCap[g_evCount * MAX_HORIZON + (n - 1)] = capture;
      }
      if(logIt)
         g_evCount++;
   }
}


//+------------------------------------------------------------------+
//| RunGrid - every LEN x MULT on the working arrays.                |
//| Bands are computed once per LEN and reused for every MULT.       |
//| logLen / logMult / logMax: record the first accepted events of   |
//| that one setting in the event log (logMax = 0 for none).         |
//+------------------------------------------------------------------+
void RunGrid(const int &lens[], const double &mults[], const int horizon,
             SettingResult &res[], Agg &aggs[],
             const int logLen, const double logMult, const int logMax)
{
   const int lenCount     = ArraySize(lens);
   const int multCount    = ArraySize(mults);
   const int settingCount = lenCount * multCount;

   ArrayResize(res,  settingCount);
   ArrayResize(aggs, settingCount * VIEW_COUNT * horizon);
   for(int k = 0; k < ArraySize(aggs); k++)
      InitAgg(aggs[k]);
   for(int li = 0; li < lenCount; li++)
      for(int mi = 0; mi < multCount; mi++)
         InitSetting(res[li * multCount + mi], lens[li], mults[mi]);

   // Event log set-up
   g_evCount = 0;
   g_evMax   = logMax;
   if(logMax > 0)
   {
      ArrayResize(g_evIdx,   logMax);
      ArrayResize(g_evSide,  logMax);
      ArrayResize(g_evTime,  logMax);
      ArrayResize(g_evClose, logMax);
      ArrayResize(g_evSma,   logMax);
      ArrayResize(g_evSd,    logMax);
      ArrayResize(g_evCap,   logMax * MAX_HORIZON);
   }

   // First bar opening on/after the range start, last bar opening on/before the range end
   int firstIdx = -1;
   for(int i = 0; i < g_wN; i++)
   {
      if(g_wTime[i] >= g_wRangeStart) { firstIdx = i; break; }
   }
   int lastIdx = -1;
   for(int i = g_wN - 1; i >= 0; i--)
   {
      if(g_wTime[i] <= g_wRangeEnd) { lastIdx = i; break; }
   }
   g_gFirstIdx    = firstIdx;
   g_gLastIdx     = lastIdx;
   g_gBarsInRange = 0;
   if(firstIdx < 0 || lastIdx < 0 || lastIdx < firstIdx)
      return;                                      // nothing inside the range
   g_gBarsInRange = (long)(lastIdx - firstIdx + 1);

   if(g_wTrackOos && g_wTime[lastIdx] > g_symMaxUsed)
      g_symMaxUsed = g_wTime[lastIdx];

   BuildPrefixSums();
   for(int li = 0; li < lenCount; li++)
   {
      ComputeBandArrays(lens[li]);
      for(int mi = 0; mi < multCount; mi++)
      {
         const int  s       = li * multCount + mi;
         const bool logThis = (logMax > 0 && lens[li] == logLen && MathAbs(mults[mi] - logMult) < 1.0e-9);
         ProcessSetting(s, lens[li], mults[mi], horizon, firstIdx, lastIdx, res[s], aggs, logThis, logMax);
      }
   }
}


//+------------------------------------------------------------------+
//| Validation: warm-up                                              |
//| The bar just before the range start needs a full band window so  |
//| the freshness of the first in-range bar is real.                 |
//+------------------------------------------------------------------+
void CheckWarmup()
{
   if(g_gFirstIdx < 0)
   {
      Print("WARNING: ", g_symbol, " has no bar inside the range.");
      AddIssue(g_symbol + ": no bar inside the range, all rows empty");
      return;
   }
   for(int li = 0; li < ArraySize(g_lenList); li++)
   {
      if(g_gFirstIdx < g_lenList[li])
      {
         Print("WARNING: ", g_symbol, " LEN ", g_lenList[li], ": only ", g_gFirstIdx,
               " bars before the range start. Freshness of the first in-range bars is not fully judged. Raise InpWarmupDays.");
         AddIssue(g_symbol + " LEN " + IntegerToString(g_lenList[li]) + ": warm-up too short (raise InpWarmupDays)");
      }
   }
   if(g_gFirstIdx < ATR_PERIOD)
      AddIssue(g_symbol + ": warm-up shorter than ATR(14); early events have no ATR value");
}


//+------------------------------------------------------------------+
//| Validation: bucket identity, all-outside monotonic, lockout      |
//+------------------------------------------------------------------+
// n_raw_fresh = n_locked_out + n_excl_range + n_excl_weekend + n_events,
// for each view; and the "all" view equals up + dn in every bucket.
int CheckBucketIdentity(const SettingResult &res[])
{
   int failures = 0;
   for(int s = 0; s < ArraySize(res); s++)
   {
      for(int v = 0; v < VIEW_COUNT; v++)
      {
         const long sum = res[s].nLocked[v] + res[s].nExclRange[v] + res[s].nExclWeekend[v] + res[s].nEvents[v];
         if(sum != res[s].nRawFresh[v])
         {
            failures++;
            Print("  IDENTITY FAIL: ", g_symbol, " LEN ", res[s].len, " MULT ", FormatMult(res[s].mult),
                  " view ", ViewName(v), "  raw=", res[s].nRawFresh[v], " but buckets sum to ", sum);
         }
      }
      const bool allEqualsParts =
         (res[s].nRawFresh[VIEW_ALL]    == res[s].nRawFresh[VIEW_UP]    + res[s].nRawFresh[VIEW_DN]) &&
         (res[s].nLocked[VIEW_ALL]      == res[s].nLocked[VIEW_UP]      + res[s].nLocked[VIEW_DN]) &&
         (res[s].nExclRange[VIEW_ALL]   == res[s].nExclRange[VIEW_UP]   + res[s].nExclRange[VIEW_DN]) &&
         (res[s].nExclWeekend[VIEW_ALL] == res[s].nExclWeekend[VIEW_UP] + res[s].nExclWeekend[VIEW_DN]) &&
         (res[s].nEvents[VIEW_ALL]      == res[s].nEvents[VIEW_UP]      + res[s].nEvents[VIEW_DN]);
      if(!allEqualsParts)
      {
         failures++;
         Print("  IDENTITY FAIL: ", g_symbol, " LEN ", res[s].len, " MULT ", FormatMult(res[s].mult),
               " view 'all' is not up + dn");
      }
   }
   return failures;
}

// For a fixed LEN, the count of ALL bars outside the band (either side) must
// never rise as MULT rises: a larger band sits inside the next smaller one.
// That is the ERROR check. A rise in the FRESH count is legitimate (a long run
// outside a narrow band can split into several first-crossings of a wider one),
// so it is printed as information only.
int CheckMonotonic(const SettingResult &res[])
{
   const int lenCount  = ArraySize(g_lenList);
   const int multCount = ArraySize(g_multList);
   int errors = 0;
   int shown  = 0;

   for(int li = 0; li < lenCount; li++)
   {
      // ERROR check: every pair with mult(a) < mult(b)
      for(int a = 0; a < multCount; a++)
      {
         for(int b = 0; b < multCount; b++)
         {
            if(g_multList[a] >= g_multList[b])
               continue;
            if(res[li * multCount + b].nOutside > res[li * multCount + a].nOutside)
            {
               errors++;
               Print("  MONOTONIC ERROR: ", g_symbol, " LEN ", g_lenList[li], " all-outside count rises from MULT ",
                     FormatMult(g_multList[a]), " (", res[li * multCount + a].nOutside, ") to MULT ",
                     FormatMult(g_multList[b]), " (", res[li * multCount + b].nOutside, ")");
            }
         }
      }

      // INFO only: fresh count of the next MULT in the list is higher
      for(int m = 0; m + 1 < multCount; m++)
      {
         if(g_multList[m + 1] <= g_multList[m])
            continue;
         const long f1 = res[li * multCount + m].nRawFresh[VIEW_ALL];
         const long f2 = res[li * multCount + m + 1].nRawFresh[VIEW_ALL];
         if(f2 > f1)
         {
            g_freshRises++;
            if(shown < 10)
            {
               Print("  INFO (not an error): ", g_symbol, " LEN ", g_lenList[li], " fresh count rises from MULT ",
                     FormatMult(g_multList[m]), " (", f1, ") to MULT ", FormatMult(g_multList[m + 1]), " (", f2, ")");
               shown++;
            }
         }
      }
   }
   return errors;
}

// No two accepted events may be closer than the horizon. Prints the smallest gap found.
int CheckLockout(const SettingResult &res[])
{
   int smallest = 0;
   int failures = 0;
   for(int s = 0; s < ArraySize(res); s++)
   {
      if(res[s].minGap > 0 && (smallest == 0 || res[s].minGap < smallest))
         smallest = res[s].minGap;
      if(res[s].minGap > 0 && res[s].minGap < g_horizon)
      {
         failures++;
         Print("  LOCKOUT FAIL: ", g_symbol, " LEN ", res[s].len, " MULT ", FormatMult(res[s].mult),
               " has accepted events only ", res[s].minGap, " bars apart (horizon ", g_horizon, ")");
      }
   }
   Print(g_symbol, " lockout check: smallest gap between accepted events = ", smallest,
         " bars (must be >= ", g_horizon, ")  -> ", (failures == 0 ? "PASS" : "FAIL"));
   return failures;
}


//+------------------------------------------------------------------+
//| Regression against the earlier AUDUSD counter run.               |
//| Compares n_raw_fresh (view all) with the counter's A_fresh_total.|
//| Printed as differences only. No pass or fail verdict is given:   |
//| a few events can differ after a history refresh.                 |
//+------------------------------------------------------------------+
void CheckRegressionVsCounter()
{
   Print("---------------- REGRESSION vs S1 counter (AUDUSD H1 2015-2024) ----------------");
   if(!(g_symbol == "AUDUSD" && InpTimeframe == PERIOD_H1 &&
        g_rangeStart == D'2015.01.01 00:00' && g_rangeEnd == OOS_LAST_ALLOWED))
   {
      Print("Skipped: needs symbol AUDUSD, timeframe H1, range 2015.01.01 00:00 to 2024.12.31 23:59:59.");
      Print("--------------------------------------------------------------------------------");
      return;
   }

   const int lenCount  = ArraySize(g_lenList);
   const int multCount = ArraySize(g_multList);
   int  compared = 0;
   int  exact    = 0;
   long maxAbs   = 0;

   for(int ri = 0; ri < 5; ri++)
   {
      for(int rj = 0; rj < 7; rj++)
      {
         int li = -1;
         int mi = -1;
         for(int a = 0; a < lenCount; a++)
            if(g_lenList[a] == REF_LEN[ri]) li = a;
         for(int b = 0; b < multCount; b++)
            if(MathAbs(g_multList[b] - REF_MULT[rj]) < 1.0e-9) mi = b;
         if(li < 0 || mi < 0)
            continue;                                   // this reference cell is not in the current grid

         const long ours = g_res[li * multCount + mi].nRawFresh[VIEW_ALL];
         const long ref  = REF_FRESH[ri * 7 + rj];
         const long diff = ours - ref;
         compared++;
         if(diff == 0)
            exact++;
         else
         {
            Print("  DIFF: LEN ", REF_LEN[ri], " MULT ", FormatMult(REF_MULT[rj]),
                  "  ours=", ours, "  counter=", ref, "  difference=", diff);
            if(MathAbs((double)diff) > (double)maxAbs)
               maxAbs = (long)MathAbs((double)diff);
         }
      }
   }
   Print("Cells compared: ", compared, "   exact matches: ", exact, "   differing: ", compared - exact,
         "   largest |difference|: ", maxAbs);
   Print("(A difference of a few events can come from a history refresh. Anything larger must be explained.)");

   // LEN 20, MULT 2.0 detail
   int li20 = -1;
   int mi20 = -1;
   for(int a = 0; a < lenCount; a++)
      if(g_lenList[a] == 20) li20 = a;
   for(int b = 0; b < multCount; b++)
      if(MathAbs(g_multList[b] - 2.0) < 1.0e-9) mi20 = b;
   if(li20 >= 0 && mi20 >= 0)
   {
      const int s = li20 * multCount + mi20;
      Print("LEN 20 MULT 2.0: fresh up ", g_res[s].nRawFresh[VIEW_UP], " (counter ", REF_LEN20_MULT20_UP, ")",
            "   fresh dn ", g_res[s].nRawFresh[VIEW_DN], " (counter ", REF_LEN20_MULT20_DN, ")",
            "   bars in range ", g_gBarsInRange, " (counter ", REF_LEN20_BARS_IN_RNG, ")");
   }
   Print("--------------------------------------------------------------------------------");
}


//+------------------------------------------------------------------+
//| Scale check: mean |close-to-close change| in pips over the range |
//| (the "handful of pips" check on H1) plus the pierce-event scale. |
//+------------------------------------------------------------------+
void PrintScaleCheck()
{
   double sumAbs = 0.0;
   long   count  = 0;
   for(int i = 1; i < g_wN; i++)
   {
      if(g_wTime[i] >= g_wRangeStart && g_wTime[i] <= g_wRangeEnd)
      {
         sumAbs += MathAbs(g_wClose[i] - g_wClose[i - 1]) / g_pip;
         count++;
      }
   }
   Print(g_symbol, " scale check: pip=", DoubleToString(g_pip, g_digits),
         "   mean |1-bar close change| over the range = ",
         (count > 0 ? DoubleToString(sumAbs / (double)count, 2) : "nan"), " pips",
         "  (H1 on the major pairs: a handful of pips; a JPY pair must use pip 0.01)");

   // mean_abs_move_pips at N=1 for LEN 20 / MULT 2.0, if that setting exists
   const int multCount = ArraySize(g_multList);
   for(int li = 0; li < ArraySize(g_lenList); li++)
   {
      if(g_lenList[li] != 20)
         continue;
      for(int mi = 0; mi < multCount; mi++)
      {
         if(MathAbs(g_multList[mi] - 2.0) > 1.0e-9)
            continue;
         AggStats st;
         CalcAggStats(g_agg[AggIndex(li * multCount + mi, VIEW_ALL, 1, g_horizon)], st);
         Print(g_symbol, " scale check: mean_abs_move_pips at N=1 after a pierce (LEN 20, MULT 2.0) = ",
               NumOrNan(st.okMean, st.meanAbs, 2));
      }
   }
}


//+------------------------------------------------------------------+
//| Hand-check: first accepted events of LEN 20 / MULT 2.0           |
//+------------------------------------------------------------------+
void PrintHandCheck()
{
   Print("---------------- HAND-CHECK: ", g_symbol, " LEN 20 MULT 2.0 (first ", g_evCount, " accepted events) ----------------");
   if(g_evCount == 0)
   {
      Print("No accepted events logged (LEN 20 / MULT 2.0 must be in the grid).");
      Print("--------------------------------------------------------------------------------");
      return;
   }

   const int midN = MathMin(5, g_horizon);          // the "+5" column, or the horizon if it is shorter
   for(int e = 0; e < g_evCount; e++)
   {
      const int    i = g_evIdx[e];
      const double z = (g_evClose[e] - g_evSma[e]) / g_evSd[e];
      Print("  event#", e + 1, "  ", FormatTime(g_evTime[e]), "  side=", (g_evSide[e] > 0 ? "UP" : "DN"),
            "  close=", DoubleToString(g_evClose[e], g_digits),
            "  SMA=", DoubleToString(g_evSma[e], g_digits + 1),
            "  SD=", DoubleToString(g_evSd[e], g_digits + 1),
            "  z=", DoubleToString(z, 3));
      Print("      close[+1]=", DoubleToString(g_wClose[i + 1], g_digits),
            "  close[+", midN, "]=", DoubleToString(g_wClose[i + midN], g_digits),
            "  close[+", g_horizon, "]=", DoubleToString(g_wClose[i + g_horizon], g_digits),
            "   capture[+1]=", DoubleToString(g_evCap[e * MAX_HORIZON + 0], 2),
            "  capture[+", midN, "]=", DoubleToString(g_evCap[e * MAX_HORIZON + (midN - 1)], 2),
            "  capture[+", g_horizon, "]=", DoubleToString(g_evCap[e * MAX_HORIZON + (g_horizon - 1)], 2), " pips");
   }
   Print("--------------------------------------------------------------------------------");
}


//+------------------------------------------------------------------+
//| iBands cross-check (once, first symbol that loads).              |
//| LEN 20, MULT 2.0 on InpTimeframe. Compares our SMA and SD with   |
//| MT5's built-in indicator, bar by bar. Uses the real working      |
//| arrays, so it must run before the synthetic tests.               |
//+------------------------------------------------------------------+
void RunIBandsSelfTest()
{
   Print("---------------- iBands CROSS-CHECK on ", g_symbol, " ", TfLabel(InpTimeframe), " (LEN 20, MULT 2.0) ----------------");

   const int    len       = 20;
   const double mult      = 2.0;
   const double tolerance = 1.0e-7;

   if(g_wN <= len)
   {
      Print("CROSS-CHECK SKIPPED: not enough bars.");
      return;
   }

   const int handle = iBands(g_symbol, InpTimeframe, len, 0, mult, PRICE_CLOSE);
   if(handle == INVALID_HANDLE)
   {
      Print("CROSS-CHECK FAILED: iBands handle could not be created. Error ", GetLastError());
      g_checkFailures++;
      return;
   }

   // Wait until the indicator has calculated at least as many bars as we loaded
   const ulong limitMs   = (ulong)InpLoadTimeoutSec * 1000;
   const ulong startTick = GetTickCount64();
   while(BarsCalculated(handle) < g_wN && !IsStopped())
   {
      if(GetTickCount64() - startTick > limitMs)
         break;
      Sleep(500);
   }

   double base[];
   double up[];
   double lo[];
   ArraySetAsSeries(base, false);
   ArraySetAsSeries(up,   false);
   ArraySetAsSeries(lo,   false);

   // Buffer 0 = middle line (SMA), 1 = upper band, 2 = lower band. Same time range as our data.
   const int copiedBase = CopyBuffer(handle, 0, g_loadFrom, g_rangeEnd, base);
   const int copiedUp   = CopyBuffer(handle, 1, g_loadFrom, g_rangeEnd, up);
   const int copiedLo   = CopyBuffer(handle, 2, g_loadFrom, g_rangeEnd, lo);
   if(copiedBase != g_wN || copiedUp != g_wN || copiedLo != g_wN)
   {
      Print("CROSS-CHECK FAILED: iBands returned ", copiedBase, "/", copiedUp, "/", copiedLo,
            " values but we loaded ", g_wN, " bars. Cannot compare.");
      g_checkFailures++;
      IndicatorRelease(handle);
      return;
   }

   BuildPrefixSums();
   ComputeBandArrays(len);

   double maxDiffSma  = 0.0;
   double maxDiffSd   = 0.0;
   int    statusDiffs = 0;
   for(int i = len - 1; i < g_wN; i++)
   {
      const double dSma = MathAbs(g_sma[i] - base[i]);
      const double dSd  = MathAbs(g_sd[i] - (up[i] - base[i]) / mult);     // iBands upper = SMA + mult * SD
      if(dSma > maxDiffSma) maxDiffSma = dSma;
      if(dSd  > maxDiffSd)  maxDiffSd  = dSd;

      const double c = g_wClose[i];
      const bool oursUp = (g_sd[i] > 0.0 && c > g_sma[i] + mult * g_sd[i]);
      const bool oursDn = (g_sd[i] > 0.0 && c < g_sma[i] - mult * g_sd[i]);
      if((oursUp != (c > up[i])) || (oursDn != (c < lo[i])))
         statusDiffs++;
   }

   const bool ok = (maxDiffSma <= tolerance && maxDiffSd <= tolerance);
   Print("Max |SMA diff| = ", DoubleToString(maxDiffSma, 12), "   Max |SD diff| = ", DoubleToString(maxDiffSd, 12),
         "   tolerance = ", DoubleToString(tolerance, 9), "  -> ", (ok ? "PASS" : "FAIL"));
   Print("Bars where outside status differs between methods: ", statusDiffs,
         "  (a few can come from a close sitting almost exactly on a band; many means a bug)");
   if(!ok)
      g_checkFailures++;

   IndicatorRelease(handle);
   Print("---------------------------------------------------------------------------");
}


//+------------------------------------------------------------------+
//| Sign check (once): hand-built series, same event code.           |
//|   bars 0-39   quiet (alternating 0 / 1 pip)                      |
//|   bar 40      jumps +100 pips (upper pierce), then falls back    |
//|               5 pips per bar                                     |
//|   bars 61-100 quiet again                                        |
//|   bar 101     jumps -100 pips (lower pierce), then rises back    |
//|               5 pips per bar                                     |
//| Expected: the first upper event is bar 40 and the first lower    |
//| event is bar 101, both with capture +5, +10, +15 pips at N=1..3. |
//+------------------------------------------------------------------+
void RunSignCheck()
{
   Print("---------------- SIGN CHECK (hand-built series) ----------------");

   const int n = 160;
   g_wN = n;
   ArrayResize(g_wTime,  n);
   ArrayResize(g_wHigh,  n);
   ArrayResize(g_wLow,   n);
   ArrayResize(g_wClose, n);

   const datetime t0 = D'2020.01.06 00:00';          // a Monday; 160 hourly bars never reach a weekend
   for(int i = 0; i < n; i++)
   {
      double pips = 0.0;
      if(i <= 39)       pips = (i % 2 == 0) ? 0.0 : 1.0;
      else if(i <= 60)  pips = 100.0 - 5.0 * (double)(i - 40);
      else if(i <= 100) pips = (i % 2 == 0) ? 0.0 : 1.0;
      else if(i <= 121) pips = -100.0 + 5.0 * (double)(i - 101);
      else              pips = (i % 2 == 0) ? 0.0 : 1.0;

      g_wTime[i]  = t0 + i * 3600;
      g_wClose[i] = 1.0 + pips * g_pip;
      g_wHigh[i]  = g_wClose[i];
      g_wLow[i]   = g_wClose[i];
   }
   g_wRangeStart = g_wTime[0];
   g_wRangeEnd   = g_wTime[n - 1];
   g_wTrackOos   = false;                            // synthetic times must not touch the OOS bookkeeping
   ComputeWorkingAtr();

   int    lens[1];
   double mults[1];
   lens[0]  = 10;
   mults[0] = 2.0;
   RunGrid(lens, mults, 3, g_testRes, g_testAgg, 10, 2.0, 10);

   int firstUp = -1;
   int firstDn = -1;
   for(int e = 0; e < g_evCount; e++)
   {
      if(g_evSide[e] > 0 && firstUp < 0) firstUp = e;
      if(g_evSide[e] < 0 && firstDn < 0) firstDn = e;
   }

   bool upOk = false;
   bool dnOk = false;
   if(firstUp >= 0)
      upOk = (g_evIdx[firstUp] == 40 &&
              MathAbs(g_evCap[firstUp * MAX_HORIZON + 0] -  5.0) < 1.0e-6 &&
              MathAbs(g_evCap[firstUp * MAX_HORIZON + 1] - 10.0) < 1.0e-6 &&
              MathAbs(g_evCap[firstUp * MAX_HORIZON + 2] - 15.0) < 1.0e-6);
   if(firstDn >= 0)
      dnOk = (g_evIdx[firstDn] == 101 &&
              MathAbs(g_evCap[firstDn * MAX_HORIZON + 0] -  5.0) < 1.0e-6 &&
              MathAbs(g_evCap[firstDn * MAX_HORIZON + 1] - 10.0) < 1.0e-6 &&
              MathAbs(g_evCap[firstDn * MAX_HORIZON + 2] - 15.0) < 1.0e-6);

   if(firstUp >= 0)
      Print("Upper pierce: bar ", g_evIdx[firstUp], "  capture N=1,2,3 = ",
            DoubleToString(g_evCap[firstUp * MAX_HORIZON + 0], 2), ", ",
            DoubleToString(g_evCap[firstUp * MAX_HORIZON + 1], 2), ", ",
            DoubleToString(g_evCap[firstUp * MAX_HORIZON + 2], 2), " pips (expected bar 40, +5, +10, +15)  -> ",
            (upOk ? "PASS" : "FAIL"));
   else
      Print("Upper pierce: no accepted event found  -> FAIL");

   if(firstDn >= 0)
      Print("Lower pierce: bar ", g_evIdx[firstDn], "  capture N=1,2,3 = ",
            DoubleToString(g_evCap[firstDn * MAX_HORIZON + 0], 2), ", ",
            DoubleToString(g_evCap[firstDn * MAX_HORIZON + 1], 2), ", ",
            DoubleToString(g_evCap[firstDn * MAX_HORIZON + 2], 2), " pips (expected bar 101, +5, +10, +15)  -> ",
            (dnOk ? "PASS" : "FAIL"));
   else
      Print("Lower pierce: no accepted event found  -> FAIL");

   if(!upOk || !dnOk)
      g_checkFailures++;
   Print("----------------------------------------------------------------");
}


//+------------------------------------------------------------------+
//| Random-walk self-test (once, first symbol that loads).           |
//| Synthetic closes (normal returns, step size = real volatility),  |
//| the same number of bars, evenly spaced times (no weekends).      |
//| Same event and measurement code. Mean capture should sit near 0  |
//| at every N and t should centre on 0 with no systematic sign.     |
//| Cells share one walk, so they are not independent.               |
//+------------------------------------------------------------------+
void RunRandomWalkSelfTest()
{
   Print("---------------- RANDOM-WALK SELF-TEST on ", g_symbol, " (seed ", InpRandomSeed, ") ----------------");
   MathSrand((uint)InpRandomSeed);

   // Step size = standard deviation of the real close-to-close change
   double sum  = 0.0;
   double sum2 = 0.0;
   for(int i = 1; i < g_rN; i++)
   {
      const double d = g_rClose[i] - g_rClose[i - 1];
      sum  += d;
      sum2 += d * d;
   }
   const double count = (double)(g_rN - 1);
   double variance = (count > 0.0) ? (sum2 / count - (sum / count) * (sum / count)) : 0.0;
   if(variance < 0.0) variance = 0.0;
   const double sigma = MathSqrt(variance);

   // Index of the first real bar inside the range: the synthetic range starts at the same index
   int realFirst = 0;
   for(int i = 0; i < g_rN; i++)
   {
      if(g_rTime[i] >= g_rangeStart) { realFirst = i; break; }
   }

   g_wN = g_rN;
   ArrayResize(g_wTime,  g_wN);
   ArrayResize(g_wHigh,  g_wN);
   ArrayResize(g_wLow,   g_wN);
   ArrayResize(g_wClose, g_wN);

   const int step = PeriodSeconds(InpTimeframe);
   for(int i = 0; i < g_wN; i++)
   {
      g_wTime[i] = g_rTime[0] + i * step;             // evenly spaced: no weekend gaps
      if(i == 0)
      {
         g_wClose[i] = g_rClose[0];
         g_wHigh[i]  = g_wClose[i];
         g_wLow[i]   = g_wClose[i];
      }
      else
      {
         g_wClose[i] = NormalizeDouble(g_wClose[i - 1] + sigma * RandNormal(), g_digits);
         g_wHigh[i]  = MathMax(g_wClose[i], g_wClose[i - 1]);
         g_wLow[i]   = MathMin(g_wClose[i], g_wClose[i - 1]);
      }
   }
   g_wRangeStart = g_wTime[realFirst];
   g_wRangeEnd   = g_wTime[g_wN - 1];
   g_wTrackOos   = false;                            // synthetic times must not touch the OOS bookkeeping
   ComputeWorkingAtr();

   RunGrid(g_lenList, g_multList, g_horizon, g_testRes, g_testAgg, 0, 0.0, 0);

   int    cells      = 0;
   int    cellsAbsT2 = 0;
   double sumT       = 0.0;
   double maxAbsMean = 0.0;
   double maxAbsT    = 0.0;
   for(int s = 0; s < ArraySize(g_testRes); s++)
   {
      for(int n = 1; n <= g_horizon; n++)
      {
         AggStats st;
         CalcAggStats(g_testAgg[AggIndex(s, VIEW_ALL, n, g_horizon)], st);
         if(!st.okT)
            continue;
         cells++;
         sumT += st.t;
         if(MathAbs(st.t) > 2.0) cellsAbsT2++;
         if(MathAbs(st.t) > maxAbsT) maxAbsT = MathAbs(st.t);
         if(MathAbs(st.mean) > maxAbsMean) maxAbsMean = MathAbs(st.mean);
      }
   }

   if(cells > 0)
   {
      Print("Cells with a t-statistic (view all): ", cells);
      Print("Average t across cells: ", DoubleToString(sumT / (double)cells, 3),
            "   (should be near 0; cells share one walk, so it can wander a little)");
      Print("Cells with |t| > 2: ", cellsAbsT2, " of ", cells,
            "   (about ", DoubleToString(cells * 0.05, 1), " expected by chance, in clusters)");
      Print("Largest |mean capture| = ", DoubleToString(maxAbsMean, 3), " pips,  largest |t| = ", DoubleToString(maxAbsT, 2));
   }
   else
      Print("Random-walk test produced no cells with a t-statistic.");
   Print("-----------------------------------------------------------------------");
}


//+------------------------------------------------------------------+
//| Experts-tab table: LEN 20, side all, N = 1, 4, 10               |
//+------------------------------------------------------------------+
void PrintCompactTable()
{
   const int multCount = ArraySize(g_multList);
   int li20 = -1;
   for(int li = 0; li < ArraySize(g_lenList); li++)
      if(g_lenList[li] == 20) li20 = li;

   Print("---------------- ", g_symbol, " ", TfLabel(InpTimeframe),
         " LEN 20, side all: n_events and mean_capture_pips at N = 1, 4, 10 ----------------");
   if(li20 < 0)
   {
      Print("LEN 20 is not in the LEN list, so there is no compact table.");
      Print("----------------------------------------------------------------------------------");
      return;
   }

   const int shownN[3] = {1, 4, 10};
   for(int mi = 0; mi < multCount; mi++)
   {
      const int s = li20 * multCount + mi;
      string line = "MULT " + FormatMult(g_multList[mi]) + " | n_events=" + IntegerToString(g_res[s].nEvents[VIEW_ALL]);
      for(int k = 0; k < 3; k++)
      {
         if(shownN[k] > g_horizon)
            continue;
         AggStats st;
         CalcAggStats(g_agg[AggIndex(s, VIEW_ALL, shownN[k], g_horizon)], st);
         line += " | N=" + IntegerToString(shownN[k]) + ": " + NumOrNan(st.okMean, st.mean, 3);
      }
      Print(line);
   }
   if(!g_rStartOk)
      Print("   [PARTIAL HISTORY: data_start_ok=false]");
   Print("----------------------------------------------------------------------------------");
}


//+------------------------------------------------------------------+
//| CSV output                                                       |
//+------------------------------------------------------------------+
string BuildStamp()
{
   string stamp = TimeToString(TimeLocal(), TIME_DATE | TIME_MINUTES);   // "2026.12.07 22:19"
   StringReplace(stamp, ".", "");
   StringReplace(stamp, ":", "");
   StringReplace(stamp, " ", "_");                                       // "20261207_2219"
   return stamp;
}

// Open both CSV files and write their header rows. The names carry a
// timestamp only (not a symbol): one set of files per run.
bool OpenOutputs(const string stamp, string &summaryName, string &byYearName)
{
   summaryName = "pierce_summary_" + stamp + ".csv";
   byYearName  = "pierce_byyear_"  + stamp + ".csv";

   g_hSummary = FileOpen(summaryName, FILE_WRITE | FILE_TXT | FILE_ANSI);
   if(g_hSummary == INVALID_HANDLE)
   {
      Print("ERROR: could not open ", summaryName, " for writing. Error ", GetLastError());
      return false;
   }
   g_hByYear = FileOpen(byYearName, FILE_WRITE | FILE_TXT | FILE_ANSI);
   if(g_hByYear == INVALID_HANDLE)
   {
      Print("ERROR: could not open ", byYearName, " for writing. Error ", GetLastError());
      FileClose(g_hSummary);
      g_hSummary = INVALID_HANDLE;
      return false;
   }

   FileWriteString(g_hSummary,
      "symbol,tf,len,mult,side,N,data_start_ok,n_raw_fresh,n_locked_out,n_excl_range,n_excl_weekend,"
      "n_events,mean_capture_pips,sd_capture_pips,se_capture_pips,t_capture,hit_rate,"
      "mean_capture_atr,mean_room_pips,mean_abs_move_pips,years_pos,years_neg,years_counted\r\n");
   FileWriteString(g_hByYear,
      "symbol,tf,len,mult,N,year,n_events,mean_capture_pips,hit_rate\r\n");
   FileFlush(g_hSummary);
   FileFlush(g_hByYear);
   return true;
}

void CloseOutputs()
{
   if(g_hSummary != INVALID_HANDLE) FileClose(g_hSummary);
   if(g_hByYear  != INVALID_HANDLE) FileClose(g_hByYear);
   g_hSummary = INVALID_HANDLE;
   g_hByYear  = INVALID_HANDLE;
}

// Append the current symbol's summary rows: setting x view x N.
void AppendSummaryRows()
{
   const string label     = TfLabel(InpTimeframe);
   const int    multCount = ArraySize(g_multList);

   for(int s = 0; s < ArraySize(g_res); s++)
   {
      const int    li   = s / multCount;
      const int    mi   = s % multCount;
      const string head = g_symbol + "," + label + "," + IntegerToString(g_lenList[li]) + "," +
                          FormatMult(g_multList[mi]);

      for(int v = 0; v < VIEW_COUNT; v++)
      {
         for(int n = 1; n <= g_horizon; n++)
         {
            const Agg a = g_agg[AggIndex(s, v, n, g_horizon)];
            AggStats st;
            CalcAggStats(a, st);
            int yearsPos = 0;
            int yearsNeg = 0;
            int yearsCounted = 0;
            CountYearSigns(a, yearsPos, yearsNeg, yearsCounted);

            const string line = head + "," + ViewName(v) + "," + IntegerToString(n) + "," +
                                (g_rStartOk ? "true" : "false") + "," +
                                IntegerToString(g_res[s].nRawFresh[v]) + "," +
                                IntegerToString(g_res[s].nLocked[v]) + "," +
                                IntegerToString(g_res[s].nExclRange[v]) + "," +
                                IntegerToString(g_res[s].nExclWeekend[v]) + "," +
                                IntegerToString(g_res[s].nEvents[v]) + "," +
                                NumOrNan(st.okMean,   st.mean,     4) + "," +
                                NumOrNan(st.okSpread, st.sd,       4) + "," +
                                NumOrNan(st.okSpread, st.se,       4) + "," +
                                NumOrNan(st.okT,      st.t,        3) + "," +
                                NumOrNan(st.okMean,   st.hitRate,  5) + "," +
                                NumOrNan(st.okAtr,    st.meanAtr,  5) + "," +
                                NumOrNan(st.okMean,   st.meanRoom, 4) + "," +
                                NumOrNan(st.okMean,   st.meanAbs,  4) + "," +
                                IntegerToString(yearsPos) + "," +
                                IntegerToString(yearsNeg) + "," +
                                IntegerToString(yearsCounted);
            FileWriteString(g_hSummary, line + "\r\n");
         }
      }
   }
   FileFlush(g_hSummary);
}

// Append the current symbol's by-year rows: side "all" only, years with at least one event.
void AppendByYearRows()
{
   const string label     = TfLabel(InpTimeframe);
   const int    multCount = ArraySize(g_multList);

   for(int s = 0; s < ArraySize(g_res); s++)
   {
      const int li = s / multCount;
      const int mi = s % multCount;

      for(int n = 1; n <= g_horizon; n++)
      {
         const Agg a = g_agg[AggIndex(s, VIEW_ALL, n, g_horizon)];
         for(int y = 0; y < MAX_YEARS; y++)
         {
            if(a.yrN[y] <= 0)
               continue;
            const double yearMean = a.yrSum[y] / (double)a.yrN[y];
            const double yearHit  = (double)a.yrPos[y] / (double)a.yrN[y];
            const string line = g_symbol + "," + label + "," + IntegerToString(g_lenList[li]) + "," +
                                FormatMult(g_multList[mi]) + "," + IntegerToString(n) + "," +
                                IntegerToString(g_yearBase + y) + "," +
                                IntegerToString(a.yrN[y]) + "," +
                                DoubleToString(yearMean, 4) + "," +
                                DoubleToString(yearHit, 5);
            FileWriteString(g_hByYear, line + "\r\n");
         }
      }
   }
   FileFlush(g_hByYear);
}


//+------------------------------------------------------------------+
//| ProcessSymbol - everything for one symbol. History is loaded,    |
//| used, written out, then freed. Returns true if rows were written.|
//+------------------------------------------------------------------+
bool ProcessSymbol()
{
   g_symMaxRead = 0;
   g_symMaxUsed = 0;

   if(!LoadHistory())
   {
      Print("SKIP: ", g_symbol, " - history could not be loaded. No rows written.");
      FreeSymbolData();
      return false;
   }
   if(IsStopped())
   {
      FreeSymbolData();
      return false;
   }

   PrintDataDepthReport();

   //--- Real-data grid
   PrepareWorkingReal();
   const bool logHand = !g_handCheckDone;
   RunGrid(g_lenList, g_multList, g_horizon, g_res, g_agg, 20, 2.0, (logHand ? 5 : 0));
   Print(g_symbol, " grid done: ", ArraySize(g_res), " settings, bars in range = ", g_gBarsInRange);

   //--- Validation on the real data (before any synthetic test touches the working arrays)
   CheckWarmup();

   int failures = 0;
   failures += CheckBucketIdentity(g_res);
   Print(g_symbol, " bucket identity (raw = locked + excl_range + excl_weekend + events; all = up + dn): ",
         (failures == 0 ? "PASS" : "FAIL"));

   const int monoErrors = CheckMonotonic(g_res);
   failures += monoErrors;
   Print(g_symbol, " all-outside count never rises with MULT: ", (monoErrors == 0 ? "PASS" : "FAIL"),
         "   (fresh-count rises so far this run, information only: ", g_freshRises, ")");

   failures += CheckLockout(g_res);
   g_checkFailures += failures;

   if(logHand)
   {
      PrintHandCheck();
      g_handCheckDone = true;
   }
   CheckRegressionVsCounter();
   PrintScaleCheck();

   //--- Self-tests: once, on the first symbol that loads. They overwrite the working arrays.
   if(InpRunSelfTest && !g_selfTestsDone)
   {
      RunIBandsSelfTest();
      RunSignCheck();
      RunRandomWalkSelfTest();
      g_selfTestsDone = true;
   }

   //--- Table, CSV rows, OOS seal
   PrintCompactTable();
   AppendSummaryRows();
   AppendByYearRows();

   const bool oosPass = (g_symMaxRead <= OOS_LAST_ALLOWED && g_symMaxUsed <= OOS_LAST_ALLOWED);
   Print(g_symbol, " OOS seal: max bar time READ = ", FormatTime(g_symMaxRead),
         "  max bar time USED = ", FormatTime(g_symMaxUsed),
         "  limit = ", TimeToString(OOS_LAST_ALLOWED, TIME_DATE | TIME_SECONDS),
         "  -> ", (oosPass ? "PASS" : "FAIL"));
   if(!oosPass)
      g_oosAllPass = false;
   if(g_symMaxRead > g_maxTimeRead) g_maxTimeRead = g_symMaxRead;
   if(g_symMaxUsed > g_maxTimeUsed) g_maxTimeUsed = g_symMaxUsed;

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
   Print("Pierce Follow-Through v1.00 | multi-symbol | MEASURES ONLY, NO TRADING");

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
   if(InpWarmupDays < 0)
   {
      Print("ERROR: InpWarmupDays must be 0 or more. Aborting.");
      return;
   }
   g_loadFrom = g_rangeStart - (datetime)InpWarmupDays * 86400;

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

   //--- Horizon and lists
   if(InpMaxHorizon < 1 || InpMaxHorizon > MAX_HORIZON)
   {
      Print("ERROR: InpMaxHorizon must be between 1 and ", MAX_HORIZON, ". Aborting.");
      return;
   }
   g_horizon = InpMaxHorizon;

   if(!ParseIntList(InpLenList, g_lenList, MAX_LEN_VALUES, 2, "LEN"))
      return;
   if(!ParseDoubleList(InpMultList, g_multList, MAX_MULT_VALUES, "MULT"))
      return;
   if(!ParseSymbolList())
      return;

   const int symCount = ArraySize(g_symList);
   Print("Symbols (", symCount, "): ", InpSymbolList);
   Print("Timeframe: ", TfLabel(InpTimeframe), "   LEN list: ", InpLenList, "   MULT list: ", InpMultList,
         "   horizon N = 1..", g_horizon);
   Print("Range: ", FormatTime(g_rangeStart), " -> ", FormatTime(g_rangeEnd),
         "   history requested from ", FormatTime(g_loadFrom), " (", InpWarmupDays, " days warm-up)");
   if(PeriodSeconds(InpTimeframe) >= 86400)
      Print("WARNING: on D1 and higher, every ", g_horizon, "-bar window contains a weekend, so the weekend rule will exclude nearly all events.");

   //--- Output files (one set per run, rows appended per symbol)
   string summaryName = "";
   string byYearName  = "";
   if(!OpenOutputs(BuildStamp(), summaryName, byYearName))
      return;

   //--- One symbol at a time
   int symbolsDone = 0;
   for(int s = 0; s < symCount; s++)
   {
      if(IsStopped())
      {
         Print("Script stopped by the user. Finished symbols are already in the CSV files.");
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

      if(ProcessSymbol())
         symbolsDone++;

      Print("======== ", g_symList[s], " finished in ", (long)(GetTickCount64() - symStart) / 1000,
            " s  (run total ", (long)(GetTickCount64() - scriptStart) / 1000, " s) ========");
   }

   CloseOutputs();

   //--- End-of-run report
   Print("---------------- RUN SUMMARY ----------------");
   Print("Symbols processed: ", symbolsDone, " of ", symCount);
   Print("Checks failed (bucket identity, all-outside monotonic, lockout, self-tests): ", g_checkFailures,
         "  -> ", (g_checkFailures == 0 ? "PASS" : "FAIL"));
   Print("Fresh-count rises with MULT (information only, not an error): ", g_freshRises);
   Print("OOS seal (all symbols): max bar time READ = ", FormatTime(g_maxTimeRead),
         "  max bar time USED = ", FormatTime(g_maxTimeUsed),
         "  limit = ", TimeToString(OOS_LAST_ALLOWED, TIME_DATE | TIME_SECONDS),
         "  -> ", ((g_oosAllPass && g_maxTimeRead <= OOS_LAST_ALLOWED && g_maxTimeUsed <= OOS_LAST_ALLOWED) ? "PASS" : "FAIL"));

   const int issueCount = ArraySize(g_issues);
   if(issueCount > 0)
   {
      Print("ISSUES TO REVIEW (", issueCount, "):");
      for(int i = 0; i < issueCount; i++)
         Print("  - ", g_issues[i]);
   }
   else
      Print("ISSUES TO REVIEW: none (no load problems or skipped symbols).");

   Print("Summary CSV: ", summaryName);
   Print("By-year CSV: ", byYearName);
   Print("Location: ", TerminalInfoString(TERMINAL_DATA_PATH), "\\MQL5\\Files\\");
   Print("Total run time: ", (long)(GetTickCount64() - scriptStart) / 1000, " s");
   Print("==================================================================");
}
//+------------------------------------------------------------------+
