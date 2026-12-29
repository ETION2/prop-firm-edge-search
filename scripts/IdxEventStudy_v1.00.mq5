//+------------------------------------------------------------------+
//|  IdxEventStudy.mq5                                               |
//|  Index event study: leveraged-fund rebalancing before the 16:00  |
//|  New York close. SCRIPT. Step 2 of 3.                            |
//|  MEASUREMENT ONLY. NO TRADING, no indicators, no chart changes.  |
//|                                                                  |
//|  v1.00  First version. Time conversion, loading (ForceSync /     |
//|         LoadChunk), the OOS clamp, date helpers and the Experts- |
//|         tab check conventions are reused from IdxDataCheck v1.01.|
//|         The statistics (two-pass, Welford, trimmed z) are reused |
//|         from FxMonthEndEventStudy v1.00.                         |
//|                                                                  |
//|  THE TEST (pre-registered, exactly 12 gating cells)              |
//|    3 indices x 4 windows. For each usable day:                   |
//|      setup_bp  = (open at cutoff - previous 16:00 NY open)       |
//|                  / previous close * 10000                        |
//|      follow_bp = (open of the 16:00 NY bar - open at cutoff)     |
//|                  / open at cutoff * 10000                        |
//|      score_bp  = sign(setup) * follow                            |
//|    Positive = CONTINUATION, negative = REVERSION. Up and down    |
//|    days are pooled. Cutoffs 14:00 / 14:30 / 15:00 / 15:30 New    |
//|    York = server 21:00 / 21:30 / 22:00 / 22:30, close 23:00.     |
//|                                                                  |
//|  HARD RULES                                                      |
//|    - No bar opened after 2024.12.31 23:59:59 server time is read |
//|      (every copy is clamped; the max bar time read per symbol is |
//|      printed and checked). The start is the NYSE calendar start  |
//|      2018.01.01 (see choice 1).                                  |
//|    - Nothing is filled, interpolated or repaired. A day missing  |
//|      any needed bar is excluded and logged.                      |
//|    - Cells, bars and rules are fixed. Report and flag only.      |
//|                                                                  |
//|  TIME MAPPING                                                    |
//|    US convention for every date: server = New York + 7 h.        |
//|    New York -> UTC -> server by rules, no hard-coded hours.      |
//|                                                                  |
//|  DISCRETIONARY CHOICES (the spec was silent or ambiguous)        |
//|    1 Days are processed from 2018.01.01 (the first date of the   |
//|      NYSE lists) to the clamp, for all three symbols. Earlier    |
//|      bars cannot be classified and are not read. A weekday with  |
//|      no bars is MISSING_BAR. Each symbol's real first bar time   |
//|      is printed for information.                                 |
//|    2 FIRST_DAY is last in the exclusion order, after             |
//|      NO_PREV_CLOSE. The first weekday (2018.01.01) is a closed   |
//|      day and the next ones have no previous session, so          |
//|      FIRST_DAY will normally show 0. Taken literally.            |
//|    3 Time-map groups with fewer than 4 usable days get flag      |
//|      LOW_N instead of a verdict (as in the data check). Only a   |
//|      group with 4 or more days can be TIME_MAP_SUSPECT. It never |
//|      excludes a day. A group with no usable days gets no row.    |
//|    4 A boundary open that is zero or negative is treated as a    |
//|      missing bar (MISSING_BAR) and counted for the CHECK.        |
//|    5 Years rule counted years use the symbol's usable days per   |
//|      year (not the cell's days, which exclude zero-setup days).  |
//|    6 byyear has one row per cell per calendar year 2018-2024     |
//|      (84 rows); years without days show n_days 0 and mean NA.    |
//|    7 Setup bands: days sorted by |setup| (ties by date), band 1  |
//|      = positions [0, n/3), band 2 = [n/3, 2n/3), band 3 = rest   |
//|      (integer division). Limits are the min and max |setup| of  |
//|      each band.                                                  |
//|    8 windows CSV shows counts of indices (0 to 3) per direction. |
//|    9 A sample with fewer than 2 values, or sd = 0, gives z = NA. |
//|   10 score_bp is NA in the raw file on a zero-setup day.         |
//|   11 A "loading" line is printed before each year load.          |
//+------------------------------------------------------------------+
#property copyright "Index event study"
#property version   "1.00"
#property description "Index last-hours event study. Measurement only. No trading."
#property script_show_inputs

//--- Hard OOS limit: no bar opened after this time may be read.
const datetime OOS_LAST_ALLOWED = D'2024.12.31 23:59:59';
const datetime CAL_START        = D'2018.01.01 00:00';     // first date of the NYSE lists
const datetime COMMON_START     = D'2022.01.01 00:00';     // common-window start

#define N_SYM           3
#define N_WIN           4
#define N_CELL          12
#define N_BND           5            // 14:00 14:30 15:00 15:30 16:00 New York
#define N_YEARS         7            // 2018 .. 2024
#define YEAR_BASE       2018
#define MAX_WD          1900         // weekdays 2018-01-01 .. 2024-12-31 are 1827
#define N_CLOSED        66
#define N_EARLY         15
#define N_FILES         10
#define N_REASON        8
#define N_GRP           3
#define MAX_TM          64
#define SYNC_PROBE_DAYS 7
#define OFFSET_LIMIT_HRS 48
#define MIN_FIRST       780          // 13:00 server, first minute of the time-map window
#define TM_MINUTE       990          // 16:30 server = 09:30 New York cash open
#define AGREE_TOL       1.0e-9
#define MIN_USABLE_FLOOR 500

//--- New York minute-of-day constants
#define NY_OPEN   570                // 09:30
#define NY_16     960                // 16:00

//--- Convention codes (self-test only; this script maps every date with the US rule)
#define CONV_US   0
#define CONV_EU   1

//--- Exclusion reason codes (in test order; 0 = usable)
#define RS_USABLE   0
#define RS_CLOSED   1
#define RS_EARLY    2
#define RS_DAYAFTER 3
#define RS_MISSING  4
#define RS_LOWSESS  5
#define RS_NOPREV   6
#define RS_FIRST    7

const int    BND_MIN[5]      = {840, 870, 900, 930, 960};
const string BND_LABEL[5]    = {"14:00", "14:30", "15:00", "15:30", "16:00"};
const string BND_COL[5]      = {"o_2100", "o_2130", "o_2200", "o_2230", "o_2300"};
const string WIN_NAME[4]     = {"W120", "W90", "W60", "W30"};
const string GRP_NAME[3]     = {"normal", "mismatch_spring", "mismatch_autumn"};
const string CONV_NAME[3]    = {"US", "EU", "NONE"};
const string REASON_TEXT[8]  = {"USABLE", "CAL_CLOSED", "CAL_EARLY", "DAY_AFTER_EARLY", "MISSING_BAR", "LOW_SESSION_BARS",
                                "NO_PREV_CLOSE", "FIRST_DAY"};
const string SYMS[3]         = {"US100.cash", "US500.cash", "US2000.cash"};
const int    EXPECT_YEARS[3] = {3, 3, 7};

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

//--- NYSE calendar 2018.01.01 .. 2024.12.31: closed weekdays (66), including 2018.12.05
const datetime CLOSED_DAYS[66] =
{
   D'2018.01.01', D'2018.01.15', D'2018.02.19', D'2018.03.30', D'2018.05.28', D'2018.07.04', D'2018.09.03', D'2018.11.22',
   D'2018.12.05', D'2018.12.25', D'2019.01.01', D'2019.01.21', D'2019.02.18', D'2019.04.19', D'2019.05.27', D'2019.07.04',
   D'2019.09.02', D'2019.11.28', D'2019.12.25', D'2020.01.01', D'2020.01.20', D'2020.02.17', D'2020.04.10', D'2020.05.25',
   D'2020.07.03', D'2020.09.07', D'2020.11.26', D'2020.12.25', D'2021.01.01', D'2021.01.18', D'2021.02.15', D'2021.04.02',
   D'2021.05.31', D'2021.07.05', D'2021.09.06', D'2021.11.25', D'2021.12.24', D'2022.01.17', D'2022.02.21', D'2022.04.15',
   D'2022.05.30', D'2022.06.20', D'2022.07.04', D'2022.09.05', D'2022.11.24', D'2022.12.26', D'2023.01.02', D'2023.01.16',
   D'2023.02.20', D'2023.04.07', D'2023.05.29', D'2023.06.19', D'2023.07.04', D'2023.09.04', D'2023.11.23', D'2023.12.25',
   D'2024.01.01', D'2024.01.15', D'2024.02.19', D'2024.03.29', D'2024.05.27', D'2024.06.19', D'2024.07.04', D'2024.09.02',
   D'2024.11.28', D'2024.12.25'
};

//--- Early closes at 13:00 New York (15)
const datetime EARLY_DAYS[15] =
{
   D'2018.07.03', D'2018.11.23', D'2018.12.24', D'2019.07.03', D'2019.11.29', D'2019.12.24', D'2020.11.27', D'2020.12.24',
   D'2021.11.26', D'2022.11.25', D'2023.07.03', D'2023.11.24', D'2024.07.03', D'2024.11.29', D'2024.12.24'
};

//=== Inputs ==========================================================
input group "=== Rules (fixed before any run; do not loosen) ==="
input double   InpZBar           = 2.865;   // |z| bar for a cell (two-sided, 0.05 / 12)
input int      InpMinSessionBars = 371;     // Session bars (09:30-16:00 NY) needed for real minute data (about 95% of 390)
input int      InpMinYearDays    = 100;     // Usable days a year needs to count in the years rule

input group "=== Time-map check (report only) ==="
input int      InpTopN           = 5;       // 16:30 server minute must rank within this many to be OK
input int      InpMinGrpDays     = 4;       // Groups with fewer usable days are flagged LOW_N

