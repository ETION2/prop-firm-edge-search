//+------------------------------------------------------------------+
//|  IdxDataCheck.mq5                                                |
//|  Index data check for the last-hours (leveraged-fund rebalancing)|
//|  test. SCRIPT. Step 1 of 3. Availability, gaps, time mapping,    |
//|  close behaviour, spread and UNSIGNED move sizes only.           |
//|  NO TRADING, no indicators, no chart changes.                    |
//|                                                                  |
//|  v1.01  Fix: zero divide in the close row when a year has no usable|
//|         days (the 16:00 volume ratio is now guarded).            |
//|  v1.00  Loading (ForceSync / LoadChunk), the OOS clamp, the date |
//|         helpers and the Experts-tab check conventions are reused |
//|         from FxDataCheck v1.00 / CryptoFirstBar v2.00.           |
//|                                                                  |
//|  WHAT IT DOES (per symbol, M1, one calendar year at a time)      |
//|    Pass 1  server minute-of-day range spikes per DST group ->    |
//|            US or EU time-mapping verdict per year and group      |
//|    Pass 2  day types, gaps, early-close suspects, usable days,   |
//|            close behaviour, spreads, costs, unsigned sizes       |
//|                                                                  |
//|  HARD RULES                                                      |
//|    - No bar opened after 2024.12.31 23:59:59 server time is read|
//|      (end clamp only; the start is NOT clamped, the first bar is |
//|      whatever the broker has).                                   |
//|    - Only UNSIGNED price outputs: bar range, spread, the         |
//|      unsigned close jump, unsigned window / setup sizes. A signed|
//|      move is turned into |move| at once and never stored.        |
//|    - Report and flag only. No pass/fail verdict on the data.     |
//|    - Nothing is filled, interpolated or repaired.                |
//|                                                                  |
//|  TIME MAPPING                                                    |
//|    Server = UTC+3 / UTC+2 under the US rule (2nd Sun Mar 07:00   |
//|    UTC to 1st Sun Nov 06:00 UTC) or the EU rule (last Sun Mar    |
//|    01:00 UTC to last Sun Oct 01:00 UTC). New York = UTC-4 / -5  |
//|    on the US rule. Groups (by server date): normal (US and EU    |
//|    agree), mismatch_spring, mismatch_autumn (US on, EU off).     |
//|                                                                  |
//|  DISCRETIONARY CHOICES (the spec was silent)                     |
//|    1 Time-map mean range per minute = mean over the days that    |
//|      have a bar at that minute; "days" = days in the group with  |
//|      at least one bar from 13:00 server onward.                  |
//|    2 A day whose group verdict is NONE gets no session           |
//|      measurements. If its server date has no bars at all it is  |
//|      NO_BARS, else it is counted as UNMAPPED and excluded as     |
//|      TIME_MAP.                                                   |
//|    3 A day whose previous trading day was TIME_MAP-excluded has  |
//|      no trusted previous close: reason PREV_PARTIAL.             |
//|    4 byyear adds two columns the spec lacks: unmapped (after     |
//|      full) and excl_first_day (before flag), so that the day     |
//|      counts add up exactly.                                      |
//|    5 Windows after the close (16-17, 17-18, 18-19 New York) are  |
//|      counted only when they end inside the loaded year (the last |
//|      weekday of a year, and the 2024.12.31 clamp, give NA).      |
//|    6 vol_1600_ratio = median over usable days of the 16:00 bar's |
//|      tick volume / median tick volume of all 15:50-15:59 bars    |
//|      pooled over those days (a ratio of two medians).            |
//|    7 NO_BARS_RUN rows in the gaps CSV list every run of 2 or     |
//|      more consecutive missing weekdays, plus the longest run.    |
//|      Columns: date = first day, end_ny = last day.               |
//|    8 No retry pass on a first-bar mismatch (rows are streamed to |
//|      the CSVs as each year finishes).                            |
//+------------------------------------------------------------------+
#property copyright "Index data check"
#property version   "1.01"
#property description "Index data check for the last-hours test. No trading."
#property script_show_inputs

//--- Hard OOS limit: no bar opened after this time may be read.
const datetime OOS_LAST_ALLOWED = D'2024.12.31 23:59:59';

#define MAX_YEARS       20
#define MAX_SYMS        8
#define MAX_DAYS        270          // weekdays in one calendar year never exceed 262
#define MAX_ALL         5400         // weekdays over 20 years
#define N_GRP           3            // normal, mismatch_spring, mismatch_autumn
#define N_BND           5            // 14:00 14:30 15:00 15:30 16:00 New York
#define N_WIN           4            // W120 W90 W60 W30
#define N_ITEM          8            // 4 follow items then 4 setup items
#define SYNC_PROBE_DAYS 7            // size of the small sync copy, ending at the clamp
#define OFFSET_LIMIT_HRS 48          // first-bar offset of this many hours or more = MISMATCH
#define LIST_CAP        60           // jump dates listed per symbol
#define ZERO_SPREAD_ATTN_PCT 20.0
#define MIN_USABLE_FLOOR 500
#define N_FILES         9
#define MIN_GRP_DAYS    4            // LOW_N below this many days with bars
#define MIN_FIRST       780          // 13:00 server, first minute of the time-map window
#define SESS_MINUTES    390
#define FINAL_MINUTES   120

//--- New York minute-of-day constants
#define NY_OPEN   570                // 09:30
#define NY_10     600
#define NY_12     720
#define NY_14     840
#define NY_16     960
#define NY_17     1020
#define NY_18     1080
#define NY_19     1140
#define NY_1550   950

//--- Convention codes (also the verdict codes; 2 = NONE)
#define CONV_US   0
#define CONV_EU   1
#define CONV_NONE 2

//--- Day state codes (symbol-wide)
#define ST_NOBARS  0
#define ST_PARTIAL 1
#define ST_FULL    2
#define ST_EARLY   3                 // FULL and flagged EARLY_CLOSE_SUSPECT
#define ST_UNMAPPED 4

//--- Exclusion reason codes
#define RS_USABLE   0
#define RS_NOBARS   1
#define RS_PARTIAL  2
#define RS_EARLY    3
#define RS_TIMEMAP  4
#define RS_HOLE     5
#define RS_PREVPART 6
#define RS_DAYAFTER 7
#define RS_FIRST    8
#define N_REASON    9

const int    BND_MIN[5]      = {840, 870, 900, 930, 960};
const string BND_LABEL[5]    = {"14:00", "14:30", "15:00", "15:30", "16:00"};
const string WIN_NAME[4]     = {"W120", "W90", "W60", "W30"};
const string SETUP_ITEM[4]   = {"S1400", "S1430", "S1500", "S1530"};
const string GRP_NAME[3]     = {"normal", "mismatch_spring", "mismatch_autumn"};
const string GRP_SHORT[3]    = {"N", "S", "A"};
const string CONV_NAME[3]    = {"US", "EU", "NONE"};
const string REASON_TEXT[9]  = {"USABLE", "NO_BARS", "PARTIAL", "EARLY_CLOSE", "TIME_MAP", "DATA_HOLE",
                                "PREV_PARTIAL", "DAY_AFTER_EARLY_CLOSE", "FIRST_DAY"};
const string DOW_NAME[7]     = {"Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"};

//--- Section 4 self-test: 16:00 New York on the date -> expected server HH, group
const int    VEC_Y[5]   = {2024, 2024, 2024, 2024, 2024};
const int    VEC_MON[5] = {1, 3, 7, 10, 11};
const int    VEC_DAY[5] = {15, 12, 15, 30, 5};
const int    VEC_GRP[5] = {0, 1, 0, 2, 0};
const int    VEC_US[5]  = {23, 23, 23, 23, 23};
const int    VEC_EU[5]  = {23, 22, 23, 22, 23};

//--- Date-rule vectors: {2nd Sunday March, last Sunday March, last Sunday October, 1st Sunday November}
const int    RULE_YEAR[4] = {2015, 2019, 2021, 2024};
const datetime RULE_EXPECT[16] =
{
   D'2015.03.08', D'2015.03.29', D'2015.10.25', D'2015.11.01',
   D'2019.03.10', D'2019.03.31', D'2019.10.27', D'2019.11.03',
   D'2021.03.14', D'2021.03.28', D'2021.10.31', D'2021.11.07',
   D'2024.03.10', D'2024.03.31', D'2024.10.27', D'2024.11.03'
};

//=== Inputs ==========================================================
input group "=== Symbols (comma separated, exact broker names) ==="
input string   InpSymbolList = "US100.cash,US500.cash,US2000.cash";    // Symbol list

input group "=== Range (end is clamped to 2024.12.31 23:59:59; the start is not clamped) ==="
input datetime InpRangeStart = D'2007.03.11 00:00';        // Earliest day processed (US DST rules valid from 2007)
input datetime InpRangeEnd   = D'2024.12.31 23:59:59';     // Range end

input group "=== Flags and housekeeping ==="
input int      InpGapMinMinutes  = 5;       // Smallest gap listed in the gaps CSV (minutes)
input double   InpUsableFlagPct  = 90.0;    // Symbol-year flagged LOW below this percent of usable weekdays
input double   InpEarlyRatio     = 0.5;     // Early-close suspect threshold (6D)
input int      InpFitTopN        = 5;       // Rank cut-off of the time-mapping fit (6B)
input double   InpZBar           = 2.865;   // Indicative only: printed smallest detectable effect (6I)
input datetime InpHandCheckDate  = D'2023.06.13 00:00';    // Weekday printed in full for US500.cash
input int      InpLoadTimeoutSec = 120;     // Max seconds to wait per step, per symbol-year chunk

//=== Data structures =================================================

struct SymRow
{
   string   symbol;
   string   status;          // OK, MISMATCH, NO_IS_DATA, NO_M1, LOAD_FAILED, NOT_FOUND
   string   issues;
   int      digits;
   double   point;
   datetime firstLocal;
   datetime firstServer;
   datetime firstCopy;
   datetime lastIn;
   datetime maxRead;
   datetime firstUsable;
   datetime lastUsable;
   long     bars;
   long     preBars;         // bars before InpRangeStart (counted, not processed)
   long     minSpacing;      // seconds
   int      years;
   long     weekdays;
   long     usable;
   bool     recountOk;
   bool     built;
   long     runLen;
   datetime runStart;
   datetime runEnd;
   long     yearBarsSum;
   long     earlyTotal;
};

struct YearRes
{
   bool     has;
   int      year;
   long     bars;
   int      weekdays;
   int      noBars;
   int      partial;
   int      full;
   int      unmapped;
   int      early;
   double   covSess;
   double   covFinal;
   int      g5;
   int      g30;
   int      g120;
   int      longestGap;
   double   flatPct;
   long     bad;
   long     jumps;
   int      usable;
   double   usablePct;
   int      exTime;
   int      exEarly;
   int      exAfter;
   int      exHole;
   int      exPrev;
   int      exFirst;
   string   flag;
   int      verd[N_GRP];
   bool     lowN[N_GRP];
   bool     grpRow[N_GRP];
   double   costMed[N_WIN];
   int      costN[N_WIN];
   double   rms[N_WIN];
   double   zeroSpPct;
   int      dayRows;
   int      tmRows;
};


//=== Global state (g_ prefix) ========================================
string      g_symList[];
SymRow      g_rows[];
YearRes     g_yr[];                      // [symIdx * MAX_YEARS + yo]
int         g_yearBase = 2007;
int         g_nYears   = 0;
datetime    g_rangeStartDate = 0;
datetime    g_rangeEnd = 0;
bool        g_selfTestOk = false;
int         g_selfTestCount = 0;

//--- Current symbol
int         g_curSym = 0;
double      g_curPoint = 0.0;
bool        g_isHandSym = false;
long        g_minSpacing = 0;
datetime    g_prevBarTime = 0;
datetime    g_firstDay = 0;              // date of the first bar returned
bool        g_haveFirst = false;
bool        g_passOos = false;
bool        g_passTimedOut = false;
string      g_passIssues = "";
int         g_jumpListN = 0;
datetime    g_jumpDates[LIST_CAP];
int         g_gapRows = 0;

//--- Symbol-wide day arrays (carry the previous-session state across years)
datetime    g_sDate[];
int         g_sCode[];
double      g_sClose[];                  // open of the 16:00 bar on FULL days
int         g_sN = 0;

//--- Pass 1 accumulators
double      g_sumR[N_GRP * 1440];
int         g_cntR[N_GRP * 1440];
double      g_mean[1440];
int         g_grpDays[N_GRP];
int         g_grpWd[N_GRP];
int         g_verd[N_GRP];
bool        g_lowN[N_GRP];
bool        g_grpRow[N_GRP];
long        g_yBad = 0;
long        g_yJumps = 0;

