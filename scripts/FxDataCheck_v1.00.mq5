//+------------------------------------------------------------------+
//|  FxDataCheck.mq5                                                 |
//|  M1 data check for the 4pm London fix and month-end tests        |
//|  (SCRIPT). Step 1 of 3. Measures AVAILABILITY, GAPS, SPREAD and  |
//|  TIME MAPPING only. No trading, no indicators, no chart changes, |
//|  no waiting for ticks. Reports and flags; never decides pass/    |
//|  fail and never fills or repairs missing bars.                   |
//|                                                                  |
//|  v1.00  Built from the structure of CryptoFirstBar v2.00         |
//|         (loading loop, OOS clamp, first-bar logic, status order, |
//|         CSV-per-symbol, Experts-tab checks).                     |
//|                                                                  |
//|  WHAT IT READS                                                   |
//|    Bar times, counts, the spread field and the bar OPEN price.   |
//|    For the time-mapping check also high and low, used ONLY as an |
//|    absolute range (high - low). No signed price change, return, |
//|    trend or direction statistic is computed or printed anywhere. |
//|    (US500.cash: opens are used only for "<= 0" and an unsigned   |
//|    "jump above 2%" count; no price value is printed.)            |
//|                                                                  |
//|  TIME                                                            |
//|    All timestamps are raw broker SERVER time unless a column or  |
//|    line is labelled London. London -> UTC -> server by RULES:    |
//|      UK : BST (UTC+1) from 01:00 UTC last Sunday of March to     |
//|           01:00 UTC last Sunday of October, otherwise GMT.       |
//|      US : DST from 07:00 UTC 2nd Sunday of March to 06:00 UTC    |
//|           1st Sunday of November. Server = UTC+3 inside, UTC+2   |
//|           outside.                                               |
//|    A start-up self-test (5 vectors plus date-rule vectors)       |
//|    aborts the run if anything disagrees.                         |
//|                                                                  |
//|  EVENT DAYS                                                      |
//|    London weekday = Monday-Friday London date. Boundary bar =    |
//|    the M1 bar whose OPEN time equals the boundary exactly.       |
//|    Daily boundaries (London): 12:00 14:00 15:00 15:55 16:05      |
//|                               17:00 18:00 20:00                  |
//|    Month-end boundaries     : 15:00 15:55 16:05 17:00            |
//|    Window = 12:00-20:00 London inclusive = 481 M1 bars/day.      |
//|    Fix window = 15:55-16:05 inclusive = 11 bars/day.             |
//|    Usable daily day = all 8 daily boundary bars exist.           |
//|    Month-end day E = last Mon-Fri of the calendar month; usable  |
//|    if all 4 month-end boundary bars exist. Never moved.          |
//|    A weekday is included only if its whole date lies inside the  |
//|    (clamped) range.                                              |
//|                                                                  |
//|  CHOICES WHERE THE SPEC WAS SILENT (all stated again in the log) |
//|    - A gap = run of consecutive missing M1 minutes inside one    |
//|      day's window. start = first missing minute, end = last      |
//|      missing minute (inclusive), minutes = number missing.       |
//|    - WHOLE_DAY weekdays are listed once and are NOT counted in   |
//|      gaps_ge5/30/120 or longest_gap_min (whole_days_missing      |
//|      carries them).                                              |
//|    - longest run of WHOLE_DAY = consecutive weekdays in the      |
//|      weekday sequence (Friday then Monday are consecutive).      |
//|      Ties: the earliest run is reported.                         |
//|    - Spread: every boundary bar that exists is used (not only    |
//|      usable days). bars_used counts all of them, zero or not.    |
//|      Median and 90th percentile (nearest rank) use non-zero      |
//|      spreads only. pips = spread points / 10 (3 or 5 digits).    |
//|      ATTENTION if zero-spread bars exceed 20% of a pair-year's   |
//|      boundary bars (all 8 boundaries together).                  |
//|    - Time map: server minutes 14:00..17:00 INCLUSIVE (181), mean |
//|      of (high-low) in pips over the days where that minute's bar |
//|      exists. days = weekdays in the group with at least one bar  |
//|      in that period. Rank of 15:30: 1 + number of minutes with a |
//|      strictly higher mean. top3 is joined with |.                |
//|    - US500.cash: first/last date = first and last weekday with a |
//|      23:00 bar in that year. Jump check only between M1 bars     |
//|      exactly 60 s apart. Month-end rule: a date before the range |
//|      start is not read and shows N/A.                            |
//|    - First-bar check compares max(server first date, range      |
//|      start) with the first M1 bar returned by the year copies.   |
//|                                                                  |
//|  LOADING                                                         |
//|    One calendar (server) year of M1 at a time with CopyRates,    |
//|    processed and freed. The London date of every boundary is the |
//|    same calendar date as the server date (12:00-20:00 London is  |
//|    14:00-23:00 server), so no lookup crosses a year edge.        |
//|    A year entirely before the server first date is not copied.   |
//|                                                                  |
//|  OOS SEAL                                                        |
//|    Range end is hard-clamped to 2024.12.31 23:59:59 in code.     |
//|    Every copy ends at or before the clamp. The maximum bar time  |
//|    read is printed per symbol and checked.                       |
//|                                                                  |
//|  OUTPUT (MQL5/Files, stamp YYYYMMDD_HHMM)                        |
//|    fxcheck_summary_*  fxcheck_byyear_*  fxcheck_gaps_*           |
//|    fxcheck_spread_*   fxcheck_timemap_* fxcheck_monthend_*       |
//|    fxcheck_us500_byyear_*                                        |
//|  Rows are appended as each symbol finishes.                      |
//+------------------------------------------------------------------+
#property copyright "FX data check"
#property version   "1.00"
#property description "M1 availability, gaps, spread and time-mapping check. No trading."
#property script_show_inputs

//--- Hard OOS limit: no bar opened after this time may be read.
const datetime OOS_LAST_ALLOWED = D'2024.12.31 23:59:59';

//--- The one index symbol; every other symbol in the list is treated as an FX pair.
const string   INDEX_SYMBOL = "US500.cash";

#define MAX_YEARS             30      // maximum calendar years in the range
#define N_BOUND               8       // daily boundaries
#define WIN_MINUTES           481     // 12:00..20:00 London inclusive
#define FIX_FIRST_MIN         235     // 15:55 = 12:00 + 235 min
#define FIX_LAST_MIN          245     // 16:05 = 12:00 + 245 min
#define FIX_EXPECTED          11      // bars per day in the fix window
#define TM_MINUTES            181     // server 14:00..17:00 inclusive
#define TM_1530_INDEX         90      // 15:30 = 14:00 + 90 min
#define MAX_DAYS_PER_YEAR     400     // capacity of the spread value store per boundary
#define SYNC_PROBE_DAYS       7       // size of the small sync copy, ending at the clamp
#define OFFSET_LIMIT_HRS      48      // first-bar offset of this many hours or more = MISMATCH
#define LIST_CAP              60      // dates listed in the log for US500 sanity items
#define ZERO_SPREAD_ATTN_PCT  20.0    // ATTENTION above this percent of zero-spread boundary bars

//--- Boundaries in minutes after 12:00 London, and their labels (London time)
const int    BOUND_OFF[8]   = {0, 120, 180, 235, 245, 300, 360, 480};
const string BOUND_LABEL[8] = {"12:00", "14:00", "15:00", "15:55", "16:05", "17:00", "18:00", "20:00"};
//--- Month-end set = indices into the daily table: 15:00, 15:55, 16:05, 17:00
const int    ME_IDX[4]      = {2, 3, 4, 5};

//--- Time self-test vectors: 16:00 London on 2024-MM-DD should be HH:00 server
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
input group "=== Symbols (comma separated, exact broker names, no suffix) ==="
input string   InpSymbolList = "EURUSD,GBPUSD,AUDUSD,NZDUSD,USDJPY,USDCAD,USDCHF,US500.cash";   // Symbol list

input group "=== Range (end is clamped to 2024.12.31 23:59:59) ==="
input datetime InpRangeStart = D'2015.01.01 00:00';        // First day checked (server date)
input datetime InpRangeEnd   = D'2024.12.31 23:59:59';     // Range end

input group "=== Gaps, flags, housekeeping ==="
input int      InpGapMinMinutes  = 5;       // Smallest gap listed in the gaps CSV (minutes)
input double   InpUsableFlagPct  = 95.0;    // Pair-year flagged LOW below this percent of usable weekdays
input int      InpLoadTimeoutSec = 120;     // Max seconds to wait per step, per symbol-year chunk


//=== Data structures =================================================

// One output row = one requested symbol.
struct SymRow
{
   string   symbol;
   string   status;          // OK, NOT_FOUND, LOAD_FAILED, MISMATCH, NO_IS_DATA
   string   issues;
   bool     isIndex;
   int      digits;
   double   point;
   double   pip;             // 10 * point (FX pairs only)
   datetime firstServer;     // SERIES_SERVER_FIRSTDATE, 0 = not available
   datetime firstLocal;      // SERIES_FIRSTDATE read before any copy, 0 = not available
   datetime firstCopy;       // first M1 bar returned by the year copies, 0 = none
   datetime lastIn;          // last bar returned (always <= clamp), 0 = none
   long     bars;            // M1 bars returned in range
   datetime maxRead;         // latest bar time read, 0 = none
   bool     recountOk;       // recount of every copy equals its count and times ascend
   bool     dataBuilt;       // per-year data exist for this symbol
   long     weekdaysTotal;
   long     usableTotal;     // usable daily days (FX)
   long     meUsableTotal;   // usable month-end events (FX) or rule_inputs_ok = Y months (US500)
   int      runLen;          // longest run of consecutive missing weekdays
   datetime runStart;
   datetime runEnd;
};

// Per symbol and calendar year. Numbers only.
struct YearAcc
{
   long     weekdays;
   long     m1Bars;          // bars returned for the year
   long     winBars;         // FX: window bars present.  US500: weekdays with a 23:00 bar
   long     fixBars;
   int      wholeDays;
   int      gap5;
   int      gap30;
   int      gap120;
   int      longestGap;
   long     gapMinSum;       // all missing minutes on non-WHOLE_DAY days (any run length)
   int      usableDaily;
   int      meEvents;
   int      meUsable;
   int      sprUsed[N_BOUND];
   int      sprZero[N_BOUND];
   double   sprMed[N_BOUND];
   double   sprP90[N_BOUND];
   bool     zeroAttn;
   int      tmDays[2];       // group 0 = all weekdays, 1 = mismatch weekdays
   int      tmPeakMin[2];    // index into the 181 minutes
   int      tmRank[2];       // rank of 15:30, 0 = not available
   double   tmPeak[2];
   double   tmMedian[2];
   datetime firstDate;       // US500
   datetime lastDate;
   long     nonPos;
   long     jumps;
};