input group "=== Cost bars in bp (from the data check: median round trip x 1.5; fixed, never recomputed) ==="
input double   InpCost_US100_W120  = 0.7517;   // US100.cash W120
input double   InpCost_US100_W90   = 0.7878;   // US100.cash W90
input double   InpCost_US100_W60   = 0.7541;   // US100.cash W60
input double   InpCost_US100_W30   = 0.7882;   // US100.cash W30
input double   InpCost_US500_W120  = 1.2970;   // US500.cash W120
input double   InpCost_US500_W90   = 1.3065;   // US500.cash W90
input double   InpCost_US500_W60   = 1.3005;   // US500.cash W60
input double   InpCost_US500_W30   = 1.3096;   // US500.cash W30
input double   InpCost_US2000_W120 = 2.1995;   // US2000.cash W120 (least reliable: spread looked like a fixed setting)
input double   InpCost_US2000_W90  = 2.1990;   // US2000.cash W90
input double   InpCost_US2000_W60  = 2.1993;   // US2000.cash W60
input double   InpCost_US2000_W30  = 2.1989;   // US2000.cash W30

input group "=== Housekeeping ==="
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
   int      weekdays;
   int      usable;
   bool     recountOk;
   bool     built;
};

struct StatRes
{
   int      n;
   double   mean;
   double   sd;
   double   z;
   bool     zDef;
};

struct CellRes
{
   int      sym;
   int      win;
   int      n;
   int      nZero;
   int      nPos;
   int      nNeg;
   double   sum;
   double   mean;
   double   sd;
   double   z;
   bool     zDef;
   double   zTrim;
   bool     trimDef;
   double   meanW;
   double   sdW;
   bool     agreeTwoWay;
   double   hit;
   int      dir;                    // 1 continuation, -1 reversion, 0 none
   int      yrN[N_YEARS];
   double   yrSum[N_YEARS];
   bool     yrCounted[N_YEARS];
   bool     yrMatch[N_YEARS];
   int      yearsCounted;
   int      yearsMatching;
   int      yearsRequired;
   bool     yearsOk;
   double   costBar;
   bool     costOk;
   bool     zOk;
   bool     trimWarn;
   bool     agreeOk;
   bool     candidate;
};

struct WinRes
{
   int      cont;
   int      rev;
   int      majority;               // 1, -1 or 0
   bool     majZOk;
   bool     agreeOk;
};

//=== Global state (g_ prefix) ========================================
SymRow      g_rows[N_SYM];
CellRes     g_cells[N_CELL];
WinRes      g_wins[N_WIN];
StatRes     g_ud[N_CELL * 2];                // [cell * 2 + side], side 0 = UP_SETUP, 1 = DOWN_SETUP
StatRes     g_bd[N_CELL * 3];                // [cell * 3 + band]
double      g_bdLo[N_CELL * 3];
double      g_bdHi[N_CELL * 3];
StatRes     g_cm[N_CELL];                    // common window 2022-2024
int         g_cmDir[N_CELL];
double      g_costBar[N_CELL];

datetime    g_rangeEnd = 0;
bool        g_selfTestOk = false;
int         g_selfTestCount = 0;
bool        g_dowOk = false;
bool        g_stopped = false;

//--- Calendar (all weekdays 2018-01-01 .. 2024-12-31, symbol independent)
int         g_nCal = 0;
datetime    g_cal[MAX_WD];
int         g_calYear[MAX_WD];               // year index 0 .. 6
int         g_calGrp[MAX_WD];
bool        g_calClosed[MAX_WD];
bool        g_calEarly[MAX_WD];
int         g_calPrev[MAX_WD];               // most recent earlier weekday not in the closed list, -1 = none
int         g_yrFirst[N_YEARS];
int         g_yrLast[N_YEARS];
int         g_wdYear[N_YEARS];
int         g_calClosedCount = 0;
int         g_calEarlyCount = 0;
int         g_calNonWeekday = 0;

//--- Current symbol, per calendar day
int         g_curSym = 0;
double      g_curPoint = 0.0;
int         g_curDigits = 5;
int         g_dSess[MAX_WD];                 // session bars (server 16:30 up to but not including 23:00)
int         g_dHave[MAX_WD];                 // number of boundary bars found (0 .. 5)
double      g_dOpen[MAX_WD * N_BND];         // boundary opens (0.0 when missing)
bool        g_dFull[MAX_WD];                 // FULL session
int         g_dReason[MAX_WD];
int         g_dPrev[MAX_WD];                 // previous session index used (calendar prev), -1 = none

//--- Symbol-year counters
int         g_exc[N_SYM * N_YEARS * N_REASON];
int         g_usableYear[N_SYM * N_YEARS];
datetime    g_firstU[N_SYM * N_YEARS];
datetime    g_lastU[N_SYM * N_YEARS];

//--- Cell data (non-zero-setup days), index = cell * MAX_WD + k
double      g_cSc[N_CELL * MAX_WD];
double      g_cSu[N_CELL * MAX_WD];          // signed setup bp
int         g_cYr[N_CELL * MAX_WD];
datetime    g_cDt[N_CELL * MAX_WD];
int         g_cN[N_CELL];
int         g_cZero[N_CELL];

//--- Time-map accumulators and results
double      g_sumR[N_GRP * 1440];
int         g_cntR[N_GRP * 1440];
double      g_mean[1440];
int         g_grpDays[N_GRP];
int         g_tmN = 0;
int         g_tmSym[MAX_TM];
int         g_tmYear[MAX_TM];
int         g_tmGrp[MAX_TM];
int         g_tmDays[MAX_TM];
int         g_tmRank[MAX_TM];
string      g_tmFlag[MAX_TM];
int         g_tmSuspect = 0;

//--- Integrity counters
int         g_boundDateBad = 0;              // boundary times that fall on another server date
int         g_boundNonPos = 0;               // boundary opens that are zero or negative
int         g_prevBad = 0;                   // usable days whose previous close date is not before the day or is a closed date
int         g_cellRowsBad = 0;

//--- Hand-check
string      g_hcLines[];

//--- ATTENTION collection
string      g_attention[];

//--- Outputs
int         g_h[N_FILES];
string      g_fileNames[N_FILES];
string      g_headers[N_FILES];
long        g_rows_[N_FILES];                // rows written per file
long        g_expDays = 0, g_expRaw = 0, g_expSkips = 0;


//=== REUSED FROM IdxDataCheck v1.01: small helpers, date helpers, loading, time conversion ===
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

//=== REUSED FROM FxMonthEndEventStudy v1.00: statistics ===
void TwoPass(const double &v[], const int n, double &mean, double &sd, bool &sdOk, double &variance)
{
   mean = 0.0;
   sd   = 0.0;
   variance  = 0.0;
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
   variance  = ss / (double)(n - 1);
   sd   = MathSqrt(variance);
   sdOk = (sd > 0.0);
}

void Welford(const double &v[], const int n, double &mean, double &variance)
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
   variance  = (n >= 2) ? m2 / (double)(n - 1) : 0.0;
}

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

   double variance = 0.0;
   bool sdOk = false;
   TwoPass(kept, m, mean, sd, sdOk, variance);
   def = sdOk;
   ArrayFree(keys);
   ArrayFree(kept);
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

void FlushAll()
{
   for(int i = 0; i < N_FILES; i++)
      if(g_h[i] != INVALID_HANDLE)
         FileFlush(g_h[i]);
}

string BuildStamp()
{
   string stamp = TimeToString(TimeLocal(), TIME_DATE | TIME_MINUTES);
   StringReplace(stamp, ".", "");
   StringReplace(stamp, ":", "");
   StringReplace(stamp, " ", "_");
   return stamp;
}

void AddAttention(const string text)
{
   const int sz = ArraySize(g_attention);
   ArrayResize(g_attention, sz + 1);
   g_attention[sz] = text;
}

void AddRowIssue(SymRow &row, const string text)
{
   if(StringLen(row.issues) > 0)
      row.issues += "; ";
   row.issues += text;
}

string NumNa(const bool ok, const double v, const int digits)
{
   if(!ok) return "NA";
   return DoubleToString(v, digits);
}

string Pad(const string s, const int width)
{
   string r = s;
   while(StringLen(r) < width)
      r += " ";
   return r;
}

string PadLeft(const string s, const int width)
{
   string r = s;
   while(StringLen(r) < width)
      r = " " + r;
   return r;
}

string DirText(const int dir)
{
   if(dir > 0) return "CONTINUATION";
   if(dir < 0) return "REVERSION";
   return "NONE";
}

string Px(const double v)
{
   return DoubleToString(v, g_curDigits);
}

string Bp(const double v)
{
   return DoubleToString(v, 4);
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
   row.weekdays = 0;
   row.usable = 0;
   row.recountOk = true;
   row.built = false;
}

bool InList(const datetime &arr[], const int cnt, const datetime d)
{
   for(int i = 0; i < cnt; i++)
   {
      if(arr[i] == d)
         return true;
   }
   return false;
}