//--- Year-local day arrays
int         g_nd = 0;
datetime    g_dDate[MAX_DAYS];
int         g_dGrp[MAX_DAYS];
int         g_dConv[MAX_DAYS];
int         g_dCode[MAX_DAYS];
int         g_dSess[MAX_DAYS];
int         g_dFinal[MAX_DAYS];
int         g_dBidx[MAX_DAYS * N_BND];
datetime    g_dTb[MAX_DAYS * N_BND];
double      g_dR[MAX_DAYS];
int         g_dLast17[MAX_DAYS];         // New York minute of the last bar before 17:00, -1 = NA
int         g_dB1[MAX_DAYS];
int         g_dB2[MAX_DAYS];
int         g_dB3[MAX_DAYS];
long        g_dDelta[MAX_DAYS];          // server minus New York wall seconds
int         g_dPrev[MAX_DAYS];           // symbol-wide index of the previous day used, -1 = none
int         g_dReason[MAX_DAYS];
datetime    g_yearEndSec = 0;            // last second available in the loaded year

//--- Year-local coverage counters
long        g_ySessBars = 0, g_yFinalBars = 0, g_yFlat = 0;
int         g_yCovDays = 0;
int         g_yG5 = 0, g_yG30 = 0, g_yG120 = 0, g_yLongest = 0;

//--- Year-local measurement arrays (flat, index = item * MAX_DAYS + i)
double      g_yJump[MAX_DAYS];
int         g_yJumpN = 0;
double      g_yVol16[MAX_DAYS];
int         g_yVol16N = 0;
double      g_yPool[MAX_DAYS * 10];
int         g_yPoolN = 0;
double      g_yB1[MAX_DAYS];
double      g_yB2[MAX_DAYS];
double      g_yB3[MAX_DAYS];
int         g_yB1N = 0, g_yB2N = 0, g_yB3N = 0;
double      g_ySpPts[N_BND * MAX_DAYS];
double      g_ySpBp[N_BND * MAX_DAYS];
int         g_ySpN[N_BND];
int         g_ySpZero[N_BND];
int         g_ySpUsed[N_BND];
double      g_yCost[N_WIN * MAX_DAYS];
int         g_yCostN[N_WIN];
double      g_yAbs[N_ITEM * MAX_DAYS];   // absolute sizes only
int         g_yAbsN[N_ITEM];
double      g_ySq[N_ITEM];               // sums of squares
double      g_ySum[N_ITEM];              // sums of absolute values
int         g_yZero[N_ITEM];
//--- Symbol-wide (ALL years) versions
double      g_aCost[N_WIN * MAX_ALL];
int         g_aCostN[N_WIN];
double      g_aAbs[N_ITEM * MAX_ALL];
int         g_aAbsN[N_ITEM];
double      g_aSq[N_ITEM];
double      g_aSum[N_ITEM];
int         g_aZero[N_ITEM];
//--- Stored ALL results for the Experts tables
double      g_allCostMed[MAX_SYMS * N_WIN];
double      g_allRms[MAX_SYMS * N_ITEM];
int         g_allN[MAX_SYMS * N_ITEM];

//--- Hand-check
string      g_hcLines[];
string      g_hcYearLine = "";
bool        g_hcFound = false;

//--- ATTENTION collection
string      g_attention[];

//--- Outputs
int         g_h[N_FILES];
string      g_fileNames[N_FILES];
string      g_headers[N_FILES];
long        g_rows_[N_FILES];            // rows written per file
long        g_expDays = 0, g_expYear = 0, g_expTm = 0, g_expClose = 0, g_expSpread = 0, g_expCost = 0, g_expSizes = 0;
bool        g_stopped = false;
long        g_yearBarsOfSym = 0;
datetime    g_curFirstUsable = 0;
datetime    g_curLastUsable = 0;
long        g_runRows = 0;
long        g_gapRowsTotal = 0;
long        g_rows_summary_done = 0;

//=== REUSED FROM FxDataCheck v1.00: small helpers, date helpers, loading ===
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

string HmText(const int minuteOfDay)
{
   return StringFormat("%02d:%02d", minuteOfDay / 60, minuteOfDay % 60);
}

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

int DayOfWeekOf(const datetime t)
{
   return (int)((((long)t / 86400) + 4) % 7);
}

bool IsWeekdayDate(const datetime t)
{
   const int w = DayOfWeekOf(t);
   return (w >= 1 && w <= 5);
}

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

datetime PrevWeekday(const datetime d)
{
   datetime r = d - 86400;
   while(!IsWeekdayDate(r))
      r -= 86400;
   return r;
}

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

double MedianSorted(const double &v[], const int cnt)
{
   if(cnt <= 0) return 0.0;
   if(cnt % 2 == 1)
      return v[cnt / 2];
   return 0.5 * (v[cnt / 2 - 1] + v[cnt / 2]);
}

double PercentileSorted(const double &v[], const int cnt, const double p)
{
   if(cnt <= 0) return 0.0;
   int idx = (int)MathCeil(p * (double)cnt) - 1;
   if(idx < 0) idx = 0;
   if(idx > cnt - 1) idx = cnt - 1;
   return v[idx];
}

datetime NthSunday(const int year, const int mon, const int n)
{
   const datetime first = MakeDate(year, mon, 1);
   const int dow = DayOfWeekOf(first);
   const int toSunday = (7 - dow) % 7;           // days from the 1st to the first Sunday
   return first + (datetime)((toSunday + 7 * (n - 1)) * 86400);
}

datetime LastSunday(const int year, const int mon)
{
   const datetime nextFirst = (mon == 12) ? MakeDate(year + 1, 1, 1) : MakeDate(year, mon + 1, 1);
   const datetime lastDay   = nextFirst - 86400;
   return lastDay - (datetime)(DayOfWeekOf(lastDay) * 86400);
}

bool IsUsDstUtc(const datetime utc)
{
   const int y = YearOfTime(utc);
   const datetime usStart = NthSunday(y, 3, 2)  + 7 * 3600;    // 07:00 UTC
   const datetime usEnd   = NthSunday(y, 11, 1) + 6 * 3600;    // 06:00 UTC
   return (utc >= usStart && utc < usEnd);
}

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

string YN(const bool b)
{
   return b ? "Y" : "N";
}

// US daylight saving on a New York date (the transitions happen at 02:00, so date-level is exact
// for the 09:30-19:00 New York times used here)
bool IsUsDstDate(const datetime d)
{
   const int y = YearOfTime(d);
   return (d >= NthSunday(y, 3, 2) && d < NthSunday(y, 11, 1));
}

// EU daylight saving on a date (last Sunday of March to the day before the last Sunday of October)
bool IsEuDstDate(const datetime d)
{
   const int y = YearOfTime(d);
   return (d >= LastSunday(y, 3) && d < LastSunday(y, 10));
}

// Group of a Monday-Friday date: 0 normal, 1 mismatch_spring, 2 mismatch_autumn
int GroupOfDate(const datetime d)
{
   const bool us = IsUsDstDate(d);
   const bool eu = IsEuDstDate(d);
   if(us == eu)
      return 0;
   if(us && !eu)
   {
      MqlDateTime dt;
      TimeToStruct(d, dt);
      return (dt.mon <= 6) ? 1 : 2;
   }
   return 0;          // EU on while US off never happens; kept harmless
}

// EU daylight saving at a UTC time (01:00 UTC on the last Sunday of March / October)
bool IsEuDstUtc(const datetime utc)
{
   const int y = YearOfTime(utc);
   const datetime euStart = LastSunday(y, 3)  + 3600;
   const datetime euEnd   = LastSunday(y, 10) + 3600;
   return (utc >= euStart && utc < euEnd);
}

// New York wall clock (date + minute of the day) -> UTC
datetime NyToUtc(const datetime nyDate, const int minuteOfDay)
{
   const datetime wall = nyDate + (datetime)(minuteOfDay * 60);
   return wall + (datetime)((IsUsDstDate(nyDate) ? 4 : 5) * 3600);
}

// UTC -> server time under a convention
datetime UtcToServerConv(const datetime utc, const int conv)
{
   const bool dst = (conv == CONV_EU) ? IsEuDstUtc(utc) : IsUsDstUtc(utc);
   return utc + (datetime)((dst ? 3 : 2) * 3600);
}

// New York date + minute of the day -> server time under a convention
datetime NyToServer(const datetime nyDate, const int minuteOfDay, const int conv)
{
   return UtcToServerConv(NyToUtc(nyDate, minuteOfDay), conv);
}

// Server minus New York wall seconds for that date (constant across the business day)
long DeltaSeconds(const datetime nyDate, const int conv)
{
   return (long)NyToServer(nyDate, 720, conv) - ((long)nyDate + 720 * 60);
}

// Start-up self-test. Returns false if any vector fails (the run then aborts).
bool RunTimeSelfTest()
{
   bool ok = true;
   g_selfTestCount = 0;
   Print("---------------- TIME-CONVERSION SELF-TEST ----------------");

   for(int v = 0; v < 5; v++)
   {
      const datetime dte = MakeDate(VEC_Y[v], VEC_MON[v], VEC_DAY[v]);
      const int grp = GroupOfDate(dte);
      const datetime sUs = NyToServer(dte, NY_16, CONV_US);
      const datetime sEu = NyToServer(dte, NY_16, CONV_EU);
      const int hUs = (int)(((long)sUs % 86400) / 3600);
      const int mUs = (int)(((long)sUs % 3600) / 60);
      const int hEu = (int)(((long)sEu % 86400) / 3600);
      const int mEu = (int)(((long)sEu % 3600) / 60);
      const bool passG  = (grp == VEC_GRP[v]);
      const bool passUs = (DayStart(sUs) == dte && hUs == VEC_US[v] && mUs == 0);
      const bool passEu = (DayStart(sEu) == dte && hEu == VEC_EU[v] && mEu == 0);
      g_selfTestCount += 3;
      if(!passG || !passUs || !passEu) ok = false;
      Print("  16:00 NY ", FormatDate(dte), " group ", GRP_NAME[grp], " (expected ", GRP_NAME[VEC_GRP[v]], ")  US -> ",
            FormatDT(sUs), " (expected ", StringFormat("%02d:00", VEC_US[v]), ")  EU -> ", FormatDT(sEu),
            " (expected ", StringFormat("%02d:00", VEC_EU[v]), ")  -> ", ((passG && passUs && passEu) ? "PASS" : "FAIL"));
   }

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
            Print("  FAIL: ", y, " date rule ", q, " gave ", FormatDate(got[q]), " expected ", FormatDate(RULE_EXPECT[r * 4 + q]));
         }
      }
   }
   Print("  DST date rules (2nd Sun Mar, last Sun Mar, last Sun Oct, 1st Sun Nov) for 2015, 2019, 2021, 2024: ",
         (ok ? "all match" : "AT LEAST ONE DIFFERS"));
   Print("Self-test checks: ", g_selfTestCount, "  -> ", (ok ? "PASS" : "FAIL"));
   Print("-----------------------------------------------------------");
   g_selfTestOk = ok;
   return ok;
}

