//+------------------------------------------------------------------+
//|  FxFixEventStudy.mq5                                             |
//|  Daily 4pm London fix event study (SCRIPT). Step 2 of 3.         |
//|  MEASUREMENT ONLY. No trading, no indicators, no chart changes.  |
//|                                                                  |
//|  v1.00  Reuses, unchanged, the time-conversion functions, the    |
//|         21-vector start-up self-test, the mismatch classification|
//|         with its cross-check, ForceSync / LoadChunk, the OOS     |
//|         clamp and the Experts-tab check conventions of           |
//|         FxDataCheck v1.00.                                       |
//|                                                                  |
//|  QUESTION                                                        |
//|    Does the USD move BEFORE the 4pm London fix window predict    |
//|    the USD move AFTER it?                                        |
//|                                                                  |
//|  PRE-REGISTERED DESIGN (fixed in code, never changed here)       |
//|    Pairs (7): EURUSD GBPUSD AUDUSD NZDUSD USDJPY USDCAD USDCHF   |
//|    Event days: London weekdays 2015.02.16 - 2024.12.31.          |
//|    Prices: OPEN of the M1 bar whose open time equals the         |
//|            boundary's server time exactly (London 12:00 14:00    |
//|            15:00 15:55 16:05 17:00 18:00 20:00 = P1..P8).        |
//|    Setups (end at P4 = 15:55): S4H P1->P4, S2H P2->P4, S1H P3->P4|
//|    Follows: FWIN P4->P5, F1H P5->P6, F2H P5->P7, F4H P5->P8      |
//|    3 setups x 4 follows x 7 pairs = 84 cells; 12 combos.         |
//|    USD move (pips) = s * (B - A) / pip, s = -1 for EURUSD GBPUSD |
//|    AUDUSD NZDUSD, s = +1 for USDJPY USDCAD USDCHF.               |
//|    score = -sign(setup move) * follow move.                      |
//|      positive mean = REVERSION, negative mean = CONTINUATION.    |
//|    A setup move of exactly 0 (whole points) excludes that day    |
//|    from that cell and is counted.                                |
//|                                                                  |
//|  EXCLUSIONS (applied in this order, each weekday gets ONE reason)|
//|    BEFORE_START  London dates before 2015.02.16                  |
//|    GBP_EXCLUDED  GBPUSD, every weekday of 2018 and 2019          |
//|    MISMATCH_SKIP London mismatch days in 2015-2020 (2021-2024    |
//|                  mismatch days are kept)                         |
//|    MISSING_BAR   any of the 8 boundary bars absent               |
//|  (GBP_EXCLUDED is tested before MISMATCH_SKIP so that EVERY      |
//|   weekday of GBPUSD 2018-2019 carries the GBP_EXCLUDED reason.)  |
//|                                                                  |
//|  PASS RULES (fixed)                                              |
//|    z bar      |z| >= InpZBar (3.43 = two-sided p 0.05/84)        |
//|    trim       drop the ceil(n/100) days with the largest |score|;|
//|               TRIM_WARN if |z| passes but trimmed |z| does not   |
//|               (flag only, never changes the pass rule)           |
//|    years rule 7 matching years (GBPUSD 6); a year matches if its |
//|               mean has the sign of the overall mean (a zero mean |
//|               never matches)                                     |
//|    cost bar   |mean| >= 1.5 x round-trip cost (fixed table)      |
//|    pair rule  per combo: >= 5 of 7 pairs share a direction and   |
//|               at least one of those pairs has |z| >= bar         |
//|    CANDIDATE  z bar AND years rule AND cost bar AND combo passes |
//|    cell_in_majority (informational only, never used in the pass  |
//|    rule): Y if the cell's direction equals its combo's majority. |
//|                                                                  |
//|  The script never fills or repairs a bar and never reads a bar   |
//|  after 2024.12.31 23:59:59 server time (hard clamp).             |
//|                                                                  |
//|  OUTPUT (MQL5/Files, stamp YYYYMMDD_HHMM)                        |
//|    fixstudy_raw_*       pair, used event day (8 open prices)     |
//|    fixstudy_cells_*     84 rows                                  |
//|    fixstudy_byyear_*    cell, year (years with at least 1 day)   |
//|    fixstudy_combos_*    12 rows                                  |
//|    fixstudy_skips_*     pair, year                               |
//|    fixstudy_skipdays_*  every skipped day with its reason        |
//|  Raw, skips and skipdays rows are appended as each pair finishes.|
//|  The cells, by-year and combos files are written at the END,     |
//|  because the pair rule needs all seven pairs.                    |
//+------------------------------------------------------------------+
#property copyright "FX fix event study"
#property version   "1.00"
#property description "Daily 4pm London fix event study. Measurement only, no trading."
#property script_show_inputs

//--- Hard OOS limit: no bar opened after this time may be read.
const datetime OOS_LAST_ALLOWED = D'2024.12.31 23:59:59';

//--- Pre-registered period
const datetime STUDY_START = D'2015.02.16 00:00';   // first event day
const datetime CAL_START   = D'2015.01.01 00:00';   // weekday calendar starts here so skip counts add up

#define N_PAIRS        7
#define N_BOUND        8
#define N_SETUP        3
#define N_FOLLOW       4
#define N_COMBO        12
#define N_CELLS        84
#define N_YEARS        10        // 2015 .. 2024
#define YEAR_BASE      2015
#define N_REASON       5         // 0 used, 1 before start, 2 mismatch skip, 3 GBP excluded, 4 missing bar
#define SYNC_PROBE_DAYS 7        // size of the small sync copy, ending at the clamp
#define AGREE_TOL      1.0e-9    // two-way mean / variance agreement
#define HC_DAYS        5         // days printed in the hand-check
#define N_FILES        6

//--- The pairs, in output order, and their fixed parameters
const string PAIRS[7]      = {"EURUSD", "GBPUSD", "AUDUSD", "NZDUSD", "USDJPY", "USDCAD", "USDCHF"};
const int    PAIR_SIGN[7]  = {-1, -1, -1, -1, 1, 1, 1};                       // USD-move sign s
const double COST_BAR[7]   = {1.05, 1.50, 1.20, 1.65, 1.82, 1.68, 1.25};      // pips = 1.5 x round trip
const int    YEARS_REQ[7]  = {7, 6, 7, 7, 7, 7, 7};
//--- Generous plausible price range per pair (check only, nothing is skipped because of it)
const double PLAUS_LO[7]   = {0.80, 1.00, 0.50, 0.45, 90.0, 1.00, 0.75};
const double PLAUS_HI[7]   = {1.60, 2.20, 1.10, 1.00, 170.0, 1.60, 1.15};

//--- Boundaries P1..P8: London clock time and output name
const int    BOUND_HH[8]   = {12, 14, 15, 15, 16, 17, 18, 20};
const int    BOUND_MM[8]   = {0, 0, 0, 55, 5, 0, 0, 0};
const string BOUND_LABEL[8] = {"12:00", "14:00", "15:00", "15:55", "16:05", "17:00", "18:00", "20:00"};
const string BOUND_NAME[8]  = {"p_1200", "p_1400", "p_1500", "p_1555", "p_1605", "p_1700", "p_1800", "p_2000"};

//--- Setups (earlier move, all end at P4 = index 3) and follows (later move)
const string SETUP_NAME[3]  = {"S4H", "S2H", "S1H"};
const int    SETUP_FROM[3]  = {0, 1, 2};
const int    SETUP_TO       = 3;
const string FOLLOW_NAME[4] = {"FWIN", "F1H", "F2H", "F4H"};
const int    FOLLOW_FROM[4] = {3, 4, 4, 4};
const int    FOLLOW_TO[4]   = {4, 5, 6, 7};

const string REASON_TEXT[5] = {"USED", "BEFORE_START", "MISMATCH_SKIP", "GBP_EXCLUDED", "MISSING_BAR"};

//--- Time self-test vectors (reused unchanged): 16:00 London on 2024-MM-DD should be HH:00 server
const int    VEC_MON[5]  = {1, 3, 7, 11, 11};
const int    VEC_DAY[5]  = {15, 20, 15, 1, 5};
const int    VEC_HOUR[5] = {18, 19, 18, 19, 18};

//--- Date-rule vectors: {2nd Sunday March, last Sunday March, last Sunday October, 1st Sunday November}
//--- for 2015, 2019, 2021, 2024
const int    RULE_YEAR[4] = {2015, 2019, 2021, 2024};
const datetime RULE_EXPECT[16] =
{
   D'2015.03.08', D'2015.03.29', D'2015.10.25', D'2015.11.01',
   D'2019.03.10', D'2019.03.31', D'2019.10.27', D'2019.11.03',
   D'2021.03.14', D'2021.03.28', D'2021.10.31', D'2021.11.07',
   D'2024.03.10', D'2024.03.31', D'2024.10.27', D'2024.11.03'
};


//=== Inputs ==========================================================
input group "=== Pre-registered test (cells, period, exclusions and cost bars are fixed in code) ==="
input double   InpZBar           = 3.43;    // |z| bar (two-sided z for p = 0.05 / 84)

input group "=== Housekeeping ==="
input int      InpLoadTimeoutSec = 120;     // Max seconds to wait per step, per symbol-year chunk


//=== Data structures =================================================

// One row per pair.
struct PairRow
{
   string   symbol;
   string   status;          // OK, LOAD_FAILED, NO_IS_DATA
   string   issues;
   int      digits;
   double   point;
   double   pip;             // 10 * point
   datetime firstServer;     // SERIES_SERVER_FIRSTDATE, 0 = not available
   datetime maxRead;         // latest bar time read, 0 = none
   long     bars;            // M1 bars returned
   bool     recountOk;
   int      nUsed;           // event days with all 8 boundary bars
   int      priceBad;        // boundary prices that are <= 0 or outside the plausible range
   bool     done;
};