// One listed gap / whole day / missing 23:00 bar.
struct GapRow
{
   int      kind;            // 0 GAP, 1 WHOLE_DAY, 2 NO_2300_BAR
   datetime date;
   datetime startL;
   datetime endL;
   datetime startS;
   int      minutes;
};


//=== Global state (g_ prefix) ========================================
string      g_symList[];
SymRow      g_rows[];
YearAcc     g_acc[];                     // index = symbol * g_nYears + year index
string      g_tmTop3[];                  // index = (symbol * g_nYears + year index) * 2 + group
string      g_tmFlag[];

datetime    g_rangeStartDate = 0;        // midnight of the first day
datetime    g_rangeEnd       = 0;        // clamped
int         g_yearBase = 0;
int         g_nYears   = 0;
datetime    g_yStart[];                  // Jan 1 00:00 of each year; one extra entry after the last
int         g_yDateFirst[];              // first / last index in the weekday list for each year
int         g_yDateLast[];

//--- Weekday calendar (London weekdays = same calendar dates as server dates)
datetime    g_dDate[];                   // midnight of the date
datetime    g_dWin[];                    // SERVER time of 12:00 London
bool        g_dMismatch[];               // UK and US DST states differ
bool        g_dMonthEnd[];
int         g_dMonthIdx[];
int         g_nDates = 0;

//--- Months (E = last Mon-Fri of the month)
datetime    g_mE[];
datetime    g_mD[];                      // Mon-Fri before E
datetime    g_mP[];                      // last Mon-Fri of the previous month
int         g_mUsable[];                 // FX: -1 not seen, 0 no, 1 yes
string      g_mMissing[];                // FX: missing month-end boundaries
int         g_nMonths = 0;
bool        g_has2300[];                 // US500: bar at 23:00 by calendar day
long        g_dayBase = 0;               // day number of g_rangeStartDate

//--- Calendar / self-test results (reported in CHECKS)
bool        g_selfTestOk    = false;
int         g_selfTestCount = 0;
int         g_calDisagree   = 0;         // state-based vs rule-based mismatch classification
int         g_boundDisagree = 0;         // per-boundary conversion vs 12:00 + offset
int         g_mismatchDays  = 0;

//--- Per-year work arrays (FX)
double      g_sprVals[N_BOUND][MAX_DAYS_PER_YEAR];
int         g_sprCnt[N_BOUND];
int         g_sprZeroCnt[N_BOUND];
int         g_sprUsedCnt[N_BOUND];
double      g_tmSum[2][TM_MINUTES];
int         g_tmCnt[2][TM_MINUTES];
int         g_tmDaysCnt[2];

//--- Gap buffer for the current symbol
GapRow      g_gaps[];
int         g_gapCount = 0;

//--- Longest missing-weekday run (current symbol)
int         g_runCur = 0;
datetime    g_runCurStart = 0;
datetime    g_runCurEnd   = 0;
int         g_runBest = 0;
datetime    g_runBestStart = 0;
datetime    g_runBestEnd   = 0;

//--- US500 sanity carry between year copies
datetime    g_prevTime = 0;
double      g_prevOpen = 0.0;
datetime    g_jumpDates[];
datetime    g_nonPosDates[];

//--- Pass status (current symbol)
bool        g_passTimedOut = false;
bool        g_passOos      = false;
string      g_passIssues   = "";

//--- Worked hand-check (EURUSD 2018): first three listed gaps
bool        g_hcActive = false;
int         g_hcCount  = 0;
int         g_hcKind[3];
datetime    g_hcDate[3];
datetime    g_hcStartL[3];
datetime    g_hcEndL[3];
int         g_hcMin[3];

//--- Output files
#define N_FILES 7
int         g_h[N_FILES];
string      g_fileNames[N_FILES];
long        g_rowsSummary = 0, g_rowsByYear = 0, g_rowsGaps = 0, g_rowsSpread = 0,
            g_rowsTimemap = 0, g_rowsMonthend = 0, g_rowsUsByYear = 0;
long        g_expByYear = 0, g_expGaps = 0, g_expSpread = 0, g_expTimemap = 0,
            g_expMonthend = 0, g_expUsByYear = 0;

long        g_neededBars = 0;            // weekdays * 1440, for the TERMINAL_MAXBARS flag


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

void AddRowIssue(SymRow &row, const string text)
{
   if(StringLen(row.issues) > 0)
      row.issues += "; ";
   row.issues += text;
}