//+------------------------------------------------------------------+
//| Calendar                                                         |
//+------------------------------------------------------------------+
void BuildCalendar()
{
   g_nCal = 0;
   for(int y = 0; y < N_YEARS; y++)
   {
      g_yrFirst[y] = -1;
      g_yrLast[y]  = -1;
      g_wdYear[y]  = 0;
   }
   g_calClosedCount = 0;
   g_calEarlyCount  = 0;

   const datetime endDay = DayStart(OOS_LAST_ALLOWED);
   int lastOpen = -1;
   for(datetime d = CAL_START; d <= endDay; d += 86400)
   {
      if(!IsWeekdayDate(d))
         continue;
      if(g_nCal >= MAX_WD)
      {
         Print("ERROR: more weekdays than MAX_WD (", MAX_WD, ").");
         break;
      }
      const int i = g_nCal;
      g_cal[i]       = d;
      g_calYear[i]   = YearOfTime(d) - YEAR_BASE;
      g_calGrp[i]    = GroupOfDate(d);
      g_calClosed[i] = InList(CLOSED_DAYS, N_CLOSED, d);
      g_calEarly[i]  = InList(EARLY_DAYS, N_EARLY, d);
      g_calPrev[i]   = lastOpen;                // most recent earlier weekday that is not closed
      if(g_calClosed[i]) g_calClosedCount++;
      if(g_calEarly[i])  g_calEarlyCount++;
      if(!g_calClosed[i])
         lastOpen = i;

      const int yi = g_calYear[i];
      if(yi >= 0 && yi < N_YEARS)
      {
         if(g_yrFirst[yi] < 0) g_yrFirst[yi] = i;
         g_yrLast[yi] = i;
         g_wdYear[yi]++;
      }
      g_nCal++;
   }

   //--- Calendar lists: every entry must be a Monday to Friday date
   g_calNonWeekday = 0;
   for(int i = 0; i < N_CLOSED; i++)
      if(!IsWeekdayDate(CLOSED_DAYS[i])) g_calNonWeekday++;
   for(int i = 0; i < N_EARLY; i++)
      if(!IsWeekdayDate(EARLY_DAYS[i])) g_calNonWeekday++;
}

//+------------------------------------------------------------------+
//| Per-day formulas (one place, used by the cells and the raw file) |
//+------------------------------------------------------------------+
double SetupBp(const double oc, const double pc)
{
   return (oc - pc) / pc * 10000.0;
}

double FollowBp(const double o16, const double oc)
{
   return (o16 - oc) / oc * 10000.0;
}

//+------------------------------------------------------------------+
//| Year extraction: boundary opens and session-bar count per day    |
//+------------------------------------------------------------------+
void ExtractYear(const MqlRates &rates[], const int n, const int yi)
{
   for(int i = g_yrFirst[yi]; i <= g_yrLast[yi]; i++)
   {
      const datetime d = g_cal[i];
      int have = 0;
      for(int b = 0; b < N_BND; b++)
      {
         g_dOpen[i * N_BND + b] = 0.0;
         const datetime t = NyToServer(d, BND_MIN[b], CONV_US);
         if(DayStart(t) != d)
            g_boundDateBad++;
         if(n <= 0)
            continue;
         const int k = LowerBound(rates, n, t);
         if(k < n && rates[k].time == t)
         {
            if(rates[k].open > 0.0)
            {
               g_dOpen[i * N_BND + b] = rates[k].open;
               have++;
            }
            else
               g_boundNonPos++;                // treated as a missing bar, counted for the CHECK
         }
      }
      g_dHave[i] = have;

      int sess = 0;
      if(n > 0)
      {
         const datetime s0 = NyToServer(d, NY_OPEN, CONV_US);
         const datetime s1 = NyToServer(d, NY_16, CONV_US);
         if(DayStart(s0) != d || DayStart(s1) != d)
            g_boundDateBad++;
         sess = LowerBound(rates, n, s1) - LowerBound(rates, n, s0);
         if(sess < 0) sess = 0;
      }
      g_dSess[i] = sess;
      g_dFull[i] = (!g_calClosed[i] && !g_calEarly[i] && have == N_BND && sess >= InpMinSessionBars);
   }
}

// Store one usable day into the four cells of the symbol
void AddDayToCells(const int s, const int i)
{
   const int    p   = g_dPrev[i];
   const double pc  = g_dOpen[p * N_BND + 4];
   const double o16 = g_dOpen[i * N_BND + 4];
   for(int w = 0; w < N_WIN; w++)
   {
      const double oc = g_dOpen[i * N_BND + w];
      const int cell = s * N_WIN + w;
      if(oc == pc)
      {
         g_cZero[cell]++;                      // setup exactly 0: excluded from this cell and counted
         continue;
      }
      const double setup  = SetupBp(oc, pc);
      const double follow = FollowBp(o16, oc);
      const double sg     = (setup > 0.0) ? 1.0 : -1.0;
      const int k   = g_cN[cell];
      const int idx = cell * MAX_WD + k;
      g_cSc[idx] = sg * follow;
      g_cSu[idx] = setup;
      g_cYr[idx] = g_calYear[i];
      g_cDt[idx] = g_cal[i];
      g_cN[cell] = k + 1;
   }
}

// Apply the seven rules in order to every day of the year; log the first failing reason
void ClassifyYear(const int s, const int yi)
{
   for(int i = g_yrFirst[yi]; i <= g_yrLast[yi]; i++)
   {
      const int p = g_calPrev[i];
      g_dPrev[i] = p;

      int reason = RS_USABLE;
      if(g_calClosed[i])
         reason = RS_CLOSED;
      else if(g_calEarly[i])
         reason = RS_EARLY;
      else if(p >= 0 && g_calEarly[p])
         reason = RS_DAYAFTER;
      else if(g_dHave[i] < N_BND)
         reason = RS_MISSING;
      else if(g_dSess[i] < InpMinSessionBars)
         reason = RS_LOWSESS;
      else if(p < 0 || !g_dFull[p] || g_dOpen[p * N_BND + 4] <= 0.0)
         reason = RS_NOPREV;
      else if(i == 0)
         reason = RS_FIRST;                    // last in the order: see choice 2 in the header

      g_dReason[i] = reason;
      g_exc[(s * N_YEARS + yi) * N_REASON + reason]++;

      if(reason == RS_USABLE)
      {
         const int sy = s * N_YEARS + yi;
         g_usableYear[sy]++;
         if(g_firstU[sy] <= 0) g_firstU[sy] = g_cal[i];
         g_lastU[sy] = g_cal[i];
         if(!(g_cal[p] < g_cal[i]) || g_calClosed[p])
            g_prevBad++;
         AddDayToCells(s, i);
      }
   }
}