//+------------------------------------------------------------------+
//| Small helpers specific to this script                            |
//+------------------------------------------------------------------+
void WriteLine(const int idx, const string line)
{
   FileWriteString(g_h[idx], line + "\r\n");
   g_rows_[idx]++;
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
   string stamp = TimeToString(TimeLocal(), TIME_DATE | TIME_MINUTES);
   StringReplace(stamp, ".", "");
   StringReplace(stamp, ":", "");
   StringReplace(stamp, " ", "_");
   return stamp;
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

void AddAttention(const string text)
{
   const int sz = ArraySize(g_attention);
   ArrayResize(g_attention, sz + 1);
   g_attention[sz] = text;
}

// Median / nearest-rank percentile of a slice arr[off .. off+cnt-1] (the slice is copied and sorted)
void SliceStats(const double &arr[], const int off, const int cnt, const double p, double &med, double &pct)
{
   med = 0.0;
   pct = 0.0;
   if(cnt <= 0) return;
   double tmp[];
   ArrayResize(tmp, cnt);
   for(int i = 0; i < cnt; i++)
      tmp[i] = arr[off + i];
   ArraySort(tmp);
   med = MedianSorted(tmp, cnt);
   pct = PercentileSorted(tmp, cnt, p);
   ArrayFree(tmp);
}

string NumNa(const bool ok, const double v, const int digits)
{
   if(!ok) return "NA";
   return DoubleToString(v, digits);
}

YearRes ZeroYear()
{
   YearRes y;
   y.has = false; y.year = 0; y.bars = 0; y.weekdays = 0; y.noBars = 0; y.partial = 0; y.full = 0;
   y.unmapped = 0; y.early = 0; y.covSess = 0.0; y.covFinal = 0.0; y.g5 = 0; y.g30 = 0; y.g120 = 0;
   y.longestGap = 0; y.flatPct = 0.0; y.bad = 0; y.jumps = 0; y.usable = 0; y.usablePct = 0.0;
   y.exTime = 0; y.exEarly = 0; y.exAfter = 0; y.exHole = 0; y.exPrev = 0; y.exFirst = 0; y.flag = "";
   for(int g = 0; g < N_GRP; g++)
   {
      y.verd[g] = CONV_NONE;
      y.lowN[g] = false;
      y.grpRow[g] = false;
   }
   for(int w = 0; w < N_WIN; w++)
   {
      y.costMed[w] = 0.0;
      y.costN[w] = 0;
      y.rms[w] = 0.0;
   }
   y.zeroSpPct = 0.0;
   y.dayRows = 0;
   y.tmRows = 0;
   return y;
}

void InitRow(SymRow &row, const string symbol)
{
   row.symbol = symbol;
   row.status = "OK";
   row.issues = "";
   row.digits = 0;
   row.point = 0.0;
   row.firstLocal = 0;
   row.firstServer = 0;
   row.firstCopy = 0;
   row.lastIn = 0;
   row.maxRead = 0;
   row.firstUsable = 0;
   row.lastUsable = 0;
   row.bars = 0;
   row.preBars = 0;
   row.minSpacing = 0;
   row.years = 0;
   row.weekdays = 0;
   row.usable = 0;
   row.recountOk = true;
   row.built = false;
   row.runLen = 0;
   row.runStart = 0;
   row.runEnd = 0;
   row.yearBarsSum = 0;
   row.earlyTotal = 0;
}

//+------------------------------------------------------------------+
//| Pass 1: server minute-of-day mean ranges per group               |
//+------------------------------------------------------------------+
void Pass1(const MqlRates &rates[], const int n, const datetime spanStart)
{
   ArrayInitialize(g_sumR, 0.0);
   ArrayInitialize(g_cntR, 0);
   for(int g = 0; g < N_GRP; g++)
      g_grpDays[g] = 0;
   g_yBad = 0;
   g_yJumps = 0;

   datetime cacheDate = 0;
   int      cacheGrp  = 0;
   bool     cacheWd   = false;
   datetime lastCounted = 0;

   for(int i = 0; i < n; i++)
   {
      const datetime t = rates[i].time;
      const double   o = rates[i].open;
      const double   h = rates[i].high;
      const double   l = rates[i].low;

      //--- sanity on every bar (unsigned counts only)
      if(o <= 0.0 || h < l || o < l || o > h)
         g_yBad++;

      //--- spacing, and a jump check between bars exactly one minute apart
      if(i > 0)
      {
         const long dt = (long)(t - rates[i - 1].time);
         if(g_minSpacing == 0 || dt < g_minSpacing)
            g_minSpacing = dt;
         if(dt == 60 && rates[i - 1].open > 0.0)
         {
            if(MathAbs(o - rates[i - 1].open) / rates[i - 1].open > 0.02)
            {
               g_yJumps++;
               if(g_jumpListN < LIST_CAP)
               {
                  g_jumpDates[g_jumpListN] = t;
                  g_jumpListN++;
               }
            }
         }
      }
      else if(g_prevBarTime > 0)
      {
         const long dt0 = (long)(t - g_prevBarTime);
         if(dt0 > 0 && (g_minSpacing == 0 || dt0 < g_minSpacing))
            g_minSpacing = dt0;
      }

      //--- time-map accumulation: weekday bars of the span, server minute 13:00 to 23:59
      const datetime d = DayStart(t);
      if(d != cacheDate)
      {
         cacheDate = d;
         cacheWd   = (IsWeekdayDate(d) && d >= spanStart);
         cacheGrp  = GroupOfDate(d);
      }
      if(!cacheWd)
         continue;
      const int minute = (int)(((long)t % 86400) / 60);
      if(minute < MIN_FIRST)
         continue;
      g_sumR[cacheGrp * 1440 + minute] += (h - l) / g_curPoint;
      g_cntR[cacheGrp * 1440 + minute]++;
      if(d != lastCounted)
      {
         lastCounted = d;
         g_grpDays[cacheGrp]++;
      }
   }
   if(n > 0)
      g_prevBarTime = rates[n - 1].time;
}

// Rank (1 = largest mean range) of a server minute within a group, 0 if that minute has no bars
int RankOfMinute(const int grp, const int minute)
{
   const int go = grp * 1440;
   if(g_cntR[go + minute] <= 0)
      return 0;
   int rank = 1;
   for(int m = MIN_FIRST; m < 1440; m++)
   {
      if(g_cntR[go + m] > 0 && g_mean[m] > g_mean[minute])
         rank++;
   }
   return rank;
}

// Verdicts for the three groups of the year; writes the timemap CSV rows.
void ComputeVerdicts(const string sym, const int year)
{
   YearRes y = g_yr[g_curSym * MAX_YEARS + (year - g_yearBase)];
   for(int g = 0; g < N_GRP; g++)
   {
      const int go = g * 1440;
      for(int m = 0; m < 1440; m++)
         g_mean[m] = (g_cntR[go + m] > 0) ? g_sumR[go + m] / (double)g_cntR[go + m] : 0.0;

      g_verd[g]   = CONV_NONE;
      g_lowN[g]   = false;
      g_grpRow[g] = (g_grpWd[g] > 0);
      if(!g_grpRow[g])
         continue;

      //--- ranks of the expected events
      const int expUs0830 = 930, expUs0930 = 990;
      const int expEu0830 = (g == 0) ? 930 : 870;
      const int expEu0930 = (g == 0) ? 990 : 930;
      const int r1 = RankOfMinute(g, expUs0830);
      const int r2 = RankOfMinute(g, expUs0930);
      const int r3 = RankOfMinute(g, expEu0830);
      const int r4 = RankOfMinute(g, expEu0930);
      int fitUs = 0, fitEu = 0;
      if(r1 > 0 && r1 <= InpFitTopN) fitUs++;
      if(r2 > 0 && r2 <= InpFitTopN) fitUs++;
      if(r3 > 0 && r3 <= InpFitTopN) fitEu++;
      if(r4 > 0 && r4 <= InpFitTopN) fitEu++;

      int verdict = CONV_NONE;
      if(g == 0)
      {
         if(fitUs >= 1) verdict = CONV_US;
      }
      else
      {
         if(fitUs >= 1 && fitUs > fitEu)      verdict = CONV_US;
         else if(fitEu >= 1 && fitEu > fitUs) verdict = CONV_EU;
      }
      g_verd[g] = verdict;
      g_lowN[g] = (g_grpDays[g] < MIN_GRP_DAYS);

      //--- top 5 minutes and the median over the window
      string topMin = "", topVal = "";
      bool used[1440];
      ArrayInitialize(used, false);
      for(int k = 0; k < 5; k++)
      {
         int best = -1;
         for(int m = MIN_FIRST; m < 1440; m++)
         {
            if(used[m] || g_cntR[go + m] <= 0)
               continue;
            if(best < 0 || g_mean[m] > g_mean[best])
               best = m;
         }
         if(best < 0)
            break;
         used[best] = true;
         topMin += (k > 0 ? "|" : "") + HmText(best);
         topVal += (k > 0 ? "|" : "") + DoubleToString(g_mean[best], 1);
      }
      double vals[];
      int nv = 0;
      ArrayResize(vals, 1440 - MIN_FIRST);
      for(int m = MIN_FIRST; m < 1440; m++)
      {
         if(g_cntR[go + m] > 0)
         {
            vals[nv] = g_mean[m];
            nv++;
         }
      }
      double med = 0.0, dummy = 0.0;
      SliceStats(vals, 0, nv, 0.5, med, dummy);
      ArrayFree(vals);

      WriteLine(4, sym + "," + IntegerToString(year) + "," + GRP_NAME[g] + "," + IntegerToString(g_grpDays[g]) + "," +
                   topMin + "," + topVal + "," + NumNa(nv > 0, med, 2) + "," +
                   IntegerToString(r1) + "," + IntegerToString(r2) + "," + IntegerToString(r3) + "," + IntegerToString(r4) + "," +
                   IntegerToString(fitUs) + "," + IntegerToString(fitEu) + "," + CONV_NAME[verdict] + "," + (g_lowN[g] ? "Y" : "N"));
      y.tmRows++;
      g_expTm++;
   }
   for(int g = 0; g < N_GRP; g++)
   {
      y.verd[g]   = g_verd[g];
      y.lowN[g]   = g_lowN[g];
      y.grpRow[g] = g_grpRow[g];
   }
   g_yr[g_curSym * MAX_YEARS + (year - g_yearBase)] = y;
}

//+------------------------------------------------------------------+
//| Gap scan of one cash session                                     |
//+------------------------------------------------------------------+
void RecordGap(const string sym, const datetime date, const datetime startSrv, const int minutes, const long delta)
{
   if(minutes >= 5)   g_yG5++;
   if(minutes >= 30)  g_yG30++;
   if(minutes >= 120) g_yG120++;
   if(minutes > g_yLongest)
      g_yLongest = minutes;
   if(minutes >= InpGapMinMinutes)
   {
      const int nyStart = (int)(((long)startSrv - delta - (long)date) / 60);
      const int nyEnd   = nyStart + minutes - 1;
      WriteLine(3, sym + ",GAP," + FormatDate(date) + "," + HmText(nyStart) + "," + HmText(nyEnd) + "," +
                   FormatDT(startSrv) + "," + IntegerToString(minutes));
      g_gapRows++;
   }
}

void AddSize(const int item, const double a, const bool isZero)
{
   if(g_yAbsN[item] < MAX_DAYS)
   {
      g_yAbs[item * MAX_DAYS + g_yAbsN[item]] = a;
      g_yAbsN[item]++;
      g_ySq[item]  += a * a;
      g_ySum[item] += a;
      if(isZero) g_yZero[item]++;
   }
   if(g_aAbsN[item] < MAX_ALL)
   {
      g_aAbs[item * MAX_ALL + g_aAbsN[item]] = a;
      g_aAbsN[item]++;
      g_aSq[item]  += a * a;
      g_aSum[item] += a;
      if(isZero) g_aZero[item]++;
   }
}

//+------------------------------------------------------------------+
//| Measurements of one usable day (6F, 6G, 6H, 6I). Signed moves are|
//| turned into absolute values at once and never stored.            |
//+------------------------------------------------------------------+
void MeasureUsableDay(const string sym, const int s, const int d, const int gi, const MqlRates &rates[], const int n)
{
   int bi[N_BND];
   double opn[N_BND];
   for(int b = 0; b < N_BND; b++)
   {
      bi[b]  = g_dBidx[d * N_BND + b];
      opn[b] = rates[bi[b]].open;
   }
   const int prevIdx = g_dPrev[d];
   const double prevClose = (prevIdx >= 0) ? g_sClose[prevIdx] : 0.0;
   const datetime t16 = g_dTb[d * N_BND + 4];

   //--- 6F: unsigned jump at 16:00, bars after the close, volume of the 16:00 bar
   const int i15 = bi[4] - 1;
   if(i15 >= 0 && rates[i15].time == t16 - 60 && rates[i15].close > 0.0 && g_yJumpN < MAX_DAYS)
   {
      g_yJump[g_yJumpN] = MathAbs(opn[4] - rates[i15].close) / rates[i15].close * 10000.0;
      g_yJumpN++;
   }
   if(g_dB1[d] >= 0 && g_yB1N < MAX_DAYS) { g_yB1[g_yB1N] = (double)g_dB1[d]; g_yB1N++; }
   if(g_dB2[d] >= 0 && g_yB2N < MAX_DAYS) { g_yB2[g_yB2N] = (double)g_dB2[d]; g_yB2N++; }
   if(g_dB3[d] >= 0 && g_yB3N < MAX_DAYS) { g_yB3[g_yB3N] = (double)g_dB3[d]; g_yB3N++; }
   if(g_yVol16N < MAX_DAYS)
   {
      g_yVol16[g_yVol16N] = (double)rates[bi[4]].tick_volume;
      g_yVol16N++;
   }
   const int j0 = LowerBound(rates, n, t16 - 600);
   for(int j = j0; j < bi[4]; j++)
   {
      if(g_yPoolN < MAX_DAYS * 10)
      {
         g_yPool[g_yPoolN] = (double)rates[j].tick_volume;
         g_yPoolN++;
      }
   }

   //--- 6G: spread at each boundary, points and basis points
   double sp[N_BND];
   double bp[N_BND];
   for(int b = 0; b < N_BND; b++)
   {
      sp[b] = (double)rates[bi[b]].spread;
      bp[b] = (opn[b] > 0.0) ? sp[b] * g_curPoint / opn[b] * 10000.0 : 0.0;
      g_ySpUsed[b]++;
      if(rates[bi[b]].spread == 0)
         g_ySpZero[b]++;
      else if(g_ySpN[b] < MAX_DAYS)
      {
         g_ySpPts[b * MAX_DAYS + g_ySpN[b]] = sp[b];
         g_ySpBp[b * MAX_DAYS + g_ySpN[b]]  = bp[b];
         g_ySpN[b]++;
      }
   }

   //--- 6H and 6I per window
   for(int w = 0; w < N_WIN; w++)
   {
      if(sp[w] > 0.0 && sp[4] > 0.0)
      {
         const double cost = 0.5 * bp[w] + 0.5 * bp[4];
         if(g_yCostN[w] < MAX_DAYS)
         {
            g_yCost[w * MAX_DAYS + g_yCostN[w]] = cost;
            g_yCostN[w]++;
         }
         if(g_aCostN[w] < MAX_ALL)
         {
            g_aCost[w * MAX_ALL + g_aCostN[w]] = cost;
            g_aCostN[w]++;
         }
      }

      // follow size, absolute at once
      if(opn[w] > 0.0)
      {
         const double a = MathAbs((opn[4] - opn[w]) / opn[w] * 10000.0);
         AddSize(w, a, false);
      }
      // setup size, absolute at once
      if(prevClose > 0.0)
      {
         const bool isZero = (MathAbs(opn[w] - prevClose) < 0.5 * g_curPoint);
         const double a = MathAbs((opn[w] - prevClose) / prevClose * 10000.0);
         AddSize(4 + w, a, isZero);
      }
   }
}

//+------------------------------------------------------------------+
//| Per-day CSV rows and the hand-check                              |
//+------------------------------------------------------------------+
string DayTypeText(const int code, const int dayIdx)
{
   if(code == ST_NOBARS)   return "NO_BARS";
   if(code == ST_PARTIAL)  return "PARTIAL";
   if(code == ST_UNMAPPED) return "UNMAPPED";
   return "FULL";
}

void WriteDayRows(const string sym, YearRes &y, const int base, const MqlRates &rates[], const int n)
{
   const datetime handDate = DayStart(InpHandCheckDate);
   for(int d = 0; d < g_nd; d++)
   {
      const int gi = base + d;
      const int code = g_sCode[gi];
      const bool mapped = (g_dConv[d] != CONV_NONE);
      const bool early = (code == ST_EARLY);
      const bool noSess = (code == ST_NOBARS || code == ST_UNMAPPED);
      const datetime date = g_dDate[d];

      string line = sym + "," + FormatDate(date) + "," + DOW_NAME[DayOfWeekOf(date)] + "," + GRP_NAME[g_dGrp[d]] + "," +
                    CONV_NAME[g_dConv[d]] + "," + DayTypeText(code, d) + "," +
                    (mapped ? IntegerToString(g_dSess[d]) : "NA") + "," + (mapped && !noSess ? IntegerToString(g_dFinal[d]) : (mapped ? "0" : "NA")) + "," +
                    (g_dLast17[d] >= 0 ? HmText(g_dLast17[d]) : "NA") + "," +
                    (g_dR[d] >= 0.0 ? DoubleToString(g_dR[d], 4) : "NA") + "," + YN(early) + "," +
                    (g_dPrev[d] >= 0 ? FormatDate(g_sDate[g_dPrev[d]]) : "NA") + "," + YN(g_dReason[d] == RS_USABLE) + "," +
                    (g_dReason[d] == RS_USABLE ? "" : REASON_TEXT[g_dReason[d]]) + "," +
                    (g_dB1[d] >= 0 ? IntegerToString(g_dB1[d]) : "NA") + "," +
                    (g_dB2[d] >= 0 ? IntegerToString(g_dB2[d]) : "NA") + "," +
                    (g_dB3[d] >= 0 ? IntegerToString(g_dB3[d]) : "NA");
      WriteLine(2, line);
      y.dayRows++;

      if(g_isHandSym && date == handDate)
      {
         g_hcFound = true;
         ArrayResize(g_hcLines, 0);
         string l0 = "Date " + FormatDate(date) + " (" + DOW_NAME[DayOfWeekOf(date)] + "), group " + GRP_NAME[g_dGrp[d]] +
                     ", convention used " + CONV_NAME[g_dConv[d]];
         int sz = ArraySize(g_hcLines);
         ArrayResize(g_hcLines, sz + 1);
         g_hcLines[sz] = l0;
         if(mapped && code != ST_NOBARS)
         {
            for(int b = 0; b < N_BND; b++)
            {
               const datetime tb = g_dTb[d * N_BND + b];
               const int bj = g_dBidx[d * N_BND + b];
               string lb = "   " + BND_LABEL[b] + " NY -> server " + FormatDT(tb) + ", bar found: ";
               if(bj >= 0)
               {
                  const double sp = (double)rates[bj].spread;
                  const double bp = (rates[bj].open > 0.0) ? sp * g_curPoint / rates[bj].open * 10000.0 : 0.0;
                  lb += "open time " + FormatDT(rates[bj].time) + ", spread " + DoubleToString(sp, 0) + " points = " +
                        DoubleToString(bp, 3) + " bp";
               }
               else
                  lb += "MISSING";
               sz = ArraySize(g_hcLines);
               ArrayResize(g_hcLines, sz + 1);
               g_hcLines[sz] = lb;
            }
         }
         else
         {
            sz = ArraySize(g_hcLines);
            ArrayResize(g_hcLines, sz + 1);
            g_hcLines[sz] = "   no session measurements for this day (" + DayTypeText(code, d) + ")";
         }
         string l1 = "   day type " + DayTypeText(code, d) + (early ? " + EARLY_CLOSE_SUSPECT" : "") + ", previous date used " +
                     (g_dPrev[d] >= 0 ? FormatDate(g_sDate[g_dPrev[d]]) : "none") + ", usable " + YN(g_dReason[d] == RS_USABLE) +
                     (g_dReason[d] == RS_USABLE ? "" : " (" + REASON_TEXT[g_dReason[d]] + ")");
         sz = ArraySize(g_hcLines);
         ArrayResize(g_hcLines, sz + 1);
         g_hcLines[sz] = l1;
      }
   }
}

void WriteSizeRow(const string sym, const string yearText, const int item, const double &arr[], const int off,
                  const int cnt, const double sq, const double sum, const int zeros)
{
   double med = 0.0, p90 = 0.0;
   SliceStats(arr, off, cnt, 0.9, med, p90);
   const bool has = (cnt > 0);
   const double rms = has ? MathSqrt(sq / (double)cnt) : 0.0;
   const bool isFollow = (item < N_WIN);
   const string name = isFollow ? WIN_NAME[item] : SETUP_ITEM[item - N_WIN];
   WriteLine(8, sym + "," + yearText + "," + name + "," + IntegerToString(cnt) + "," + NumNa(has, rms, 3) + "," +
                NumNa(has, has ? sum / (double)cnt : 0.0, 3) + "," + NumNa(has, med, 3) + "," + NumNa(has, p90, 3) + "," +
                (isFollow ? "NA" : IntegerToString(zeros)) + "," +
                (isFollow && has ? DoubleToString(InpZBar * rms / MathSqrt((double)cnt), 3) : "NA"));
   g_expSizes++;
}

//+------------------------------------------------------------------+
//| Year rows for 6F, 6G, 6H, 6I                                     |
//+------------------------------------------------------------------+
void FinishMeasurements(const string sym, const int s, const int year, YearRes &y)
{
   double med = 0.0, p = 0.0;

   //--- 6F close behaviour
   double jm = 0.0, j95 = 0.0, b1 = 0.0, b2 = 0.0, b3 = 0.0, dummy = 0.0, v16 = 0.0, vpool = 0.0;
   SliceStats(g_yJump, 0, g_yJumpN, 0.95, jm, j95);
   SliceStats(g_yB1, 0, g_yB1N, 0.5, b1, dummy);
   SliceStats(g_yB2, 0, g_yB2N, 0.5, b2, dummy);
   SliceStats(g_yB3, 0, g_yB3N, 0.5, b3, dummy);
   SliceStats(g_yVol16, 0, g_yVol16N, 0.5, v16, dummy);
   SliceStats(g_yPool, 0, g_yPoolN, 0.5, vpool, dummy);
   // Divide only when the pooled volume is positive (arguments are evaluated before NumNa checks its flag)
   const bool volOk = (g_yVol16N > 0 && g_yPoolN > 0 && vpool > 0.0);
   const double volRatio = volOk ? v16 / vpool : 0.0;
   WriteLine(5, sym + "," + IntegerToString(year) + "," + NumNa(g_yJumpN > 0, jm, 3) + "," + NumNa(g_yJumpN > 0, j95, 3) + "," +
                NumNa(g_yB1N > 0, b1, 1) + "," + NumNa(g_yB2N > 0, b2, 1) + "," + NumNa(g_yB3N > 0, b3, 1) + "," +
                NumNa(volOk, volRatio, 3));
   g_expClose++;

   //--- 6G spread
   long zeroAll = 0, usedAll = 0;
   for(int b = 0; b < N_BND; b++)
   {
      double mp = 0.0, pp = 0.0, mb = 0.0, pb = 0.0;
      SliceStats(g_ySpPts, b * MAX_DAYS, g_ySpN[b], 0.9, mp, pp);
      SliceStats(g_ySpBp,  b * MAX_DAYS, g_ySpN[b], 0.9, mb, pb);
      const bool has = (g_ySpN[b] > 0);
      WriteLine(6, sym + "," + IntegerToString(year) + "," + BND_LABEL[b] + "," + IntegerToString(g_ySpUsed[b]) + "," +
                   IntegerToString(g_ySpZero[b]) + "," + NumNa(has, mp, 1) + "," + NumNa(has, pp, 1) + "," +
                   NumNa(has, mb, 4) + "," + NumNa(has, pb, 4));
      g_expSpread++;
      zeroAll += g_ySpZero[b];
      usedAll += g_ySpUsed[b];
   }
   y.zeroSpPct = (usedAll > 0) ? 100.0 * (double)zeroAll / (double)usedAll : 0.0;

   //--- 6H cost
   for(int w = 0; w < N_WIN; w++)
   {
      SliceStats(g_yCost, w * MAX_DAYS, g_yCostN[w], 0.9, med, p);
      const bool has = (g_yCostN[w] > 0);
      WriteLine(7, sym + "," + IntegerToString(year) + "," + WIN_NAME[w] + "," + IntegerToString(g_yCostN[w]) + "," +
                   NumNa(has, med, 4) + "," + NumNa(has, p, 4) + "," + NumNa(has, 1.5 * med, 4));
      g_expCost++;
      y.costMed[w] = has ? med : 0.0;
      y.costN[w] = g_yCostN[w];
   }

   //--- 6I sizes (absolute values only)
   for(int k = 0; k < N_ITEM; k++)
   {
      WriteSizeRow(sym, IntegerToString(year), k, g_yAbs, k * MAX_DAYS, g_yAbsN[k], g_ySq[k], g_ySum[k], g_yZero[k]);
      if(k < N_WIN)
         y.rms[k] = (g_yAbsN[k] > 0) ? MathSqrt(g_ySq[k] / (double)g_yAbsN[k]) : 0.0;
   }
}

//+------------------------------------------------------------------+
//| Pass 2: classify the days of the year, then usability, then      |
//| measurements. Rates are the year's sorted bars.                  |
//+------------------------------------------------------------------+
void ProcessYear(const string sym, const int s, const int year, const MqlRates &rates[], const int n,
                 const datetime spanStart, const datetime lastDate)
{
   const int yo = year - g_yearBase;
   YearRes y = ZeroYear();
   y.has = true;
   y.year = year;
   y.bars = n;

   //--- 1. Day list of the year (Monday-Friday dates inside the span)
   g_nd = 0;
   for(int g = 0; g < N_GRP; g++)
      g_grpWd[g] = 0;
   for(datetime d = spanStart; d <= lastDate; d += 86400)
   {
      if(!IsWeekdayDate(d) || g_nd >= MAX_DAYS)
         continue;
      if(d + 86399 > g_rangeEnd)
         continue;
      g_dDate[g_nd] = d;
      g_dGrp[g_nd]  = GroupOfDate(d);
      g_grpWd[g_dGrp[g_nd]]++;
      g_nd++;
   }
   y.weekdays = g_nd;

   //--- 2. Pass 1 and the verdicts
   Pass1(rates, n, spanStart);
   y.bad = g_yBad;
   y.jumps = g_yJumps;
   g_yr[s * MAX_YEARS + yo] = y;
   ComputeVerdicts(sym, year);
   y = g_yr[s * MAX_YEARS + yo];

   //--- 3. Pass 2a: day types, gaps, volumes
   g_ySessBars = 0;
   g_yFinalBars = 0;
   g_yFlat = 0;
   g_yCovDays = 0;
   g_yG5 = 0; g_yG30 = 0; g_yG120 = 0; g_yLongest = 0;

   const int base = g_sN;                      // symbol-wide index of the first day of this year
   ArrayResize(g_sDate,  g_sN + g_nd, 1024);
   ArrayResize(g_sCode,  g_sN + g_nd, 1024);
   ArrayResize(g_sClose, g_sN + g_nd, 1024);

   for(int d = 0; d < g_nd; d++)
   {
      const datetime date = g_dDate[d];
      const int verdict = g_verd[g_dGrp[d]];
      g_dConv[d] = verdict;
      g_dSess[d] = 0;
      g_dFinal[d] = 0;
      g_dR[d] = -1.0;
      g_dLast17[d] = -1;
      g_dB1[d] = -1; g_dB2[d] = -1; g_dB3[d] = -1;
      g_dDelta[d] = 0;
      g_dPrev[d] = -1;
      g_dReason[d] = RS_USABLE;
      for(int b = 0; b < N_BND; b++)
      {
         g_dBidx[d * N_BND + b] = -1;
         g_dTb[d * N_BND + b] = 0;
      }
      g_sDate[base + d]  = date;
      g_sClose[base + d] = 0.0;

      if(verdict == CONV_NONE)
      {
         // No trusted mapping: no session measurements. NO_BARS only if the whole server date is empty.
         const int a = LowerBound(rates, n, date);
         const int bEnd = LowerBound(rates, n, date + 86400);
         g_dCode[d] = (bEnd - a > 0) ? ST_UNMAPPED : ST_NOBARS;
         g_sCode[base + d] = g_dCode[d];
         continue;
      }

      const int conv = verdict;
      const long delta = DeltaSeconds(date, conv);
      g_dDelta[d] = delta;
      const datetime tS  = NyToServer(date, NY_OPEN, conv);
      const datetime tE  = NyToServer(date, NY_16, conv);
      const datetime t10 = NyToServer(date, NY_10, conv);
      const datetime t12 = NyToServer(date, NY_12, conv);
      const datetime t14 = NyToServer(date, NY_14, conv);
      const datetime t17 = NyToServer(date, NY_17, conv);
      const datetime t18 = NyToServer(date, NY_18, conv);
      const datetime t19 = NyToServer(date, NY_19, conv);

      const int iLo = LowerBound(rates, n, tS);
      const int iHi = LowerBound(rates, n, tE);
      g_dSess[d] = iHi - iLo;

      if(g_dSess[d] <= 0)
      {
         g_dCode[d] = ST_NOBARS;
         g_sCode[base + d] = ST_NOBARS;
         continue;
      }

      //--- boundary bars
      bool allPresent = true;
      for(int b = 0; b < N_BND; b++)
      {
         const datetime tb = NyToServer(date, BND_MIN[b], conv);
         g_dTb[d * N_BND + b] = tb;
         const int j = LowerBound(rates, n, tb);
         if(j < n && rates[j].time == tb)
            g_dBidx[d * N_BND + b] = j;
         else
            allPresent = false;
      }
      g_dCode[d] = allPresent ? ST_FULL : ST_PARTIAL;

      //--- one scan of the cash session: gaps, flat bars, volumes
      const int iF = LowerBound(rates, n, t14);
      g_dFinal[d] = iHi - iF;
      g_yCovDays++;
      g_ySessBars  += g_dSess[d];
      g_yFinalBars += g_dFinal[d];

      double v1012 = 0.0, v1416 = 0.0;
      datetime prevT = tS - 60;
      for(int i = iLo; i < iHi; i++)
      {
         const datetime t = rates[i].time;
         const int miss = (int)(((long)t - (long)prevT) / 60) - 1;
         if(miss >= 1)
            RecordGap(sym, date, prevT + 60, miss, delta);
         prevT = t;
         if(rates[i].high == rates[i].low)
            g_yFlat++;
         if(t >= t10 && t < t12)
            v1012 += (double)rates[i].tick_volume;
         if(t >= t14)
            v1416 += (double)rates[i].tick_volume;
      }
      const int tailMiss = (int)(((long)tE - (long)prevT) / 60) - 1;
      if(tailMiss >= 1)
         RecordGap(sym, date, prevT + 60, tailMiss, delta);

      if(g_dCode[d] == ST_FULL)
      {
         if(v1012 > 0.0)
            g_dR[d] = v1416 / v1012;
         const int jl = LowerBound(rates, n, t17) - 1;
         if(jl >= 0 && rates[jl].time >= date)
            g_dLast17[d] = (int)(((long)rates[jl].time - delta - (long)date) / 60);
      }

      //--- bars after the close, only where the window ends inside the loaded year
      const datetime t16 = tE;
      if(t17 <= g_yearEndSec + 1)
         g_dB1[d] = LowerBound(rates, n, t17) - LowerBound(rates, n, t16);
      if(t18 <= g_yearEndSec + 1)
         g_dB2[d] = LowerBound(rates, n, t18) - LowerBound(rates, n, t17);
      if(t19 <= g_yearEndSec + 1)
         g_dB3[d] = LowerBound(rates, n, t19) - LowerBound(rates, n, t18);

      g_sCode[base + d] = g_dCode[d];
   }
   g_sN += g_nd;

   //--- 4. Early-close suspects (needs the median r of the year's FULL days)
   double rv[];
   int nr = 0;
   ArrayResize(rv, MathMax(g_nd, 1));
   for(int d = 0; d < g_nd; d++)
   {
      if(g_dCode[d] == ST_FULL && g_dR[d] >= 0.0)
      {
         rv[nr] = g_dR[d];
         nr++;
      }
   }
   double rMed = 0.0, rDummy = 0.0;
   SliceStats(rv, 0, nr, 0.5, rMed, rDummy);
   ArrayFree(rv);
   if(nr > 0 && rMed > 0.0)
   {
      for(int d = 0; d < g_nd; d++)
      {
         if(g_dCode[d] == ST_FULL && g_dR[d] >= 0.0 && g_dR[d] < InpEarlyRatio * rMed)
         {
            g_dCode[d] = ST_EARLY;
            g_sCode[base + d] = ST_EARLY;
         }
      }
   }

   //--- 5. Reset measurement arrays
   g_yJumpN = 0; g_yVol16N = 0; g_yPoolN = 0; g_yB1N = 0; g_yB2N = 0; g_yB3N = 0;
   for(int b = 0; b < N_BND; b++) { g_ySpN[b] = 0; g_ySpZero[b] = 0; g_ySpUsed[b] = 0; }
   for(int w = 0; w < N_WIN; w++) g_yCostN[w] = 0;
   for(int k = 0; k < N_ITEM; k++) { g_yAbsN[k] = 0; g_ySq[k] = 0.0; g_ySum[k] = 0.0; g_yZero[k] = 0; }

   //--- 6. Usability, then the measurements of the usable days
   int cnt[N_REASON];
   for(int r = 0; r < N_REASON; r++)
      cnt[r] = 0;
   for(int d = 0; d < g_nd; d++)
   {
      const int gi = base + d;
      const int code = g_sCode[gi];
      int reason = RS_USABLE;
      int prev = -1;
      if(code == ST_NOBARS)        reason = RS_NOBARS;
      else if(code == ST_UNMAPPED) reason = RS_TIMEMAP;
      else if(code == ST_PARTIAL)  reason = RS_PARTIAL;
      else if(code == ST_EARLY)    reason = RS_EARLY;
      else
      {
         int j = gi - 1;
         int holes = 0;
         bool tooMany = false;
         while(j >= 0 && g_sCode[j] == ST_NOBARS)
         {
            holes++;
            if(holes > 3)
            {
               tooMany = true;
               break;
            }
            j--;
         }
         if(tooMany)                       reason = RS_HOLE;
         else if(j < 0)                    reason = RS_FIRST;
         else if(g_sCode[j] == ST_FULL)    { reason = RS_USABLE; prev = j; }
         else if(g_sCode[j] == ST_EARLY)   reason = RS_DAYAFTER;
         else                              reason = RS_PREVPART;   // PARTIAL, or UNMAPPED (no trusted close)
      }
      g_dReason[d] = reason;
      g_dPrev[d] = prev;
      cnt[reason]++;
      if(reason == RS_USABLE)
      {
         if(g_curFirstUsable == 0)
            g_curFirstUsable = g_dDate[d];
         g_curLastUsable = g_dDate[d];
      }

      if(code == ST_FULL || code == ST_EARLY)
      {
         // the 16:00 bar open is the close of that session
         const int i16 = g_dBidx[d * N_BND + 4];
         if(i16 >= 0)
            g_sClose[gi] = rates[i16].open;
      }

      if(reason == RS_USABLE)
         MeasureUsableDay(sym, s, d, gi, rates, n);
   }

   //--- 7. Counts, coverage, per-day CSV rows
   int nNo = 0, nPart = 0, nFull = 0, nUnm = 0, nEarly = 0;
   for(int d = 0; d < g_nd; d++)
   {
      const int c = g_sCode[base + d];
      if(c == ST_NOBARS) nNo++;
      else if(c == ST_PARTIAL) nPart++;
      else if(c == ST_UNMAPPED) nUnm++;
      else
      {
         nFull++;
         if(c == ST_EARLY) nEarly++;
      }
   }
   y.noBars = nNo; y.partial = nPart; y.full = nFull; y.unmapped = nUnm; y.early = nEarly;
   y.usable = cnt[RS_USABLE];
   y.exTime = cnt[RS_TIMEMAP];
   y.exEarly = cnt[RS_EARLY];
   y.exAfter = cnt[RS_DAYAFTER];
   y.exHole = cnt[RS_HOLE];
   y.exPrev = cnt[RS_PREVPART];
   y.exFirst = cnt[RS_FIRST];
   y.usablePct = Round1(PctOf(y.usable, y.weekdays));
   y.flag = (y.usablePct < InpUsableFlagPct) ? "LOW" : "";
   y.covSess  = Round1(PctOf(g_ySessBars, (long)SESS_MINUTES * g_yCovDays));
   y.covFinal = Round1(PctOf(g_yFinalBars, (long)FINAL_MINUTES * g_yCovDays));
   y.g5 = g_yG5; y.g30 = g_yG30; y.g120 = g_yG120; y.longestGap = g_yLongest;
   y.flatPct = (g_ySessBars > 0) ? Round1(PctOf(g_yFlat, g_ySessBars)) : 0.0;

   WriteDayRows(sym, y, base, rates, n);
   FinishMeasurements(sym, s, year, y);
   g_yr[s * MAX_YEARS + yo] = y;

   //--- 8. Year row
   WriteLine(1, sym + "," + IntegerToString(year) + "," + IntegerToString(y.weekdays) + "," + IntegerToString(y.noBars) + "," +
                IntegerToString(y.partial) + "," + IntegerToString(y.full) + "," + IntegerToString(y.unmapped) + "," +
                IntegerToString(y.early) + "," + DoubleToString(y.covSess, 1) + "," + DoubleToString(y.covFinal, 1) + "," +
                IntegerToString(y.g5) + "," + IntegerToString(y.g30) + "," + IntegerToString(y.g120) + "," +
                IntegerToString(y.longestGap) + "," + DoubleToString(y.flatPct, 1) + "," + IntegerToString((int)y.bad) + "," +
                IntegerToString((int)y.jumps) + "," + IntegerToString(y.usable) + "," + DoubleToString(y.usablePct, 1) + "," +
                IntegerToString(y.exTime) + "," + IntegerToString(y.exEarly) + "," + IntegerToString(y.exAfter) + "," +
                IntegerToString(y.exHole) + "," + IntegerToString(y.exPrev) + "," + IntegerToString(y.exFirst) + "," + y.flag);
   g_expYear++;
}

// ALL-years rows of one finished symbol (6H and 6I)
void WriteAllRows(const string sym, const int s)
{
   for(int w = 0; w < N_WIN; w++)
   {
      double med = 0.0, p = 0.0;
      SliceStats(g_aCost, w * MAX_ALL, g_aCostN[w], 0.9, med, p);
      const bool has = (g_aCostN[w] > 0);
      WriteLine(7, sym + ",ALL," + WIN_NAME[w] + "," + IntegerToString(g_aCostN[w]) + "," + NumNa(has, med, 4) + "," +
                   NumNa(has, p, 4) + "," + NumNa(has, 1.5 * med, 4));
      g_expCost++;
      g_allCostMed[s * N_WIN + w] = has ? med : 0.0;
   }
   for(int k = 0; k < N_ITEM; k++)
   {
      WriteSizeRow(sym, "ALL", k, g_aAbs, k * MAX_ALL, g_aAbsN[k], g_aSq[k], g_aSum[k], g_aZero[k]);
      g_allRms[s * N_ITEM + k] = (g_aAbsN[k] > 0) ? MathSqrt(g_aSq[k] / (double)g_aAbsN[k]) : 0.0;
      g_allN[s * N_ITEM + k] = g_aAbsN[k];
   }
}

//+------------------------------------------------------------------+
//| ProcessSymbol                                                    |
//+------------------------------------------------------------------+
void ResetSymbolState()
{
   g_sN = 0;
   g_minSpacing = 0;
   g_prevBarTime = 0;
   g_firstDay = 0;
   g_haveFirst = false;
   g_passOos = false;
   g_passTimedOut = false;
   g_passIssues = "";
   g_jumpListN = 0;
   g_gapRows = 0;
   g_curFirstUsable = 0;
   g_curLastUsable = 0;
   for(int w = 0; w < N_WIN; w++) g_aCostN[w] = 0;
   for(int k = 0; k < N_ITEM; k++) { g_aAbsN[k] = 0; g_aSq[k] = 0.0; g_aSum[k] = 0.0; g_aZero[k] = 0; }
}

// Totals, NO_BARS runs and the ALL rows of a finished symbol
void FinalizeSymbol(const int s, const string sym, SymRow &row)
{
   for(int yo = 0; yo < g_nYears; yo++)
   {
      const YearRes y = g_yr[s * MAX_YEARS + yo];
      if(!y.has)
         continue;
      row.years++;
      row.weekdays += y.weekdays;
      row.usable   += y.usable;
      row.earlyTotal += y.early;
   }
   row.firstUsable = g_curFirstUsable;
   row.lastUsable  = g_curLastUsable;

   //--- runs of consecutive NO_BARS weekdays
   long best = 0;
   datetime bestS = 0, bestE = 0;
   int i = 0;
   int runsListed = 0;
   bool longestListed = false;
   while(i < g_sN)
   {
      if(g_sCode[i] != ST_NOBARS)
      {
         i++;
         continue;
      }
      int j = i;
      while(j + 1 < g_sN && g_sCode[j + 1] == ST_NOBARS)
         j++;
      const long len = j - i + 1;
      if(len > best)
      {
         best = len;
         bestS = g_sDate[i];
         bestE = g_sDate[j];
      }
      if(len >= 2)
      {
         WriteLine(3, sym + ",NO_BARS_RUN," + FormatDate(g_sDate[i]) + ",NA," + FormatDate(g_sDate[j]) + ",NA," + IntegerToString((int)len));
         g_runRows++;
         runsListed++;
      }
      i = j + 1;
   }
   if(best == 1)
   {
      WriteLine(3, sym + ",NO_BARS_RUN," + FormatDate(bestS) + ",NA," + FormatDate(bestE) + ",NA,1");
      g_runRows++;
   }
   row.runLen = best;
   row.runStart = bestS;
   row.runEnd = bestE;
   g_gapRowsTotal += g_gapRows;

   WriteAllRows(sym, s);

   //--- jump dates
   if(g_jumpListN > 0)
   {
      string dl = "";
      for(int k = 0; k < g_jumpListN; k++)
         dl += FormatDT(g_jumpDates[k]) + "; ";
      Print("   M1 open jumps above 2% (first ", g_jumpListN, "): ", dl);
   }
}

void ProcessSymbol(const int s, const string sym, SymRow &row)
{
   InitRow(row, sym);
   g_curSym = s;
   g_isHandSym = (sym == "US500.cash");

   //--- 1. Find / select the symbol
   ResetLastError();
   if(!SymbolSelect(sym, true))
   {
      row.status = "NOT_FOUND";
      AddRowIssue(row, "symbol not found or could not be selected (error " + IntegerToString(GetLastError()) + "); check the exact name");
      Print("NOT_FOUND: ", sym);
      return;
   }
   row.digits = (int)SymbolInfoInteger(sym, SYMBOL_DIGITS);
   row.point  = SymbolInfoDouble(sym, SYMBOL_POINT);
   g_curPoint = row.point;
   if(row.point <= 0.0)
   {
      row.status = "LOAD_FAILED";
      AddRowIssue(row, "SYMBOL_POINT is not positive");
      return;
   }

   //--- 2. Local first date, read BEFORE any copy
   row.firstLocal = (datetime)SeriesInfoInteger(sym, PERIOD_M1, SERIES_FIRSTDATE);

   //--- 3. Force synchronisation
   if(!ForceSync(sym))
   {
      row.status = "LOAD_FAILED";
      AddRowIssue(row, "M1 series did not synchronise within " + IntegerToString(InpLoadTimeoutSec) + " s");
      Print("LOAD_FAILED: ", sym, " (sync timeout)");
      return;
   }

   //--- 4. Server first date; NO_M1 if only coarser data exist; NO_IS_DATA if after the clamp
   row.firstServer = (datetime)SeriesInfoInteger(sym, PERIOD_M1, SERIES_SERVER_FIRSTDATE);
   if(row.firstServer <= 0)
   {
      const ENUM_TIMEFRAMES tfs[4] = {PERIOD_M5, PERIOD_M15, PERIOD_H1, PERIOD_D1};
      string coarse = "";
      for(int i = 0; i < 4; i++)
      {
         if((datetime)SeriesInfoInteger(sym, tfs[i], SERIES_SERVER_FIRSTDATE) > 0)
         {
            coarse = EnumToString(tfs[i]);
            break;
         }
      }
      row.status = "NO_M1";
      AddRowIssue(row, (StringLen(coarse) > 0) ? "no M1 data; only coarser data exist (first found on " + coarse + "); other measurements skipped"
                                               : "no M1 data and no coarser data found; other measurements skipped");
      Print("NO_M1: ", sym);
      return;
   }
   if(row.firstServer > g_rangeEnd)
   {
      row.status = "NO_IS_DATA";
      AddRowIssue(row, "first server bar " + FormatDT(row.firstServer) + " is after the 2024.12.31 clamp; no bar read");
      Print("NO_IS_DATA: ", sym, " first server bar ", FormatDT(row.firstServer));
      return;
   }

   //--- 5. Bars before InpRangeStart: counted, not processed (the copy ends before the range start)
   if(row.firstServer < g_rangeStartDate)
   {
      datetime pre[];
      ArraySetAsSeries(pre, false);
      const int c = CopyTime(sym, PERIOD_M1, row.firstServer, g_rangeStartDate - 1, pre);
      row.preBars = (c > 0) ? c : 0;
      ArrayFree(pre);
      AddRowIssue(row, "FIRST_BAR_BEFORE_RULES (first bar " + FormatDT(row.firstServer) + " is before the range start " +
                       FormatDT(g_rangeStartDate) + "; " + IntegerToString((int)row.preBars) + " earlier M1 bars counted, not processed)");
   }

   ResetSymbolState();
   const int lastYear = YearOfTime(g_rangeEnd);
   const datetime firstWanted = (row.firstServer > g_rangeStartDate) ? row.firstServer : g_rangeStartDate;
   int firstYear = YearOfTime(firstWanted);
   if(firstYear < g_yearBase) firstYear = g_yearBase;

   //--- 6. Year by year
   for(int yr = firstYear; yr <= lastYear; yr++)
   {
      if(IsStopped())
      {
         g_stopped = true;
         break;
      }
      const datetime yearStart = MakeDate(yr, 1, 1);
      datetime from = yearStart;
      if(from < g_rangeStartDate) from = g_rangeStartDate;
      datetime to = MakeDate(yr + 1, 1, 1) - 1;
      if(to > g_rangeEnd) to = g_rangeEnd;
      if(row.firstServer > 0 && to < row.firstServer)
         continue;

      const ulong chunkStart = GetTickCount64();
      MqlRates rates[];
      bool timedOut = false;
      const int n = LoadChunk(sym, from, to, rates, timedOut);
      if(timedOut)
      {
         g_passTimedOut = true;
         AddPassIssue(IntegerToString(yr) + " copy timed out after " + IntegerToString(InpLoadTimeoutSec) + " s (PARTIAL data)");
      }

      if(n > 0)
      {
         const datetime lastTime = rates[n - 1].time;
         if(lastTime > row.maxRead)
            row.maxRead = lastTime;
         if(lastTime > OOS_LAST_ALLOWED)
         {
            Print("FATAL: ", sym, " ", yr, " returned a bar after the OOS limit (", FormatDT(lastTime), "). Aborting the symbol.");
            g_passOos = true;
            AddPassIssue("FATAL: a bar after the OOS limit was returned (" + FormatDT(lastTime) + "); data discarded");
            ArrayFree(rates);
            break;
         }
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
            AddPassIssue(IntegerToString(yr) + ": recount differs from the copy count or times not ascending");
         }
         if(!g_haveFirst)
         {
            g_haveFirst = true;
            row.firstCopy = rates[0].time;
            g_firstDay = DayStart(rates[0].time);
         }
         row.lastIn = lastTime;
         row.bars += n;
         row.yearBarsSum += n;
      }

      if(!g_haveFirst)
      {
         ArrayFree(rates);
         continue;                            // before the first bar: no weekdays are counted
      }

      const datetime spanStart = (yr == YearOfTime(g_firstDay)) ? g_firstDay : yearStart;
      g_yearEndSec = to;
      ProcessYear(sym, s, yr, rates, n, spanStart, DayStart(to));
      ArrayFree(rates);
      Print("   ", sym, " ", yr, ": ", n, " M1 bars   weekdays ", g_yr[s * MAX_YEARS + (yr - g_yearBase)].weekdays,
            "  usable ", g_yr[s * MAX_YEARS + (yr - g_yearBase)].usable, "  (", (long)(GetTickCount64() - chunkStart) / 1000, " s)");
   }

   //--- 7. Decide the status
   bool loadFailed = false;
   bool mismatch = false;
   if(StringLen(g_passIssues) > 0)
      AddRowIssue(row, g_passIssues);
   if(g_passOos)
   {
      loadFailed = true;
      row.bars = 0;
      row.firstCopy = 0;
      row.lastIn = 0;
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
            AddRowIssue(row, "HINT: 'Max bars in chart' / 'Max bars in history' is " + IntegerToString(maxBars) +
                             ", close to the " + IntegerToString(row.bars) + " bars returned");
      }
      else if(diffSec >= 3600)
         AddRowIssue(row, "first-bar offset " + DoubleToString(offsetHours, 1) + " h");
      if(!row.recountOk)
         AddRowIssue(row, "recount of the returned bars differs from the copy count");
      const long maxBars2 = (long)TerminalInfoInteger(TERMINAL_MAXBARS);
      if(maxBars2 < row.bars)
         AddRowIssue(row, "TERMINAL_MAXBARS (" + IntegerToString(maxBars2) + ") is below the " + IntegerToString(row.bars) + " bars needed");
   }

   if(loadFailed)      row.status = "LOAD_FAILED";
   else if(mismatch)   row.status = "MISMATCH";
   else                row.status = "OK";

   row.built = (row.bars > 0 && !g_passOos);
   row.minSpacing = g_minSpacing;
   if(row.built)
      FinalizeSymbol(s, sym, row);

   Print(sym, ": ", row.status, "  first server ", FormatDTOrNa(row.firstServer), "  first bar returned ",
         FormatDTOrNa(row.firstCopy), "  M1 bars ", row.bars, "  max time read ", FormatDTOrNa(row.maxRead));
   if(row.built)
   {
      Print("   weekdays ", row.weekdays, ", usable days ", row.usable, " (", DoubleToString(PctOf(row.usable, row.weekdays), 1),
            "%), min bar spacing ", row.minSpacing, " s, early-close suspects ", row.earlyTotal);
      Print("   longest run of consecutive NO_BARS weekdays: ", row.runLen,
            (row.runLen > 0 ? " (" + FormatDate(row.runStart) + " to " + FormatDate(row.runEnd) + ")" : ""),
            "   listed gap rows: ", g_gapRows);
   }
}