void AddPassIssue(const string text)
{
   if(StringLen(g_passIssues) > 0)
      g_passIssues += "; ";
   g_passIssues += text;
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


//+------------------------------------------------------------------+
//| BuildCalendar - weekday list, month list, per-date server times  |
//+------------------------------------------------------------------+
bool BuildCalendar()
{
   g_yearBase = YearOfTime(g_rangeStartDate);
   g_nYears   = YearOfTime(g_rangeEnd) - g_yearBase + 1;
   if(g_nYears < 1 || g_nYears > MAX_YEARS)
   {
      Print("ERROR: the range spans ", g_nYears, " calendar years; the limit is ", MAX_YEARS, ". Aborting.");
      return false;
   }

   ArrayResize(g_yStart, g_nYears + 1);
   for(int i = 0; i <= g_nYears; i++)
      g_yStart[i] = MakeDate(g_yearBase + i, 1, 1);

   ArrayResize(g_yDateFirst, g_nYears);
   ArrayResize(g_yDateLast,  g_nYears);
   for(int i = 0; i < g_nYears; i++)
   {
      g_yDateFirst[i] = -1;
      g_yDateLast[i]  = -1;
   }

   //--- Weekday list: a date is included only if the whole date is inside the range
   g_nDates = 0;
   for(datetime d = g_rangeStartDate; d + 86399 <= g_rangeEnd; d += 86400)
   {
      if(!IsWeekdayDate(d))
         continue;

      const int idx = g_nDates;
      ArrayResize(g_dDate,      idx + 1);
      ArrayResize(g_dWin,       idx + 1);
      ArrayResize(g_dMismatch,  idx + 1);
      ArrayResize(g_dMonthEnd,  idx + 1);
      ArrayResize(g_dMonthIdx,  idx + 1);

      g_dDate[idx]     = d;
      g_dWin[idx]      = LondonToServer(d, 12, 0);
      g_dMismatch[idx] = IsMismatchState(d);
      g_dMonthEnd[idx] = false;
      g_dMonthIdx[idx] = -1;
      g_nDates++;

      const int yi = YearOfTime(d) - g_yearBase;
      if(g_yDateFirst[yi] < 0)
         g_yDateFirst[yi] = idx;
      g_yDateLast[yi] = idx;

      // Cross-checks: rule-based mismatch, and every boundary against 12:00 + offset
      if(g_dMismatch[idx] != IsMismatchRule(d))
         g_calDisagree++;
      if(g_dMismatch[idx])
         g_mismatchDays++;
      for(int b = 0; b < N_BOUND; b++)
      {
         const int off = BOUND_OFF[b];
         const datetime conv = LondonToServer(d, 12 + off / 60, off % 60);
         if(conv != g_dWin[idx] + (datetime)(off * 60))
            g_boundDisagree++;
      }
   }
   if(g_nDates == 0)
   {
      Print("ERROR: no weekday inside the range. Aborting.");
      return false;
   }

   //--- Month list: E = last Mon-Fri of each calendar month wholly or partly in range
   g_nMonths = 0;
   const int endYear = YearOfTime(g_rangeEnd);
   for(int y = g_yearBase; y <= endYear; y++)
   {
      for(int m = 1; m <= 12; m++)
      {
         const datetime first     = MakeDate(y, m, 1);
         const datetime nextFirst = (m == 12) ? MakeDate(y + 1, 1, 1) : MakeDate(y, m + 1, 1);
         const datetime e         = LastWeekdayOnOrBefore(nextFirst - 86400);
         if(e < g_rangeStartDate || e + 86399 > g_rangeEnd)
            continue;

         const int mi = g_nMonths;
         ArrayResize(g_mE,       mi + 1);
         ArrayResize(g_mD,       mi + 1);
         ArrayResize(g_mP,       mi + 1);
         ArrayResize(g_mUsable,  mi + 1);
         ArrayResize(g_mMissing, mi + 1);
         g_mE[mi]       = e;
         g_mD[mi]       = PrevWeekday(e);
         g_mP[mi]       = LastWeekdayOnOrBefore(first - 86400);
         g_mUsable[mi]  = -1;
         g_mMissing[mi] = "";
         g_nMonths++;

         for(int di = 0; di < g_nDates; di++)
         {
            if(g_dDate[di] == e)
            {
               g_dMonthEnd[di] = true;
               g_dMonthIdx[di] = mi;
               break;
            }
         }
      }
   }

   //--- US500 presence table (calendar days from the first day)
   g_dayBase = (long)g_rangeStartDate / 86400;
   const int spanDays = (int)(((long)g_rangeEnd / 86400) - g_dayBase) + 2;
   ArrayResize(g_has2300, spanDays);

   g_neededBars = (long)g_nDates * 1440;
   return true;
}


//+------------------------------------------------------------------+
//| Account / symbol list                                            |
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

void InitRow(SymRow &row, const string symbol)
{
   row.symbol        = symbol;
   row.status        = "OK";
   row.issues        = "";
   row.isIndex       = (symbol == INDEX_SYMBOL);
   row.digits        = 0;
   row.point         = 0.0;
   row.pip           = 0.0;
   row.firstServer   = 0;
   row.firstLocal    = 0;
   row.firstCopy     = 0;
   row.lastIn        = 0;
   row.bars          = 0;
   row.maxRead       = 0;
   row.recountOk     = true;
   row.dataBuilt     = false;
   row.weekdaysTotal = 0;
   row.usableTotal   = 0;
   row.meUsableTotal = 0;
   row.runLen        = 0;
   row.runStart      = 0;
   row.runEnd        = 0;
}

void InitAcc(YearAcc &a)
{
   a.weekdays   = 0;
   a.m1Bars     = 0;
   a.winBars    = 0;
   a.fixBars    = 0;
   a.wholeDays  = 0;
   a.gap5       = 0;
   a.gap30      = 0;
   a.gap120     = 0;
   a.longestGap = 0;
   a.gapMinSum  = 0;
   a.usableDaily = 0;
   a.meEvents   = 0;
   a.meUsable   = 0;
   a.zeroAttn   = false;
   for(int b = 0; b < N_BOUND; b++)
   {
      a.sprUsed[b] = 0;
      a.sprZero[b] = 0;
      a.sprMed[b]  = 0.0;
      a.sprP90[b]  = 0.0;
   }
   for(int g = 0; g < 2; g++)
   {
      a.tmDays[g]    = 0;
      a.tmPeakMin[g] = 0;
      a.tmRank[g]    = 0;
      a.tmPeak[g]    = 0.0;
      a.tmMedian[g]  = 0.0;
   }
   a.firstDate = 0;
   a.lastDate  = 0;
   a.nonPos    = 0;
   a.jumps     = 0;
}

// Clear everything a pass accumulates for one symbol (also used before the retry pass).
void ResetSymbolState(const int symIdx, SymRow &row)
{
   for(int yi = 0; yi < g_nYears; yi++)
   {
      const int ai = symIdx * g_nYears + yi;
      InitAcc(g_acc[ai]);
      g_tmTop3[ai * 2]     = "";
      g_tmTop3[ai * 2 + 1] = "";
      g_tmFlag[ai * 2]     = "";
      g_tmFlag[ai * 2 + 1] = "";
   }

   ArrayResize(g_gaps, 0);
   g_gapCount = 0;

   for(int mi = 0; mi < g_nMonths; mi++)
   {
      g_mUsable[mi]  = -1;
      g_mMissing[mi] = "";
   }
   ArrayInitialize(g_has2300, false);

   g_runCur = 0;
   g_runCurStart = 0;
   g_runCurEnd = 0;
   g_runBest = 0;
   g_runBestStart = 0;
   g_runBestEnd = 0;

   g_prevTime = 0;
   g_prevOpen = 0.0;
   ArrayResize(g_jumpDates, 0);
   ArrayResize(g_nonPosDates, 0);

   g_passTimedOut = false;
   g_passOos      = false;
   g_passIssues   = "";

   g_hcActive = (row.symbol == "EURUSD");
   g_hcCount  = 0;

   row.firstCopy = 0;
   row.lastIn    = 0;
   row.bars      = 0;
   row.maxRead   = 0;
   row.recountOk = true;
}

// Record a listed gap, whole day or missing 23:00 bar.
void AddGap(const int kind, const datetime date, const datetime startL, const datetime endL,
            const datetime startS, const int minutes)
{
   const int sz = ArraySize(g_gaps);
   ArrayResize(g_gaps, sz + 1, 8192);
   g_gaps[sz].kind    = kind;
   g_gaps[sz].date    = date;
   g_gaps[sz].startL  = startL;
   g_gaps[sz].endL    = endL;
   g_gaps[sz].startS  = startS;
   g_gaps[sz].minutes = minutes;
   g_gapCount = sz + 1;

   // Worked hand-check: first three listed rows of EURUSD 2018
   if(g_hcActive && kind != 2 && g_hcCount < 3 && YearOfTime(date) == 2018)
   {
      g_hcKind[g_hcCount]   = kind;
      g_hcDate[g_hcCount]   = date;
      g_hcStartL[g_hcCount] = startL;
      g_hcEndL[g_hcCount]   = endL;
      g_hcMin[g_hcCount]    = minutes;
      g_hcCount++;
   }
}

// Track the longest run of consecutive missing weekdays (ties: the earliest run is kept).
void TrackMissingDay(const datetime d, const bool missing)
{
   if(missing)
   {
      if(g_runCur == 0)
         g_runCurStart = d;
      g_runCur++;
      g_runCurEnd = d;
      if(g_runCur > g_runBest)
      {
         g_runBest      = g_runCur;
         g_runBestStart = g_runCurStart;
         g_runBestEnd   = g_runCurEnd;
      }
   }
   else
      g_runCur = 0;
}


//+------------------------------------------------------------------+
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
void FinalizeYearSpreadAndTimeMap(const int accIdx)
{
   //--- Spread per boundary
   int usedAll = 0;
   int zeroAll = 0;
   for(int b = 0; b < N_BOUND; b++)
   {
      g_acc[accIdx].sprUsed[b] = g_sprUsedCnt[b];
      g_acc[accIdx].sprZero[b] = g_sprZeroCnt[b];
      usedAll += g_sprUsedCnt[b];
      zeroAll += g_sprZeroCnt[b];

      const int nz = g_sprCnt[b];
      if(nz > 0)
      {
         double tmp[];
         ArrayResize(tmp, nz);
         for(int i = 0; i < nz; i++)
            tmp[i] = g_sprVals[b][i];
         ArraySort(tmp);
         g_acc[accIdx].sprMed[b] = MedianSorted(tmp, nz);
         g_acc[accIdx].sprP90[b] = PercentileSorted(tmp, nz, 0.9);
         ArrayFree(tmp);
      }
   }
   g_acc[accIdx].zeroAttn = (usedAll > 0 && (double)zeroAll * 100.0 > ZERO_SPREAD_ATTN_PCT * (double)usedAll);

   //--- Time map per group
   for(int g = 0; g < 2; g++)
   {
      g_acc[accIdx].tmDays[g] = g_tmDaysCnt[g];

      double means[TM_MINUTES];
      bool   has[TM_MINUTES];
      bool   used[TM_MINUTES];
      int    nHas = 0;
      for(int m = 0; m < TM_MINUTES; m++)
      {
         used[m] = false;
         if(g_tmCnt[g][m] > 0)
         {
            means[m] = g_tmSum[g][m] / (double)g_tmCnt[g][m];
            has[m]   = true;
            nHas++;
         }
         else
         {
            means[m] = 0.0;
            has[m]   = false;
         }
      }

      const int idx2 = accIdx * 2 + g;
      if(g_tmDaysCnt[g] <= 0 || nHas == 0)
      {
         g_tmTop3[idx2] = "n/a";
         g_tmFlag[idx2] = "";
         g_acc[accIdx].tmRank[g] = 0;
         continue;
      }

      // Median of the mean ranges over the minutes that have data
      double sorted[];
      ArrayResize(sorted, nHas);
      int k = 0;
      for(int m = 0; m < TM_MINUTES; m++)
      {
         if(has[m])
         {
            sorted[k] = means[m];
            k++;
         }
      }
      ArraySort(sorted);
      g_acc[accIdx].tmMedian[g] = MedianSorted(sorted, nHas);
      ArrayFree(sorted);

      // Top 3 minutes (ties: the earlier minute first)
      int top[3] = {-1, -1, -1};
      for(int t = 0; t < 3; t++)
      {
         int best = -1;
         for(int m = 0; m < TM_MINUTES; m++)
         {
            if(has[m] && !used[m] && (best < 0 || means[m] > means[best]))
               best = m;
         }
         if(best < 0)
            break;
         used[best] = true;
         top[t] = best;
      }
      g_acc[accIdx].tmPeakMin[g] = top[0];
      g_acc[accIdx].tmPeak[g]    = means[top[0]];

      string top3 = "";
      for(int t = 0; t < 3; t++)
      {
         if(top[t] < 0)
            continue;
         if(StringLen(top3) > 0)
            top3 += "|";
         top3 += HmText(14 * 60 + top[t]);
      }
      g_tmTop3[idx2] = top3;

      // Rank of 15:30: 1 + number of minutes with a strictly higher mean
      int rank = 0;
      if(has[TM_1530_INDEX])
      {
         rank = 1;
         for(int m = 0; m < TM_MINUTES; m++)
         {
            if(has[m] && means[m] > means[TM_1530_INDEX])
               rank++;
         }
      }
      g_acc[accIdx].tmRank[g] = rank;
      g_tmFlag[idx2] = (rank == 0 || rank > 3) ? "TIME_MAP_SUSPECT" : "";
   }
}

void ProcessYearFx(const int accIdx, const int yi, const MqlRates &rates[], const int n, const double pip)
{
   // Reset the per-year work arrays
   for(int b = 0; b < N_BOUND; b++)
   {
      g_sprCnt[b]     = 0;
      g_sprZeroCnt[b] = 0;
      g_sprUsedCnt[b] = 0;
   }
   ArrayInitialize(g_tmSum, 0.0);
   ArrayInitialize(g_tmCnt, 0);
   g_tmDaysCnt[0] = 0;
   g_tmDaysCnt[1] = 0;

   if(g_yDateFirst[yi] < 0)
      return;

   int bidx[WIN_MINUTES];

   for(int di = g_yDateFirst[yi]; di <= g_yDateLast[yi]; di++)
   {
      const datetime d        = g_dDate[di];
      const datetime winStart = g_dWin[di];            // server time of 12:00 London
      g_acc[accIdx].weekdays++;

      //--- Window walk: which of the 481 expected minutes have a bar
      ArrayInitialize(bidx, -1);
      int winBars = 0;
      int fixBars = 0;
      int j = LowerBound(rates, n, winStart);
      for(int k = 0; k < WIN_MINUTES; k++)
      {
         const datetime tk = winStart + (datetime)(60 * k);
         while(j < n && rates[j].time < tk)
            j++;
         if(j < n && rates[j].time == tk)
         {
            bidx[k] = j;
            winBars++;
            if(k >= FIX_FIRST_MIN && k <= FIX_LAST_MIN)
               fixBars++;
         }
      }
      g_acc[accIdx].winBars += winBars;
      g_acc[accIdx].fixBars += fixBars;

      //--- Whole day missing, or gaps inside the window
      const datetime londonNoon = d + 12 * 3600;
      if(winBars == 0)
      {
         g_acc[accIdx].wholeDays++;
         AddGap(1, d, londonNoon, londonNoon + 480 * 60, winStart, WIN_MINUTES);
         TrackMissingDay(d, true);
      }
      else
      {
         TrackMissingDay(d, false);
         int k = 0;
         while(k < WIN_MINUTES)
         {
            if(bidx[k] >= 0)
            {
               k++;
               continue;
            }
            const int s = k;
            while(k < WIN_MINUTES && bidx[k] < 0)
               k++;
            const int len = k - s;                   // minutes missing in this run

            g_acc[accIdx].gapMinSum += len;
            if(len >= 5)   g_acc[accIdx].gap5++;
            if(len >= 30)  g_acc[accIdx].gap30++;
            if(len >= 120) g_acc[accIdx].gap120++;
            if(len > g_acc[accIdx].longestGap)
               g_acc[accIdx].longestGap = len;

            if(len >= InpGapMinMinutes)
               AddGap(0, d, londonNoon + (datetime)(60 * s), londonNoon + (datetime)(60 * (k - 1)),
                      winStart + (datetime)(60 * s), len);
         }
      }

      //--- Usable daily day: all 8 boundary bars exist
      bool allDaily = true;
      for(int b = 0; b < N_BOUND; b++)
      {
         if(bidx[BOUND_OFF[b]] < 0)
            allDaily = false;
      }
      if(allDaily)
         g_acc[accIdx].usableDaily++;

      //--- Spread at each boundary bar that exists
      for(int b = 0; b < N_BOUND; b++)
      {
         const int bi = bidx[BOUND_OFF[b]];
         if(bi < 0)
            continue;
         g_sprUsedCnt[b]++;
         const int sp = rates[bi].spread;            // points
         if(sp <= 0)
            g_sprZeroCnt[b]++;
         else if(g_sprCnt[b] < MAX_DAYS_PER_YEAR)
         {
            g_sprVals[b][g_sprCnt[b]] = (double)sp / 10.0;   // 10 points = 1 pip (3 or 5 digits)
            g_sprCnt[b]++;
         }
      }

      //--- Month-end event on this day
      if(g_dMonthEnd[di])
      {
         const int mi = g_dMonthIdx[di];
         string missing = "";
         for(int q = 0; q < 4; q++)
         {
            if(bidx[BOUND_OFF[ME_IDX[q]]] < 0)
            {
               if(StringLen(missing) > 0)
                  missing += "|";
               missing += BOUND_LABEL[ME_IDX[q]];
            }
         }
         g_mUsable[mi]  = (StringLen(missing) == 0) ? 1 : 0;
         g_mMissing[mi] = missing;
         g_acc[accIdx].meEvents++;
         if(StringLen(missing) == 0)
            g_acc[accIdx].meUsable++;
      }

      //--- Time map: absolute range (high - low) in pips for server 14:00..17:00
      const datetime tmStart = d + 14 * 3600;
      int jt = LowerBound(rates, n, tmStart);
      bool anyBar = false;
      for(int m = 0; m < TM_MINUTES; m++)
      {
         const datetime tm = tmStart + (datetime)(60 * m);
         while(jt < n && rates[jt].time < tm)
            jt++;
         if(jt < n && rates[jt].time == tm)
         {
            const double rng = (rates[jt].high - rates[jt].low) / pip;
            g_tmSum[0][m] += rng;
            g_tmCnt[0][m]++;
            if(g_dMismatch[di])
            {
               g_tmSum[1][m] += rng;
               g_tmCnt[1][m]++;
            }
            anyBar = true;
         }
      }
      if(anyBar)
      {
         g_tmDaysCnt[0]++;
         if(g_dMismatch[di])
            g_tmDaysCnt[1]++;
      }
   }

   FinalizeYearSpreadAndTimeMap(accIdx);
}


//+------------------------------------------------------------------+
//| US500.cash: process one year chunk                               |
//+------------------------------------------------------------------+
void ProcessYearIndex(const int accIdx, const int yi, const MqlRates &rates[], const int n)
{
   //--- 23:00 server bar on every Monday-Friday date
   if(g_yDateFirst[yi] >= 0)
   {
      for(int di = g_yDateFirst[yi]; di <= g_yDateLast[yi]; di++)
      {
         const datetime d = g_dDate[di];
         g_acc[accIdx].weekdays++;

         const datetime t2300 = d + 23 * 3600;
         const int j = LowerBound(rates, n, t2300);
         const bool present = (j < n && rates[j].time == t2300);
         if(present)
         {
            g_acc[accIdx].winBars++;                 // weekdays with a 23:00 bar
            if(g_acc[accIdx].firstDate == 0)
               g_acc[accIdx].firstDate = d;
            g_acc[accIdx].lastDate = d;
            const int dayIdx = (int)(((long)d / 86400) - g_dayBase);
            if(dayIdx >= 0 && dayIdx < ArraySize(g_has2300))
               g_has2300[dayIdx] = true;
            TrackMissingDay(d, false);
         }
         else
         {
            AddGap(2, d, 0, 0, t2300, 1);
            TrackMissingDay(d, true);
         }
      }
   }

   //--- Sanity: opens <= 0 and unsigned jumps above 2% between M1 bars exactly 60 s apart
   for(int i = 0; i < n; i++)
   {
      const double op = rates[i].open;
      if(op <= 0.0)
      {
         g_acc[accIdx].nonPos++;
         if(ArraySize(g_nonPosDates) < LIST_CAP)
         {
            const int sz = ArraySize(g_nonPosDates);
            ArrayResize(g_nonPosDates, sz + 1);
            g_nonPosDates[sz] = rates[i].time;
         }
      }
      if(g_prevTime > 0 && g_prevOpen > 0.0 && (long)(rates[i].time - g_prevTime) == 60)
      {
         if(MathAbs(op / g_prevOpen - 1.0) > 0.02)
         {
            g_acc[accIdx].jumps++;
            if(ArraySize(g_jumpDates) < LIST_CAP)
            {
               const int sz = ArraySize(g_jumpDates);
               ArrayResize(g_jumpDates, sz + 1);
               g_jumpDates[sz] = rates[i].time;
            }
         }
      }
      g_prevTime = rates[i].time;
      g_prevOpen = op;
   }
}


//+------------------------------------------------------------------+
//| RunPass - one full pass over all year chunks of one symbol.      |
//| Called once, and once more only if the first pass shows a        |
//| first-bar mismatch.                                              |
//+------------------------------------------------------------------+
void RunPass(const int symIdx, const string sym, SymRow &row)
{
   ResetSymbolState(symIdx, row);

   for(int yi = 0; yi < g_nYears; yi++)
   {
      if(IsStopped())
         return;

      const int accIdx = symIdx * g_nYears + yi;
      const datetime from = (g_yStart[yi] > g_rangeStartDate) ? g_yStart[yi] : g_rangeStartDate;
      datetime to = g_yStart[yi + 1] - 1;
      if(to > g_rangeEnd)
         to = g_rangeEnd;

      const ulong chunkStart = GetTickCount64();
      MqlRates rates[];
      int n = 0;

      // A chunk entirely before the server first date holds no bar: do not copy it.
      const bool beforeHistory = (row.firstServer > 0 && to < row.firstServer);
      if(!beforeHistory)
      {
         bool chunkTimedOut = false;
         n = LoadChunk(sym, from, to, rates, chunkTimedOut);
         if(chunkTimedOut)
         {
            g_passTimedOut = true;
            AddPassIssue(IntegerToString(g_yearBase + yi) + " copy timed out after " +
                         IntegerToString(InpLoadTimeoutSec) + " s (PARTIAL data for that year)");
         }
      }

      if(n > 0)
      {
         // OOS safety net: every copy ends at or before the clamp, so this must never fire.
         const datetime lastTime = rates[n - 1].time;
         if(lastTime > row.maxRead)
            row.maxRead = lastTime;
         if(lastTime > OOS_LAST_ALLOWED)
         {
            g_passOos = true;
            AddPassIssue("FATAL: a bar after the OOS limit was returned (" + FormatDT(lastTime) + ")");
            ArrayFree(rates);
            return;
         }

         // Independent recount: every returned bar lies inside [from, to] and times ascend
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
            row.recountOk = false;
            AddPassIssue(IntegerToString(g_yearBase + yi) + ": recount of the returned bars differs from the copy count or times are not ascending");
         }

         if(row.firstCopy == 0)
            row.firstCopy = rates[0].time;
         row.lastIn = lastTime;
         row.bars  += n;
         g_acc[accIdx].m1Bars = n;
      }

      if(row.isIndex)
         ProcessYearIndex(accIdx, yi, rates, n);
      else
         ProcessYearFx(accIdx, yi, rates, n, row.pip);

      ArrayFree(rates);
      Print("   ", sym, " ", g_yearBase + yi, ": ", n, " M1 bars",
            (beforeHistory ? " (year is before the server first date, not copied)" : ""),
            "  (", (long)(GetTickCount64() - chunkStart) / 1000, " s)");
   }
}