// One cell = one pair x one setup x one follow.
struct CellRes
{
   int      pair;
   int      setup;
   int      follow;
   int      n;               // days used
   int      nSetupZero;      // days excluded because the setup move was exactly 0
   int      nPos;
   int      nNeg;
   int      nZero;
   double   sum;
   double   mean;
   double   sd;              // sample sd, n - 1
   double   z;
   double   zTrim;
   double   hitRate;         // percent of non-zero-score days with score > 0
   double   meanW;           // Welford mean and sd (independent second method)
   double   sdW;
   bool     zDef;            // z is defined (n >= 2 and sd > 0)
   bool     trimDef;         // trimmed z is defined
   bool     agree;           // two-pass and Welford agree to AGREE_TOL
   int      yrN[N_YEARS];
   double   yrSum[N_YEARS];
   int      yearsInSample;
   int      yearsMatching;
   int      yearsRequired;
   bool     yearsOk;
   bool     costOk;
   bool     zPass;           // |z| >= InpZBar
   bool     trimWarn;
   bool     comboOk;
   bool     candidate;
   bool     inMajority;      // informational only
   int      dir;             // +1 REVERSION, -1 CONTINUATION, 0 not available
};

// One row per combo (setup x follow).
struct ComboRes
{
   int      setup;
   int      follow;
   int      nRev;
   int      nCont;
   int      majority;        // +1, -1, 0 = tie / none
   int      nZinMaj;         // pairs in the majority direction with |z| >= bar
   bool     ok;
};


//=== Global state (g_ prefix) ========================================
PairRow     g_pairs[];
CellRes     g_cells[];                   // index = pair * 12 + setup * 4 + follow
ComboRes    g_combos[];                  // index = setup * 4 + follow

datetime    g_rangeEnd = 0;              // clamped
datetime    g_yStart[];                  // Jan 1 00:00 of each year; one extra entry after the last

//--- Weekday calendar (London weekdays = same calendar dates as server dates)
datetime    g_dDate[];                   // midnight of the date
bool        g_dMis[];                    // UK and US DST states differ
int         g_dYi[];                     // year index
datetime    g_dBound[];                  // [date * 8 + boundary] = SERVER time of that London boundary
int         g_nDates = 0;
int         g_yFirst[];                  // first / last date index in each year
int         g_yLast[];
long        g_wdYear[];                  // weekdays per year

//--- Calendar / self-test results (reported in CHECKS)
bool        g_selfTestOk    = false;
int         g_selfTestCount = 0;
int         g_calDisagree   = 0;         // state-based vs rule-based mismatch classification
int         g_boundDateBad  = 0;         // a boundary whose server date differs from its London date

//--- Skip / use counts: [pair][year][reason]
int         g_cnt[N_PAIRS][N_YEARS][N_REASON];

//--- Used days of the pair being processed
datetime    g_uDate[];
int         g_uYi[];
bool        g_uMis[];
double      g_uPx[];                     // [day * 8 + boundary]
int         g_nUsed = 0;

//--- Hand-check text (EURUSD)
string      g_hcLines[];
int         g_hcRowOk = 0;               // the S4H x F1H score of the first printed day, recomputed independently
bool        g_hcDone  = false;

//--- Price-plausibility examples
string      g_priceBadText[];

//--- Cell statistics bookkeeping
int         g_agreeBad = 0;

//--- Output files
int         g_h[N_FILES];
string      g_fileNames[N_FILES];
long        g_rowsRaw = 0, g_rowsCells = 0, g_rowsByYear = 0, g_rowsCombos = 0, g_rowsSkips = 0, g_rowsSkipDays = 0;
long        g_expRaw = 0, g_expByYear = 0, g_expSkipDays = 0;
bool        g_stopped = false;


//=== REUSED UNCHANGED FROM FxDataCheck v1.00: helpers and time conversion ===
//+------------------------------------------------------------------+
//| Small helpers                                                    |
//+------------------------------------------------------------------+
string FormatDate(const datetime t)
{
   return TimeToString(t, TIME_DATE);
}

string FormatDT(const datetime t)
{
   return TimeToString(t, TIME_DATE | TIME_MINUTES);
}

string FormatDTOrNa(const datetime t)
{
   if(t <= 0) return "n/a";
   return FormatDT(t);
}

string FormatDateOrNa(const datetime t)
{
   if(t <= 0) return "n/a";
   return FormatDate(t);
}

// "HH:MM" from a minute of the day
string HmText(const int minuteOfDay)
{
   return StringFormat("%02d:%02d", minuteOfDay / 60, minuteOfDay % 60);
}

// "YYYY-MM" of a date
string MonthText(const datetime t)
{
   MqlDateTime dt;
   TimeToStruct(t, dt);
   return StringFormat("%04d-%02d", dt.year, dt.mon);
}

// Commas would break the CSV columns.
string CsvSafe(const string s)
{
   string r = s;
   StringReplace(r, ",", ";");
   return r;
}

double Round1(const double v)
{
   return MathRound(v * 10.0) / 10.0;
}

double PctOf(const long part, const long whole)
{
   if(whole <= 0) return 0.0;
   return 100.0 * (double)part / (double)whole;
}

string NumOrNan(const bool ok, const double v, const int digits)
{
   if(!ok) return "nan";
   return DoubleToString(v, digits);
}


// Day of week of a server time: 0 = Sunday ... 6 = Saturday (same numbering as MqlDateTime).
// 1970.01.01 was a Thursday (4). Plain integer maths, no struct call per bar.
int DayOfWeekOf(const datetime t)
{
   return (int)((((long)t / 86400) + 4) % 7);
}

bool IsWeekdayDate(const datetime t)
{
   const int w = DayOfWeekOf(t);
   return (w >= 1 && w <= 5);
}

// Midnight of the day that contains t
datetime DayStart(const datetime t)
{
   return (datetime)(((long)t / 86400) * 86400);
}

int YearOfTime(const datetime t)
{
   MqlDateTime dt;
   TimeToStruct(t, dt);
   return dt.year;
}

// Midnight of a calendar date
datetime MakeDate(const int year, const int mon, const int day)
{
   MqlDateTime dt;
   dt.year = year;
   dt.mon  = mon;
   dt.day  = day;
   dt.hour = 0;
   dt.min  = 0;
   dt.sec  = 0;
   dt.day_of_week = 0;
   dt.day_of_year = 0;
   return StructToTime(dt);
}

// The weekday before d (skips Saturday and Sunday)
datetime PrevWeekday(const datetime d)
{
   datetime r = d - 86400;
   while(!IsWeekdayDate(r))
      r -= 86400;
   return r;
}

// Last Monday-Friday on or before d
datetime LastWeekdayOnOrBefore(const datetime d)
{
   datetime r = d;
   while(!IsWeekdayDate(r))
      r -= 86400;
   return r;
}

// First index in the ascending bar array whose open time is >= t (n if none)
int LowerBound(const MqlRates &r[], const int n, const datetime t)
{
   int lo = 0;
   int hi = n;
   while(lo < hi)
   {
      const int mid = (lo + hi) / 2;
      if(r[mid].time < t)
         lo = mid + 1;
      else
         hi = mid;
   }
   return lo;
}

// Median of a sorted array of cnt values
double MedianSorted(const double &v[], const int cnt)
{
   if(cnt <= 0) return 0.0;
   if(cnt % 2 == 1)
      return v[cnt / 2];
   return 0.5 * (v[cnt / 2 - 1] + v[cnt / 2]);
}

// Nearest-rank percentile (p in 0..1) of a sorted array of cnt values
double PercentileSorted(const double &v[], const int cnt, const double p)
{
   if(cnt <= 0) return 0.0;
   int idx = (int)MathCeil(p * (double)cnt) - 1;
   if(idx < 0) idx = 0;
   if(idx > cnt - 1) idx = cnt - 1;
   return v[idx];
}


//+------------------------------------------------------------------+
//| Time conversion by rules (section 4)                             |
//+------------------------------------------------------------------+

// The n-th Sunday of a month (n = 1 is the first), as midnight
datetime NthSunday(const int year, const int mon, const int n)
{
   const datetime first = MakeDate(year, mon, 1);
   const int dow = DayOfWeekOf(first);
   const int toSunday = (7 - dow) % 7;           // days from the 1st to the first Sunday
   return first + (datetime)((toSunday + 7 * (n - 1)) * 86400);
}

// The last Sunday of a month, as midnight
datetime LastSunday(const int year, const int mon)
{
   const datetime nextFirst = (mon == 12) ? MakeDate(year + 1, 1, 1) : MakeDate(year, mon + 1, 1);
   const datetime lastDay   = nextFirst - 86400;
   return lastDay - (datetime)(DayOfWeekOf(lastDay) * 86400);
}

// London wall-clock time -> UTC. isBst tells which UK rule was used.
// Valid for non-Sunday times (the ambiguous hour only exists on transition Sundays).
datetime LondonToUtc(const datetime londonWall, bool &isBst)
{
   const int y = YearOfTime(londonWall);
   const datetime bstStart = LastSunday(y, 3)  + 3600;     // 01:00 UTC
   const datetime bstEnd   = LastSunday(y, 10) + 3600;     // 01:00 UTC
   const datetime utcIfBst = londonWall - 3600;
   if(utcIfBst >= bstStart && utcIfBst < bstEnd)
   {
      isBst = true;
      return utcIfBst;
   }
   isBst = false;
   return londonWall;
}

// US daylight saving at a UTC time
bool IsUsDstUtc(const datetime utc)
{
   const int y = YearOfTime(utc);
   const datetime usStart = NthSunday(y, 3, 2)  + 7 * 3600;    // 07:00 UTC
   const datetime usEnd   = NthSunday(y, 11, 1) + 6 * 3600;    // 06:00 UTC
   return (utc >= usStart && utc < usEnd);
}

datetime UtcToServer(const datetime utc)
{
   return utc + (datetime)((IsUsDstUtc(utc) ? 3 : 2) * 3600);
}

// London date (midnight) + London wall time -> server time
datetime LondonToServer(const datetime londonDate, const int hh, const int mm)
{
   bool bst = false;
   const datetime utc = LondonToUtc(londonDate + (datetime)(hh * 3600 + mm * 60), bst);
   return UtcToServer(utc);
}

// Mismatch day by STATE: UK and US are in different DST states at 16:00 London that day.
bool IsMismatchState(const datetime d)
{
   bool bst = false;
   const datetime utc = LondonToUtc(d + 16 * 3600, bst);
   return (bst != IsUsDstUtc(utc));
}

// Mismatch day by the explicit date rule in the spec (used as an independent cross-check).
bool IsMismatchRule(const datetime d)
{
   const int y = YearOfTime(d);
   const datetime s1 = NthSunday(y, 3, 2);
   const datetime s2 = LastSunday(y, 3);
   const datetime s3 = LastSunday(y, 10);
   const datetime s4 = NthSunday(y, 11, 1);
   return ((d >= s1 && d < s2) || (d >= s3 && d < s4));
}