//+------------------------------------------------------------------+
//| CSV                                                              |
//+------------------------------------------------------------------+
bool OpenOutputs(const string stamp)
{
   g_fileNames[0] = "idxcheck_summary_"  + stamp + ".csv";
   g_fileNames[1] = "idxcheck_byyear_"   + stamp + ".csv";
   g_fileNames[2] = "idxcheck_days_"     + stamp + ".csv";
   g_fileNames[3] = "idxcheck_gaps_"     + stamp + ".csv";
   g_fileNames[4] = "idxcheck_timemap_"  + stamp + ".csv";
   g_fileNames[5] = "idxcheck_close_"    + stamp + ".csv";
   g_fileNames[6] = "idxcheck_spread_"   + stamp + ".csv";
   g_fileNames[7] = "idxcheck_cost_"     + stamp + ".csv";
   g_fileNames[8] = "idxcheck_sizes_"    + stamp + ".csv";

   g_headers[0] = "symbol,status,digits,point,first_bar_server,first_bar_local,first_bar_copy,last_bar_in_sample,m1_bars,"
                  "min_bar_spacing_s,years,usable_total,usable_pct_total,floor_500,first_usable,last_usable,"
                  "longest_no_bars_run_days,longest_no_bars_start,longest_no_bars_end,issues";
   g_headers[1] = "symbol,year,weekdays,no_bars,partial,full,unmapped,early_close_suspect,cov_session,cov_final2h,gaps_ge5,gaps_ge30,"
                  "gaps_ge120,longest_gap_min,flat_bar_pct,bad_bars,jumps_over_2pct,usable,usable_pct,excl_time_map,excl_early_close,"
                  "excl_day_after,excl_data_hole,excl_prev_partial,excl_first_day,flag";
   g_headers[2] = "symbol,date,dow,group,convention,day_type,session_bars,final2h_bars,last_bar_ny_before_1700,vol_ratio_r,"
                  "early_close_suspect,prev_date_used,usable,excl_reason,bars_1600_1700,bars_1700_1800,bars_1800_1900";
   g_headers[3] = "symbol,kind,date,start_ny,end_ny,start_server,minutes_or_days";
   g_headers[4] = "symbol,year,group,days,top5_server_minutes,top5_mean_range_points,median_range_points,rank_0830_US,rank_0930_US,"
                  "rank_0830_EU,rank_0930_EU,fit_US,fit_EU,convention,low_n";
   g_headers[5] = "symbol,year,jump_abs_bp_median,jump_abs_bp_p95,bars_1600_1700_median,bars_1700_1800_median,bars_1800_1900_median,"
                  "vol_1600_ratio_median";
   g_headers[6] = "symbol,year,boundary_ny,bars_used,zero_spread_bars,median_points,p90_points,median_bp,p90_bp";
   g_headers[7] = "symbol,year,window,days_used,cost_bp_median,cost_bp_p90,cost_bp_1p5x_median";
   g_headers[8] = "symbol,year,item,n,rms_bp,mean_abs_bp,median_abs_bp,p90_abs_bp,zero_count,indicative_mde_bp";

   for(int i = 0; i < N_FILES; i++)
   {
      g_h[i] = INVALID_HANDLE;
      g_rows_[i] = 0;
   }
   for(int i = 0; i < N_FILES; i++)
   {
      g_h[i] = FileOpen(g_fileNames[i], FILE_WRITE | FILE_TXT | FILE_ANSI);
      if(g_h[i] == INVALID_HANDLE)
      {
         Print("ERROR: could not open ", g_fileNames[i], " for writing. Error ", GetLastError());
         CloseOutputs();
         return false;
      }
      FileWriteString(g_h[i], g_headers[i] + "\r\n");
      FileFlush(g_h[i]);
   }
   return true;
}