// True if the server first date is missing, or differs from the expected first bar by 48 h or more.
bool IsRealMismatch(const SymRow &row)
{
   if(row.firstServer <= 0)
      return true;
   const datetime expectedFirst = (row.firstServer > g_rangeStartDate) ? row.firstServer : g_rangeStartDate;
   const long diffSec = MathAbs((long)expectedFirst - (long)row.firstCopy);
   return (diffSec >= (long)OFFSET_LIMIT_HRS * 3600);
}

// Totals from the per-year numbers, and the longest missing run, after the final pass.
void FinalizeTotals(const int symIdx, SymRow &row)
{
   row.weekdaysTotal = 0;
   row.usableTotal   = 0;
   row.meUsableTotal = 0;
   for(int yi = 0; yi < g_nYears; yi++)
   {
      const int ai = symIdx * g_nYears + yi;
      row.weekdaysTotal += g_acc[ai].weekdays;
      row.usableTotal   += g_acc[ai].usableDaily;
      row.meUsableTotal += g_acc[ai].meUsable;
   }
   row.runLen   = g_runBest;
   row.runStart = g_runBestStart;
   row.runEnd   = g_runBestEnd;

   // US500: month-end rule inputs are known only after all years are in
   if(row.isIndex)
   {
      row.meUsableTotal = 0;
      for(int mi = 0; mi < g_nMonths; mi++)
      {
         const bool pBefore = (g_mP[mi] < g_rangeStartDate);
         const bool dBefore = (g_mD[mi] < g_rangeStartDate);
         if(pBefore || dBefore)
            continue;
         const int pi = (int)(((long)g_mP[mi] / 86400) - g_dayBase);
         const int di = (int)(((long)g_mD[mi] / 86400) - g_dayBase);
         if(pi >= 0 && di >= 0 && pi < ArraySize(g_has2300) && di < ArraySize(g_has2300) &&
            g_has2300[pi] && g_has2300[di])
            row.meUsableTotal++;
      }
   }
}