// Start-up self-test. Returns false if any vector fails (the run then aborts).
bool RunTimeSelfTest()
{
   bool ok = true;
   g_selfTestCount = 0;
   Print("---------------- TIME-CONVERSION SELF-TEST ----------------");

   // 16:00 London on the date -> expected server hour (and the same server date)
   for(int v = 0; v < 5; v++)
   {
      const datetime dte = MakeDate(2024, VEC_MON[v], VEC_DAY[v]);
      const datetime srv = LondonToServer(dte, 16, 0);
      const int hour = (int)(((long)srv % 86400) / 3600);
      const int minu = (int)(((long)srv % 3600) / 60);
      const bool pass = (DayStart(srv) == dte && hour == VEC_HOUR[v] && minu == 0);
      g_selfTestCount++;
      if(!pass) ok = false;
      Print("  16:00 London ", FormatDate(dte), " -> server ", FormatDT(srv), "  expected ",
            StringFormat("%02d:00", VEC_HOUR[v]), "  -> ", (pass ? "PASS" : "FAIL"));
   }

   // DST date rules for four years
   for(int r = 0; r < 4; r++)
   {
      const int y = RULE_YEAR[r];
      datetime got[4];
      got[0] = NthSunday(y, 3, 2);
      got[1] = LastSunday(y, 3);
      got[2] = LastSunday(y, 10);
      got[3] = NthSunday(y, 11, 1);
      for(int q = 0; q < 4; q++)
      {
         g_selfTestCount++;
         if(got[q] != RULE_EXPECT[r * 4 + q])
         {
            ok = false;
            Print("  FAIL: ", y, " date rule ", q, " gave ", FormatDate(got[q]),
                  " expected ", FormatDate(RULE_EXPECT[r * 4 + q]));
         }
      }
   }
   Print("  DST date rules (2nd Sun Mar, last Sun Mar, last Sun Oct, 1st Sun Nov) for 2015, 2019, 2021, 2024: ",
         (ok ? "all match" : "AT LEAST ONE DIFFERS"));
   Print("Self-test vectors checked: ", g_selfTestCount, "  -> ", (ok ? "PASS" : "FAIL"));
   Print("-----------------------------------------------------------");
   g_selfTestOk = ok;
   return ok;
}

//=== REUSED UNCHANGED FROM FxDataCheck v1.00: loading ===
//| Loading                                                          |
//+------------------------------------------------------------------+

// Make the terminal build and synchronise the M1 series. A SMALL copy that ends at
// the clamp is used, so nothing from 2025 onward is touched. Never waits for a tick.
bool ForceSync(const string sym)
{
   datetime probe[];
   ArraySetAsSeries(probe, false);

   const datetime probeFrom = g_rangeEnd - (datetime)SYNC_PROBE_DAYS * 86400;
   const ulong    limitMs   = (ulong)InpLoadTimeoutSec * 1000;
   const ulong    startTick = GetTickCount64();

   while(!IsStopped())
   {
      ResetLastError();
      CopyTime(sym, PERIOD_M1, probeFrom, g_rangeEnd, probe);
      if(SeriesInfoInteger(sym, PERIOD_M1, SERIES_SYNCHRONIZED) != 0)
         return true;

      if(GetTickCount64() - startTick > limitMs)
         return false;
      Sleep(500);
   }
   return false;
}

// Copy one year chunk with CopyRates. Repeats until the count has stopped growing AND
// the series is synchronized, or the timeout is hit. An empty answer needs a longer
// stable streak before it is accepted as "no data".
int LoadChunk(const string sym, const datetime from, const datetime to, MqlRates &rates[], bool &timedOut)
{
   ArraySetAsSeries(rates, false);                 // oldest bar at index 0
   timedOut = false;

   const ulong limitMs   = (ulong)InpLoadTimeoutSec * 1000;
   const ulong startTick = GetTickCount64();

   int copied = 0;
   int prev   = -2;
   int stable = 0;

   while(!IsStopped())
   {
      ResetLastError();
      copied = CopyRates(sym, PERIOD_M1, from, to, rates);
      const bool synced = (SeriesInfoInteger(sym, PERIOD_M1, SERIES_SYNCHRONIZED) != 0);

      if(copied == prev)
         stable++;
      else
         stable = 0;
      prev = copied;

      const int need = (copied > 0) ? 2 : 6;
      if(stable >= need && synced)
         return (copied > 0 ? copied : 0);

      if(GetTickCount64() - startTick > limitMs)
      {
         timedOut = true;
         return (copied > 0 ? copied : 0);
      }
      Sleep(500);
   }
   return (copied > 0 ? copied : 0);
}


//+------------------------------------------------------------------+
//| FX pair: process one year chunk                                  |



//+------------------------------------------------------------------+
//| Day-of-week formula check against MT5's own date functions.      |
//+------------------------------------------------------------------+
bool CheckDayOfWeekFormula()
{
   const datetime samples[5] = {D'1970.01.01 00:00', D'2017.10.23 00:00', D'2020.11.11 13:00',
                                D'2024.02.29 23:00', D'2024.12.31 23:00'};
   bool ok = true;
   for(int i = 0; i < 5; i++)
   {
      MqlDateTime dt;
      TimeToStruct(samples[i], dt);
      if(dt.day_of_week != DayOfWeekOf(samples[i]))
         ok = false;
   }
   return ok;
}


//+------------------------------------------------------------------+
//| Validation checks and ATTENTION lines (end of run)               |

//+------------------------------------------------------------------+
//| Small helpers specific to this script                            |
//+------------------------------------------------------------------+
string YN(const bool b)
{
   return b ? "Y" : "N";
}

string DirText(const int dir)
{
   if(dir > 0) return "REVERSION";
   if(dir < 0) return "CONTINUATION";
   return "n/a";
}

string MajorityText(const int dir)
{
   if(dir > 0) return "REVERSION";
   if(dir < 0) return "CONTINUATION";
   return "NONE";
}

void WriteLine(const int idx, const string line)
{
   FileWriteString(g_h[idx], line + "\r\n");
}

void CloseOutputs()
{
   for(int i = 0; i < N_FILES; i++)
   {
      if(g_h[i] != INVALID_HANDLE)
         FileClose(g_h[i]);
      g_h[i] = INVALID_HANDLE;
   }
}

string BuildStamp()
{
   string stamp = TimeToString(TimeLocal(), TIME_DATE | TIME_MINUTES);   // "2026.12.24 17:50"
   StringReplace(stamp, ".", "");
   StringReplace(stamp, ":", "");
   StringReplace(stamp, " ", "_");
   return stamp;
}

void AddPairIssue(const int p, const string text)
{
   if(StringLen(g_pairs[p].issues) > 0)
      g_pairs[p].issues += "; ";
   g_pairs[p].issues += text;
}


//+------------------------------------------------------------------+
//| BuildCalendar - London weekdays from 2015.01.01 to the clamp,    |
//| with the SERVER time of each of the 8 boundaries, converted one  |
//| boundary at a time with the data check's functions.              |
//+------------------------------------------------------------------+
bool BuildCalendar()
{
   ArrayResize(g_yStart, N_YEARS + 1);
   for(int i = 0; i <= N_YEARS; i++)
      g_yStart[i] = MakeDate(YEAR_BASE + i, 1, 1);

   ArrayResize(g_yFirst, N_YEARS);
   ArrayResize(g_yLast,  N_YEARS);
   ArrayResize(g_wdYear, N_YEARS);
   for(int i = 0; i < N_YEARS; i++)
   {
      g_yFirst[i] = -1;
      g_yLast[i]  = -1;
      g_wdYear[i] = 0;
   }

   g_nDates = 0;
   for(datetime d = CAL_START; d + 86399 <= g_rangeEnd; d += 86400)
   {
      if(!IsWeekdayDate(d))
         continue;

      const int yi = YearOfTime(d) - YEAR_BASE;
      if(yi < 0 || yi >= N_YEARS)
      {
         Print("ERROR: a calendar date falls outside the ", N_YEARS, " pre-registered years. Aborting.");
         return false;
      }

      const int idx = g_nDates;
      ArrayResize(g_dDate,  idx + 1);
      ArrayResize(g_dMis,   idx + 1);
      ArrayResize(g_dYi,    idx + 1);
      ArrayResize(g_dBound, (idx + 1) * N_BOUND);

      g_dDate[idx] = d;
      g_dMis[idx]  = IsMismatchState(d);
      g_dYi[idx]   = yi;
      g_nDates++;

      if(g_yFirst[yi] < 0)
         g_yFirst[yi] = idx;
      g_yLast[yi] = idx;
      g_wdYear[yi]++;

      // Cross-check against the explicit date rule (as in the data check)
      if(g_dMis[idx] != IsMismatchRule(d))
         g_calDisagree++;

      // Every boundary converted on its own, London -> UTC -> server
      for(int b = 0; b < N_BOUND; b++)
      {
         const datetime srv = LondonToServer(d, BOUND_HH[b], BOUND_MM[b]);
         g_dBound[idx * N_BOUND + b] = srv;
         if(DayStart(srv) != d)
            g_boundDateBad++;                      // would cross midnight / a year edge
      }
   }

   if(g_nDates == 0)
   {
      Print("ERROR: no weekday inside the range. Aborting.");
      return false;
   }
   return true;
}

// The one reason a weekday is skipped before any bar is looked at (0 = needs a bar lookup).
//   1 BEFORE_START, 3 GBP_EXCLUDED, 2 MISMATCH_SKIP (tested in this order)
int ClassifyDate(const int p, const int di)
{
   if(g_dDate[di] < STUDY_START)
      return 1;
   const int year = YEAR_BASE + g_dYi[di];
   if(p == 1 && (year == 2018 || year == 2019))
      return 3;
   if(year <= 2020 && g_dMis[di])
      return 2;
   return 0;
}