void FlushAll()
{
   for(int i = 0; i < N_FILES; i++)
      if(g_h[i] != INVALID_HANDLE)
         FileFlush(g_h[i]);
}

void WriteSummaryRow(const SymRow &row)
{
   WriteLine(0, row.symbol + "," + row.status + "," + IntegerToString(row.digits) + "," + DoubleToString(row.point, 8) + "," +
                FormatDTOrNa(row.firstServer) + "," + FormatDTOrNa(row.firstLocal) + "," + FormatDTOrNa(row.firstCopy) + "," +
                FormatDTOrNa(row.lastIn) + "," + IntegerToString((int)row.bars) + "," +
                (row.built ? IntegerToString((int)row.minSpacing) : "NA") + "," + IntegerToString(row.years) + "," +
                IntegerToString((int)row.usable) + "," + (row.built ? DoubleToString(Round1(PctOf(row.usable, row.weekdays)), 1) : "NA") + "," +
                (row.built ? (row.usable >= MIN_USABLE_FLOOR ? "Y" : "N") : "NA") + "," +
                FormatDateOrNa(row.firstUsable) + "," + FormatDateOrNa(row.lastUsable) + "," +
                IntegerToString((int)row.runLen) + "," + (row.runLen > 0 ? FormatDate(row.runStart) : "NA") + "," +
                (row.runLen > 0 ? FormatDate(row.runEnd) : "NA") + "," + CsvSafe(row.issues));
   g_rows_summary_done++;
}