//+------------------------------------------------------------------+
//| ProcessSymbol - fill one row (and run the passes)                |
//+------------------------------------------------------------------+
void ProcessSymbol(const int symIdx, const string sym, SymRow &row)
{
   InitRow(row, sym);

   //--- 1. Find / select the symbol
   ResetLastError();
   if(!SymbolSelect(sym, true))
   {
      row.status = "NOT_FOUND";
      AddRowIssue(row, "symbol not found or could not be selected on this terminal (error " +
                       IntegerToString(GetLastError()) + "); check the exact name");
      Print("NOT_FOUND: ", sym);
      return;
   }

   row.digits = (int)SymbolInfoInteger(sym, SYMBOL_DIGITS);
   row.point  = SymbolInfoDouble(sym, SYMBOL_POINT);
   row.pip    = 10.0 * row.point;

   //--- 2. FX pairs need 3 or 5 digits (10 points = 1 pip). Anything else: abort the pair.
   if(!row.isIndex && ((row.digits != 3 && row.digits != 5) || row.point <= 0.0))
   {
      row.status = "LOAD_FAILED";
      AddRowIssue(row, "SYMBOL_DIGITS = " + IntegerToString(row.digits) + " (expected 3 or 5); pair skipped, 10 points = 1 pip does not hold");
      Print("LOAD_FAILED: ", sym, " has ", row.digits, " digits; pair skipped.");
      return;
   }

   //--- 3. Local first date, read BEFORE any copy (what the local cache held)
   row.firstLocal = (datetime)SeriesInfoInteger(sym, PERIOD_M1, SERIES_FIRSTDATE);

   //--- 4. Force synchronisation (small copy ending at the clamp)
   if(!ForceSync(sym))
   {
      row.status = "LOAD_FAILED";
      AddRowIssue(row, "M1 series did not synchronise within " + IntegerToString(InpLoadTimeoutSec) + " s");
      Print("LOAD_FAILED: ", sym, " (sync timeout)");
      return;
   }

   //--- 5. Server first date. After the clamp = no in-sample data; read nothing else.
   row.firstServer = (datetime)SeriesInfoInteger(sym, PERIOD_M1, SERIES_SERVER_FIRSTDATE);
   if(row.firstServer > g_rangeEnd)
   {
      row.status = "NO_IS_DATA";
      AddRowIssue(row, "first server bar " + FormatDT(row.firstServer) + " is after the 2024.12.31 clamp; no bar read");
      Print("NO_IS_DATA: ", sym, " first server bar ", FormatDT(row.firstServer));
      return;
   }

   //--- 6. Year-by-year pass (one retry if the first pass looks like a real mismatch)
   RunPass(symIdx, sym, row);
   if(row.bars > 0 && !g_passTimedOut && !g_passOos && IsRealMismatch(row) && !IsStopped())
   {
      Print(sym, ": server first date and first bar returned differ by 48 h or more (or the server date is missing); retrying once.");
      Sleep(2000);
      ForceSync(sym);
      RunPass(symIdx, sym, row);
   }

   //--- 7. Decide the status and collect every problem
   bool loadFailed = false;
   bool mismatch   = false;

   if(StringLen(g_passIssues) > 0)
      AddRowIssue(row, g_passIssues);

   if(g_passOos)
   {
      loadFailed = true;
      row.firstCopy = 0;
      row.lastIn    = 0;
      row.bars      = 0;
   }
   else if(row.bars <= 0)
   {
      loadFailed = true;
      AddRowIssue(row, "no M1 bars returned although the server first date is " + FormatDTOrNa(row.firstServer));
   }
   else if(g_passTimedOut)
      loadFailed = true;

   if(row.bars > 0 && !g_passOos)
   {
      if(row.firstServer <= 0)
      {
         mismatch = true;
         AddRowIssue(row, "server first date unavailable (SERIES_SERVER_FIRSTDATE returned 0)");
      }
      else
      {
         const datetime expectedFirst = (row.firstServer > g_rangeStartDate) ? row.firstServer : g_rangeStartDate;
         const long diffSec = MathAbs((long)expectedFirst - (long)row.firstCopy);
         const double offsetHours = (double)diffSec / 3600.0;
         if(diffSec >= (long)OFFSET_LIMIT_HRS * 3600)
         {
            mismatch = true;
            AddRowIssue(row, "expected first bar " + FormatDT(expectedFirst) + " (later of server first date and range start) differs from the first bar returned " +
                             FormatDT(row.firstCopy) + " by " + DoubleToString(offsetHours, 1) + " h");
            const long maxBars = (long)TerminalInfoInteger(TERMINAL_MAXBARS);
            if(row.firstCopy > expectedFirst && maxBars < row.bars + row.bars / 10)
               AddRowIssue(row, "HINT: 'Max bars in chart' / 'Max bars in history' (Tools > Options > Charts) is " +
                                IntegerToString(maxBars) + ", close to the " + IntegerToString(row.bars) + " bars returned");
         }
         else if(diffSec >= 3600)
            AddRowIssue(row, "first-bar offset " + DoubleToString(offsetHours, 1) + " h");
      }
      if(row.firstCopy >= g_rangeStartDate + 2 * 86400)
         AddRowIssue(row, "FIRST_BAR_AFTER_START (first M1 bar " + FormatDT(row.firstCopy) + " is after " +
                          FormatDate(g_rangeStartDate + 86400) + ")");
      if(!row.recountOk)
         AddRowIssue(row, "recount of the returned bars differs from the copy count");
   }

   if(loadFailed)
      row.status = "LOAD_FAILED";
   else if(mismatch)
      row.status = "MISMATCH";
   else
      row.status = "OK";

   //--- 8. Per-year data exist for every symbol that returned bars
   row.dataBuilt = (row.bars > 0 && !g_passOos);
   if(row.dataBuilt)
      FinalizeTotals(symIdx, row);

   Print(sym, ": ", row.status, "  first server ", FormatDTOrNa(row.firstServer),
         "  first bar returned ", FormatDTOrNa(row.firstCopy),
         "  M1 bars ", row.bars, "  max time read ", FormatDTOrNa(row.maxRead));
   if(row.dataBuilt)
   {
      if(row.isIndex)
      {
         long has = 0;
         for(int yi = 0; yi < g_nYears; yi++)
            has += g_acc[symIdx * g_nYears + yi].winBars;
         Print("   weekdays ", row.weekdaysTotal, ", with a 23:00 bar ", has,
               " (", DoubleToString(PctOf(has, row.weekdaysTotal), 1), "%);  month-end rule inputs OK in ",
               row.meUsableTotal, " of ", g_nMonths, " months");
         long np = 0, jp = 0;
         for(int yi = 0; yi < g_nYears; yi++)
         {
            np += g_acc[symIdx * g_nYears + yi].nonPos;
            jp += g_acc[symIdx * g_nYears + yi].jumps;
         }
         Print("   sanity: opens <= 0: ", np, "   M1 opens jumping more than 2% from the previous minute: ", jp);
         if(ArraySize(g_nonPosDates) > 0)
         {
            string dl = "";
            for(int i = 0; i < ArraySize(g_nonPosDates); i++)
               dl += FormatDT(g_nonPosDates[i]) + "; ";
            Print("   non-positive open dates (first ", ArraySize(g_nonPosDates), "): ", dl);
         }
         if(ArraySize(g_jumpDates) > 0)
         {
            string dl = "";
            for(int i = 0; i < ArraySize(g_jumpDates); i++)
               dl += FormatDT(g_jumpDates[i]) + "; ";
            Print("   jump dates (first ", ArraySize(g_jumpDates), " of ", jp, "): ", dl);
         }
      }
      else
      {
         Print("   weekdays ", row.weekdaysTotal, ", usable daily days ", row.usableTotal,
               " (", DoubleToString(PctOf(row.usableTotal, row.weekdaysTotal), 1), "%), usable month-end events ",
               row.meUsableTotal, " of ", g_nMonths);
      }
      Print("   longest run of consecutive missing weekdays: ", row.runLen,
            (row.runLen > 0 ? " (" + FormatDate(row.runStart) + " to " + FormatDate(row.runEnd) + ")" : ""),
            "   listed gap rows: ", g_gapCount);
   }
}