//+------------------------------------------------------------------+
//| Statistics                                                       |
//+------------------------------------------------------------------+
// Straightforward two-pass mean and sample variance (n - 1).
void TwoPass(const double &v[], const int n, double &mean, double &sd, bool &sdOk, double &var)
{
   mean = 0.0;
   sd   = 0.0;
   var  = 0.0;
   sdOk = false;
   if(n <= 0) return;

   double s = 0.0;
   for(int i = 0; i < n; i++)
      s += v[i];
   mean = s / (double)n;
   if(n < 2) return;

   double ss = 0.0;
   for(int i = 0; i < n; i++)
   {
      const double d = v[i] - mean;
      ss += d * d;
   }
   var  = ss / (double)(n - 1);
   sd   = MathSqrt(var);
   sdOk = (sd > 0.0);
}

// Running (Welford) mean and sample variance: the independent second method.
void Welford(const double &v[], const int n, double &mean, double &var)
{
   double m  = 0.0;
   double m2 = 0.0;
   for(int i = 0; i < n; i++)
   {
      const double d = v[i] - m;
      m  += d / (double)(i + 1);
      m2 += d * (v[i] - m);
   }
   mean = (n > 0) ? m : 0.0;
   var  = (n >= 2) ? m2 / (double)(n - 1) : 0.0;
}

// Mean and sd after dropping the k days with the largest |value| (ties: earliest dropped first).
void TrimmedStats(const double &v[], const int n, const int k, double &mean, double &sd, bool &def)
{
   mean = 0.0;
   sd   = 0.0;
   def  = false;
   if(k < 0 || n - k < 2) return;

   double keys[];
   ArrayResize(keys, n);
   for(int i = 0; i < n; i++)
      keys[i] = MathAbs(v[i]);
   ArraySort(keys);
   const double thr = keys[n - k];                 // the k-th largest |value|

   int above = 0;
   for(int i = 0; i < n; i++)
   {
      if(MathAbs(v[i]) > thr)
         above++;
   }
   int atThr = k - above;                          // how many days equal to the threshold are dropped too

   double kept[];
   ArrayResize(kept, n - k);
   int m = 0;
   for(int i = 0; i < n; i++)
   {
      const double a = MathAbs(v[i]);
      if(a > thr)
         continue;
      if(a == thr && atThr > 0)
      {
         atThr--;
         continue;
      }
      if(m < n - k)
      {
         kept[m] = v[i];
         m++;
      }
   }
   if(m < 2) return;

   double var = 0.0;
   bool sdOk = false;
   TwoPass(kept, m, mean, sd, sdOk, var);
   def = sdOk;
   ArrayFree(keys);
   ArrayFree(kept);
}

// USD move in pips from price a to price b. Exactly 0 (whole points) is returned as 0.0.
double UsdMovePips(const int p, const double a, const double b)
{
   const long pts = (long)MathRound((b - a) / g_pairs[p].point);
   if(pts == 0)
      return 0.0;
   return (double)PAIR_SIGN[p] * (b - a) / g_pairs[p].pip;
}

void InitCell(CellRes &c, const int p, const int s, const int f)
{
   c.pair = p;
   c.setup = s;
   c.follow = f;
   c.n = 0;
   c.nSetupZero = 0;
   c.nPos = 0;
   c.nNeg = 0;
   c.nZero = 0;
   c.sum = 0.0;
   c.mean = 0.0;
   c.sd = 0.0;
   c.z = 0.0;
   c.zTrim = 0.0;
   c.hitRate = 0.0;
   c.meanW = 0.0;
   c.sdW = 0.0;
   c.zDef = false;
   c.trimDef = false;
   c.agree = true;
   for(int y = 0; y < N_YEARS; y++)
   {
      c.yrN[y]   = 0;
      c.yrSum[y] = 0.0;
   }
   c.yearsInSample = 0;
   c.yearsMatching = 0;
   c.yearsRequired = YEARS_REQ[p];
   c.yearsOk = false;
   c.costOk = false;
   c.zPass = false;
   c.trimWarn = false;
   c.comboOk = false;
   c.candidate = false;
   c.inMajority = false;
   c.dir = 0;
}

// True if year y of the cell matches the sign of the overall mean.
bool YearMatches(const CellRes &c, const int y)
{
   if(c.yrN[y] <= 0 || c.n <= 0)
      return false;
   const double m = c.yrSum[y] / (double)c.yrN[y];
   if(m == 0.0 || c.mean == 0.0)
      return false;
   return ((m > 0.0) == (c.mean > 0.0));
}

// All statistics of one cell from its daily scores sc[0..n-1] and their year indices yy[].
void ComputeCellStats(const int p, const int s, const int f, const double &sc[], const int &yy[],
                      const int n, const int nSetupZero)
{
   const int ci = p * (N_SETUP * N_FOLLOW) + s * N_FOLLOW + f;
   InitCell(g_cells[ci], p, s, f);
   g_cells[ci].n = n;
   g_cells[ci].nSetupZero = nSetupZero;
   if(n <= 0)
      return;

   //--- Counts, sum and yearly tallies
   double sum = 0.0;
   for(int i = 0; i < n; i++)
   {
      const double v = sc[i];
      sum += v;
      if(v > 0.0)      g_cells[ci].nPos++;
      else if(v < 0.0) g_cells[ci].nNeg++;
      else             g_cells[ci].nZero++;
      const int y = yy[i];
      if(y >= 0 && y < N_YEARS)
      {
         g_cells[ci].yrN[y]++;
         g_cells[ci].yrSum[y] += v;
      }
   }
   g_cells[ci].sum = sum;

   //--- Mean and sd, two ways
   double mean = 0.0, sd = 0.0, var = 0.0;
   bool   sdOk = false;
   TwoPass(sc, n, mean, sd, sdOk, var);
   double meanW = 0.0, varW = 0.0;
   Welford(sc, n, meanW, varW);

   g_cells[ci].mean  = mean;
   g_cells[ci].sd    = sd;
   g_cells[ci].meanW = meanW;
   g_cells[ci].sdW   = MathSqrt(varW);

   bool agree = (MathAbs(mean - meanW) <= AGREE_TOL * MathMax(1.0, MathAbs(mean)));
   if(n >= 2 && MathAbs(var - varW) > AGREE_TOL * MathMax(1.0, MathAbs(var)))
      agree = false;
   g_cells[ci].agree = agree;
   if(!agree)
      g_agreeBad++;

   //--- z and the z bar
   if(sdOk)
   {
      g_cells[ci].z    = mean / (sd / MathSqrt((double)n));
      g_cells[ci].zDef = true;
      g_cells[ci].zPass = (MathAbs(g_cells[ci].z) >= InpZBar);
   }

   //--- Direction and hit rate
   g_cells[ci].dir = (mean > 0.0) ? 1 : -1;
   const int nz = g_cells[ci].nPos + g_cells[ci].nNeg;
   g_cells[ci].hitRate = (nz > 0) ? 100.0 * (double)g_cells[ci].nPos / (double)nz : 0.0;

   //--- Trimmed z (flag only): drop ceil(n / 100) days with the largest |score|
   const int k = (n + 99) / 100;
   double tMean = 0.0, tSd = 0.0;
   bool   tDef = false;
   TrimmedStats(sc, n, k, tMean, tSd, tDef);
   if(tDef)
   {
      g_cells[ci].zTrim   = tMean / (tSd / MathSqrt((double)(n - k)));
      g_cells[ci].trimDef = true;
   }
   const bool trimPass = (g_cells[ci].trimDef && MathAbs(g_cells[ci].zTrim) >= InpZBar);
   g_cells[ci].trimWarn = (g_cells[ci].zPass && !trimPass);

   //--- Years rule
   int inSample = 0;
   int matching = 0;
   for(int y = 0; y < N_YEARS; y++)
   {
      if(g_cells[ci].yrN[y] > 0)
         inSample++;
      if(YearMatches(g_cells[ci], y))
         matching++;
   }
   g_cells[ci].yearsInSample = inSample;
   g_cells[ci].yearsMatching = matching;
   g_cells[ci].yearsOk = (matching >= g_cells[ci].yearsRequired);

   //--- Cost bar
   g_cells[ci].costOk = (MathAbs(mean) >= COST_BAR[p]);
}

// The 12 cells of one pair from its used days.
void ComputePairCells(const int p)
{
   const int nUsed = g_nUsed;
   double sc[];
   int    yy[];
   ArrayResize(sc, MathMax(nUsed, 1));
   ArrayResize(yy, MathMax(nUsed, 1));

   for(int s = 0; s < N_SETUP; s++)
   {
      for(int f = 0; f < N_FOLLOW; f++)
      {
         int nv = 0;
         int nSetupZero = 0;
         for(int i = 0; i < nUsed; i++)
         {
            const double setupMove = UsdMovePips(p, g_uPx[i * N_BOUND + SETUP_FROM[s]], g_uPx[i * N_BOUND + SETUP_TO]);
            if(setupMove == 0.0)
            {
               nSetupZero++;                       // excluded and counted
               continue;
            }
            const double followMove = UsdMovePips(p, g_uPx[i * N_BOUND + FOLLOW_FROM[f]], g_uPx[i * N_BOUND + FOLLOW_TO[f]]);

            // score = -sign(setup) * follow. Positive = follow went AGAINST the setup (reversion).
            double score = ((setupMove > 0.0) ? -1.0 : 1.0) * followMove;
            if(followMove == 0.0)
               score = 0.0;                        // no negative zero
            sc[nv] = score;
            yy[nv] = g_uYi[i];
            nv++;
         }
         ComputeCellStats(p, s, f, sc, yy, nv, nSetupZero);
      }
   }
   ArrayFree(sc);
   ArrayFree(yy);
}