//+------------------------------------------------------------------+
//| Experts-tab tables                                               |
//+------------------------------------------------------------------+
void PrintCoverageGrid()
{
   Print("---------------- CASH-SESSION COVERAGE BY YEAR (09:30-16:00 New York; * = usable flag clear, >= ",
         DoubleToString(InpUsableFlagPct, 1), "% usable weekdays) ----------------");
   for(int s = 0; s < ArraySize(g_rows); s++)
   {
      if(!g_rows[s].built)
      {
         Print(g_rows[s].symbol, " (", g_rows[s].status, ": no per-year data)");
         continue;
      }
      string line = g_rows[s].symbol + " ";
      for(int yo = 0; yo < g_nYears; yo++)
      {
         const YearRes y = g_yr[s * MAX_YEARS + yo];
         if(!y.has)
            continue;
         line += IntegerToString(y.year) + ":" + DoubleToString(y.covSess, 1) + (y.usablePct >= InpUsableFlagPct ? "*" : "") + " ";
      }
      Print(line);
   }
   Print("---------------------------------------------------------------------------------");
}

void PrintSummaryTable()
{
   Print("---------------- SUMMARY ----------------");
   Print("symbol | status | digits | point | first bar returned | last in-sample bar | M1 bars | min spacing s | years | weekdays | usable | usable % | floor 500");
   for(int s = 0; s < ArraySize(g_rows); s++)
   {
      const SymRow r = g_rows[s];
      Print(r.symbol, " | ", r.status, " | ", r.digits, " | ", DoubleToString(r.point, 8), " | ", FormatDTOrNa(r.firstCopy), " | ",
            FormatDTOrNa(r.lastIn), " | ", r.bars, " | ", (r.built ? IntegerToString((int)r.minSpacing) : "NA"), " | ", r.years, " | ",
            r.weekdays, " | ", r.usable, " | ", (r.built ? DoubleToString(Round1(PctOf(r.usable, r.weekdays)), 1) : "NA"), " | ",
            (r.built ? (r.usable >= MIN_USABLE_FLOOR ? "Y" : "N") : "NA"));
   }
   Print("-----------------------------------------");
}