//+------------------------------------------------------------------+
//| CSV output                                                       |
//+------------------------------------------------------------------+
string BuildStamp()
{
   string stamp = TimeToString(TimeLocal(), TIME_DATE | TIME_MINUTES);   // "2026.12.23 11:40"
   StringReplace(stamp, ".", "");
   StringReplace(stamp, ":", "");
   StringReplace(stamp, " ", "_");                                       // "20261223_1140"
   return stamp;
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

bool OpenOutputs(const string stamp)
{
   g_fileNames[0] = "fxcheck_summary_"       + stamp + ".csv";
   g_fileNames[1] = "fxcheck_byyear_"        + stamp + ".csv";
   g_fileNames[2] = "fxcheck_gaps_"          + stamp + ".csv";
   g_fileNames[3] = "fxcheck_spread_"        + stamp + ".csv";
   g_fileNames[4] = "fxcheck_timemap_"       + stamp + ".csv";
   g_fileNames[5] = "fxcheck_monthend_"      + stamp + ".csv";
   g_fileNames[6] = "fxcheck_us500_byyear_"  + stamp + ".csv";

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

   WriteLine(0, "symbol,status,first_bar_server,first_bar_local,first_bar_copy,last_bar_in_sample,m1_bars,years,"
                "usable_daily_days_total,usable_daily_pct_total,monthend_usable_total,"
                "longest_missing_run_days,longest_missing_run_start,longest_missing_run_end,issues");
   WriteLine(1, "symbol,year,weekdays,window_expected,window_bars,cov_window,fix_expected,fix_bars,cov_fix,"
                "whole_days_missing,gaps_ge5,gaps_ge30,gaps_ge120,longest_gap_min,usable_daily_days,"
                "usable_daily_pct,monthend_events,monthend_usable,flag");
   WriteLine(2, "symbol,kind,london_date,start_london,end_london,start_server,minutes");
   WriteLine(3, "symbol,year,boundary_london,bars_used,zero_spread_bars,median_pips,p90_pips");
   WriteLine(4, "symbol,year,group,days,peak_server_minute,peak_range_pips,median_range_pips,rank_1530,top3,flag");
   WriteLine(5, "symbol,month,event_date_E,usable,missing_boundaries,D_date,P_date,bar_P,bar_D,rule_inputs_ok");
   WriteLine(6, "year,weekdays,bars_2300,pct,first_date,last_date,nonpositive_opens,jumps_over_2pct");
   for(int i = 0; i < N_FILES; i++)
      FileFlush(g_h[i]);
   return true;
}

// All CSV rows of one finished symbol.
void WriteSymbolOutputs(const int symIdx)
{
   const SymRow row = g_rows[symIdx];

   //--- Summary row (always)
   const bool hasBars = row.dataBuilt;
   string years = "n/a";
   if(row.firstCopy > 0)
      years = DoubleToString((double)((long)g_rangeEnd - (long)row.firstCopy) / (365.25 * 86400.0), 1);

   string usableDays = "n/a";
   string usablePct  = "n/a";
   string meTotal    = "n/a";
   string runDays    = "n/a";
   string runStart   = "n/a";
   string runEnd     = "n/a";
   if(hasBars)
   {
      if(!row.isIndex)
      {
         usableDays = IntegerToString(row.usableTotal);
         usablePct  = DoubleToString(Round1(PctOf(row.usableTotal, row.weekdaysTotal)), 1);
      }
      meTotal = IntegerToString(row.meUsableTotal);
      runDays = IntegerToString(row.runLen);
      if(row.runLen > 0)
      {
         runStart = FormatDate(row.runStart);
         runEnd   = FormatDate(row.runEnd);
      }
   }

   WriteLine(0, row.symbol + "," + row.status + "," +
                FormatDTOrNa(row.firstServer) + "," + FormatDTOrNa(row.firstLocal) + "," +
                FormatDTOrNa(row.firstCopy) + "," + FormatDTOrNa(row.lastIn) + "," +
                (row.status != "NOT_FOUND" ? IntegerToString(row.bars) : "n/a") + "," + years + "," +
                usableDays + "," + usablePct + "," + meTotal + "," +
                runDays + "," + runStart + "," + runEnd + "," + CsvSafe(row.issues));
   g_rowsSummary++;

   if(!row.dataBuilt)
   {
      for(int i = 0; i < N_FILES; i++)
         FileFlush(g_h[i]);
      return;
   }

   //--- Gaps (FX gaps and whole days, or US500 missing 23:00 bars)
   for(int gi = 0; gi < g_gapCount; gi++)
   {
      const string kindText = (g_gaps[gi].kind == 0) ? "GAP" : ((g_gaps[gi].kind == 1) ? "WHOLE_DAY" : "NO_2300_BAR");
      const string sl = (g_gaps[gi].kind == 2) ? "n/a" : FormatDT(g_gaps[gi].startL);
      const string el = (g_gaps[gi].kind == 2) ? "n/a" : FormatDT(g_gaps[gi].endL);
      WriteLine(2, row.symbol + "," + kindText + "," + FormatDate(g_gaps[gi].date) + "," + sl + "," + el + "," +
                   FormatDT(g_gaps[gi].startS) + "," + IntegerToString(g_gaps[gi].minutes));
      g_rowsGaps++;
   }
   g_expGaps += g_gapCount;

   //--- Month-end rows
   for(int mi = 0; mi < g_nMonths; mi++)
   {
      string line = row.symbol + "," + MonthText(g_mE[mi]) + "," + FormatDate(g_mE[mi]) + ",";
      if(row.isIndex)
      {
         const bool pBefore = (g_mP[mi] < g_rangeStartDate);
         const bool dBefore = (g_mD[mi] < g_rangeStartDate);
         const int  pi = (int)(((long)g_mP[mi] / 86400) - g_dayBase);
         const int  di = (int)(((long)g_mD[mi] / 86400) - g_dayBase);
         const bool hasP = (!pBefore && pi >= 0 && pi < ArraySize(g_has2300) && g_has2300[pi]);
         const bool hasD = (!dBefore && di >= 0 && di < ArraySize(g_has2300) && g_has2300[di]);
         string ok = "N";
         if(pBefore || dBefore)
            ok = "N/A";
         else if(hasP && hasD)
            ok = "Y";
         line += "n/a,n/a," + FormatDate(g_mD[mi]) + "," + FormatDate(g_mP[mi]) + "," +
                 (pBefore ? "N/A" : (hasP ? "Y" : "N")) + "," +
                 (dBefore ? "N/A" : (hasD ? "Y" : "N")) + "," + ok;
      }
      else
      {
         line += (g_mUsable[mi] == 1 ? "Y" : "N") + "," +
                 (StringLen(g_mMissing[mi]) > 0 ? g_mMissing[mi] : "none") + ",n/a,n/a,n/a,n/a,n/a";
      }
      WriteLine(5, line);
      g_rowsMonthend++;
   }
   g_expMonthend += g_nMonths;

   //--- Per-year rows
   for(int yi = 0; yi < g_nYears; yi++)
   {
      const int ai = symIdx * g_nYears + yi;
      const YearAcc a = g_acc[ai];
      const int year = g_yearBase + yi;

      if(row.isIndex)
      {
         WriteLine(6, IntegerToString(year) + "," + IntegerToString(a.weekdays) + "," + IntegerToString(a.winBars) + "," +
                      DoubleToString(Round1(PctOf(a.winBars, a.weekdays)), 1) + "," +
                      FormatDateOrNa(a.firstDate) + "," + FormatDateOrNa(a.lastDate) + "," +
                      IntegerToString(a.nonPos) + "," + IntegerToString(a.jumps));
         g_rowsUsByYear++;
         g_expUsByYear++;
         continue;
      }

      const long expWin = (long)WIN_MINUTES * a.weekdays;
      const long expFix = (long)FIX_EXPECTED * a.weekdays;
      const double covWin = Round1(PctOf(a.winBars, expWin));
      const double covFix = Round1(PctOf(a.fixBars, expFix));
      const double usablePctY = Round1(PctOf(a.usableDaily, a.weekdays));
      const string flag = (a.weekdays > 0 && usablePctY < InpUsableFlagPct) ? "LOW" : "";

      WriteLine(1, row.symbol + "," + IntegerToString(year) + "," + IntegerToString(a.weekdays) + "," +
                   IntegerToString(expWin) + "," + IntegerToString(a.winBars) + "," + DoubleToString(covWin, 1) + "," +
                   IntegerToString(expFix) + "," + IntegerToString(a.fixBars) + "," + DoubleToString(covFix, 1) + "," +
                   IntegerToString(a.wholeDays) + "," + IntegerToString(a.gap5) + "," + IntegerToString(a.gap30) + "," +
                   IntegerToString(a.gap120) + "," + IntegerToString(a.longestGap) + "," +
                   IntegerToString(a.usableDaily) + "," + DoubleToString(usablePctY, 1) + "," +
                   IntegerToString(a.meEvents) + "," + IntegerToString(a.meUsable) + "," + flag);
      g_rowsByYear++;
      g_expByYear++;

      for(int b = 0; b < N_BOUND; b++)
      {
         const bool okMed = (a.sprUsed[b] - a.sprZero[b] > 0);
         WriteLine(3, row.symbol + "," + IntegerToString(year) + "," + BOUND_LABEL[b] + "," +
                      IntegerToString(a.sprUsed[b]) + "," + IntegerToString(a.sprZero[b]) + "," +
                      NumOrNan(okMed, a.sprMed[b], 2) + "," + NumOrNan(okMed, a.sprP90[b], 2));
         g_rowsSpread++;
         g_expSpread++;
      }

      for(int g = 0; g < 2; g++)
      {
         const bool okTm = (a.tmDays[g] > 0 && StringLen(g_tmTop3[ai * 2 + g]) > 0 && g_tmTop3[ai * 2 + g] != "n/a");
         WriteLine(4, row.symbol + "," + IntegerToString(year) + "," + (g == 0 ? "all" : "mismatch") + "," +
                      IntegerToString(a.tmDays[g]) + "," +
                      (okTm ? HmText(14 * 60 + a.tmPeakMin[g]) : "nan") + "," +
                      NumOrNan(okTm, a.tmPeak[g], 3) + "," + NumOrNan(okTm, a.tmMedian[g], 3) + "," +
                      (okTm && a.tmRank[g] > 0 ? IntegerToString(a.tmRank[g]) : "nan") + "," +
                      (okTm ? g_tmTop3[ai * 2 + g] : "nan") + "," + g_tmFlag[ai * 2 + g]);
         g_rowsTimemap++;
         g_expTimemap++;
      }
   }

   for(int i = 0; i < N_FILES; i++)
      FileFlush(g_h[i]);
}


//+------------------------------------------------------------------+
//| Experts-tab output                                               |
//+------------------------------------------------------------------+

// FX: one line per pair, each year as YYYY:window coverage, * if the usable flag is clear.
void PrintCoverageGrid()
{
   Print("---------------- WINDOW COVERAGE BY YEAR (London 12:00-20:00 weekdays; * = usable flag clear, >= ",
         DoubleToString(InpUsableFlagPct, 1), "% usable weekdays) ----------------");
   for(int s = 0; s < ArraySize(g_rows); s++)
   {
      if(g_rows[s].isIndex)
         continue;
      if(!g_rows[s].dataBuilt)
      {
         Print(g_rows[s].symbol, " (", g_rows[s].status, ": no per-year data)");
         continue;
      }
      string line = g_rows[s].symbol + " ";
      for(int yi = 0; yi < g_nYears; yi++)
      {
         const YearAcc a = g_acc[s * g_nYears + yi];
         const double cov = Round1(PctOf(a.winBars, (long)WIN_MINUTES * a.weekdays));
         const double up  = Round1(PctOf(a.usableDaily, a.weekdays));
         line += IntegerToString(g_yearBase + yi) + ":" + DoubleToString(cov, 1) + (up >= InpUsableFlagPct ? "*" : "") + " ";
      }
      Print(line);
   }
   Print("---------------------------------------------------------------------------------");
}

// US500: share of weekdays with a 23:00 bar per year.
void PrintIndexGrid()
{
   for(int s = 0; s < ArraySize(g_rows); s++)
   {
      if(!g_rows[s].isIndex)
         continue;
      if(!g_rows[s].dataBuilt)
      {
         Print(g_rows[s].symbol, " (", g_rows[s].status, ": no per-year data)");
         continue;
      }
      string line = g_rows[s].symbol + " 23:00 bar share by year: ";
      for(int yi = 0; yi < g_nYears; yi++)
      {
         const YearAcc a = g_acc[s * g_nYears + yi];
         line += IntegerToString(g_yearBase + yi) + ":" + DoubleToString(Round1(PctOf(a.winBars, a.weekdays)), 1) + " ";
      }
      Print(line);
   }
}

void PrintSummaryTable()
{
   Print("---------------- SUMMARY TABLE (input order) ----------------");
   Print("symbol | status | first_bar_server | first_bar_local | first_bar_copy | last_bar_in_sample | m1_bars | usable_daily_days | usable_pct | monthend_usable | longest_missing_run | issues");
   for(int s = 0; s < ArraySize(g_rows); s++)
   {
      const SymRow r = g_rows[s];
      string usable = "n/a";
      string upct   = "n/a";
      if(r.dataBuilt && !r.isIndex)
      {
         usable = IntegerToString(r.usableTotal);
         upct   = DoubleToString(Round1(PctOf(r.usableTotal, r.weekdaysTotal)), 1);
      }
      Print(r.symbol, " | ", r.status, " | ", FormatDTOrNa(r.firstServer), " | ", FormatDTOrNa(r.firstLocal),
            " | ", FormatDTOrNa(r.firstCopy), " | ", FormatDTOrNa(r.lastIn), " | ", r.bars,
            " | ", usable, " | ", upct, " | ", (r.dataBuilt ? IntegerToString(r.meUsableTotal) : "n/a"),
            " | ", (r.dataBuilt ? IntegerToString(r.runLen) : "n/a"), " | ", r.issues);
   }
   Print("-------------------------------------------------------------");
}

// Rank of 15:30 per pair and year: all weekdays / mismatch weekdays.
void PrintTimeMapTable()
{
   Print("---------------- TIME MAP: rank of server 15:30 by mean (high-low) range, per year as all/mismatch ----------------");
   Print("A rank of 1-3 means the 8:30 New York release sits at 15:30 server time. n/a = no days in that group.");
   for(int s = 0; s < ArraySize(g_rows); s++)
   {
      if(g_rows[s].isIndex || !g_rows[s].dataBuilt)
         continue;
      string line = g_rows[s].symbol + " ";
      for(int yi = 0; yi < g_nYears; yi++)
      {
         const YearAcc a = g_acc[s * g_nYears + yi];
         const string r0 = (a.tmDays[0] > 0 && a.tmRank[0] > 0) ? IntegerToString(a.tmRank[0]) : "n/a";
         const string r1 = (a.tmDays[1] > 0 && a.tmRank[1] > 0) ? IntegerToString(a.tmRank[1]) : "n/a";
         line += IntegerToString(g_yearBase + yi) + ":" + r0 + "/" + r1 + " ";
      }
      Print(line);
   }
   Print("---------------------------------------------------------------------------------------------------------------");
}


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
void PrintChecks(const int requested)
{
   Print("---------------- CHECKS ----------------");

   //--- A. OOS seal
   datetime overallMax = 0;
   bool     oosOk      = true;
   for(int s = 0; s < ArraySize(g_rows); s++)
   {
      if(g_rows[s].maxRead > overallMax) overallMax = g_rows[s].maxRead;
      if(g_rows[s].maxRead > OOS_LAST_ALLOWED) oosOk = false;
      if(g_rows[s].maxRead > 0)
         Print(g_rows[s].symbol, " max bar time READ = ", FormatDT(g_rows[s].maxRead),
               "  (limit ", TimeToString(OOS_LAST_ALLOWED, TIME_DATE | TIME_SECONDS), ")  -> ",
               (g_rows[s].maxRead <= OOS_LAST_ALLOWED ? "PASS" : "FAIL"));
   }
   Print("OOS seal: overall max bar time READ = ", FormatDTOrNa(overallMax),
         "  limit = ", TimeToString(OOS_LAST_ALLOWED, TIME_DATE | TIME_SECONDS),
         "  -> ", (oosOk && overallMax <= OOS_LAST_ALLOWED ? "PASS" : "FAIL"));

   //--- B. Time conversion
   Print("Time-conversion self-test (", g_selfTestCount, " vectors, run at start-up)  -> ", (g_selfTestOk ? "PASS" : "FAIL"));
   Print("Mismatch-day classification: state-based vs explicit date rule, weekdays that disagree: ", g_calDisagree,
         "  -> ", (g_calDisagree == 0 ? "PASS" : "FAIL"), "   (mismatch weekdays in the range: ", g_mismatchDays, ")");
   Print("Every daily boundary converted separately equals 12:00 server + offset, disagreements: ", g_boundDisagree,
         "  -> ", (g_boundDisagree == 0 ? "PASS" : "FAIL"));

   //--- C. Calendar sizes
   int weekdayBad = 0;
   int meBad      = 0;
   string wdText  = "";
   for(int yi = 0; yi < g_nYears; yi++)
   {
      const int cnt = (g_yDateFirst[yi] >= 0) ? (g_yDateLast[yi] - g_yDateFirst[yi] + 1) : 0;
      wdText += IntegerToString(g_yearBase + yi) + ":" + IntegerToString(cnt) + " ";
      const bool fullYear = (g_yStart[yi] >= g_rangeStartDate && g_yStart[yi + 1] - 1 <= g_rangeEnd);
      if(fullYear)
      {
         if(cnt != 260 && cnt != 261 && cnt != 262)
            weekdayBad++;
         int me = 0;
         for(int mi = 0; mi < g_nMonths; mi++)
         {
            if(YearOfTime(g_mE[mi]) == g_yearBase + yi)
               me++;
         }
         if(me != 12)
            meBad++;
      }
   }
   Print("Weekdays per year: ", wdText);
   Print("Full years with 260, 261 or 262 weekdays: ", weekdayBad, " errors  -> ", (weekdayBad == 0 ? "PASS" : "FAIL"),
         "   (total weekdays ", g_nDates, "; about 2610 for 2015-2024)");
   Print("Full years with 12 month-end days: ", meBad, " errors  -> ", (meBad == 0 ? "PASS" : "FAIL"),
         "   (total month-end days ", g_nMonths, "; 120 for 2015-2024)");

   //--- D. Per-symbol consistency
   int recountBad = 0, sumBad = 0, accWdBad = 0, gapIdBad = 0, boundsBad = 0, meAccBad = 0;
   for(int s = 0; s < ArraySize(g_rows); s++)
   {
      if(!g_rows[s].dataBuilt)
         continue;
      if(!g_rows[s].recountOk)
         recountBad++;

      long sumBars = 0;
      for(int yi = 0; yi < g_nYears; yi++)
      {
         const YearAcc a = g_acc[s * g_nYears + yi];
         sumBars += a.m1Bars;

         const int calCnt = (g_yDateFirst[yi] >= 0) ? (g_yDateLast[yi] - g_yDateFirst[yi] + 1) : 0;
         if(a.weekdays != calCnt)
            accWdBad++;

         if(g_rows[s].isIndex)
         {
            if(a.winBars > a.weekdays)
               boundsBad++;
            continue;
         }

         // Missing window minutes = minutes in listed-or-not gap runs + 481 per whole day
         const long expWin = (long)WIN_MINUTES * a.weekdays;
         if(expWin - a.winBars != a.gapMinSum + (long)a.wholeDays * WIN_MINUTES)
         {
            gapIdBad++;
            Print("  ERROR: ", g_rows[s].symbol, " ", g_yearBase + yi, " missing window minutes ", expWin - a.winBars,
                  " != gap minutes ", a.gapMinSum, " + whole days ", a.wholeDays, " x ", WIN_MINUTES);
         }
         if(a.winBars > expWin || a.fixBars > (long)FIX_EXPECTED * a.weekdays || a.usableDaily > a.weekdays ||
            a.wholeDays > a.weekdays)
            boundsBad++;
         for(int b = 0; b < N_BOUND; b++)
         {
            if(a.sprUsed[b] > a.weekdays || a.sprZero[b] > a.sprUsed[b])
               boundsBad++;
         }

         int calMe = 0;
         for(int mi = 0; mi < g_nMonths; mi++)
         {
            if(YearOfTime(g_mE[mi]) == g_yearBase + yi)
               calMe++;
         }
         if(a.meEvents != calMe)
            meAccBad++;
      }
      if(sumBars != g_rows[s].bars)
      {
         sumBad++;
         Print("  ERROR: ", g_rows[s].symbol, " sum of yearly bars ", sumBars, " != m1_bars ", g_rows[s].bars);
      }
   }
   Print("Bars returned vs independent recount (every copy): ", recountBad, " symbols differ  -> ", (recountBad == 0 ? "PASS" : "FAIL"));
   Print("Sum of yearly bars equals m1_bars for every symbol: ", sumBad, " errors  -> ", (sumBad == 0 ? "PASS" : "FAIL"));
   Print("Weekdays counted per symbol-year equal the calendar: ", accWdBad, " errors  -> ", (accWdBad == 0 ? "PASS" : "FAIL"));
   Print("Month-end events counted per pair-year equal the calendar: ", meAccBad, " errors  -> ", (meAccBad == 0 ? "PASS" : "FAIL"));
   Print("Missing window minutes = gap minutes + whole days x 481, every pair-year: ", gapIdBad, " errors  -> ", (gapIdBad == 0 ? "PASS" : "FAIL"));
   Print("Counts within their bounds (bars <= expected, usable <= weekdays, zero-spread <= used): ", boundsBad,
         " errors  -> ", (boundsBad == 0 ? "PASS" : "FAIL"));

   //--- E. CSV row counts
   Print("CSV rows: summary ", g_rowsSummary, " (symbols requested ", requested, ")  -> ",
         (g_rowsSummary == requested && ArraySize(g_rows) == requested ? "PASS" : "FAIL"));
   Print("CSV rows: byyear ", g_rowsByYear, " expected ", g_expByYear, "  -> ", (g_rowsByYear == g_expByYear ? "PASS" : "FAIL"));
   Print("CSV rows: gaps ", g_rowsGaps, " expected ", g_expGaps, "  -> ", (g_rowsGaps == g_expGaps ? "PASS" : "FAIL"));
   Print("CSV rows: spread ", g_rowsSpread, " expected ", g_expSpread, "  -> ", (g_rowsSpread == g_expSpread ? "PASS" : "FAIL"));
   Print("CSV rows: timemap ", g_rowsTimemap, " expected ", g_expTimemap, "  -> ", (g_rowsTimemap == g_expTimemap ? "PASS" : "FAIL"));
   Print("CSV rows: monthend ", g_rowsMonthend, " expected ", g_expMonthend, "  -> ", (g_rowsMonthend == g_expMonthend ? "PASS" : "FAIL"));
   Print("CSV rows: us500_byyear ", g_rowsUsByYear, " expected ", g_expUsByYear, "  -> ", (g_rowsUsByYear == g_expUsByYear ? "PASS" : "FAIL"));

   //--- F. Day-of-week formula
   Print("Day-of-week formula agrees with MT5 date functions  -> ", (CheckDayOfWeekFormula() ? "PASS" : "FAIL"));

   //--- G. Worked hand-check: EURUSD 2018
   int eur = -1;
   for(int s = 0; s < ArraySize(g_rows); s++)
   {
      if(g_rows[s].symbol == "EURUSD" && g_rows[s].dataBuilt)
         eur = s;
   }
   const int y18 = 2018 - g_yearBase;
   if(eur >= 0 && y18 >= 0 && y18 < g_nYears)
   {
      const YearAcc a = g_acc[eur * g_nYears + y18];
      const long expWin = (long)WIN_MINUTES * a.weekdays;
      Print("Worked hand-check EURUSD 2018: weekdays ", a.weekdays, ", expected window bars ", a.weekdays, " x ", WIN_MINUTES,
            " = ", expWin, ", window bars present ", a.winBars, ", coverage ",
            DoubleToString(Round1(PctOf(a.winBars, expWin)), 1), "%");
      Print("   usable daily days ", a.usableDaily, " of ", a.weekdays, " (",
            DoubleToString(Round1(PctOf(a.usableDaily, a.weekdays)), 1), "%), whole days missing ", a.wholeDays,
            ", gaps >= 5 min ", a.gap5, ", longest gap ", a.longestGap, " min");
      if(g_hcCount == 0)
         Print("   no listed gaps in EURUSD 2018.");
      for(int i = 0; i < g_hcCount; i++)
         Print("   listed gap ", i + 1, ": ", (g_hcKind[i] == 1 ? "WHOLE_DAY" : "GAP"), "  London date ", FormatDate(g_hcDate[i]),
               "  start ", FormatDT(g_hcStartL[i]), " London  end ", FormatDT(g_hcEndL[i]), " London  minutes ", g_hcMin[i]);
   }
   else
      Print("Worked hand-check EURUSD 2018: skipped (EURUSD has no per-year data in this run or 2018 is outside the range).");

   //--- H. ATTENTION lines: flag, never fix
   Print("---------------- ATTENTION ----------------");
   int attention = 0;

   const long maxBars = (long)TerminalInfoInteger(TERMINAL_MAXBARS);
   Print("TERMINAL_MAXBARS = ", maxBars, "   M1 bars needed for the range (weekdays x 1440) = about ", g_neededBars);
   if(maxBars < g_neededBars)
   {
      attention++;
      Print("*** ATTENTION: TERMINAL_MAXBARS (", maxBars, ") is below the M1 bars needed (about ", g_neededBars,
            "). Set Max bars in history and in chart to Unlimited (Tools > Options > Charts).");
   }

   for(int s = 0; s < ArraySize(g_rows); s++)
   {
      if(g_rows[s].status == "NOT_FOUND" || g_rows[s].status == "LOAD_FAILED")
      {
         attention++;
         Print("*** ATTENTION: ", g_rows[s].symbol, " is ", g_rows[s].status, ". ", g_rows[s].issues);
      }
      if(StringFind(g_rows[s].issues, "FIRST_BAR_AFTER_START") >= 0)
      {
         attention++;
         Print("*** ATTENTION: FIRST_BAR_AFTER_START for ", g_rows[s].symbol, ": first M1 bar ", FormatDTOrNa(g_rows[s].firstCopy),
               " (server first date ", FormatDTOrNa(g_rows[s].firstServer), ").");
      }
      if(!g_rows[s].dataBuilt || g_rows[s].isIndex)
         continue;

      string lowYears  = "";
      string zeroYears = "";
      string tmYears   = "";
      for(int yi = 0; yi < g_nYears; yi++)
      {
         const int ai = s * g_nYears + yi;
         const YearAcc a = g_acc[ai];
         const double up = Round1(PctOf(a.usableDaily, a.weekdays));
         if(a.weekdays > 0 && up < InpUsableFlagPct)
            lowYears += IntegerToString(g_yearBase + yi) + "(" + DoubleToString(up, 1) + "%) ";
         if(a.zeroAttn)
            zeroYears += IntegerToString(g_yearBase + yi) + " ";
         for(int g = 0; g < 2; g++)
         {
            if(g_tmFlag[ai * 2 + g] == "TIME_MAP_SUSPECT")
               tmYears += IntegerToString(g_yearBase + yi) + (g == 0 ? "-all " : "-mismatch ");
         }
      }
      if(StringLen(lowYears) > 0)
      {
         attention++;
         Print("*** ATTENTION: ", g_rows[s].symbol, " LOW usable daily years (below ", DoubleToString(InpUsableFlagPct, 1), "%): ", lowYears);
      }
      if(StringLen(zeroYears) > 0)
      {
         attention++;
         Print("*** ATTENTION: ", g_rows[s].symbol, " more than ", DoubleToString(ZERO_SPREAD_ATTN_PCT, 0),
               "% zero-spread boundary bars in: ", zeroYears, " (historical spread may not have been recorded).");
      }
      if(StringLen(tmYears) > 0)
      {
         attention++;
         Print("*** ATTENTION: ", g_rows[s].symbol, " TIME_MAP_SUSPECT (15:30 not in the top 3): ", tmYears);
      }
   }
   if(attention == 0)
      Print("No ATTENTION conditions were raised.");
   Print("Nothing was fixed, filled or moved. These lines only flag.");

   Print("The script made no trading calls, set no indicators, and did not wait for a tick or touch a chart.");
   Print("----------------------------------------");
}


//+------------------------------------------------------------------+
//| OnStart - script entry point                                     |
//+------------------------------------------------------------------+
void OnStart()
{
   const ulong scriptStart = GetTickCount64();

   Print("==================================================================");
   Print("FX Data Check v1.00 | M1 | availability, gaps, spread, time mapping | NO TRADING");
   Print("All timestamps are raw broker SERVER time as returned by MT5, unless a column or line says London.");

   //--- Range: clamp the end to the OOS limit
   g_rangeEnd = InpRangeEnd;
   if(g_rangeEnd > OOS_LAST_ALLOWED)
   {
      Print("WARNING: range end ", FormatDT(InpRangeEnd), " is beyond the sealed OOS limit. Clamped to ",
            TimeToString(OOS_LAST_ALLOWED, TIME_DATE | TIME_SECONDS), ".");
      g_rangeEnd = OOS_LAST_ALLOWED;
   }
   g_rangeStartDate = DayStart(InpRangeStart);
   if(g_rangeStartDate >= g_rangeEnd)
   {
      Print("ERROR: range start must be before the range end. Aborting.");
      return;
   }
   if(InpLoadTimeoutSec < 1 || InpGapMinMinutes < 1)
   {
      Print("ERROR: InpLoadTimeoutSec and InpGapMinMinutes must be 1 or more. Aborting.");
      return;
   }
   if(!CheckDayOfWeekFormula())
   {
      Print("ERROR: the day-of-week formula disagrees with MT5's own date functions. Aborting.");
      return;
   }

   //--- Time-conversion self-test: abort if any vector fails
   if(!RunTimeSelfTest())
   {
      Print("ERROR: the time-conversion self-test failed. Aborting before any history is read.");
      return;
   }

   //--- Calendar (weekdays, month-end days, server times). Abort on any disagreement.
   if(!BuildCalendar())
      return;
   if(g_calDisagree > 0 || g_boundDisagree > 0)
   {
      Print("ERROR: calendar cross-checks failed (rule-based mismatch disagreements ", g_calDisagree,
            ", boundary disagreements ", g_boundDisagree, "). Aborting before any history is read.");
      return;
   }

   if(!ParseSymbolList())
      return;
   const int requested = ArraySize(g_symList);

   Print("Symbols (", requested, "): ", InpSymbolList);
   Print("Range: ", FormatDate(g_rangeStartDate), " -> ", FormatDT(g_rangeEnd), "   calendar years ", g_yearBase, " to ",
         g_yearBase + g_nYears - 1);
   Print("London weekdays in range: ", g_nDates, " (about 2610 for 2015-2024)   month-end days: ", g_nMonths,
         " (120 for 2015-2024)   mismatch weekdays (UK and US DST differ): ", g_mismatchDays);
   Print("Terminal 'Max bars in chart' (TERMINAL_MAXBARS) = ", TerminalInfoInteger(TERMINAL_MAXBARS),
         "   M1 bars needed for the range: about ", g_neededBars);
   Print("Gap list threshold: ", InpGapMinMinutes, " min.   LOW flag below ", DoubleToString(InpUsableFlagPct, 1),
         "% usable weekdays.   Spread pips = points / 10 (3 or 5 digits only).");
   Print("Symbol ", INDEX_SYMBOL, " gets the 23:00 server-time checks; every other symbol is treated as an FX pair.");

   ArrayResize(g_rows, requested);
   ArrayResize(g_acc, requested * g_nYears);
   ArrayResize(g_tmTop3, requested * g_nYears * 2);
   ArrayResize(g_tmFlag, requested * g_nYears * 2);
   for(int i = 0; i < ArraySize(g_acc); i++)
      InitAcc(g_acc[i]);

   if(!OpenOutputs(BuildStamp()))
      return;

   //--- One symbol at a time
   for(int s = 0; s < requested; s++)
   {
      if(IsStopped())
      {
         Print("Script stopped by the user. Finished symbols are already in the CSV files.");
         break;
      }

      const ulong symStart = GetTickCount64();
      Print("======== [", s + 1, "/", requested, "] ", g_symList[s], "  (elapsed ",
            (long)(GetTickCount64() - scriptStart) / 1000, " s) ========");

      ProcessSymbol(s, g_symList[s], g_rows[s]);
      WriteSymbolOutputs(s);

      // Free the gap buffer before the next symbol
      ArrayFree(g_gaps);
      g_gapCount = 0;

      Print("======== ", g_symList[s], " finished in ", (long)(GetTickCount64() - symStart) / 1000,
            " s  (run total ", (long)(GetTickCount64() - scriptStart) / 1000, " s) ========");
   }

   CloseOutputs();

   //--- Reports
   PrintCoverageGrid();
   PrintIndexGrid();
   PrintSummaryTable();
   PrintTimeMapTable();
   PrintChecks(requested);

   int okCount = 0;
   int issueCount = 0;
   for(int s = 0; s < ArraySize(g_rows); s++)
   {
      if(g_rows[s].status == "OK") okCount++;
      if(StringLen(g_rows[s].issues) > 0) issueCount++;
   }
   Print("SUMMARY: symbols requested ", requested, ", OK ", okCount, ", with issues ", issueCount);
   for(int i = 0; i < N_FILES; i++)
      Print("CSV: ", g_fileNames[i]);
   Print("Location: ", TerminalInfoString(TERMINAL_DATA_PATH), "\\MQL5\\Files\\");
   Print("Total run time: ", (long)(GetTickCount64() - scriptStart) / 1000, " s");
   Print("==================================================================");
}
//+------------------------------------------------------------------+