//+------------------------------------------------------------------+
//| Combos, pair rule, candidates (after all seven pairs)            |
//+------------------------------------------------------------------+
void ComputeCombos()
{
   for(int s = 0; s < N_SETUP; s++)
   {
      for(int f = 0; f < N_FOLLOW; f++)
      {
         const int gi = s * N_FOLLOW + f;
         g_combos[gi].setup  = s;
         g_combos[gi].follow = f;
         g_combos[gi].nRev   = 0;
         g_combos[gi].nCont  = 0;

         for(int p = 0; p < N_PAIRS; p++)
         {
            const int ci = p * (N_SETUP * N_FOLLOW) + gi;
            if(g_cells[ci].n <= 0)
               continue;                           // a pair with no days has no direction
            if(g_cells[ci].dir > 0) g_combos[gi].nRev++;
            else                    g_combos[gi].nCont++;
         }

         g_combos[gi].majority = 0;
         if(g_combos[gi].nRev > g_combos[gi].nCont)  g_combos[gi].majority = 1;
         if(g_combos[gi].nCont > g_combos[gi].nRev)  g_combos[gi].majority = -1;

         g_combos[gi].nZinMaj = 0;
         if(g_combos[gi].majority != 0)
         {
            for(int p = 0; p < N_PAIRS; p++)
            {
               const int ci = p * (N_SETUP * N_FOLLOW) + gi;
               if(g_cells[ci].n > 0 && g_cells[ci].dir == g_combos[gi].majority && g_cells[ci].zPass)
                  g_combos[gi].nZinMaj++;
            }
         }

         const int biggest = MathMax(g_combos[gi].nRev, g_combos[gi].nCont);
         g_combos[gi].ok = (g_combos[gi].majority != 0 && biggest >= 5 && g_combos[gi].nZinMaj >= 1);

         // Cell flags that depend on the combo
         for(int p = 0; p < N_PAIRS; p++)
         {
            const int ci = p * (N_SETUP * N_FOLLOW) + gi;
            g_cells[ci].comboOk    = g_combos[gi].ok;
            g_cells[ci].inMajority = (g_cells[ci].n > 0 && g_combos[gi].majority != 0 &&
                                      g_cells[ci].dir == g_combos[gi].majority);
            g_cells[ci].candidate  = (g_cells[ci].n > 0 && g_cells[ci].zPass && g_cells[ci].yearsOk &&
                                      g_cells[ci].costOk && g_cells[ci].comboOk);
         }
      }
   }
}


//+------------------------------------------------------------------+
//| CSV                                                              |
//+------------------------------------------------------------------+
bool OpenOutputs(const string stamp)
{
   g_fileNames[0] = "fixstudy_raw_"      + stamp + ".csv";
   g_fileNames[1] = "fixstudy_cells_"    + stamp + ".csv";
   g_fileNames[2] = "fixstudy_byyear_"   + stamp + ".csv";
   g_fileNames[3] = "fixstudy_combos_"   + stamp + ".csv";
   g_fileNames[4] = "fixstudy_skips_"    + stamp + ".csv";
   g_fileNames[5] = "fixstudy_skipdays_" + stamp + ".csv";

   for(int i = 0; i < N_FILES; i++)
      g_h[i] = INVALID_HANDLE;
   for(int i = 0; i < N_FILES; i++)
   {
      g_h[i] = FileOpen(g_fileNames[i], FILE_WRITE | FILE_TXT | FILE_ANSI);
      if(g_h[i] == INVALID_HANDLE)
      {
         Print("ERROR: could not open ", g_fileNames[i], " for writing. Error ", GetLastError());
         CloseOutputs();
         return false;
      }
   }

   WriteLine(0, "symbol,london_date,year,mismatch_day,p_1200,p_1400,p_1500,p_1555,p_1605,p_1700,p_1800,p_2000");
   WriteLine(1, "symbol,setup,follow,n_days,n_setup_zero_excluded,mean_score_pips,sd_pips,z,z_trim,n_pos,n_neg,n_zero,"
                "hit_rate_pct,direction,years_in_sample,years_matching,years_required,years_ok,cost_bar,cost_ok,z_ok,"
                "trim_warn,combo_pair_ok,candidate,cell_in_majority");
   WriteLine(2, "symbol,setup,follow,year,n_days,mean_score_pips,matches_overall_sign");
   WriteLine(3, "setup,follow,pairs_reversion,pairs_continuation,majority_direction,pairs_z_ok_in_majority,combo_pair_ok");
   WriteLine(4, "symbol,year,weekdays,before_start,mismatch_skip,gbp_excluded,missing_bar,days_used");
   WriteLine(5, "symbol,london_date,reason,detail");
   for(int i = 0; i < N_FILES; i++)
      FileFlush(g_h[i]);
   return true;
}

void WriteSkipDay(const string sym, const datetime d, const int reason, const string detail)
{
   WriteLine(5, sym + "," + FormatDate(d) + "," + REASON_TEXT[reason] + "," + CsvSafe(detail));
   g_rowsSkipDays++;
}

// Raw rows, skip counts of one finished pair.
void WritePairOutputs(const int p)
{
   const string sym = PAIRS[p];
   const int digits = g_pairs[p].digits;

   for(int i = 0; i < g_nUsed; i++)
   {
      string line = sym + "," + FormatDate(g_uDate[i]) + "," + IntegerToString(YEAR_BASE + g_uYi[i]) + "," +
                    YN(g_uMis[i]);
      for(int b = 0; b < N_BOUND; b++)
         line += "," + DoubleToString(g_uPx[i * N_BOUND + b], digits);
      WriteLine(0, line);
      g_rowsRaw++;
   }
   g_expRaw += g_nUsed;

   for(int yi = 0; yi < N_YEARS; yi++)
   {
      WriteLine(4, sym + "," + IntegerToString(YEAR_BASE + yi) + "," + IntegerToString(g_wdYear[yi]) + "," +
                   IntegerToString(g_cnt[p][yi][1]) + "," + IntegerToString(g_cnt[p][yi][2]) + "," +
                   IntegerToString(g_cnt[p][yi][3]) + "," + IntegerToString(g_cnt[p][yi][4]) + "," +
                   IntegerToString(g_cnt[p][yi][0]));
      g_rowsSkips++;
   }

   for(int i = 0; i < N_FILES; i++)
      FileFlush(g_h[i]);
}

// Cells, by-year and combos: written once all pairs are in.
void WriteResultFiles()
{
   for(int ci = 0; ci < N_CELLS; ci++)
   {
      const CellRes c = g_cells[ci];
      const bool okMean = (c.n > 0);
      WriteLine(1, PAIRS[c.pair] + "," + SETUP_NAME[c.setup] + "," + FOLLOW_NAME[c.follow] + "," +
                   IntegerToString(c.n) + "," + IntegerToString(c.nSetupZero) + "," +
                   NumOrNan(okMean, c.mean, 6) + "," + NumOrNan(c.zDef, c.sd, 6) + "," +
                   NumOrNan(c.zDef, c.z, 4) + "," + NumOrNan(c.trimDef, c.zTrim, 4) + "," +
                   IntegerToString(c.nPos) + "," + IntegerToString(c.nNeg) + "," + IntegerToString(c.nZero) + "," +
                   NumOrNan(okMean, c.hitRate, 2) + "," + DirText(c.dir) + "," +
                   IntegerToString(c.yearsInSample) + "," + IntegerToString(c.yearsMatching) + "," +
                   IntegerToString(c.yearsRequired) + "," + YN(c.yearsOk) + "," +
                   DoubleToString(COST_BAR[c.pair], 2) + "," + YN(c.costOk) + "," + YN(c.zPass) + "," +
                   YN(c.trimWarn) + "," + YN(c.comboOk) + "," + YN(c.candidate) + "," + YN(c.inMajority));
      g_rowsCells++;

      for(int y = 0; y < N_YEARS; y++)
      {
         if(c.yrN[y] <= 0)
            continue;
         WriteLine(2, PAIRS[c.pair] + "," + SETUP_NAME[c.setup] + "," + FOLLOW_NAME[c.follow] + "," +
                      IntegerToString(YEAR_BASE + y) + "," + IntegerToString(c.yrN[y]) + "," +
                      DoubleToString(c.yrSum[y] / (double)c.yrN[y], 6) + "," + YN(YearMatches(c, y)));
         g_rowsByYear++;
         g_expByYear++;
      }
   }

   for(int gi = 0; gi < N_COMBO; gi++)
   {
      const ComboRes k = g_combos[gi];
      WriteLine(3, SETUP_NAME[k.setup] + "," + FOLLOW_NAME[k.follow] + "," + IntegerToString(k.nRev) + "," +
                   IntegerToString(k.nCont) + "," + MajorityText(k.majority) + "," + IntegerToString(k.nZinMaj) + "," +
                   YN(k.ok));
      g_rowsCombos++;
   }
   for(int i = 0; i < N_FILES; i++)
      FileFlush(g_h[i]);
}