void PrintTimemapTable()
{
   Print("---------------- TIME-MAP VERDICT BY YEAR (group: N normal, S mismatch_spring, A mismatch_autumn; verdict US / EU / NONE, ~ = LOW_N) ----------------");
   for(int s = 0; s < ArraySize(g_rows); s++)
   {
      if(!g_rows[s].built)
         continue;
      string line = g_rows[s].symbol + " ";
      for(int yo = 0; yo < g_nYears; yo++)
      {
         const YearRes y = g_yr[s * MAX_YEARS + yo];
         if(!y.has)
            continue;
         line += IntegerToString(y.year) + ":";
         for(int g = 0; g < N_GRP; g++)
         {
            if(!y.grpRow[g])
               line += GRP_SHORT[g] + "-";
            else
               line += GRP_SHORT[g] + CONV_NAME[y.verd[g]] + (y.lowN[g] ? "~" : "");
            line += (g < N_GRP - 1 ? "/" : "");
         }
         line += " ";
      }
      Print(line);
   }
   Print("--------------------------------------------------------------------------------------------------------");
}

void PrintCostTable()
{
   Print("---------------- ROUND-TRIP COST: median basis points per window (W120, W90, W60, W30) ----------------");
   for(int s = 0; s < ArraySize(g_rows); s++)
   {
      if(!g_rows[s].built)
         continue;
      for(int yo = 0; yo < g_nYears; yo++)
      {
         const YearRes y = g_yr[s * MAX_YEARS + yo];
         if(!y.has)
            continue;
         string line = g_rows[s].symbol + " " + IntegerToString(y.year) + ":";
         for(int w = 0; w < N_WIN; w++)
            line += " " + WIN_NAME[w] + "=" + NumNa(y.costN[w] > 0, y.costMed[w], 3) + "(n" + IntegerToString(y.costN[w]) + ")";
         Print(line);
      }
      string all = g_rows[s].symbol + " ALL:";
      for(int w = 0; w < N_WIN; w++)
         all += " " + WIN_NAME[w] + "=" + DoubleToString(g_allCostMed[s * N_WIN + w], 3);
      Print(all);
   }
   Print("--------------------------------------------------------------------------------------------------");
}

void PrintSizesTable()
{
   Print("---------------- SIZE OF MOVES (unsigned): root mean square in basis points, all years ----------------");
   for(int s = 0; s < ArraySize(g_rows); s++)
   {
      if(!g_rows[s].built)
         continue;
      string line = g_rows[s].symbol + ":";
      for(int k = 0; k < N_ITEM; k++)
      {
         const string name = (k < N_WIN) ? WIN_NAME[k] : SETUP_ITEM[k - N_WIN];
         line += " " + name + "=" + NumNa(g_allN[s * N_ITEM + k] > 0, g_allRms[s * N_ITEM + k], 2) + "(n" + IntegerToString(g_allN[s * N_ITEM + k]) + ")";
      }
      Print(line);
      string mde = "   indicative smallest detectable effect (z bar " + DoubleToString(InpZBar, 3) + ", INDICATIVE, Planning sets the final z bar):";
      for(int w = 0; w < N_WIN; w++)
      {
         const int nn = g_allN[s * N_ITEM + w];
         mde += " " + WIN_NAME[w] + "=" + NumNa(nn > 0, InpZBar * g_allRms[s * N_ITEM + w] / MathSqrt((double)MathMax(nn, 1)), 2) + " bp";
      }
      Print(mde);
   }
   Print("--------------------------------------------------------------------------------------------------");
}

void PrintInventory()
{
   Print("---------------- USABLE DAYS PER CALENDAR YEAR (6J) ----------------");
   for(int s = 0; s < ArraySize(g_rows); s++)
   {
      if(!g_rows[s].built)
         continue;
      string line = g_rows[s].symbol + " first usable " + FormatDateOrNa(g_rows[s].firstUsable) + ", last usable " +
                    FormatDateOrNa(g_rows[s].lastUsable) + ":";
      for(int yo = 0; yo < g_nYears; yo++)
      {
         const YearRes y = g_yr[s * MAX_YEARS + yo];
         if(y.has)
            line += " " + IntegerToString(y.year) + "=" + IntegerToString(y.usable) + (y.flag == "LOW" ? "(LOW)" : "");
      }
      Print(line);
   }
   Print("--------------------------------------------------------------------");
}