//+------------------------------------------------------------------+
//| Report-only time-map check on the usable days                    |
//+------------------------------------------------------------------+
void AccumTimeMap(const MqlRates &rates[], const int n, const int yi)
{
   ArrayInitialize(g_sumR, 0.0);
   ArrayInitialize(g_cntR, 0);
   for(int g = 0; g < N_GRP; g++)
      g_grpDays[g] = 0;
   if(n <= 0)
      return;

   for(int i = g_yrFirst[yi]; i <= g_yrLast[yi]; i++)
   {
      if(g_dReason[i] != RS_USABLE)
         continue;
      const datetime d = g_cal[i];
      const datetime endT = d + 86400;
      const int grp = g_calGrp[i];
      bool any = false;
      for(int k = LowerBound(rates, n, d + (datetime)(MIN_FIRST * 60)); k < n && rates[k].time < endT; k++)
      {
         const int minute = (int)(((long)rates[k].time % 86400) / 60);
         g_sumR[grp * 1440 + minute] += (rates[k].high - rates[k].low) / g_curPoint;
         g_cntR[grp * 1440 + minute]++;
         any = true;
      }
      if(any)
         g_grpDays[grp]++;
   }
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

void FinishTimeMap(const int s, const string sym, const int yi)
{
   for(int g = 0; g < N_GRP; g++)
   {
      if(g_grpDays[g] <= 0)
         continue;
      const int go = g * 1440;
      for(int m = 0; m < 1440; m++)
         g_mean[m] = (g_cntR[go + m] > 0) ? g_sumR[go + m] / (double)g_cntR[go + m] : 0.0;

      const int rank = RankOfMinute(g, TM_MINUTE);
      string flag = "OK";
      if(g_grpDays[g] < InpMinGrpDays)
         flag = "LOW_N";
      else if(rank == 0 || rank > InpTopN)
      {
         flag = "TIME_MAP_SUSPECT";
         g_tmSuspect++;
      }

      WriteLine(9, sym + "," + IntegerToString(YEAR_BASE + yi) + "," + GRP_NAME[g] + "," + IntegerToString(g_grpDays[g]) + "," +
                   IntegerToString(rank) + "," + flag);
      if(g_tmN < MAX_TM)
      {
         g_tmSym[g_tmN]  = s;
         g_tmYear[g_tmN] = YEAR_BASE + yi;
         g_tmGrp[g_tmN]  = g;
         g_tmDays[g_tmN] = g_grpDays[g];
         g_tmRank[g_tmN] = rank;
         g_tmFlag[g_tmN] = flag;
      }
      g_tmN++;
   }
}

//+------------------------------------------------------------------+
//| Per-symbol output rows (days, raw, skips)                        |
//+------------------------------------------------------------------+
void WriteSymbolFiles(const int s, const string sym)
{
   for(int i = 0; i < g_nCal; i++)
   {
      const int yi = g_calYear[i];
      const int p  = g_dPrev[i];
      const bool us = (g_dReason[i] == RS_USABLE);
      WriteLine(0, sym + "," + FormatDate(g_cal[i]) + "," + IntegerToString(YEAR_BASE + yi) + "," + GRP_NAME[g_calGrp[i]] + "," +
                   YN(us) + "," + (us ? "NONE" : REASON_TEXT[g_dReason[i]]) + "," +
                   (p >= 0 ? FormatDate(g_cal[p]) : "NA") + "," + IntegerToString(g_dSess[i]));
      g_expDays++;

      if(!us)
         continue;
      const double pc  = g_dOpen[p * N_BND + 4];
      const double o16 = g_dOpen[i * N_BND + 4];
      string line = sym + "," + FormatDate(g_cal[i]) + "," + IntegerToString(YEAR_BASE + yi) + "," + GRP_NAME[g_calGrp[i]] + "," +
                    FormatDate(g_cal[p]) + "," + Px(pc);
      for(int b = 0; b < N_BND; b++)
         line += "," + Px(g_dOpen[i * N_BND + b]);
      for(int w = 0; w < N_WIN; w++)
      {
         const double oc = g_dOpen[i * N_BND + w];
         const double setup  = SetupBp(oc, pc);
         const double follow = FollowBp(o16, oc);
         const bool   zeroSetup = (oc == pc);
         const double score  = ((setup > 0.0) ? 1.0 : -1.0) * follow;
         line += "," + Bp(setup) + "," + Bp(follow) + "," + (zeroSetup ? "NA" : Bp(score));
      }
      WriteLine(1, line);
      g_expRaw++;
   }

   for(int yi = 0; yi < N_YEARS; yi++)
   {
      const int sy = s * N_YEARS + yi;
      const int eo = sy * N_REASON;
      WriteLine(8, sym + "," + IntegerToString(YEAR_BASE + yi) + "," + IntegerToString(g_wdYear[yi]) + "," +
                   IntegerToString(g_exc[eo + RS_CLOSED]) + "," + IntegerToString(g_exc[eo + RS_EARLY]) + "," +
                   IntegerToString(g_exc[eo + RS_DAYAFTER]) + "," + IntegerToString(g_exc[eo + RS_MISSING]) + "," +
                   IntegerToString(g_exc[eo + RS_LOWSESS]) + "," + IntegerToString(g_exc[eo + RS_NOPREV]) + "," +
                   IntegerToString(g_exc[eo + RS_FIRST]) + "," + IntegerToString(g_usableYear[sy]) + "," +
                   FormatDateOrNa(g_firstU[sy]) + "," + FormatDateOrNa(g_lastU[sy]));
      g_expSkips++;
   }
   FlushAll();
}

// Hand-check lines for US500.cash: the first five usable days of 2023
void BuildHandCheck(const int s)
{
   ArrayResize(g_hcLines, 0);
   int found = 0;
   const int yi = 2023 - YEAR_BASE;
   for(int i = g_yrFirst[yi]; i <= g_yrLast[yi] && found < 5; i++)
   {
      if(g_dReason[i] != RS_USABLE)
         continue;
      const int p = g_dPrev[i];
      const double pc  = g_dOpen[p * N_BND + 4];
      const double o16 = g_dOpen[i * N_BND + 4];
      const double oc  = g_dOpen[i * N_BND + 2];                 // W60 cutoff (22:00 server)
      const double setup  = SetupBp(oc, pc);
      const double follow = FollowBp(o16, oc);
      const double score  = ((setup > 0.0) ? 1.0 : -1.0) * follow;
      const int sz = ArraySize(g_hcLines);
      ArrayResize(g_hcLines, sz + 1);
      g_hcLines[sz] = "  " + FormatDate(g_cal[i]) + "  prev " + FormatDate(g_cal[p]) + "  prev_close " + Px(pc) +
                      "  opens 21:00 " + Px(g_dOpen[i * N_BND + 0]) + "  21:30 " + Px(g_dOpen[i * N_BND + 1]) +
                      "  22:00 " + Px(g_dOpen[i * N_BND + 2]) + "  22:30 " + Px(g_dOpen[i * N_BND + 3]) +
                      "  23:00 " + Px(o16) + "   W60: setup " + Bp(setup) + " bp, follow " + Bp(follow) +
                      " bp, score " + (oc == pc ? "NA" : Bp(score)) + " bp";
      found++;
   }
}

//+------------------------------------------------------------------+
//| Symbol processing                                                |
//+------------------------------------------------------------------+
void ResetSymbolState(const int s)
{
   for(int i = 0; i < MAX_WD; i++)
   {
      g_dSess[i]   = 0;
      g_dHave[i]   = 0;
      g_dFull[i]   = false;
      g_dReason[i] = RS_MISSING;
      g_dPrev[i]   = -1;
   }
   ArrayInitialize(g_dOpen, 0.0);
   for(int y = 0; y < N_YEARS; y++)
   {
      const int sy = s * N_YEARS + y;
      g_usableYear[sy] = 0;
      g_firstU[sy] = 0;
      g_lastU[sy]  = 0;
      for(int r = 0; r < N_REASON; r++)
         g_exc[sy * N_REASON + r] = 0;
   }
   for(int w = 0; w < N_WIN; w++)
   {
      g_cN[s * N_WIN + w]    = 0;
      g_cZero[s * N_WIN + w] = 0;
   }
}

void ProcessSymbol(const int s, const string sym, SymRow &row)
{
   InitRow(row, sym);
   g_curSym = s;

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
   g_curDigits = row.digits;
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
      row.status = "NO_M1";
      AddRowIssue(row, "no M1 data found; measurements skipped");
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
   Print("   ", sym, ": first M1 bar on the server ", FormatDT(row.firstServer), " (information only; days are processed from ",
         FormatDate(CAL_START), ")");
   if(row.firstServer < CAL_START)
      AddRowIssue(row, "bars exist before " + FormatDate(CAL_START) + " (first " + FormatDT(row.firstServer) + "); not read, no calendar for them");

   ResetSymbolState(s);
   bool haveFirst = false;
   bool passOos = false;
   bool passTimedOut = false;
   string passIssues = "";

   //--- 5. Year by year, 2018 to 2024
   for(int yi = 0; yi < N_YEARS; yi++)
   {
      if(IsStopped())
      {
         g_stopped = true;
         break;
      }
      const int yr = YEAR_BASE + yi;
      const datetime from = MakeDate(yr, 1, 1);
      datetime to = MakeDate(yr + 1, 1, 1) - 1;
      if(to > g_rangeEnd) to = g_rangeEnd;

      const ulong chunkStart = GetTickCount64();
      MqlRates rates[];
      bool timedOut = false;
      int n = 0;
      if(to < row.firstServer)
         Print("   ", sym, " ", yr, ": before the symbol's first bar, no load");
      else
      {
         Print("   ", sym, " ", yr, ": loading M1 bars (the first load of a symbol can take several minutes) ...");
         n = LoadChunk(sym, from, to, rates, timedOut);
      }
      if(timedOut)
      {
         passTimedOut = true;
         if(StringLen(passIssues) > 0) passIssues += "; ";
         passIssues += IntegerToString(yr) + " copy timed out after " + IntegerToString(InpLoadTimeoutSec) + " s (PARTIAL data)";
      }

      if(n > 0)
      {
         const datetime lastTime = rates[n - 1].time;
         if(lastTime > row.maxRead)
            row.maxRead = lastTime;
         if(lastTime > OOS_LAST_ALLOWED)
         {
            Print("FATAL: ", sym, " ", yr, " returned a bar after the OOS limit (", FormatDT(lastTime), "). Aborting the symbol.");
            passOos = true;
            if(StringLen(passIssues) > 0) passIssues += "; ";
            passIssues += "FATAL: a bar after the OOS limit was returned (" + FormatDT(lastTime) + "); data discarded";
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
            if(StringLen(passIssues) > 0) passIssues += "; ";
            passIssues += IntegerToString(yr) + ": recount differs from the copy count or times not ascending";
         }
         if(!haveFirst)
         {
            haveFirst = true;
            row.firstCopy = rates[0].time;
         }
         row.lastIn = lastTime;
         row.bars += n;
      }

      ExtractYear(rates, n, yi);
      ClassifyYear(s, yi);
      AccumTimeMap(rates, n, yi);
      FinishTimeMap(s, sym, yi);
      ArrayFree(rates);
      Print("   ", sym, " ", yr, ": ", n, " M1 bars   weekdays ", g_wdYear[yi], "  usable ", g_usableYear[s * N_YEARS + yi],
            "  (", (long)(GetTickCount64() - chunkStart) / 1000, " s)");
   }

   //--- 6. Decide the status
   bool loadFailed = false;
   bool mismatch = false;
   if(StringLen(passIssues) > 0)
      AddRowIssue(row, passIssues);
   if(passOos)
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
   else if(passTimedOut)
      loadFailed = true;

   if(row.bars > 0 && !passOos)
   {
      const datetime expectedFirst = (row.firstServer > CAL_START) ? row.firstServer : CAL_START;
      const long diffSec = MathAbs((long)expectedFirst - (long)row.firstCopy);
      const double offsetHours = (double)diffSec / 3600.0;
      if(diffSec >= (long)OFFSET_LIMIT_HRS * 3600)
      {
         mismatch = true;
         AddRowIssue(row, "expected first bar " + FormatDT(expectedFirst) + " (later of server first date and calendar start) differs from the first bar returned " +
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

   row.built = (row.bars > 0 && !passOos && !g_stopped);
   if(passOos)
   {
      for(int w = 0; w < N_WIN; w++)
      {
         g_cN[s * N_WIN + w]    = 0;
         g_cZero[s * N_WIN + w] = 0;
      }
   }

   if(row.built)
   {
      row.weekdays = g_nCal;
      for(int yi = 0; yi < N_YEARS; yi++)
      {
         const int sy = s * N_YEARS + yi;
         row.usable += g_usableYear[sy];
         if(g_firstU[sy] > 0 && (row.firstUsable <= 0 || g_firstU[sy] < row.firstUsable)) row.firstUsable = g_firstU[sy];
         if(g_lastU[sy] > row.lastUsable) row.lastUsable = g_lastU[sy];
      }
      WriteSymbolFiles(s, sym);
      if(sym == "US500.cash")
         BuildHandCheck(s);
   }

   Print(sym, ": ", row.status, "  first server ", FormatDTOrNa(row.firstServer), "  first bar returned ",
         FormatDTOrNa(row.firstCopy), "  M1 bars ", row.bars, "  max time read ", FormatDTOrNa(row.maxRead));
   if(row.built)
      Print("   weekdays ", row.weekdays, ", usable days ", row.usable, " (", DoubleToString(PctOf(row.usable, row.weekdays), 1),
            "%), first usable ", FormatDateOrNa(row.firstUsable), ", last usable ", FormatDateOrNa(row.lastUsable));
}

//+------------------------------------------------------------------+
//| Statistics of the 12 cells and the descriptive splits            |
//+------------------------------------------------------------------+
int g_checkFails = 0;

void FillCostBars()
{
   g_costBar[0]  = InpCost_US100_W120;  g_costBar[1]  = InpCost_US100_W90;
   g_costBar[2]  = InpCost_US100_W60;   g_costBar[3]  = InpCost_US100_W30;
   g_costBar[4]  = InpCost_US500_W120;  g_costBar[5]  = InpCost_US500_W90;
   g_costBar[6]  = InpCost_US500_W60;   g_costBar[7]  = InpCost_US500_W30;
   g_costBar[8]  = InpCost_US2000_W120; g_costBar[9]  = InpCost_US2000_W90;
   g_costBar[10] = InpCost_US2000_W60;  g_costBar[11] = InpCost_US2000_W30;
}

// Mean, sd and z of a sample (z is not defined for n < 2 or sd = 0)
void StatOf(const double &v[], const int n, StatRes &r)
{
   r.n = n;
   r.mean = 0.0;
   r.sd = 0.0;
   r.z = 0.0;
   r.zDef = false;
   if(n <= 0)
      return;
   double mean = 0.0, sd = 0.0, variance = 0.0;
   bool sdOk = false;
   TwoPass(v, n, mean, sd, sdOk, variance);
   r.mean = mean;
   r.sd = sd;
   if(sdOk)
   {
      r.z = mean / (sd / MathSqrt((double)n));
      r.zDef = true;
   }
}

void ComputeCell(const int ci)
{
   const int s = ci / N_WIN;
   const int w = ci % N_WIN;
   CellRes c;
   c.sym = s;
   c.win = w;
   c.n = g_cN[ci];
   c.nZero = g_cZero[ci];
   c.nPos = 0;
   c.nNeg = 0;
   c.sum = 0.0;
   c.mean = 0.0;
   c.sd = 0.0;
   c.z = 0.0;
   c.zDef = false;
   c.zTrim = 0.0;
   c.trimDef = false;
   c.meanW = 0.0;
   c.sdW = 0.0;
   c.agreeTwoWay = true;
   c.hit = 0.0;
   c.dir = 0;
   for(int y = 0; y < N_YEARS; y++)
   {
      c.yrN[y] = 0;
      c.yrSum[y] = 0.0;
      c.yrCounted[y] = false;
      c.yrMatch[y] = false;
   }
   c.yearsCounted = 0;
   c.yearsMatching = 0;
   c.yearsRequired = 0;
   c.yearsOk = false;
   c.costBar = g_costBar[ci];
   c.costOk = false;
   c.zOk = false;
   c.trimWarn = false;
   c.agreeOk = false;
   c.candidate = false;

   const int n = c.n;
   const int base = ci * MAX_WD;
   double sc[];
   ArrayResize(sc, MathMax(n, 1));
   double sum = 0.0;
   for(int k = 0; k < n; k++)
   {
      const double v = g_cSc[base + k];
      sc[k] = v;
      sum += v;
      if(v > 0.0)      c.nPos++;
      else if(v < 0.0) c.nNeg++;
      const int y = g_cYr[base + k];
      if(y >= 0 && y < N_YEARS)
      {
         c.yrN[y]++;
         c.yrSum[y] += v;
      }
   }
   c.sum = sum;

   //--- Mean and sd, two independent ways
   double mean = 0.0, sd = 0.0, variance = 0.0;
   bool   sdOk = false;
   TwoPass(sc, n, mean, sd, sdOk, variance);
   double meanW = 0.0, varW = 0.0;
   Welford(sc, n, meanW, varW);
   c.mean  = mean;
   c.sd    = sd;
   c.meanW = meanW;
   c.sdW   = MathSqrt(varW);
   bool agree = (MathAbs(mean - meanW) <= AGREE_TOL * MathMax(1.0, MathAbs(mean)));
   if(n >= 2 && MathAbs(variance - varW) > AGREE_TOL * MathMax(1.0, MathAbs(variance)))
      agree = false;
   c.agreeTwoWay = agree;

   //--- z and the z bar
   if(sdOk)
   {
      c.z = mean / (sd / MathSqrt((double)n));
      c.zDef = true;
      c.zOk = (MathAbs(c.z) >= InpZBar);
   }
   c.dir = (n > 0) ? ((mean > 0.0) ? 1 : ((mean < 0.0) ? -1 : 0)) : 0;
   const int nz = c.nPos + c.nNeg;
   c.hit = (nz > 0) ? 100.0 * (double)c.nPos / (double)nz : 0.0;

   //--- Trimmed z (flag only): drop ceil(n / 100) days with the largest |score|
   const int kTrim = (n + 99) / 100;
   double tMean = 0.0, tSd = 0.0;
   bool   tDef = false;
   TrimmedStats(sc, n, kTrim, tMean, tSd, tDef);
   if(tDef)
   {
      c.zTrim = tMean / (tSd / MathSqrt((double)(n - kTrim)));
      c.trimDef = true;
   }
   const bool trimPass = (c.trimDef && MathAbs(c.zTrim) >= InpZBar);
   c.trimWarn = (c.zOk && !trimPass);

   //--- Years rule: counted years use the symbol's usable days per year
   for(int y = 0; y < N_YEARS; y++)
   {
      c.yrCounted[y] = (g_usableYear[s * N_YEARS + y] >= InpMinYearDays);
      if(c.yrCounted[y])
         c.yearsCounted++;
      bool match = false;
      if(c.yrN[y] > 0 && c.mean != 0.0)
      {
         const double ym = c.yrSum[y] / (double)c.yrN[y];
         if(ym != 0.0 && ((ym > 0.0) == (c.mean > 0.0)))
            match = true;
      }
      c.yrMatch[y] = match;
      if(match && c.yrCounted[y])
         c.yearsMatching++;
   }
   c.yearsRequired = (2 * c.yearsCounted + 2) / 3;          // ceil(2 x counted / 3)
   c.yearsOk = (c.yearsCounted > 0 && c.yearsMatching >= c.yearsRequired);

   //--- Cost bar
   c.costOk = (n > 0 && MathAbs(mean) >= c.costBar);

   g_cells[ci] = c;
   ArrayFree(sc);
}

// Index agreement per window, then the CANDIDATE flag of every cell
void ComputeWindows()
{
   for(int w = 0; w < N_WIN; w++)
   {
      int cont = 0, rev = 0;
      for(int s = 0; s < N_SYM; s++)
      {
         const int d = g_cells[s * N_WIN + w].dir;
         if(d > 0) cont++;
         else if(d < 0) rev++;
      }
      int maj = 0;
      if(cont >= 2) maj = 1;
      else if(rev >= 2) maj = -1;
      bool majZ = false;
      for(int s = 0; s < N_SYM; s++)
      {
         const CellRes c = g_cells[s * N_WIN + w];
         if(maj != 0 && c.dir == maj && c.zOk)
            majZ = true;
      }
      g_wins[w].cont = cont;
      g_wins[w].rev = rev;
      g_wins[w].majority = maj;
      g_wins[w].majZOk = majZ;
      g_wins[w].agreeOk = (maj != 0 && majZ);

      for(int s = 0; s < N_SYM; s++)
      {
         const int ci = s * N_WIN + w;
         g_cells[ci].agreeOk = (g_wins[w].agreeOk && g_cells[ci].dir == maj);
         g_cells[ci].candidate = (g_cells[ci].zOk && g_cells[ci].yearsOk && g_cells[ci].costOk && g_cells[ci].agreeOk);
      }
   }
}

// Up / down split of the score by the sign of the setup (descriptive only)
void ComputeSides(const int ci)
{
   const int n = g_cN[ci];
   const int base = ci * MAX_WD;
   double up[];
   double dn[];
   ArrayResize(up, MathMax(n, 1));
   ArrayResize(dn, MathMax(n, 1));
   int nu = 0, nd = 0;
   for(int k = 0; k < n; k++)
   {
      if(g_cSu[base + k] > 0.0)
      {
         up[nu] = g_cSc[base + k];
         nu++;
      }
      else
      {
         dn[nd] = g_cSc[base + k];
         nd++;
      }
   }
   StatOf(up, nu, g_ud[ci * 2]);
   StatOf(dn, nd, g_ud[ci * 2 + 1]);
   ArrayFree(up);
   ArrayFree(dn);
}

// Three equal-count bands by |setup| (descriptive only)
void ComputeBands(const int ci)
{
   const int n = g_cN[ci];
   const int base = ci * MAX_WD;
   int ord[];
   ArrayResize(ord, MathMax(n, 1));
   for(int k = 0; k < n; k++)
      ord[k] = k;
   // insertion sort by |setup|; ties keep date order because the comparison is strict
   for(int a = 1; a < n; a++)
   {
      const int key = ord[a];
      const double kv = MathAbs(g_cSu[base + key]);
      int b = a - 1;
      while(b >= 0 && MathAbs(g_cSu[base + ord[b]]) > kv)
      {
         ord[b + 1] = ord[b];
         b--;
      }
      ord[b + 1] = key;
   }

   for(int band = 0; band < 3; band++)
   {
      const int lo = (band * n) / 3;
      const int hi = ((band + 1) * n) / 3;
      const int cnt = hi - lo;
      double vals[];
      ArrayResize(vals, MathMax(cnt, 1));
      for(int k = 0; k < cnt; k++)
         vals[k] = g_cSc[base + ord[lo + k]];
      StatOf(vals, cnt, g_bd[ci * 3 + band]);
      if(cnt > 0)
      {
         g_bdLo[ci * 3 + band] = MathAbs(g_cSu[base + ord[lo]]);
         g_bdHi[ci * 3 + band] = MathAbs(g_cSu[base + ord[hi - 1]]);
      }
      else
      {
         g_bdLo[ci * 3 + band] = 0.0;
         g_bdHi[ci * 3 + band] = 0.0;
      }
      ArrayFree(vals);
   }
   ArrayFree(ord);
}

// Common window 2022.01.01 to 2024.12.31 (descriptive only; gating always uses the full sample)
void ComputeCommon(const int ci)
{
   const int n = g_cN[ci];
   const int base = ci * MAX_WD;
   double vals[];
   ArrayResize(vals, MathMax(n, 1));
   int m = 0;
   for(int k = 0; k < n; k++)
   {
      if(g_cDt[base + k] >= COMMON_START)
      {
         vals[m] = g_cSc[base + k];
         m++;
      }
   }
   StatOf(vals, m, g_cm[ci]);
   g_cmDir[ci] = (m > 0) ? ((g_cm[ci].mean > 0.0) ? 1 : ((g_cm[ci].mean < 0.0) ? -1 : 0)) : 0;
   ArrayFree(vals);
}

void ComputeAll()
{
   for(int ci = 0; ci < N_CELL; ci++)
      ComputeCell(ci);
   ComputeWindows();
   for(int ci = 0; ci < N_CELL; ci++)
   {
      ComputeSides(ci);
      ComputeBands(ci);
      ComputeCommon(ci);
   }
}

//+------------------------------------------------------------------+
//| CSV files                                                        |
//+------------------------------------------------------------------+
bool OpenOutputs(const string stamp)
{
   g_fileNames[0] = "idxevent_days_"    + stamp + ".csv";
   g_fileNames[1] = "idxevent_raw_"     + stamp + ".csv";
   g_fileNames[2] = "idxevent_cells_"   + stamp + ".csv";
   g_fileNames[3] = "idxevent_byyear_"  + stamp + ".csv";
   g_fileNames[4] = "idxevent_windows_" + stamp + ".csv";
   g_fileNames[5] = "idxevent_updown_"  + stamp + ".csv";
   g_fileNames[6] = "idxevent_bands_"   + stamp + ".csv";
   g_fileNames[7] = "idxevent_common_"  + stamp + ".csv";
   g_fileNames[8] = "idxevent_skips_"   + stamp + ".csv";
   g_fileNames[9] = "idxevent_timemap_" + stamp + ".csv";

   g_headers[0] = "symbol,date,year,group,usable,excl_reason,prev_date,session_bars";
   g_headers[1] = "symbol,date,year,group,prev_date,prev_close,o_2100,o_2130,o_2200,o_2230,o_2300,"
                  "W120_setup_bp,W120_follow_bp,W120_score_bp,W90_setup_bp,W90_follow_bp,W90_score_bp,"
                  "W60_setup_bp,W60_follow_bp,W60_score_bp,W30_setup_bp,W30_follow_bp,W30_score_bp";
   g_headers[2] = "symbol,window,n_days,n_setup_zero,mean_score_bp,sd_bp,z,z_trim,n_pos,n_neg,hit_rate_pct,direction,years_counted,"
                  "years_matching,years_required,years_ok,cost_bar_bp,cost_ok,z_ok,trim_warn,agree_ok,candidate";
   g_headers[3] = "symbol,window,year,n_days,mean_score_bp,matches_overall_sign,counted_year";
   g_headers[4] = "window,indices_continuation,indices_reversion,majority_direction,majority_z_ok,agree_ok";
   g_headers[5] = "symbol,window,side,n,mean_score_bp,sd_bp,z";
   g_headers[6] = "symbol,window,band,abs_setup_lo,abs_setup_hi,n,mean_score_bp,z";
   g_headers[7] = "symbol,window,sample,n,mean_score_bp,sd_bp,z,direction";
   g_headers[8] = "symbol,year,weekdays,cal_closed,cal_early,day_after_early,missing_bar,low_session_bars,no_prev_close,first_day,"
                  "usable,first_usable_date,last_usable_date";
   g_headers[9] = "symbol,year,group,days,rank_0930_US,flag";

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

void WriteResultFiles()
{
   const string sampleName = "COMMON_2022_2024";
   const string sideName[2] = {"UP_SETUP", "DOWN_SETUP"};
   const string bandName[3] = {"B1_SMALL", "B2_MID", "B3_LARGE"};

   for(int ci = 0; ci < N_CELL; ci++)
   {
      const CellRes c = g_cells[ci];
      const string sym = SYMS[c.sym];
      const string win = WIN_NAME[c.win];
      const int nz = c.nPos + c.nNeg;
      WriteLine(2, sym + "," + win + "," + IntegerToString(c.n) + "," + IntegerToString(c.nZero) + "," +
                   NumNa(c.n > 0, c.mean, 4) + "," + NumNa(c.n >= 2, c.sd, 4) + "," + NumNa(c.zDef, c.z, 3) + "," +
                   NumNa(c.trimDef, c.zTrim, 3) + "," + IntegerToString(c.nPos) + "," + IntegerToString(c.nNeg) + "," +
                   NumNa(nz > 0, c.hit, 2) + "," + DirText(c.dir) + "," + IntegerToString(c.yearsCounted) + "," +
                   IntegerToString(c.yearsMatching) + "," + IntegerToString(c.yearsRequired) + "," + YN(c.yearsOk) + "," +
                   DoubleToString(c.costBar, 4) + "," + YN(c.costOk) + "," + YN(c.zOk) + "," + YN(c.trimWarn) + "," +
                   YN(c.agreeOk) + "," + YN(c.candidate));

      for(int yi = 0; yi < N_YEARS; yi++)
      {
         WriteLine(3, sym + "," + win + "," + IntegerToString(YEAR_BASE + yi) + "," + IntegerToString(c.yrN[yi]) + "," +
                      NumNa(c.yrN[yi] > 0, (c.yrN[yi] > 0 ? c.yrSum[yi] / (double)c.yrN[yi] : 0.0), 4) + "," +
                      YN(c.yrMatch[yi]) + "," + YN(c.yrCounted[yi]));
      }

      for(int sd = 0; sd < 2; sd++)
      {
         const StatRes r = g_ud[ci * 2 + sd];
         WriteLine(5, sym + "," + win + "," + sideName[sd] + "," + IntegerToString(r.n) + "," + NumNa(r.n > 0, r.mean, 4) + "," +
                      NumNa(r.n >= 2, r.sd, 4) + "," + NumNa(r.zDef, r.z, 3));
      }
      for(int b = 0; b < 3; b++)
      {
         const StatRes r = g_bd[ci * 3 + b];
         WriteLine(6, sym + "," + win + "," + bandName[b] + "," + NumNa(r.n > 0, g_bdLo[ci * 3 + b], 4) + "," +
                      NumNa(r.n > 0, g_bdHi[ci * 3 + b], 4) + "," + IntegerToString(r.n) + "," + NumNa(r.n > 0, r.mean, 4) + "," +
                      NumNa(r.zDef, r.z, 3));
      }
      const StatRes cm = g_cm[ci];
      WriteLine(7, sym + "," + win + "," + sampleName + "," + IntegerToString(cm.n) + "," + NumNa(cm.n > 0, cm.mean, 4) + "," +
                   NumNa(cm.n >= 2, cm.sd, 4) + "," + NumNa(cm.zDef, cm.z, 3) + "," + DirText(g_cmDir[ci]));
   }

   for(int w = 0; w < N_WIN; w++)
   {
      WriteLine(4, WIN_NAME[w] + "," + IntegerToString(g_wins[w].cont) + "," + IntegerToString(g_wins[w].rev) + "," +
                   DirText(g_wins[w].majority) + "," + YN(g_wins[w].majZOk) + "," + YN(g_wins[w].agreeOk));
   }
   FlushAll();
}

//+------------------------------------------------------------------+
//| Experts-tab tables                                               |
//+------------------------------------------------------------------+
void PrintSymbolSummary()
{
   Print("---------------- SYMBOLS ----------------");
   for(int s = 0; s < N_SYM; s++)
   {
      const SymRow r = g_rows[s];
      Print(Pad(r.symbol, 12), " ", Pad(r.status, 11), " first M1 bar (server) ", FormatDTOrNa(r.firstServer), "  usable ", r.usable, " of ",
            r.weekdays, "  first usable ", FormatDateOrNa(r.firstUsable), "  last usable ", FormatDateOrNa(r.lastUsable));
      if(StringLen(r.issues) > 0)
         Print("   issues: ", r.issues);
   }
}

void PrintUsableTable()
{
   Print("---------------- USABLE DAYS PER SYMBOL AND YEAR ----------------");
   Print(Pad("symbol", 12), PadLeft("year", 5), PadLeft("weekd", 7), PadLeft("usable", 7), PadLeft("closed", 7), PadLeft("early", 6),
         PadLeft("dayAft", 7), PadLeft("missBar", 8), PadLeft("lowSess", 8), PadLeft("noPrev", 7), PadLeft("first", 6), "  first usable / last usable");
   for(int s = 0; s < N_SYM; s++)
   {
      if(!g_rows[s].built)
      {
         Print(Pad(SYMS[s], 12), "  (no data processed: ", g_rows[s].status, ")");
         continue;
      }
      for(int yi = 0; yi < N_YEARS; yi++)
      {
         const int sy = s * N_YEARS + yi;
         const int eo = sy * N_REASON;
         Print(Pad(SYMS[s], 12), PadLeft(IntegerToString(YEAR_BASE + yi), 5), PadLeft(IntegerToString(g_wdYear[yi]), 7),
               PadLeft(IntegerToString(g_usableYear[sy]), 7), PadLeft(IntegerToString(g_exc[eo + RS_CLOSED]), 7),
               PadLeft(IntegerToString(g_exc[eo + RS_EARLY]), 6), PadLeft(IntegerToString(g_exc[eo + RS_DAYAFTER]), 7),
               PadLeft(IntegerToString(g_exc[eo + RS_MISSING]), 8), PadLeft(IntegerToString(g_exc[eo + RS_LOWSESS]), 8),
               PadLeft(IntegerToString(g_exc[eo + RS_NOPREV]), 7), PadLeft(IntegerToString(g_exc[eo + RS_FIRST]), 6),
               "  ", FormatDateOrNa(g_firstU[sy]), " / ", FormatDateOrNa(g_lastU[sy]));
      }
   }
}

void PrintTimeMapTable()
{
   Print("---------------- TIME-MAP CHECK (report only, never excludes a day): rank of 16:30 server = 09:30 New York ----------------");
   if(g_tmN == 0)
   {
      Print("  no usable days, no rows");
      return;
   }
   const int shown = MathMin(g_tmN, MAX_TM);
   for(int i = 0; i < shown; i++)
   {
      Print("  ", Pad(SYMS[g_tmSym[i]], 12), " ", g_tmYear[i], "  ", Pad(GRP_NAME[g_tmGrp[i]], 16), " days ", PadLeft(IntegerToString(g_tmDays[i]), 4),
            "  rank ", PadLeft(IntegerToString(g_tmRank[i]), 3), "  ", g_tmFlag[i]);
   }
   if(g_tmN > MAX_TM)
      Print("  (only the first ", MAX_TM, " rows are listed here; all rows are in the CSV)");
   Print("  TIME_MAP_SUSPECT groups: ", g_tmSuspect);
}

void PrintWindowTable()
{
   Print("---------------- INDEX AGREEMENT PER WINDOW ----------------");
   Print(Pad("window", 8), PadLeft("cont", 6), PadLeft("rev", 6), "  ", Pad("majority", 14), Pad("majZ_ok", 9), "agree_ok");
   for(int w = 0; w < N_WIN; w++)
      Print(Pad(WIN_NAME[w], 8), PadLeft(IntegerToString(g_wins[w].cont), 6), PadLeft(IntegerToString(g_wins[w].rev), 6), "  ",
            Pad(DirText(g_wins[w].majority), 14), Pad(YN(g_wins[w].majZOk), 9), YN(g_wins[w].agreeOk));
}

void PrintCellTable()
{
   Print("---------------- THE 12 CELLS (score_bp = sign(setup) x follow; positive = continuation) ----------------");
   Print(Pad("symbol", 12), Pad("win", 6), PadLeft("n", 6), PadLeft("zeroSet", 8), PadLeft("mean_bp", 10), PadLeft("sd_bp", 9), PadLeft("z", 8),
         PadLeft("z_trim", 8), PadLeft("hit%", 7), "  ", Pad("direction", 14), PadLeft("yrs", 6), PadLeft("costbar", 9),
         "  zOK yrOK costOK agrOK trimW CAND");
   for(int ci = 0; ci < N_CELL; ci++)
   {
      const CellRes c = g_cells[ci];
      const int nz = c.nPos + c.nNeg;
      Print(Pad(SYMS[c.sym], 12), Pad(WIN_NAME[c.win], 6), PadLeft(IntegerToString(c.n), 6), PadLeft(IntegerToString(c.nZero), 8),
            PadLeft(NumNa(c.n > 0, c.mean, 4), 10), PadLeft(NumNa(c.n >= 2, c.sd, 3), 9), PadLeft(NumNa(c.zDef, c.z, 2), 8),
            PadLeft(NumNa(c.trimDef, c.zTrim, 2), 8), PadLeft(NumNa(nz > 0, c.hit, 1), 7), "  ", Pad(DirText(c.dir), 14),
            PadLeft(IntegerToString(c.yearsMatching) + "/" + IntegerToString(c.yearsCounted) + "(" + IntegerToString(c.yearsRequired) + ")", 8),
            PadLeft(DoubleToString(c.costBar, 4), 9), "   ", YN(c.zOk), "    ", YN(c.yearsOk), "     ", YN(c.costOk), "      ",
            YN(c.agreeOk), "     ", YN(c.trimWarn), "     ", YN(c.candidate));
   }
}

void PrintUpDownTable()
{
   Print("---------------- UP / DOWN SPLIT (descriptive, never gates) ----------------");
   for(int ci = 0; ci < N_CELL; ci++)
   {
      const StatRes u = g_ud[ci * 2];
      const StatRes d = g_ud[ci * 2 + 1];
      Print(Pad(SYMS[ci / N_WIN], 12), Pad(WIN_NAME[ci % N_WIN], 6), " UP_SETUP n ", PadLeft(IntegerToString(u.n), 5), " mean ",
            PadLeft(NumNa(u.n > 0, u.mean, 3), 8), " z ", PadLeft(NumNa(u.zDef, u.z, 2), 7), "   DOWN_SETUP n ", PadLeft(IntegerToString(d.n), 5),
            " mean ", PadLeft(NumNa(d.n > 0, d.mean, 3), 8), " z ", PadLeft(NumNa(d.zDef, d.z, 2), 7));
   }
}

void PrintCandidates()
{
   Print("---------------- CANDIDATE CELLS (a lead, never an edge) ----------------");
   int cnt = 0;
   for(int ci = 0; ci < N_CELL; ci++)
   {
      const CellRes c = g_cells[ci];
      if(!c.candidate)
         continue;
      cnt++;
      Print("  CANDIDATE: ", SYMS[c.sym], " ", WIN_NAME[c.win], "  ", DirText(c.dir), "  mean ", DoubleToString(c.mean, 4), " bp, z ",
            DoubleToString(c.z, 2), ", n ", c.n);
   }
   if(cnt == 0)
      Print("  none");
}

void PrintHandCheck()
{
   Print("---------------- HAND-CHECK ----------------");
   Print("First usable day per symbol:");
   for(int s = 0; s < N_SYM; s++)
      Print("  ", Pad(SYMS[s], 12), FormatDateOrNa(g_rows[s].firstUsable));
   Print("US500.cash, first five usable days of 2023 (prices are opens of the M1 bars at the server times shown):");
   if(ArraySize(g_hcLines) == 0)
      Print("  (none available)");
   for(int i = 0; i < ArraySize(g_hcLines); i++)
      Print(g_hcLines[i]);

   const int ci = 1 * N_WIN + 2;                 // US500.cash W60
   const CellRes c = g_cells[ci];
   Print("Full cell computation, US500.cash W60: n = ", c.n, "  zero-setup days = ", c.nZero, "  sum(score) = ", DoubleToString(c.sum, 6),
         "  mean = ", DoubleToString(c.mean, 6), "  sd = ", DoubleToString(c.sd, 6), "  z = ", NumNa(c.zDef, c.z, 4));
   Print("   second method (Welford): mean = ", DoubleToString(c.meanW, 6), ", sd = ", DoubleToString(c.sdW, 6),
         "   z from n, mean, sd: ", (c.n >= 2 && c.sd > 0.0 ? DoubleToString(c.mean / (c.sd / MathSqrt((double)c.n)), 4) : "NA"));
}

//+------------------------------------------------------------------+
//| CHECKS and ATTENTION                                             |
//+------------------------------------------------------------------+
void Chk(const bool ok, const string text)
{
   Print(text, "  -> ", (ok ? "PASS" : "FAIL"));
   if(!ok)
   {
      g_checkFails++;
      AddAttention("CHECK FAILED: " + text);
   }
}

void CollectAttention()
{
   for(int s = 0; s < N_SYM; s++)
   {
      const SymRow r = g_rows[s];
      if(r.status != "OK")
         AddAttention(SYMS[s] + ": status " + r.status + (StringLen(r.issues) > 0 ? " (" + r.issues + ")" : ""));
      else if(StringLen(r.issues) > 0)
         AddAttention(SYMS[s] + ": " + r.issues);
      if(r.built && r.usable < MIN_USABLE_FLOOR)
         AddAttention(SYMS[s] + ": only " + IntegerToString(r.usable) + " usable days (fewer than " + IntegerToString(MIN_USABLE_FLOOR) + ")");
      if(r.built)
      {
         const int counted = g_cells[s * N_WIN].yearsCounted;
         if(counted != EXPECT_YEARS[s])
            AddAttention(SYMS[s] + ": counted years " + IntegerToString(counted) + " differs from the expected " + IntegerToString(EXPECT_YEARS[s]));
      }
      else
         AddAttention(SYMS[s] + ": no data processed, its 4 cells are empty");
   }
   if(g_tmSuspect > 0)
      AddAttention(IntegerToString(g_tmSuspect) + " TIME_MAP_SUSPECT group(s); see the time-map table");
   if(g_stopped)
      AddAttention("the script was stopped by the user; the results are incomplete");
}

void PrintChecks()
{
   Print("---------------- CHECKS ----------------");

   //--- OOS seal
   datetime overallMax = 0;
   bool oosOk = true;
   for(int s = 0; s < N_SYM; s++)
   {
      if(g_rows[s].maxRead > overallMax) overallMax = g_rows[s].maxRead;
      if(g_rows[s].maxRead > OOS_LAST_ALLOWED) oosOk = false;
      if(g_rows[s].maxRead > 0)
         Print(SYMS[s], " max bar time READ = ", FormatDT(g_rows[s].maxRead), "  (limit ", TimeToString(OOS_LAST_ALLOWED, TIME_DATE | TIME_SECONDS),
               ")  -> ", (g_rows[s].maxRead <= OOS_LAST_ALLOWED ? "PASS" : "FAIL"));
      else
         Print(SYMS[s], " max bar time READ = n/a (no bar read)");
   }
   Chk(oosOk && overallMax <= OOS_LAST_ALLOWED, "OOS seal (all 3 symbols): overall max bar time READ = " + (overallMax > 0 ? FormatDT(overallMax) : "n/a") +
                                                ", limit " + TimeToString(OOS_LAST_ALLOWED, TIME_DATE | TIME_SECONDS));

   //--- Time and calendar
   Chk(g_selfTestOk, "Time-conversion self-test (" + IntegerToString(g_selfTestCount) + " vectors, run at start-up)");
   Chk(g_dowOk, "Day-of-week formula agrees with MT5's own date functions");
   Chk(ArraySize(CLOSED_DAYS) == 66 && g_calClosedCount == 66,
       "Closed list has 66 entries (" + IntegerToString(ArraySize(CLOSED_DAYS)) + " listed, " + IntegerToString(g_calClosedCount) + " matched a calendar weekday)");
   Chk(ArraySize(EARLY_DAYS) == 15 && g_calEarlyCount == 15,
       "Early-close list has 15 entries (" + IntegerToString(ArraySize(EARLY_DAYS)) + " listed, " + IntegerToString(g_calEarlyCount) + " matched a calendar weekday)");
   Chk(g_calNonWeekday == 0, "All calendar list dates are Monday to Friday: " + IntegerToString(g_calNonWeekday) + " exceptions");
   Chk(g_boundDateBad == 0, "Every boundary and session time falls on its own server date: " + IntegerToString(g_boundDateBad) + " exceptions");
   Chk(g_boundNonPos == 0, "Every boundary price positive: " + IntegerToString(g_boundNonPos) + " zero or negative opens (treated as missing)");
   Chk(g_prevBad == 0, "Previous close date is before the day and never a closed-list date: " + IntegerToString(g_prevBad) + " exceptions");

   //--- Day accounting
   int builtCount = 0;
   long totalUsable = 0;
   int badYear = 0;
   int badCell = 0;
   for(int s = 0; s < N_SYM; s++)
   {
      if(!g_rows[s].built)
         continue;
      builtCount++;
      totalUsable += g_rows[s].usable;
      for(int yi = 0; yi < N_YEARS; yi++)
      {
         int sum = 0;
         for(int r = 0; r < N_REASON; r++)
            sum += g_exc[(s * N_YEARS + yi) * N_REASON + r];
         if(sum != g_wdYear[yi])
            badYear++;
      }
      for(int w = 0; w < N_WIN; w++)
      {
         if(g_cN[s * N_WIN + w] + g_cZero[s * N_WIN + w] != g_rows[s].usable)
            badCell++;
      }
   }
   Chk(badYear == 0, "Usable + every exclusion count equals weekdays for every symbol-year: " + IntegerToString(badYear) + " errors");
   Chk(badCell == 0, "Cell days + zero-setup days equal the symbol's usable days for every cell: " + IntegerToString(badCell) + " errors");

   //--- Cells and statistics
   Chk(N_CELL == 12 && N_SYM * N_WIN == 12 && N_WIN == 4, "Exactly 12 gating cells and 4 window rows");
   int agreeBad = 0, yrSumBad = 0;
   for(int ci = 0; ci < N_CELL; ci++)
   {
      int ys = 0;
      for(int y = 0; y < N_YEARS; y++)
         ys += g_cells[ci].yrN[y];
      if(ys != g_cells[ci].n) yrSumBad++;
      if(!g_cells[ci].agreeTwoWay) agreeBad++;
   }
   Chk(agreeBad == 0, "Mean and variance: two-pass vs Welford agree to " + DoubleToString(AGREE_TOL, 10) + " for every cell: " + IntegerToString(agreeBad) + " disagree");
   Chk(yrSumBad == 0, "Yearly day counts sum to n for every cell: " + IntegerToString(yrSumBad) + " errors");

   //--- CSV row counts
   long expected[N_FILES];
   expected[0] = (long)builtCount * g_nCal;
   expected[1] = totalUsable;
   expected[2] = 12;
   expected[3] = 84;
   expected[4] = 4;
   expected[5] = 24;
   expected[6] = 36;
   expected[7] = 12;
   expected[8] = (long)builtCount * N_YEARS;
   expected[9] = g_tmN;
   const string names[N_FILES]  = {"days", "raw", "cells", "byyear", "windows", "updown", "bands", "common", "skips", "timemap"};
   int csvBad = 0;
   for(int i = 0; i < N_FILES; i++)
   {
      const bool ok = (g_rows_[i] == expected[i]);
      if(!ok) csvBad++;
      Print("   CSV ", Pad(names[i], 8), " rows written ", PadLeft(IntegerToString((int)g_rows_[i]), 6), "  expected ", PadLeft(IntegerToString((int)expected[i]), 6),
            "  -> ", (ok ? "PASS" : "FAIL"));
   }
   Chk(csvBad == 0, "CSV row counts equal the rows expected: " + IntegerToString(csvBad) + " files differ");
}

void PrintAttention()
{
   Print("---------------- ATTENTION ----------------");
   if(ArraySize(g_attention) == 0)
   {
      Print("  none");
      return;
   }
   for(int i = 0; i < ArraySize(g_attention); i++)
      Print("  ATTENTION: ", g_attention[i]);
}

//+------------------------------------------------------------------+
//| Script entry                                                     |
//+------------------------------------------------------------------+
void OnStart()
{
   const ulong scriptStart = GetTickCount64();

   Print("==================================================================");
   Print("Index Event Study v1.00 | M1 | MEASUREMENT ONLY, NO TRADING | 3 indices x 4 windows = 12 cells | in-sample only");
   Print("All timestamps are raw broker SERVER time as returned by MT5, unless a line says New York. Server = New York + 7 h (US rule).");

   g_rangeEnd = OOS_LAST_ALLOWED;
   Print("Calendar start ", FormatDate(CAL_START), ", end clamp ", TimeToString(g_rangeEnd, TIME_DATE | TIME_SECONDS), " (hard OOS limit)");
   if(InpZBar <= 0.0 || InpMinSessionBars < 1 || InpMinSessionBars > 390 || InpMinYearDays < 1 || InpTopN < 1 || InpMinGrpDays < 1 ||
      InpLoadTimeoutSec < 1)
   {
      Print("ERROR: an input is out of range (InpZBar > 0, 1 <= InpMinSessionBars <= 390, the other counts >= 1). Aborting.");
      return;
   }
   FillCostBars();

   g_dowOk = CheckDayOfWeekFormula();
   if(!g_dowOk)
   {
      Print("ERROR: the day-of-week formula disagrees with MT5's own date functions. Aborting.");
      return;
   }
   if(!RunTimeSelfTest())
   {
      Print("ERROR: the time-conversion self-test failed. Aborting before any history is read.");
      return;
   }

   BuildCalendar();
   Print("Calendar: ", g_nCal, " weekdays, ", g_calClosedCount, " closed (list ", ArraySize(CLOSED_DAYS), "), ", g_calEarlyCount, " early closes (list ",
         ArraySize(EARLY_DAYS), ")");
   Print("Terminal 'Max bars in chart' (TERMINAL_MAXBARS) = ", TerminalInfoInteger(TERMINAL_MAXBARS));

   for(int s = 0; s < N_SYM; s++)
      InitRow(g_rows[s], SYMS[s]);
   ArrayInitialize(g_exc, 0);
   ArrayInitialize(g_usableYear, 0);
   ArrayInitialize(g_cN, 0);
   ArrayInitialize(g_cZero, 0);
   ArrayInitialize(g_firstU, 0);
   ArrayInitialize(g_lastU, 0);

   if(!OpenOutputs(BuildStamp()))
      return;

   //--- One symbol at a time
   for(int s = 0; s < N_SYM; s++)
   {
      if(IsStopped())
      {
         g_stopped = true;
         Print("Script stopped by the user. Finished symbols are already in the CSV files.");
         break;
      }
      const ulong symStart = GetTickCount64();
      Print("======== [", s + 1, "/", N_SYM, "] ", SYMS[s], "  (elapsed ", (long)(GetTickCount64() - scriptStart) / 1000, " s) ========");
      SymRow row;
      ProcessSymbol(s, SYMS[s], row);
      g_rows[s] = row;
      FlushAll();
      Print("======== ", SYMS[s], " finished in ", (long)(GetTickCount64() - symStart) / 1000, " s  (run total ",
            (long)(GetTickCount64() - scriptStart) / 1000, " s) ========");
   }

   //--- The 12 cells and the descriptive splits
   ComputeAll();
   WriteResultFiles();
   CloseOutputs();

   PrintSymbolSummary();
   PrintUsableTable();
   PrintTimeMapTable();
   PrintWindowTable();
   PrintCellTable();
   PrintUpDownTable();
   PrintCandidates();
   PrintHandCheck();
   CollectAttention();
   PrintChecks();
   PrintAttention();

   for(int i = 0; i < N_FILES; i++)
      Print("CSV: ", g_fileNames[i], "  (", g_rows_[i], " data rows)");
   Print("Location: ", TerminalInfoString(TERMINAL_DATA_PATH), "\\MQL5\\Files\\");
   Print("Total run time: ", (long)(GetTickCount64() - scriptStart) / 1000, " s");
   Print("Measurement only. Candidates are leads, not edges. Interpretation stays in the Planning chat.");
   Print("==================================================================");
}