//+------------------------------------------------------------------+
//| ProcessPair - load one pair year by year, collect the boundary   |
//| opens of every usable day, then compute its 12 cells.            |
//+------------------------------------------------------------------+
void ProcessPair(const int p)
{
   const string sym = PAIRS[p];

   ArrayResize(g_uDate, 0);
   ArrayResize(g_uYi,   0);
   ArrayResize(g_uMis,  0);
   ArrayResize(g_uPx,   0);
   g_nUsed = 0;

   //--- Sync and server first date
   bool canLoad = true;
   if(!ForceSync(sym))
   {
      g_pairs[p].status = "LOAD_FAILED";
      AddPairIssue(p, "M1 series did not synchronise within " + IntegerToString(InpLoadTimeoutSec) +
                      " s; every day that needs a bar is logged MISSING_BAR");
      Print("LOAD_FAILED: ", sym, " (sync timeout)");
      canLoad = false;
   }
   else
   {
      g_pairs[p].firstServer = (datetime)SeriesInfoInteger(sym, PERIOD_M1, SERIES_SERVER_FIRSTDATE);
      if(g_pairs[p].firstServer > g_rangeEnd)
      {
         g_pairs[p].status = "NO_IS_DATA";
         AddPairIssue(p, "first server bar " + FormatDT(g_pairs[p].firstServer) + " is after the clamp; no bar read");
         canLoad = false;
      }
   }

   //--- Year by year
   for(int yi = 0; yi < N_YEARS; yi++)
   {
      if(IsStopped())
      {
         g_stopped = true;
         return;
      }
      if(g_yFirst[yi] < 0)
         continue;

      bool need = false;
      for(int di = g_yFirst[yi]; di <= g_yLast[yi]; di++)
      {
         if(ClassifyDate(p, di) == 0)
         {
            need = true;
            break;
         }
      }

      const ulong chunkStart = GetTickCount64();
      MqlRates rates[];
      int n = 0;
      bool beforeHistory = false;

      if(need && canLoad)
      {
         const datetime from = (g_yStart[yi] > STUDY_START) ? g_yStart[yi] : STUDY_START;
         datetime to = g_yStart[yi + 1] - 1;
         if(to > g_rangeEnd)
            to = g_rangeEnd;

         // A chunk entirely before the server first date holds no bar: do not copy it.
         beforeHistory = (g_pairs[p].firstServer > 0 && to < g_pairs[p].firstServer);
         if(!beforeHistory)
         {
            bool chunkTimedOut = false;
            n = LoadChunk(sym, from, to, rates, chunkTimedOut);
            if(chunkTimedOut)
            {
               g_pairs[p].status = "LOAD_FAILED";
               AddPairIssue(p, IntegerToString(YEAR_BASE + yi) + " copy timed out after " +
                               IntegerToString(InpLoadTimeoutSec) + " s (PARTIAL data for that year)");
            }
         }
      }

      if(n > 0)
      {
         // OOS safety net: every copy ends at or before the clamp, so this must never fire.
         const datetime lastTime = rates[n - 1].time;
         if(lastTime > g_pairs[p].maxRead)
            g_pairs[p].maxRead = lastTime;
         if(lastTime > OOS_LAST_ALLOWED)
         {
            Print("FATAL: ", sym, " ", YEAR_BASE + yi, " returned a bar after the OOS limit (", FormatDT(lastTime), "). Aborting the pair.");
            g_pairs[p].status = "LOAD_FAILED";
            AddPairIssue(p, "FATAL: a bar after the OOS limit was returned (" + FormatDT(lastTime) + "); data discarded");
            ArrayFree(rates);
            n = 0;
            canLoad = false;
         }
      }

      if(n > 0)
      {
         // Independent recount: every bar lies inside the requested range and times ascend
         const datetime from = (g_yStart[yi] > STUDY_START) ? g_yStart[yi] : STUDY_START;
         datetime to = g_yStart[yi + 1] - 1;
         if(to > g_rangeEnd)
            to = g_rangeEnd;
         long recount = 0;
         bool ascending = true;
         for(int i = 0; i < n; i++)
         {
            if(rates[i].time >= from && rates[i].time <= to)
               recount++;
            if(i > 0 && rates[i].time <= rates[i - 1].time)
               ascending = false;
         }
         if(recount != (long)n || !ascending)
         {
            g_pairs[p].recountOk = false;
            AddPairIssue(p, IntegerToString(YEAR_BASE + yi) + ": recount of the returned bars differs from the copy count or times are not ascending");
         }
         g_pairs[p].bars += n;
      }

      //--- Every weekday of the year: skip reason, or the 8 boundary opens
      for(int di = g_yFirst[yi]; di <= g_yLast[yi]; di++)
      {
         const datetime d = g_dDate[di];
         const int reason = ClassifyDate(p, di);
         if(reason != 0)
         {
            g_cnt[p][yi][reason]++;
            WriteSkipDay(sym, d, reason, "");
            continue;
         }

         double px8[N_BOUND];
         string missing = "";
         for(int b = 0; b < N_BOUND; b++)
         {
            px8[b] = 0.0;
            bool present = false;
            if(n > 0)
            {
               const datetime t = g_dBound[di * N_BOUND + b];
               const int j = LowerBound(rates, n, t);
               if(j < n && rates[j].time == t)
               {
                  px8[b] = rates[j].open;          // open of the bar that opens exactly at the boundary
                  present = true;
               }
            }
            if(!present)
            {
               if(StringLen(missing) > 0)
                  missing += "|";
               missing += BOUND_LABEL[b];
            }
         }

         if(StringLen(missing) > 0)
         {
            g_cnt[p][yi][4]++;
            WriteSkipDay(sym, d, 4, "missing " + missing);
            continue;
         }

         const int u = g_nUsed;
         ArrayResize(g_uDate, u + 1, 4096);
         ArrayResize(g_uYi,   u + 1, 4096);
         ArrayResize(g_uMis,  u + 1, 4096);
         ArrayResize(g_uPx,   (u + 1) * N_BOUND, 32768);
         g_uDate[u] = d;
         g_uYi[u]   = yi;
         g_uMis[u]  = g_dMis[di];
         for(int b = 0; b < N_BOUND; b++)
            g_uPx[u * N_BOUND + b] = px8[b];
         g_nUsed++;
         g_cnt[p][yi][0]++;
      }

      ArrayFree(rates);
      Print("   ", sym, " ", YEAR_BASE + yi, ": ", n, " M1 bars", (beforeHistory ? " (before the server first date, not copied)" : ""),
            (need ? "" : " (no bar needed)"), "   days used so far ", g_nUsed, "  (", (long)(GetTickCount64() - chunkStart) / 1000, " s)");
   }

   g_pairs[p].nUsed = g_nUsed;

   //--- Plausibility of every boundary price (check only; nothing is skipped because of it)
   int bad = 0;
   for(int i = 0; i < g_nUsed; i++)
   {
      for(int b = 0; b < N_BOUND; b++)
      {
         const double px = g_uPx[i * N_BOUND + b];
         if(px <= 0.0 || px < PLAUS_LO[p] || px > PLAUS_HI[p])
         {
            bad++;
            if(ArraySize(g_priceBadText) < 12)
            {
               const int sz = ArraySize(g_priceBadText);
               ArrayResize(g_priceBadText, sz + 1);
               g_priceBadText[sz] = sym + " " + FormatDate(g_uDate[i]) + " " + BOUND_NAME[b] + "=" +
                                    DoubleToString(px, g_pairs[p].digits) + " outside " +
                                    DoubleToString(PLAUS_LO[p], 2) + ".." + DoubleToString(PLAUS_HI[p], 2);
            }
         }
      }
   }
   g_pairs[p].priceBad = bad;

   //--- Raw rows and skip counts
   WritePairOutputs(p);

   //--- Hand-check text (EURUSD): first five used days
   if(p == 0)
   {
      ArrayResize(g_hcLines, 0);
      const int nShow = MathMin(HC_DAYS, g_nUsed);
      for(int i = 0; i < nShow; i++)
      {
         string line = FormatDate(g_uDate[i]) + "  prices:";
         for(int b = 0; b < N_BOUND; b++)
            line += " " + BOUND_NAME[b] + "=" + DoubleToString(g_uPx[i * N_BOUND + b], g_pairs[p].digits);

         line += "  | setups (USD pips):";
         double sm0 = 0.0;
         for(int s = 0; s < N_SETUP; s++)
         {
            const double sm = UsdMovePips(p, g_uPx[i * N_BOUND + SETUP_FROM[s]], g_uPx[i * N_BOUND + SETUP_TO]);
            if(s == 0) sm0 = sm;
            line += " " + SETUP_NAME[s] + "=" + DoubleToString(sm, 2);
         }
         line += "  | follows (USD pips):";
         double fm1 = 0.0;
         for(int f = 0; f < N_FOLLOW; f++)
         {
            const double fm = UsdMovePips(p, g_uPx[i * N_BOUND + FOLLOW_FROM[f]], g_uPx[i * N_BOUND + FOLLOW_TO[f]]);
            if(f == 1) fm1 = fm;
            line += " " + FOLLOW_NAME[f] + "=" + DoubleToString(fm, 2);
         }
         if(sm0 == 0.0)
            line += "  | S4H x F1H score: setup move 0, day excluded from this cell";
         else
            line += "  | S4H x F1H score = -sign(" + DoubleToString(sm0, 2) + ") x " + DoubleToString(fm1, 2) + " = " +
                    DoubleToString(((sm0 > 0.0) ? -1.0 : 1.0) * fm1, 2);
         const int sz = ArraySize(g_hcLines);
         ArrayResize(g_hcLines, sz + 1);
         g_hcLines[sz] = line;
      }
   }

   //--- The 12 cells of this pair
   ComputePairCells(p);
   g_pairs[p].done = true;
}


//+------------------------------------------------------------------+
//| Experts-tab output                                               |
//+------------------------------------------------------------------+
void PrintComboTable()
{
   Print("---------------- COMBO TABLE (12 combos: pair rule needs >= 5 of 7 pairs in one direction and >= 1 of them at |z| >= ",
         DoubleToString(InpZBar, 2), ") ----------------");
   Print("setup | follow | pairs_reversion | pairs_continuation | majority | pairs_z_ok_in_majority | combo_pair_ok");
   for(int gi = 0; gi < N_COMBO; gi++)
   {
      const ComboRes k = g_combos[gi];
      Print(SETUP_NAME[k.setup], " | ", FOLLOW_NAME[k.follow], " | ", k.nRev, " | ", k.nCont, " | ",
            MajorityText(k.majority), " | ", k.nZinMaj, " | ", YN(k.ok));
   }
   Print("--------------------------------------------------------------------------------------------------");
}

void PrintCellTable()
{
   Print("---------------- 84 CELLS (pair, setup, follow) ----------------");
   Print("pair setup follow | n | setup0 | mean | sd | z | z_trim | dir | years m/req | cost_bar | flags: z yrs cost combo majority");
   for(int ci = 0; ci < N_CELLS; ci++)
   {
      const CellRes c = g_cells[ci];
      string flags = "z:" + YN(c.zPass) + " yrs:" + YN(c.yearsOk) + " cost:" + YN(c.costOk) +
                     " combo:" + YN(c.comboOk) + " maj:" + YN(c.inMajority);
      if(c.trimWarn)
         flags += " TRIM_WARN";
      if(c.candidate)
         flags += " CANDIDATE";
      Print(PAIRS[c.pair], " ", SETUP_NAME[c.setup], " ", FOLLOW_NAME[c.follow], " | ", c.n, " | ", c.nSetupZero,
            " | ", NumOrNan(c.n > 0, c.mean, 4), " | ", NumOrNan(c.zDef, c.sd, 3), " | ", NumOrNan(c.zDef, c.z, 3),
            " | ", NumOrNan(c.trimDef, c.zTrim, 3), " | ", DirText(c.dir),
            " | ", c.yearsMatching, "/", c.yearsRequired, " | ", DoubleToString(COST_BAR[c.pair], 2), " | ", flags);
   }
   Print("----------------------------------------------------------------");
}

void PrintCandidates()
{
   Print("---------------- CANDIDATE CELLS (z bar, years rule, cost bar and combo pair rule all hold) ----------------");
   int count = 0;
   for(int ci = 0; ci < N_CELLS; ci++)
   {
      const CellRes c = g_cells[ci];
      if(!c.candidate)
         continue;
      count++;
      Print("CANDIDATE: ", PAIRS[c.pair], " ", SETUP_NAME[c.setup], " x ", FOLLOW_NAME[c.follow], "  n=", c.n,
            "  mean=", DoubleToString(c.mean, 4), " pips  z=", DoubleToString(c.z, 3), "  ", DirText(c.dir),
            "  years ", c.yearsMatching, "/", c.yearsRequired, "  cost bar ", DoubleToString(COST_BAR[c.pair], 2),
            "  cell_in_majority=", YN(c.inMajority), (c.trimWarn ? "  TRIM_WARN" : ""));
   }
   if(count == 0)
      Print("none");
   Print("A candidate is a lead, not an edge.");
   Print("-----------------------------------------------------------------------------------------------------------");
}