//+------------------------------------------------------------------+
//| Checks, hand-check and ATTENTION lines                           |
//+------------------------------------------------------------------+
void PrintChecks()
{
   Print("---------------- CHECKS ----------------");

   //--- A. OOS seal
   datetime overallMax = 0;
   bool oosOk = true;
   for(int s = 0; s < ArraySize(g_rows); s++)
   {
      if(g_rows[s].maxRead > overallMax) overallMax = g_rows[s].maxRead;
      if(g_rows[s].maxRead > OOS_LAST_ALLOWED) oosOk = false;
      if(g_rows[s].maxRead > 0)
         Print(g_rows[s].symbol, " max bar time READ = ", FormatDT(g_rows[s].maxRead), "  (limit ",
               TimeToString(OOS_LAST_ALLOWED, TIME_DATE | TIME_SECONDS), ")  -> ", (g_rows[s].maxRead <= OOS_LAST_ALLOWED ? "PASS" : "FAIL"));
   }
   Print("OOS seal: overall max bar time READ = ", (overallMax > 0 ? FormatDT(overallMax) : "n/a"), "  limit = ",
         TimeToString(OOS_LAST_ALLOWED, TIME_DATE | TIME_SECONDS), "  -> ", (oosOk && overallMax <= OOS_LAST_ALLOWED ? "PASS" : "FAIL"));

   //--- B. Self-test
   Print("Time-conversion self-test (", g_selfTestCount, " checks, run at start-up)  -> ", (g_selfTestOk ? "PASS" : "FAIL"));

   //--- C. Bars: recount, sum of yearly bars
   int recountBad = 0, sumBad = 0;
   for(int s = 0; s < ArraySize(g_rows); s++)
   {
      if(!g_rows[s].built)
         continue;
      if(!g_rows[s].recountOk) recountBad++;
      long ys = 0;
      for(int yo = 0; yo < g_nYears; yo++)
         if(g_yr[s * MAX_YEARS + yo].has)
            ys += g_yr[s * MAX_YEARS + yo].bars;
      if(ys != g_rows[s].bars) sumBad++;
   }
   Print("Bars returned vs independent recount: ", recountBad, " symbols differ  -> ", (recountBad == 0 ? "PASS" : "FAIL"));
   Print("Sum of yearly bars equals total bars: ", sumBad, " symbols differ  -> ", (sumBad == 0 ? "PASS" : "FAIL"));

   //--- D. Day-count identities and weekdays per full year
   int idBad = 0, wdBad = 0;
   long expDays = 0, expYears = 0, expTm = 0;
   for(int s = 0; s < ArraySize(g_rows); s++)
   {
      if(!g_rows[s].built)
         continue;
      for(int yo = 0; yo < g_nYears; yo++)
      {
         const YearRes y = g_yr[s * MAX_YEARS + yo];
         if(!y.has)
            continue;
         expYears++;
         expDays += y.weekdays;
         expTm += y.tmRows;
         const int excl = y.noBars + y.partial + y.exTime + y.exEarly + y.exAfter + y.exHole + y.exPrev + y.exFirst;
         if(y.usable + excl != y.weekdays || y.noBars + y.partial + y.full + y.unmapped != y.weekdays)
         {
            idBad++;
            Print("  ERROR: ", g_rows[s].symbol, " ", y.year, " weekdays ", y.weekdays, " != usable ", y.usable, " + exclusions ", excl);
         }
         const bool fullYear = (y.year > YearOfTime(g_rows[s].firstCopy));
         if(fullYear && y.weekdays != 260 && y.weekdays != 261 && y.weekdays != 262)
         {
            wdBad++;
            Print("  ERROR: ", g_rows[s].symbol, " ", y.year, " has ", y.weekdays, " weekdays");
         }
      }
   }
   Print("Usable + all exclusion counts equals weekdays, every symbol-year: ", idBad, " errors  -> ", (idBad == 0 ? "PASS" : "FAIL"));
   Print("Weekdays per full year are 260, 261 or 262: ", wdBad, " errors  -> ", (wdBad == 0 ? "PASS" : "FAIL"));

   //--- E. CSV row counts
   int builtSyms = 0;
   for(int s = 0; s < ArraySize(g_rows); s++)
      if(g_rows[s].built) builtSyms++;
   Print("CSV rows: summary ", g_rows_[0], " expected ", ArraySize(g_rows), "  -> ", (g_rows_[0] == ArraySize(g_rows) ? "PASS" : "FAIL"));
   Print("CSV rows: byyear ", g_rows_[1], " expected ", expYears, "  -> ", (g_rows_[1] == expYears ? "PASS" : "FAIL"));
   Print("CSV rows: days ", g_rows_[2], " expected ", expDays, "  -> ", (g_rows_[2] == expDays ? "PASS" : "FAIL"));
   Print("CSV rows: gaps ", g_rows_[3], " expected ", g_gapRowsTotal + g_runRows, "  -> ", (g_rows_[3] == g_gapRowsTotal + g_runRows ? "PASS" : "FAIL"));
   Print("CSV rows: timemap ", g_rows_[4], " expected ", expTm, "  -> ", (g_rows_[4] == expTm ? "PASS" : "FAIL"));
   Print("CSV rows: close ", g_rows_[5], " expected ", expYears, "  -> ", (g_rows_[5] == expYears ? "PASS" : "FAIL"));
   Print("CSV rows: spread ", g_rows_[6], " expected ", expYears * N_BND, "  -> ", (g_rows_[6] == expYears * N_BND ? "PASS" : "FAIL"));
   Print("CSV rows: cost ", g_rows_[7], " expected ", (expYears + builtSyms) * N_WIN, "  -> ", (g_rows_[7] == (expYears + builtSyms) * N_WIN ? "PASS" : "FAIL"));
   Print("CSV rows: sizes ", g_rows_[8], " expected ", (expYears + builtSyms) * N_ITEM, "  -> ", (g_rows_[8] == (expYears + builtSyms) * N_ITEM ? "PASS" : "FAIL"));

   //--- F. Day-of-week formula, no signed statistic in any column
   Print("Day-of-week formula agrees with MT5 date functions  -> ", (CheckDayOfWeekFormula() ? "PASS" : "FAIL"));
   string banned[] = {"signed", "_ret", "return", "corr", "hit", "zscore", "z_", "sharpe", "t_stat", "follow_move", "setup_move"};
   int bannedHits = 0;
   for(int i = 0; i < N_FILES; i++)
   {
      string h = g_headers[i];
      StringToLower(h);
      for(int b = 0; b < ArraySize(banned); b++)
         if(StringFind(h, banned[b]) >= 0)
         {
            bannedHits++;
            Print("  ERROR: column header in ", g_fileNames[i], " contains '", banned[b], "'");
         }
   }
   Print("No signed statistic exists in any output column (header scan; sizes are absolute values and sums of squares): ",
         bannedHits, " hits  -> ", (bannedHits == 0 ? "PASS" : "FAIL"));

   //--- G. Hand-check
   Print("---------------- HAND-CHECK US500.cash on ", FormatDate(DayStart(InpHandCheckDate)), " ----------------");
   if(!g_hcFound)
      Print("   not available: US500.cash was not processed, or that date is outside its processed weekdays");
   for(int i = 0; i < ArraySize(g_hcLines); i++)
      Print("   ", g_hcLines[i]);
   if(StringLen(g_hcYearLine) > 0)
      Print("   ", g_hcYearLine);

   //--- H. ATTENTION (flag only)
   Print("---------------- ATTENTION ----------------");
   int attention = 0;
   for(int s = 0; s < ArraySize(g_rows); s++)
   {
      const SymRow r = g_rows[s];
      if(r.status == "NOT_FOUND" || r.status == "LOAD_FAILED" || r.status == "NO_M1" || r.status == "NO_IS_DATA" || r.status == "MISMATCH")
      {
         attention++;
         Print("*** ATTENTION: ", r.symbol, " is ", r.status, ". ", r.issues);
      }
      else if(StringLen(r.issues) > 0)
      {
         attention++;
         Print("*** ATTENTION: ", r.symbol, ": ", r.issues);
      }
      if(!r.built)
         continue;
      if(r.usable < MIN_USABLE_FLOOR)
      {
         attention++;
         Print("*** ATTENTION: ", r.symbol, " usable total ", r.usable, " is below the floor of ", MIN_USABLE_FLOOR, " (Planning decides; the symbol is not dropped)");
      }
      string euYears = "", lowYears = "", zeroYears = "", earlyYears = "", noneLow = "";
      for(int yo = 0; yo < g_nYears; yo++)
      {
         const YearRes y = g_yr[s * MAX_YEARS + yo];
         if(!y.has)
            continue;
         bool anyEu = false;
         for(int g = 0; g < N_GRP; g++)
         {
            if(!y.grpRow[g])
               continue;
            if(y.verd[g] == CONV_EU) anyEu = true;
            if(y.verd[g] == CONV_NONE || y.lowN[g])
               noneLow += IntegerToString(y.year) + GRP_SHORT[g] + ":" + CONV_NAME[y.verd[g]] + (y.lowN[g] ? "(LOW_N)" : "") + " ";
         }
         if(anyEu) euYears += IntegerToString(y.year) + " ";
         if(y.flag == "LOW") lowYears += IntegerToString(y.year) + "(" + DoubleToString(y.usablePct, 1) + "%) ";
         if(y.zeroSpPct > ZERO_SPREAD_ATTN_PCT) zeroYears += IntegerToString(y.year) + "(" + DoubleToString(y.zeroSpPct, 1) + "%) ";
         if(y.early > 0) earlyYears += IntegerToString(y.year) + ":" + IntegerToString(y.early) + " ";
      }
      if(StringLen(noneLow) > 0)  { attention++; Print("*** ATTENTION: ", r.symbol, " time-map verdict NONE or LOW_N: ", noneLow); }
      if(StringLen(euYears) > 0)  { attention++; Print("*** ATTENTION: ", r.symbol, " years with an EU verdict in at least one group: ", euYears); }
      if(StringLen(lowYears) > 0) { attention++; Print("*** ATTENTION: ", r.symbol, " LOW symbol-years: ", lowYears); }
      if(StringLen(zeroYears) > 0){ attention++; Print("*** ATTENTION: ", r.symbol, " more than ", DoubleToString(ZERO_SPREAD_ATTN_PCT, 0),
                                                         "% zero-spread boundary bars (historical spread may not be recorded): ", zeroYears); }
      if(StringLen(earlyYears) > 0){ attention++; Print("*** ATTENTION: ", r.symbol, " early-close suspects by year (count): ", earlyYears,
                                                          "  (volume ratio only; flag, not a decision)"); }
   }
   if(attention == 0)
      Print("No ATTENTION conditions were raised.");
   if(g_stopped)
      Print("*** The run was stopped before every symbol finished.");
   Print("Nothing was filled, repaired or changed. These lines only flag. No pass/fail decision is made on the data.");
   Print("The script made no trading calls, set no indicators, computed no signed statistic, and did not touch a chart.");
   Print("----------------------------------------");
}

//+------------------------------------------------------------------+
//| OnStart - script entry point                                     |
//+------------------------------------------------------------------+
void OnStart()
{
   const ulong scriptStart = GetTickCount64();

   Print("==================================================================");
   Print("Index Data Check v1.01 | M1 | NO TRADING | availability, gaps, time mapping, close, spread, unsigned sizes");
   Print("All timestamps are raw broker SERVER time as returned by MT5, unless a line says New York.");

   g_rangeEnd = InpRangeEnd;
   if(g_rangeEnd > OOS_LAST_ALLOWED)
   {
      Print("InpRangeEnd ", FormatDT(InpRangeEnd), " is after the OOS limit; clamped to ", TimeToString(OOS_LAST_ALLOWED, TIME_DATE | TIME_SECONDS));
      g_rangeEnd = OOS_LAST_ALLOWED;
   }
   g_rangeStartDate = InpRangeStart;
   if(g_rangeStartDate >= g_rangeEnd)
   {
      Print("ERROR: InpRangeStart is not before the range end. Aborting.");
      return;
   }
   Print("Range start ", FormatDT(g_rangeStartDate), " (not clamped), end ", TimeToString(g_rangeEnd, TIME_DATE | TIME_SECONDS));
   if(InpLoadTimeoutSec < 1 || InpGapMinMinutes < 1 || InpFitTopN < 1)
   {
      Print("ERROR: InpLoadTimeoutSec, InpGapMinMinutes and InpFitTopN must be 1 or more. Aborting.");
      return;
   }
   if(InpEarlyRatio <= 0.0 || InpEarlyRatio >= 1.0)
   {
      Print("ERROR: InpEarlyRatio must be between 0 and 1. Aborting.");
      return;
   }
   g_yearBase = YearOfTime(g_rangeStartDate);
   g_nYears = YearOfTime(g_rangeEnd) - g_yearBase + 1;
   if(g_nYears < 1 || g_nYears > MAX_YEARS)
   {
      Print("ERROR: the range covers ", g_nYears, " calendar years; this build supports 1 to ", MAX_YEARS, ". Aborting.");
      return;
   }
   if(!ParseSymbolList())
      return;
   if(ArraySize(g_symList) > MAX_SYMS)
   {
      Print("ERROR: at most ", MAX_SYMS, " symbols are supported. Aborting.");
      return;
   }
   if(!CheckDayOfWeekFormula())
   {
      Print("ERROR: the day-of-week formula disagrees with MT5's own date functions. Aborting.");
      return;
   }
   if(!RunTimeSelfTest())
   {
      Print("ERROR: the time-conversion self-test failed. Aborting before any history is read.");
      return;
   }

   const int nSyms = ArraySize(g_symList);
   ArrayResize(g_rows, nSyms);
   ArrayResize(g_yr, MAX_SYMS * MAX_YEARS);
   for(int i = 0; i < MAX_SYMS * MAX_YEARS; i++)
      g_yr[i] = ZeroYear();
   ArrayInitialize(g_allCostMed, 0.0);
   ArrayInitialize(g_allRms, 0.0);
   ArrayInitialize(g_allN, 0);
   for(int i = 0; i < nSyms; i++)
      InitRow(g_rows[i], g_symList[i]);

   Print("Symbols (", nSyms, "): ", InpSymbolList, "   years ", g_yearBase, " to ", YearOfTime(g_rangeEnd));
   Print("Terminal 'Max bars in chart' (TERMINAL_MAXBARS) = ", TerminalInfoInteger(TERMINAL_MAXBARS));

   if(!OpenOutputs(BuildStamp()))
      return;

   //--- One symbol at a time
   int done = 0;
   for(int s = 0; s < nSyms; s++)
   {
      if(IsStopped())
      {
         g_stopped = true;
         Print("Script stopped by the user. Finished symbols are already in the CSV files.");
         break;
      }
      const ulong symStart = GetTickCount64();
      Print("======== [", s + 1, "/", nSyms, "] ", g_symList[s], "  (elapsed ", (long)(GetTickCount64() - scriptStart) / 1000, " s) ========");
      SymRow row;
      ProcessSymbol(s, g_symList[s], row);
      g_rows[s] = row;
      WriteSummaryRow(g_rows[s]);
      FlushAll();
      done++;
      Print("======== ", g_symList[s], " finished in ", (long)(GetTickCount64() - symStart) / 1000, " s  (run total ",
            (long)(GetTickCount64() - scriptStart) / 1000, " s) ========");
   }

   //--- One full symbol-year summary line for the hand-check
   for(int s = 0; s < nSyms; s++)
   {
      if(g_symList[s] != "US500.cash" || !g_rows[s].built)
         continue;
      const int hy = YearOfTime(InpHandCheckDate) - g_yearBase;
      if(hy < 0 || hy >= g_nYears || !g_yr[s * MAX_YEARS + hy].has)
         continue;
      const YearRes y = g_yr[s * MAX_YEARS + hy];
      g_hcYearLine = "Symbol-year US500.cash " + IntegerToString(y.year) + ": weekdays " + IntegerToString(y.weekdays) +
                     ", no_bars " + IntegerToString(y.noBars) + ", partial " + IntegerToString(y.partial) + ", full " + IntegerToString(y.full) +
                     ", unmapped " + IntegerToString(y.unmapped) + ", early_close_suspect " + IntegerToString(y.early) +
                     ", cash-session coverage " + DoubleToString(y.covSess, 1) + "%, final-2h coverage " + DoubleToString(y.covFinal, 1) +
                     "%, gaps>=5/30/120 " + IntegerToString(y.g5) + "/" + IntegerToString(y.g30) + "/" + IntegerToString(y.g120) +
                     ", longest gap " + IntegerToString(y.longestGap) + " min, usable " + IntegerToString(y.usable) + " (" +
                     DoubleToString(y.usablePct, 1) + "%), excluded: time_map " + IntegerToString(y.exTime) + ", early_close " +
                     IntegerToString(y.exEarly) + ", day_after " + IntegerToString(y.exAfter) + ", data_hole " + IntegerToString(y.exHole) +
                     ", prev_partial " + IntegerToString(y.exPrev) + ", first_day " + IntegerToString(y.exFirst);
   }

   CloseOutputs();

   PrintCoverageGrid();
   PrintSummaryTable();
   PrintTimemapTable();
   PrintCostTable();
   PrintSizesTable();
   PrintInventory();
   PrintChecks();

   for(int i = 0; i < N_FILES; i++)
      Print("CSV: ", g_fileNames[i], "  (", g_rows_[i], " data rows)");
   Print("Location: ", TerminalInfoString(TERMINAL_DATA_PATH), "\\MQL5\\Files\\");
   Print("Total run time: ", (long)(GetTickCount64() - scriptStart) / 1000, " s");
   Print("==================================================================");
}