void PrintSkipTable()
{
   Print("---------------- DAY COUNTS PER PAIR (weekdays = before start + GBP excluded + mismatch skip + missing bar + used) ----------------");
   Print("pair | weekdays | BEFORE_START | MISMATCH_SKIP | GBP_EXCLUDED | MISSING_BAR | days_used | status");
   double usedSum = 0.0;
   int    usedPairs = 0;
   for(int p = 0; p < N_PAIRS; p++)
   {
      long tot[N_REASON];
      for(int r = 0; r < N_REASON; r++)
         tot[r] = 0;
      long wd = 0;
      for(int yi = 0; yi < N_YEARS; yi++)
      {
         wd += g_wdYear[yi];
         for(int r = 0; r < N_REASON; r++)
            tot[r] += g_cnt[p][yi][r];
      }
      Print(PAIRS[p], " | ", wd, " | ", tot[1], " | ", tot[2], " | ", tot[3], " | ", tot[4], " | ", tot[0], " | ", g_pairs[p].status);
      if(g_pairs[p].done)
      {
         usedSum += (double)tot[0];
         usedPairs++;
      }
   }
   if(usedPairs > 0)
      Print("Average days used per pair: ", DoubleToString(usedSum / (double)usedPairs, 1),
            "   (about 2,400 expected; about 1,900 for GBPUSD)");
   Print("---------------------------------------------------------------------------------------------------------------------------------");
}


//+------------------------------------------------------------------+
//| Validation checks (printed at the end of the run)                |
//+------------------------------------------------------------------+
void PrintChecks()
{
   Print("---------------- CHECKS ----------------");

   //--- A. OOS seal
   datetime overallMax = 0;
   bool     oosOk      = true;
   for(int p = 0; p < N_PAIRS; p++)
   {
      if(g_pairs[p].maxRead > overallMax) overallMax = g_pairs[p].maxRead;
      if(g_pairs[p].maxRead > OOS_LAST_ALLOWED) oosOk = false;
      if(g_pairs[p].maxRead > 0)
         Print(PAIRS[p], " max bar time READ = ", FormatDT(g_pairs[p].maxRead),
               "  (limit ", TimeToString(OOS_LAST_ALLOWED, TIME_DATE | TIME_SECONDS), ")  -> ",
               (g_pairs[p].maxRead <= OOS_LAST_ALLOWED ? "PASS" : "FAIL"));
   }
   Print("OOS seal: overall max bar time READ = ", (overallMax > 0 ? FormatDT(overallMax) : "n/a"),
         "  limit = ", TimeToString(OOS_LAST_ALLOWED, TIME_DATE | TIME_SECONDS),
         "  -> ", (oosOk && overallMax <= OOS_LAST_ALLOWED ? "PASS" : "FAIL"));

   //--- B. Time conversion and calendar
   Print("Time-conversion self-test (", g_selfTestCount, " vectors, run at start-up)  -> ", (g_selfTestOk ? "PASS" : "FAIL"));
   Print("Mismatch-day classification: state-based vs explicit date rule, weekdays that disagree: ", g_calDisagree,
         "  -> ", (g_calDisagree == 0 ? "PASS" : "FAIL"));
   Print("Every boundary falls on its London date in server time (no midnight / year-edge crossing): ", g_boundDateBad,
         " exceptions  -> ", (g_boundDateBad == 0 ? "PASS" : "FAIL"));

   //--- C. Day counts add up, per pair and year
   int dayBad = 0;
   for(int p = 0; p < N_PAIRS; p++)
   {
      if(!g_pairs[p].done)
         continue;
      for(int yi = 0; yi < N_YEARS; yi++)
      {
         long s = 0;
         for(int r = 0; r < N_REASON; r++)
            s += g_cnt[p][yi][r];
         if(s != g_wdYear[yi])
         {
            dayBad++;
            Print("  ERROR: ", PAIRS[p], " ", YEAR_BASE + yi, " weekdays ", g_wdYear[yi], " != before start + mismatch + GBP + missing + used = ", s);
         }
      }
      if(g_pairs[p].nUsed != g_cnt[p][0][0] + g_cnt[p][1][0] + g_cnt[p][2][0] + g_cnt[p][3][0] + g_cnt[p][4][0] +
                             g_cnt[p][5][0] + g_cnt[p][6][0] + g_cnt[p][7][0] + g_cnt[p][8][0] + g_cnt[p][9][0])
         dayBad++;
   }
   Print("Day counts: weekdays = before start + mismatch skip + GBP excluded + missing bar + days used, every pair-year: ",
         dayBad, " errors  -> ", (dayBad == 0 ? "PASS" : "FAIL"));

   //--- D. Cells and combos
   int cellsRows = 0;
   int cellsDone = 0;
   for(int ci = 0; ci < N_CELLS; ci++)
   {
      cellsRows++;
      if(g_pairs[g_cells[ci].pair].done)
         cellsDone++;
   }
   Print("Cell rows: ", g_rowsCells, " written (expected ", N_CELLS, ")  -> ", (g_rowsCells == N_CELLS && cellsRows == N_CELLS ? "PASS" : "FAIL"),
         "   cells with a finished pair: ", cellsDone);
   Print("Combo rows: ", g_rowsCombos, " written (expected ", N_COMBO, ")  -> ", (g_rowsCombos == N_COMBO ? "PASS" : "FAIL"));

   //--- E. Two-way mean / variance agreement, yearly counts
   int yrSumBad = 0;
   int agreeBad = 0;
   for(int ci = 0; ci < N_CELLS; ci++)
   {
      long ys = 0;
      for(int y = 0; y < N_YEARS; y++)
         ys += g_cells[ci].yrN[y];
      if(ys != g_cells[ci].n)
         yrSumBad++;
      if(!g_cells[ci].agree)
         agreeBad++;
   }
   Print("Mean and variance: two-pass vs Welford agree to ", DoubleToString(AGREE_TOL, 10), " for every cell: ", agreeBad,
         " disagree  -> ", (agreeBad == 0 ? "PASS" : "FAIL"));
   Print("Sum of yearly day counts equals n_days for every cell: ", yrSumBad, " errors  -> ", (yrSumBad == 0 ? "PASS" : "FAIL"));

   //--- F. CSV row counts
   long skipDaysExpected = 0;
   long usedExpected = 0;
   for(int p = 0; p < N_PAIRS; p++)
   {
      usedExpected += g_pairs[p].nUsed;
      for(int yi = 0; yi < N_YEARS; yi++)
         for(int r = 1; r < N_REASON; r++)
            skipDaysExpected += g_cnt[p][yi][r];
   }
   int pairsDone = 0;
   for(int p = 0; p < N_PAIRS; p++)
      if(g_pairs[p].done) pairsDone++;
   Print("CSV rows: raw ", g_rowsRaw, " expected ", usedExpected, "  -> ", (g_rowsRaw == usedExpected ? "PASS" : "FAIL"));
   Print("CSV rows: byyear ", g_rowsByYear, " expected ", g_expByYear, "  -> ", (g_rowsByYear == g_expByYear ? "PASS" : "FAIL"));
   Print("CSV rows: skips ", g_rowsSkips, " expected ", pairsDone * N_YEARS, "  -> ", (g_rowsSkips == pairsDone * N_YEARS ? "PASS" : "FAIL"));
   Print("CSV rows: skipdays ", g_rowsSkipDays, " expected ", skipDaysExpected, "  -> ", (g_rowsSkipDays == skipDaysExpected ? "PASS" : "FAIL"));

   //--- G. Boundary prices positive and plausible
   int totalPriceBad = 0;
   for(int p = 0; p < N_PAIRS; p++)
      totalPriceBad += g_pairs[p].priceBad;
   Print("Boundary prices positive and inside the plausible range of the pair: ", totalPriceBad, " outside  -> ",
         (totalPriceBad == 0 ? "PASS" : "FAIL"));
   for(int i = 0; i < ArraySize(g_priceBadText); i++)
      Print("   ", g_priceBadText[i]);
   if(totalPriceBad > 0)
      Print("   (first examples shown; nothing was skipped or changed because of this)");

   //--- H. Recount of bars
   int recountBad = 0;
   for(int p = 0; p < N_PAIRS; p++)
      if(!g_pairs[p].recountOk) recountBad++;
   Print("Bars returned vs independent recount (every copy): ", recountBad, " pairs differ  -> ", (recountBad == 0 ? "PASS" : "FAIL"));

   Print("Day-of-week formula agrees with MT5 date functions  -> ", (CheckDayOfWeekFormula() ? "PASS" : "FAIL"));

   //--- I. Hand-check (EURUSD)
   Print("---------------- HAND-CHECK EURUSD: first ", HC_DAYS, " event days (USD pips; EURUSD s = -1) ----------------");
   if(ArraySize(g_hcLines) == 0)
      Print("   no EURUSD event day available");
   for(int i = 0; i < ArraySize(g_hcLines); i++)
      Print("   ", g_hcLines[i]);

   const int hci = 0 * (N_SETUP * N_FOLLOW) + 2 * N_FOLLOW + 1;     // EURUSD, S1H, F1H
   const CellRes hc = g_cells[hci];
   Print("Full cell computation EURUSD S1H x F1H: n = ", hc.n, ", days with setup move 0 excluded = ", hc.nSetupZero,
         ", sum = ", DoubleToString(hc.sum, 6), ", mean = ", DoubleToString(hc.mean, 6),
         ", sd = ", DoubleToString(hc.sd, 6), ", z = ", DoubleToString(hc.z, 4));
   Print("   second method (Welford): mean = ", DoubleToString(hc.meanW, 6), ", sd = ", DoubleToString(hc.sdW, 6),
         "   z = mean / (sd / sqrt(n)) = ", DoubleToString(hc.mean, 6), " / (", DoubleToString(hc.sd, 6), " / sqrt(", hc.n, "))");
   Print("   score = -sign(setup move) x follow move; positive = REVERSION. n_pos ", hc.nPos, ", n_neg ", hc.nNeg,
         ", n_zero ", hc.nZero, ", hit rate ", DoubleToString(hc.hitRate, 2), "%");

   //--- J. ATTENTION (flag only)
   Print("---------------- ATTENTION ----------------");
   int attention = 0;
   for(int p = 0; p < N_PAIRS; p++)
   {
      if(g_pairs[p].status == "LOAD_FAILED" || g_pairs[p].status == "NO_IS_DATA")
      {
         attention++;
         Print("*** ATTENTION: ", PAIRS[p], " is ", g_pairs[p].status, ". ", g_pairs[p].issues);
      }
      else if(StringLen(g_pairs[p].issues) > 0)
      {
         attention++;
         Print("*** ATTENTION: ", PAIRS[p], ": ", g_pairs[p].issues);
      }
   }
   for(int ci = 0; ci < N_CELLS; ci++)
   {
      if(g_cells[ci].trimWarn)
      {
         attention++;
         Print("*** ATTENTION: TRIM_WARN ", PAIRS[g_cells[ci].pair], " ", SETUP_NAME[g_cells[ci].setup], " x ", FOLLOW_NAME[g_cells[ci].follow],
               "  z=", DoubleToString(g_cells[ci].z, 3), "  trimmed z=", NumOrNan(g_cells[ci].trimDef, g_cells[ci].zTrim, 3));
      }
   }
   if(attention == 0)
      Print("No ATTENTION conditions were raised.");
   if(g_stopped)
      Print("*** The run was stopped before every pair finished; cells of unfinished pairs are empty and the combo table is INCOMPLETE.");
   Print("Nothing was filled, repaired or changed. These lines only flag. No pass/fail decision is made on the data.");
   Print("The script made no trading calls, set no indicators, and did not touch a chart.");
   Print("----------------------------------------");
}


//+------------------------------------------------------------------+
//| OnStart - script entry point                                     |
//+------------------------------------------------------------------+
void OnStart()
{
   const ulong scriptStart = GetTickCount64();

   Print("==================================================================");
   Print("FX Fix Event Study v1.00 | M1 | MEASUREMENT ONLY, NO TRADING | 84 pre-registered cells");
   Print("All timestamps are raw broker SERVER time as returned by MT5, unless a line says London.");

   //--- Range: clamp the end to the OOS limit
   g_rangeEnd = D'2024.12.31 23:59:59';
   if(g_rangeEnd > OOS_LAST_ALLOWED)
      g_rangeEnd = OOS_LAST_ALLOWED;
   Print("Event days: London weekdays ", FormatDate(STUDY_START), " to ", FormatDate(g_rangeEnd),
         "   (clamped at ", TimeToString(OOS_LAST_ALLOWED, TIME_DATE | TIME_SECONDS), ")");
   if(InpLoadTimeoutSec < 1)
   {
      Print("ERROR: InpLoadTimeoutSec must be 1 or more. Aborting.");
      return;
   }
   if(InpZBar <= 0.0)
   {
      Print("ERROR: InpZBar must be positive. Aborting.");
      return;
   }
   if(MathAbs(InpZBar - 3.43) > 1.0e-12)
      Print("WARNING: InpZBar is ", DoubleToString(InpZBar, 4), ", not the pre-registered 3.43.");

   if(!CheckDayOfWeekFormula())
   {
      Print("ERROR: the day-of-week formula disagrees with MT5's own date functions. Aborting.");
      return;
   }

   //--- Time-conversion self-test (21 vectors): abort if any fails
   if(!RunTimeSelfTest())
   {
      Print("ERROR: the time-conversion self-test failed. Aborting before any history is read.");
      return;
   }

   //--- Calendar and cross-checks
   if(!BuildCalendar())
      return;
   if(g_calDisagree > 0 || g_boundDateBad > 0)
   {
      Print("ERROR: calendar cross-checks failed (rule-based mismatch disagreements ", g_calDisagree,
            ", boundaries off their date ", g_boundDateBad, "). Aborting before any history is read.");
      return;
   }
   Print("London weekdays from ", FormatDate(CAL_START), ": ", g_nDates, "   years ", YEAR_BASE, " to ", YEAR_BASE + N_YEARS - 1);

   //--- Pair set-up: exact names, 3 or 5 digits (10 points = 1 pip)
   ArrayResize(g_pairs, N_PAIRS);
   ArrayResize(g_cells, N_CELLS);
   ArrayResize(g_combos, N_COMBO);
   for(int p = 0; p < N_PAIRS; p++)
   {
      g_pairs[p].symbol      = PAIRS[p];
      g_pairs[p].status      = "OK";
      g_pairs[p].issues      = "";
      g_pairs[p].firstServer = 0;
      g_pairs[p].maxRead     = 0;
      g_pairs[p].bars        = 0;
      g_pairs[p].recountOk   = true;
      g_pairs[p].nUsed       = 0;
      g_pairs[p].priceBad    = 0;
      g_pairs[p].done        = false;

      ResetLastError();
      if(!SymbolSelect(PAIRS[p], true))
      {
         Print("ERROR: symbol ", PAIRS[p], " could not be found or selected (error ", GetLastError(),
               "). The 84 cells are fixed, so the run is aborted. Check the exact broker name.");
         return;
      }
      g_pairs[p].digits = (int)SymbolInfoInteger(PAIRS[p], SYMBOL_DIGITS);
      g_pairs[p].point  = SymbolInfoDouble(PAIRS[p], SYMBOL_POINT);
      g_pairs[p].pip    = 10.0 * g_pairs[p].point;
      if((g_pairs[p].digits != 3 && g_pairs[p].digits != 5) || g_pairs[p].point <= 0.0)
      {
         Print("ERROR: ", PAIRS[p], " has SYMBOL_DIGITS = ", g_pairs[p].digits,
               " (expected 3 or 5), so 10 points = 1 pip does not hold. Aborting.");
         return;
      }
      for(int s = 0; s < N_SETUP; s++)
         for(int f = 0; f < N_FOLLOW; f++)
            InitCell(g_cells[p * (N_SETUP * N_FOLLOW) + s * N_FOLLOW + f], p, s, f);
   }
   for(int gi = 0; gi < N_COMBO; gi++)
   {
      g_combos[gi].setup = gi / N_FOLLOW;
      g_combos[gi].follow = gi % N_FOLLOW;
      g_combos[gi].nRev = 0;
      g_combos[gi].nCont = 0;
      g_combos[gi].majority = 0;
      g_combos[gi].nZinMaj = 0;
      g_combos[gi].ok = false;
   }
   ArrayInitialize(g_cnt, 0);

   Print("Pairs (", N_PAIRS, "): EURUSD, GBPUSD, AUDUSD, NZDUSD, USDJPY, USDCAD, USDCHF");
   Print("Cost bars (pips, fixed): EURUSD 1.05, GBPUSD 1.50, AUDUSD 1.20, NZDUSD 1.65, USDJPY 1.82, USDCAD 1.68, USDCHF 1.25");
   Print("Years required: 7 of 10 (GBPUSD 6 of 8). z bar ", DoubleToString(InpZBar, 2),
         ". Trim = ceil(n/100) days with the largest |score|.");
   Print("Exclusions, in order: BEFORE_START, GBP_EXCLUDED (GBPUSD 2018-2019), MISMATCH_SKIP (2015-2020 only), MISSING_BAR.");
   Print("Terminal 'Max bars in chart' (TERMINAL_MAXBARS) = ", TerminalInfoInteger(TERMINAL_MAXBARS));

   if(!OpenOutputs(BuildStamp()))
      return;

   //--- One pair at a time
   int pairsDone = 0;
   for(int p = 0; p < N_PAIRS; p++)
   {
      if(IsStopped())
      {
         g_stopped = true;
         Print("Script stopped by the user. Finished pairs are already in the raw, skips and skipdays files.");
         break;
      }

      const ulong pairStart = GetTickCount64();
      Print("======== [", p + 1, "/", N_PAIRS, "] ", PAIRS[p], "  (elapsed ", (long)(GetTickCount64() - scriptStart) / 1000, " s) ========");

      ProcessPair(p);
      if(g_pairs[p].done)
      {
         pairsDone++;
         Print(PAIRS[p], ": ", g_pairs[p].status, "  days used ", g_pairs[p].nUsed, "  M1 bars ", g_pairs[p].bars,
               "  max time read ", (g_pairs[p].maxRead > 0 ? FormatDT(g_pairs[p].maxRead) : "n/a"));
      }
      Print("======== ", PAIRS[p], " finished in ", (long)(GetTickCount64() - pairStart) / 1000,
            " s  (run total ", (long)(GetTickCount64() - scriptStart) / 1000, " s) ========");
   }

   //--- Combos, pair rule, candidates, result files
   ComputeCombos();
   WriteResultFiles();
   CloseOutputs();

   //--- Reports
   PrintSkipTable();
   PrintComboTable();
   PrintCellTable();
   PrintCandidates();
   PrintChecks();

   int candidates = 0;
   for(int ci = 0; ci < N_CELLS; ci++)
      if(g_cells[ci].candidate) candidates++;
   Print("SUMMARY: pairs finished ", pairsDone, " of ", N_PAIRS, ", cells ", N_CELLS, ", combos passing the pair rule ",
         (g_combos[0].ok ? 1 : 0) + (g_combos[1].ok ? 1 : 0) + (g_combos[2].ok ? 1 : 0) + (g_combos[3].ok ? 1 : 0) +
         (g_combos[4].ok ? 1 : 0) + (g_combos[5].ok ? 1 : 0) + (g_combos[6].ok ? 1 : 0) + (g_combos[7].ok ? 1 : 0) +
         (g_combos[8].ok ? 1 : 0) + (g_combos[9].ok ? 1 : 0) + (g_combos[10].ok ? 1 : 0) + (g_combos[11].ok ? 1 : 0),
         ", CANDIDATE cells ", candidates);
   for(int i = 0; i < N_FILES; i++)
      Print("CSV: ", g_fileNames[i]);
   Print("Location: ", TerminalInfoString(TERMINAL_DATA_PATH), "\\MQL5\\Files\\");
   Print("Total run time: ", (long)(GetTickCount64() - scriptStart) / 1000, " s");
   Print("==================================================================");
}
//+------------------------------------------------------------------+
