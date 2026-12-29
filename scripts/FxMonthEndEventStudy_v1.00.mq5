//+------------------------------------------------------------------+
//|  FxMonthEndEventStudy.mq5                                        |
//|  Month-end hedge-reset event study (SCRIPT). Step 3 of 3.        |
//|  MEASUREMENT ONLY. No trading, no indicators, no chart changes.  |
//|                                                                  |
//|  v1.00  Reuses, unchanged, the time-conversion functions, the    |
//|         21-vector start-up self-test, the mismatch classification|
//|         with its cross-check, ForceSync / LoadChunk and the OOS  |
//|         clamp of FxDataCheck v1.00, and the statistics, pass-rule|
//|         and CSV conventions of FxFixEventStudy v1.00.            |
//|                                                                  |
//|  QUESTION                                                        |
//|    Does the dollar move against the S&P's monthly direction      |
//|    around the 4pm London fix on the last weekday of the month?   |
//|    S&P up over the month -> USD sold; S&P down -> USD bought.    |
//|                                                                  |
//|  PRE-REGISTERED DESIGN (fixed in code)                           |
//|    Pairs (7): EURUSD GBPUSD AUDUSD NZDUSD USDJPY USDCAD USDCHF  |
//|    Events: last Monday-Friday London date of each month,         |
//|            2021-04 to 2024-12 = 45 events per pair.              |
//|    Prices: OPEN of the M1 bar whose open time equals the         |
//|            boundary's server time exactly (London 12:00 14:00   |
//|            15:00 15:55 16:05 17:00 18:00 20:00 = P1..P8).        |
//|    USD move (pips) = s * (B - A) / pip, s = -1 for EURUSD GBPUSD|
//|            AUDUSD NZDUSD, s = +1 for USDJPY USDCAD USDCHF.       |
//|                                                                  |
//|  S&P SIGN (US500.cash, closes only)                              |
//|    close(date) = OPEN of the M1 bar at 23:00 server time.        |
//|    D = the weekday before E; P = last weekday of previous month. |
//|    sp_ret_pct = (close(D) / close(P) - 1) * 100.                 |
//|    Missing 23:00 bar: use the most recent EARLIER weekday that   |
//|    has one (at most 5 weekdays back), flag sp_fallback = Y.      |
//|    Nothing from day E is ever used. Exactly 0 -> NO_SP_SIGN.     |
//|                                                                  |
//|  TEST A (84 cells, reversion check on month-end days)            |
//|    Setups S4H P1->P4, S2H P2->P4, S1H P3->P4.                    |
//|    Follows FWIN P4->P5, F1H P5->P6, F2H P5->P7, F4H P5->P8.      |
//|    scoreA = -sign(setup move) * follow move. Positive mean =     |
//|    REVERSION, negative = CONTINUATION. A setup move of exactly 0 |
//|    (whole points) excludes the event from that cell and is       |
//|    counted. Bar: |z| >= InpZBarA (3.43).                         |
//|  TEST B (35 cells, S&P-sign rule)                                |
//|    Slices PRE1H P3->P4, FWIN P4->P5, F1H P5->P6, F2H P5->P7,     |
//|    F4H P5->P8. scoreB = -sp_sign * usd_move(slice). Positive     |
//|    mean = RULE confirmed, negative = WRONG_WAY. Bar: z >=        |
//|    InpZBarB (3.19), one-sided in the RULE direction.             |
//|  The two tests are never pooled.                                 |
//|                                                                  |
//|  EXCLUSIONS (logged)                                             |
//|    MISSING_BAR  any of the 8 FX boundary bars absent (pair+event)|
//|    NO_SP_SIGN   S&P inputs not found even with the fallback, or  |
//|                 the S&P return is exactly 0 (excluded from      |
//|                 Test B only; Test A does not need the sign)      |
//|    Mismatch days are KEPT and flagged.                           |
//|                                                                  |
//|  PASS RULES (fixed)                                              |
//|    trim       drop ceil(n/100) events with the largest |score|;  |
//|               TRIM_WARN if the z bar passes but the trimmed z    |
//|               does not (flag only)                               |
//|    years rule 3 of 4 years (2021 has 9 events); a year matches  |
//|               if its mean has the sign of the overall mean       |
//|               (a zero mean never matches)                        |
//|    cost bar   A: |mean| >= bar.  B: mean > 0 AND mean >= bar.    |
//|    pair rule  A: per combo, >= 5 of 7 pairs share a direction    |
//|                  and one of them has |z| >= bar.                 |
//|               B: per slice, >= 5 of 7 pairs have a positive mean |
//|                  and one of them has z >= bar.                   |
//|    CANDIDATE  z bar, years rule, cost bar and pair rule all hold.|
//|               A candidate is a lead, not an edge. A Test B cell  |
//|               that goes strongly the wrong way is never one.     |
//|    cell_in_majority (Test A, informational only): Y if the       |
//|               cell's direction equals its combo's majority.      |
//|                                                                  |
//|  The script never fills or repairs a bar, never moves an event   |
//|  and never reads a bar after 2024.12.31 23:59:59 server time     |
//|  (hard clamp, all 8 symbols).                                    |
//|                                                                  |
//|  OUTPUT (MQL5/Files, stamp YYYYMMDD_HHMM)                        |
//|    monthend_events_* monthend_raw_* monthend_A_cells_*           |
//|    monthend_A_byyear_* monthend_A_combos_* monthend_B_cells_*    |
//|    monthend_B_byyear_* monthend_B_slices_* monthend_skips_*      |
//|  Events file is written after the US500 stage; raw and skips     |
//|  rows are appended as each pair finishes; cells, byyear, combos  |
//|  and slices are written at the END (the pair rules need all 7).  |
//+------------------------------------------------------------------+
#property copyright "FX month-end event study"
#property version   "1.00"
#property description "Month-end hedge-reset event study. Measurement only, no trading."
#property script_show_inputs

//--- Hard OOS limit: no bar opened after this time may be read.
const datetime OOS_LAST_ALLOWED = D'2024.12.31 23:59:59';

const string   INDEX_SYMBOL = "US500.cash";

#define N_PAIRS        7
#define N_BOUND        8
#define N_SETUP        3
#define N_FOLLOW       4
#define N_COMBO        12
#define N_CELLS_A      84
#define N_SLICE        5
#define N_CELLS_B      35
#define N_YEARS        4         // 2021 .. 2024
#define YEAR_BASE      2021
#define N_EVENTS       45        // 2021-04 .. 2024-12
#define SP_FALLBACK_MAX 5        // weekdays searched back for a US500 23:00 bar
#define SP_CLOSE_SECS  82800     // 23:00 server = 16:00 New York, all year
#define SYNC_PROBE_DAYS 7        // size of the small sync copy, ending at the clamp
#define AGREE_TOL      1.0e-9    // two-way mean / variance agreement
#define HC_EVENTS      5         // events printed in the hand-check
#define N_FILES        9
#define YEARS_REQUIRED 3
#define SP_PLAUS_LO    2500.0
#define SP_PLAUS_HI    8000.0

const string PAIRS[7]      = {"EURUSD", "GBPUSD", "AUDUSD", "NZDUSD", "USDJPY", "USDCAD", "USDCHF"};
const int    PAIR_SIGN[7]  = {-1, -1, -1, -1, 1, 1, 1};                       // USD-move sign s
const double COST_BAR[7]   = {1.05, 1.50, 1.20, 1.65, 1.82, 1.68, 1.25};      // pips = 1.5 x round trip
//--- Generous plausible price range per pair (check only, nothing is skipped because of it)
const double PLAUS_LO[7]   = {0.80, 1.00, 0.50, 0.45, 90.0, 1.00, 0.75};
const double PLAUS_HI[7]   = {1.60, 2.20, 1.10, 1.00, 170.0, 1.60, 1.15};

//--- Boundaries P1..P8: London clock time and output name
const int    BOUND_HH[8]   = {12, 14, 15, 15, 16, 17, 18, 20};
const int    BOUND_MM[8]   = {0, 0, 0, 55, 5, 0, 0, 0};
const string BOUND_LABEL[8] = {"12:00", "14:00", "15:00", "15:55", "16:05", "17:00", "18:00", "20:00"};
const string BOUND_NAME[8]  = {"p_1200", "p_1400", "p_1500", "p_1555", "p_1605", "p_1700", "p_1800", "p_2000"};

//--- Test A: setups end at P4, follows start at P4 or P5
const string SETUP_NAME[3]  = {"S4H", "S2H", "S1H"};
const int    SETUP_FROM[3]  = {0, 1, 2};
const int    SETUP_TO       = 3;
const string FOLLOW_NAME[4] = {"FWIN", "F1H", "F2H", "F4H"};
const int    FOLLOW_FROM[4] = {3, 4, 4, 4};
const int    FOLLOW_TO[4]   = {4, 5, 6, 7};

//--- Test B slices (indices into the 8 boundaries)
const string SLICE_NAME[5]  = {"PRE1H", "FWIN", "F1H", "F2H", "F4H"};
const int    SLICE_FROM[5]  = {2, 3, 4, 4, 4};
const int    SLICE_TO[5]    = {3, 4, 5, 6, 7};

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
input group "=== Pre-registered bars (cells, events, exclusions and cost bars are fixed in code) ==="
input double   InpZBarA          = 3.43;    // Test A: |z| bar (two-sided p = 0.05 / 84)
input double   InpZBarB          = 3.19;    // Test B: z bar in the RULE direction (p = 0.05 / 35)

input group "=== Housekeeping ==="
input int      InpLoadTimeoutSec = 120;     // Max seconds to wait per step, per symbol-year chunk


//=== Data structures =================================================

struct PairRow
{
   string   symbol;
   string   status;          // OK, LOAD_FAILED, NO_IS_DATA
   string   issues;
   int      digits;
   double   point;
   double   pip;             // 10 * point
   datetime firstServer;
   datetime maxRead;         // latest bar time read, 0 = none
   long     bars;
   bool     recountOk;
   int      nMissing;        // events with MISSING_BAR
   int      nNoSign;         // events NOT missing but with no S&P sign
   int      nUsedA;
   int      nUsedB;
   int      priceBad;
   bool     done;
};

// One cell. Test A: setup x follow. Test B: slice stored in 'follow', setup = 0.
struct CellRes
{
   int      pair;
   int      setup;
   int      follow;
   int      n;
   int      nSetupZero;
   int      nPos;
   int      nNeg;
   int      nZero;
   double   sum;
   double   mean;
   double   sd;
   double   z;
   double   zTrim;
   double   hitRate;
   double   meanW;
   double   sdW;
   bool     zDef;
   bool     trimDef;
   bool     agree;
   int      yrN[N_YEARS];
   double   yrSum[N_YEARS];
   int      yearsInSample;
   int      yearsMatching;
   int      yearsRequired;
   bool     yearsOk;
   bool     costOk;
   bool     zPass;
   bool     trimWarn;
   bool     comboOk;         // Test A combo pair rule / Test B slice pair rule
   bool     candidate;
   bool     inMajority;      // Test A informational only
   int      dir;             // A: +1 REVERSION, -1 CONTINUATION. B: +1 RULE, -1 WRONG_WAY. 0 = n/a
};

struct ComboRes
{
   int      setup;
   int      follow;
   int      nRev;
   int      nCont;
   int      majority;
   int      nZinMaj;
   bool     ok;
};

struct SliceRes
{
   int      slice;
   int      nPos;
   int      nNeg;
   int      nZpos;
   bool     ok;
};


//=== Global state (g_ prefix) ========================================
PairRow     g_pairs[];
CellRes     g_cellsA[];                  // index = pair * 12 + setup * 4 + follow
CellRes     g_cellsB[];                  // index = pair * 5 + slice
ComboRes    g_combos[];                  // index = setup * 4 + follow
SliceRes    g_slices[];

datetime    g_rangeEnd = 0;
datetime    g_yStart[];                  // Jan 1 of each year, plus one after the last

//--- The 45 events
datetime    g_eE[];                      // event date (London = server date)
datetime    g_eD[];                      // requested D
datetime    g_eP[];                      // requested P
datetime    g_eDu[];                     // D date actually used (0 = none)
datetime    g_ePu[];                     // P date actually used (0 = none)
double      g_eClD[];
double      g_eClP[];
double      g_eRet[];                    // sp_ret_pct
int         g_eSign[];                   // +1, -1, 0 = NO_SP_SIGN
bool        g_eFb[];                     // sp_fallback
bool        g_eMis[];                    // mismatch day
int         g_eYi[];                     // year index 0..3
datetime    g_eBound[];                  // [e * 8 + b] = SERVER time of the London boundary
int         g_evYear[];                  // events per year
bool        g_eHasSp[];                  // both closes found

//--- US500 23:00 opens
datetime    g_spT[];
double      g_spO[];
int         g_nSp = 0;
int         g_spDigits = 2;
datetime    g_spMaxRead = 0;
long        g_spBars = 0;
bool        g_spRecountOk = true;
bool        g_spOk = false;
string      g_spIssues = "";

//--- Calendar / self-test results
bool        g_selfTestOk    = false;
int         g_selfTestCount = 0;
int         g_calDisagree   = 0;
int         g_boundDateBad  = 0;
int         g_lastWdBad     = 0;         // events that are not the last weekday of their month
int         g_dpBad         = 0;         // D not before E, or P not in the previous month

//--- Per pair-event outcome: 0 used, 1 missing bar, 2 no S&P sign (used in A only)
int         g_out[N_PAIRS][N_EVENTS];

//--- Used events of the pair being processed
int         g_uEv[];
double      g_uPx[];                     // [k * 8 + boundary]
int         g_nUsed = 0;

//--- Hand-check
string      g_hcLines[];
string      g_priceBadText[];
int         g_agreeBad = 0;

//--- Outputs
int         g_h[N_FILES];
string      g_fileNames[N_FILES];
long        g_rowsEvents = 0, g_rowsRaw = 0, g_rowsACells = 0, g_rowsAYear = 0, g_rowsACombos = 0;
long        g_rowsBCells = 0, g_rowsBYear = 0, g_rowsBSlices = 0, g_rowsSkips = 0;
long        g_expRaw = 0, g_expAYear = 0, g_expBYear = 0;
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

//=== Small helpers (as in the daily-fix study) ===
string YN(const bool b)
{
   return b ? "Y" : "N";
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

double UsdMovePips(const int p, const double a, const double b)
{
   const long pts = (long)MathRound((b - a) / g_pairs[p].point);
   if(pts == 0)
      return 0.0;
   return (double)PAIR_SIGN[p] * (b - a) / g_pairs[p].pip;
}

bool YearMatches(const CellRes &c, const int y)
{
   if(c.yrN[y] <= 0 || c.n <= 0)
      return false;
   const double m = c.yrSum[y] / (double)c.yrN[y];
   if(m == 0.0 || c.mean == 0.0)
      return false;
   return ((m > 0.0) == (c.mean > 0.0));
}


string DirTextA(const int dir)
{
   if(dir > 0) return "REVERSION";
   if(dir < 0) return "CONTINUATION";
   return "n/a";
}

string DirTextB(const int dir)
{
   if(dir > 0) return "RULE";
   if(dir < 0) return "WRONG_WAY";
   return "n/a";
}

string MajorityText(const int dir)
{
   if(dir > 0) return "REVERSION";
   if(dir < 0) return "CONTINUATION";
   return "NONE";
}

// "2021-04" for the month of an event date
string MonthLabel(const datetime d)
{
   MqlDateTime dt;
   TimeToStruct(d, dt);
   return StringFormat("%04d-%02d", dt.year, dt.mon);
}

// Exact index of t in an ascending datetime array, or -1
int FindDt(const datetime &arr[], const int n, const datetime t)
{
   int lo = 0;
   int hi = n;
   while(lo < hi)
   {
      const int mid = (lo + hi) / 2;
      if(arr[mid] < t)
         lo = mid + 1;
      else
         hi = mid;
   }
   if(lo < n && arr[lo] == t)
      return lo;
   return -1;
}


//+------------------------------------------------------------------+
//| BuildEvents - the 45 month-end events and the SERVER time of     |
//| each of the 8 boundaries, converted one boundary at a time with  |
//| the data check's functions.                                      |
//+------------------------------------------------------------------+
bool BuildEvents()
{
   ArrayResize(g_yStart, N_YEARS + 1);
   for(int i = 0; i <= N_YEARS; i++)
      g_yStart[i] = MakeDate(YEAR_BASE + i, 1, 1);

   ArrayResize(g_eE,    N_EVENTS);
   ArrayResize(g_eD,    N_EVENTS);
   ArrayResize(g_eP,    N_EVENTS);
   ArrayResize(g_eDu,   N_EVENTS);
   ArrayResize(g_ePu,   N_EVENTS);
   ArrayResize(g_eClD,  N_EVENTS);
   ArrayResize(g_eClP,  N_EVENTS);
   ArrayResize(g_eRet,  N_EVENTS);
   ArrayResize(g_eSign, N_EVENTS);
   ArrayResize(g_eFb,   N_EVENTS);
   ArrayResize(g_eMis,  N_EVENTS);
   ArrayResize(g_eYi,   N_EVENTS);
   ArrayResize(g_eHasSp, N_EVENTS);
   ArrayResize(g_eBound, N_EVENTS * N_BOUND);
   ArrayResize(g_evYear, N_YEARS);
   for(int i = 0; i < N_YEARS; i++)
      g_evYear[i] = 0;

   for(int e = 0; e < N_EVENTS; e++)
   {
      const int y = YEAR_BASE + (e + 3) / 12;          // e = 0 is 2021-04
      const int m = ((e + 3) % 12) + 1;
      int ny = y;
      int nm = m + 1;
      if(nm > 12) { nm = 1; ny++; }
      int py = y;
      int pm = m - 1;
      if(pm < 1) { pm = 12; py--; }

      const datetime firstOfMonth = MakeDate(y, m, 1);
      const datetime firstNext    = MakeDate(ny, nm, 1);
      const datetime firstPrev    = MakeDate(py, pm, 1);

      const datetime E = LastWeekdayOnOrBefore(firstNext - 86400);
      const datetime P = LastWeekdayOnOrBefore(firstOfMonth - 86400);
      const datetime D = PrevWeekday(E);

      g_eE[e] = E;
      g_eD[e] = D;
      g_eP[e] = P;
      g_eDu[e] = 0;
      g_ePu[e] = 0;
      g_eClD[e] = 0.0;
      g_eClP[e] = 0.0;
      g_eRet[e] = 0.0;
      g_eSign[e] = 0;
      g_eFb[e] = false;
      g_eHasSp[e] = false;
      g_eYi[e] = y - YEAR_BASE;
      g_evYear[g_eYi[e]]++;

      if(E + 86399 > g_rangeEnd)
      {
         Print("ERROR: event ", FormatDate(E), " is beyond the OOS clamp. Aborting.");
         return false;
      }

      // Independent check that E is the last Monday-Friday of its month
      datetime nxt = E + 86400;
      while(!IsWeekdayDate(nxt))
         nxt += 86400;
      if(!IsWeekdayDate(E) || nxt < firstNext || E < firstOfMonth)
         g_lastWdBad++;

      // D before E, P in the previous calendar month
      if(!(D < E) || !(P >= firstPrev && P < firstOfMonth) || !IsWeekdayDate(D) || !IsWeekdayDate(P))
         g_dpBad++;

      // Mismatch classification, with the explicit-rule cross-check
      g_eMis[e] = IsMismatchState(E);
      if(g_eMis[e] != IsMismatchRule(E))
         g_calDisagree++;

      for(int b = 0; b < N_BOUND; b++)
      {
         const datetime srv = LondonToServer(E, BOUND_HH[b], BOUND_MM[b]);
         g_eBound[e * N_BOUND + b] = srv;
         if(DayStart(srv) != E)
            g_boundDateBad++;
      }
   }
   return true;
}


//+------------------------------------------------------------------+
//| US500.cash: collect the 23:00 server-time opens (closes only)    |
//+------------------------------------------------------------------+
void LoadUs500()
{
   g_spOk = false;
   g_nSp = 0;

   ResetLastError();
   if(!SymbolSelect(INDEX_SYMBOL, true))
   {
      g_spIssues = "symbol " + INDEX_SYMBOL + " not found or not selectable (error " + IntegerToString(GetLastError()) + ")";
      Print("ERROR: ", g_spIssues);
      return;
   }
   g_spDigits = (int)SymbolInfoInteger(INDEX_SYMBOL, SYMBOL_DIGITS);

   if(!ForceSync(INDEX_SYMBOL))
   {
      g_spIssues = "M1 series did not synchronise within " + IntegerToString(InpLoadTimeoutSec) + " s";
      Print("ERROR: ", INDEX_SYMBOL, ": ", g_spIssues);
      return;
   }

   for(int yi = 0; yi < N_YEARS; yi++)
   {
      if(IsStopped())
      {
         g_stopped = true;
         return;
      }
      const datetime from = g_yStart[yi];
      datetime to = g_yStart[yi + 1] - 1;
      if(to > g_rangeEnd)
         to = g_rangeEnd;

      const ulong chunkStart = GetTickCount64();
      MqlRates rates[];
      bool timedOut = false;
      int n = LoadChunk(INDEX_SYMBOL, from, to, rates, timedOut);
      if(timedOut)
      {
         if(StringLen(g_spIssues) > 0) g_spIssues += "; ";
         g_spIssues += IntegerToString(YEAR_BASE + yi) + " copy timed out (PARTIAL data)";
      }

      int found = 0;
      if(n > 0)
      {
         const datetime lastTime = rates[n - 1].time;
         if(lastTime > g_spMaxRead)
            g_spMaxRead = lastTime;
         if(lastTime > OOS_LAST_ALLOWED)
         {
            Print("FATAL: ", INDEX_SYMBOL, " returned a bar after the OOS limit (", FormatDT(lastTime), "). Data discarded.");
            if(StringLen(g_spIssues) > 0) g_spIssues += "; ";
            g_spIssues += "FATAL: bar after the OOS limit returned";
            ArrayFree(rates);
            return;
         }

         // Recount and the 23:00 scan
         long recount = 0;
         bool ascending = true;
         for(int i = 0; i < n; i++)
         {
            if(rates[i].time >= from && rates[i].time <= to)
               recount++;
            if(i > 0 && rates[i].time <= rates[i - 1].time)
               ascending = false;
            if(((long)rates[i].time % 86400) == SP_CLOSE_SECS)
            {
               ArrayResize(g_spT, g_nSp + 1, 2048);
               ArrayResize(g_spO, g_nSp + 1, 2048);
               g_spT[g_nSp] = rates[i].time;
               g_spO[g_nSp] = rates[i].open;       // the close of that New York day
               g_nSp++;
               found++;
            }
         }
         if(recount != (long)n || !ascending)
         {
            g_spRecountOk = false;
            if(StringLen(g_spIssues) > 0) g_spIssues += "; ";
            g_spIssues += IntegerToString(YEAR_BASE + yi) + ": recount differs or times not ascending";
         }
         g_spBars += n;
      }
      ArrayFree(rates);
      Print("   ", INDEX_SYMBOL, " ", YEAR_BASE + yi, ": ", n, " M1 bars, 23:00 closes found ", found,
            "  (", (long)(GetTickCount64() - chunkStart) / 1000, " s)");
   }
   g_spOk = true;
}

// The S&P close of date 'want', falling back to an EARLIER weekday (at most SP_FALLBACK_MAX back).
bool FindSpClose(const datetime want, datetime &used, double &close)
{
   datetime d = want;
   for(int k = 0; k <= SP_FALLBACK_MAX; k++)
   {
      const int idx = FindDt(g_spT, g_nSp, d + SP_CLOSE_SECS);
      if(idx >= 0 && g_spO[idx] > 0.0)
      {
         used  = d;
         close = g_spO[idx];
         return true;
      }
      d = PrevWeekday(d);
   }
   return false;
}

// S&P return and sign of every event. Only D and P (both before E) are used.
void ComputeEventSp()
{
   for(int e = 0; e < N_EVENTS; e++)
   {
      datetime dUsed = 0, pUsed = 0;
      double clD = 0.0, clP = 0.0;
      const bool okD = FindSpClose(g_eD[e], dUsed, clD);
      const bool okP = FindSpClose(g_eP[e], pUsed, clP);
      g_eDu[e] = okD ? dUsed : 0;
      g_ePu[e] = okP ? pUsed : 0;
      g_eClD[e] = okD ? clD : 0.0;
      g_eClP[e] = okP ? clP : 0.0;
      g_eFb[e] = ((okD && dUsed != g_eD[e]) || (okP && pUsed != g_eP[e]));
      g_eHasSp[e] = (okD && okP);
      g_eSign[e] = 0;
      g_eRet[e] = 0.0;
      if(g_eHasSp[e])
      {
         g_eRet[e] = (clD / clP - 1.0) * 100.0;
         if(g_eRet[e] > 0.0)      g_eSign[e] = 1;
         else if(g_eRet[e] < 0.0) g_eSign[e] = -1;
      }
   }
}


//+------------------------------------------------------------------+
//| Cell statistics                                                  |
//+------------------------------------------------------------------+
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
   c.yearsRequired = YEARS_REQUIRED;
   c.yearsOk = false;
   c.costOk = false;
   c.zPass = false;
   c.trimWarn = false;
   c.comboOk = false;
   c.candidate = false;
   c.inMajority = false;
   c.dir = 0;
}

// All statistics of one cell from its scores sc[0..n-1] and year indices yy[].
// oneSided = Test B (z >= bar in the positive direction, mean must be > 0 for the cost bar).
void FinishCell(CellRes &c, const double &sc[], const int &yy[], const int n, const int nSetupZero,
                const bool oneSided, const double zBar)
{
   const int p = c.pair;
   InitCell(c, p, c.setup, c.follow);
   c.n = n;
   c.nSetupZero = nSetupZero;
   if(n <= 0)
      return;

   double sum = 0.0;
   for(int i = 0; i < n; i++)
   {
      const double v = sc[i];
      sum += v;
      if(v > 0.0)      c.nPos++;
      else if(v < 0.0) c.nNeg++;
      else             c.nZero++;
      const int y = yy[i];
      if(y >= 0 && y < N_YEARS)
      {
         c.yrN[y]++;
         c.yrSum[y] += v;
      }
   }
   c.sum = sum;

   //--- Mean and sd, two ways
   double mean = 0.0, sd = 0.0, var = 0.0;
   bool   sdOk = false;
   TwoPass(sc, n, mean, sd, sdOk, var);
   double meanW = 0.0, varW = 0.0;
   Welford(sc, n, meanW, varW);
   c.mean  = mean;
   c.sd    = sd;
   c.meanW = meanW;
   c.sdW   = MathSqrt(varW);

   bool agree = (MathAbs(mean - meanW) <= AGREE_TOL * MathMax(1.0, MathAbs(mean)));
   if(n >= 2 && MathAbs(var - varW) > AGREE_TOL * MathMax(1.0, MathAbs(var)))
      agree = false;
   c.agree = agree;
   if(!agree)
      g_agreeBad++;

   //--- z and the z bar
   if(sdOk)
   {
      c.z = mean / (sd / MathSqrt((double)n));
      c.zDef = true;
      c.zPass = oneSided ? (c.z >= zBar) : (MathAbs(c.z) >= zBar);
   }

   //--- Direction and hit rate
   if(oneSided)
      c.dir = (mean > 0.0) ? 1 : ((mean < 0.0) ? -1 : 0);
   else
      c.dir = (mean > 0.0) ? 1 : -1;
   const int nz = c.nPos + c.nNeg;
   c.hitRate = (nz > 0) ? 100.0 * (double)c.nPos / (double)nz : 0.0;

   //--- Trimmed z (flag only): drop ceil(n / 100) events with the largest |score|
   const int k = (n + 99) / 100;
   double tMean = 0.0, tSd = 0.0;
   bool   tDef = false;
   TrimmedStats(sc, n, k, tMean, tSd, tDef);
   if(tDef)
   {
      c.zTrim   = tMean / (tSd / MathSqrt((double)(n - k)));
      c.trimDef = true;
   }
   bool trimPass = false;
   if(c.trimDef)
      trimPass = oneSided ? (c.zTrim >= zBar) : (MathAbs(c.zTrim) >= zBar);
   c.trimWarn = (c.zPass && !trimPass);

   //--- Years rule
   int inSample = 0;
   int matching = 0;
   for(int y = 0; y < N_YEARS; y++)
   {
      if(c.yrN[y] > 0)
         inSample++;
      if(YearMatches(c, y))
         matching++;
   }
   c.yearsInSample = inSample;
   c.yearsMatching = matching;
   c.yearsOk = (matching >= c.yearsRequired);

   //--- Cost bar (Test B: the mean must also be positive)
   if(oneSided)
      c.costOk = (mean > 0.0 && mean >= COST_BAR[p]);
   else
      c.costOk = (MathAbs(mean) >= COST_BAR[p]);
}

// Test A: the 12 cells of one pair from its used events.
void ComputePairCellsA(const int p)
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
            double score = ((setupMove > 0.0) ? -1.0 : 1.0) * followMove;
            if(followMove == 0.0)
               score = 0.0;                        // no negative zero
            sc[nv] = score;
            yy[nv] = g_eYi[g_uEv[i]];
            nv++;
         }
         const int ci = p * (N_SETUP * N_FOLLOW) + s * N_FOLLOW + f;
         g_cellsA[ci].setup = s;
         g_cellsA[ci].follow = f;
         FinishCell(g_cellsA[ci], sc, yy, nv, nSetupZero, false, InpZBarA);
      }
   }
   ArrayFree(sc);
   ArrayFree(yy);
}

// Test B: the 5 cells of one pair from its used events that have an S&P sign.
void ComputePairCellsB(const int p)
{
   const int nUsed = g_nUsed;
   double sc[];
   int    yy[];
   ArrayResize(sc, MathMax(nUsed, 1));
   ArrayResize(yy, MathMax(nUsed, 1));

   for(int k = 0; k < N_SLICE; k++)
   {
      int nv = 0;
      for(int i = 0; i < nUsed; i++)
      {
         const int ev = g_uEv[i];
         if(g_eSign[ev] == 0)
            continue;                              // NO_SP_SIGN: Test B only
         const double mv = UsdMovePips(p, g_uPx[i * N_BOUND + SLICE_FROM[k]], g_uPx[i * N_BOUND + SLICE_TO[k]]);
         double score = -(double)g_eSign[ev] * mv;
         if(mv == 0.0)
            score = 0.0;
         sc[nv] = score;
         yy[nv] = g_eYi[ev];
         nv++;
      }
      const int ci = p * N_SLICE + k;
      g_cellsB[ci].setup = 0;
      g_cellsB[ci].follow = k;
      FinishCell(g_cellsB[ci], sc, yy, nv, 0, true, InpZBarB);
   }
   ArrayFree(sc);
   ArrayFree(yy);
}


//+------------------------------------------------------------------+
//| Combos (Test A), slices (Test B), pair rules, candidates         |
//+------------------------------------------------------------------+
void ComputeCombosAndSlices()
{
   //--- Test A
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
            if(g_cellsA[ci].n <= 0)
               continue;
            if(g_cellsA[ci].dir > 0) g_combos[gi].nRev++;
            else                     g_combos[gi].nCont++;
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
               if(g_cellsA[ci].n > 0 && g_cellsA[ci].dir == g_combos[gi].majority && g_cellsA[ci].zPass)
                  g_combos[gi].nZinMaj++;
            }
         }
         const int biggest = MathMax(g_combos[gi].nRev, g_combos[gi].nCont);
         g_combos[gi].ok = (g_combos[gi].majority != 0 && biggest >= 5 && g_combos[gi].nZinMaj >= 1);

         for(int p = 0; p < N_PAIRS; p++)
         {
            const int ci = p * (N_SETUP * N_FOLLOW) + gi;
            g_cellsA[ci].comboOk    = g_combos[gi].ok;
            g_cellsA[ci].inMajority = (g_cellsA[ci].n > 0 && g_combos[gi].majority != 0 &&
                                       g_cellsA[ci].dir == g_combos[gi].majority);
            g_cellsA[ci].candidate  = (g_cellsA[ci].n > 0 && g_cellsA[ci].zPass && g_cellsA[ci].yearsOk &&
                                       g_cellsA[ci].costOk && g_cellsA[ci].comboOk);
         }
      }
   }

   //--- Test B
   for(int k = 0; k < N_SLICE; k++)
   {
      g_slices[k].slice = k;
      g_slices[k].nPos  = 0;
      g_slices[k].nNeg  = 0;
      g_slices[k].nZpos = 0;
      for(int p = 0; p < N_PAIRS; p++)
      {
         const int ci = p * N_SLICE + k;
         if(g_cellsB[ci].n <= 0)
            continue;
         if(g_cellsB[ci].mean > 0.0)
         {
            g_slices[k].nPos++;
            if(g_cellsB[ci].zPass)
               g_slices[k].nZpos++;
         }
         else if(g_cellsB[ci].mean < 0.0)
            g_slices[k].nNeg++;
      }
      g_slices[k].ok = (g_slices[k].nPos >= 5 && g_slices[k].nZpos >= 1);
      for(int p = 0; p < N_PAIRS; p++)
      {
         const int ci = p * N_SLICE + k;
         g_cellsB[ci].comboOk   = g_slices[k].ok;
         g_cellsB[ci].candidate = (g_cellsB[ci].n > 0 && g_cellsB[ci].zPass && g_cellsB[ci].yearsOk &&
                                   g_cellsB[ci].costOk && g_cellsB[ci].comboOk);
      }
   }
}


//+------------------------------------------------------------------+
//| CSV                                                              |
//+------------------------------------------------------------------+
bool OpenOutputs(const string stamp)
{
   g_fileNames[0] = "monthend_events_"     + stamp + ".csv";
   g_fileNames[1] = "monthend_raw_"        + stamp + ".csv";
   g_fileNames[2] = "monthend_A_cells_"    + stamp + ".csv";
   g_fileNames[3] = "monthend_A_byyear_"   + stamp + ".csv";
   g_fileNames[4] = "monthend_A_combos_"   + stamp + ".csv";
   g_fileNames[5] = "monthend_B_cells_"    + stamp + ".csv";
   g_fileNames[6] = "monthend_B_byyear_"   + stamp + ".csv";
   g_fileNames[7] = "monthend_B_slices_"   + stamp + ".csv";
   g_fileNames[8] = "monthend_skips_"      + stamp + ".csv";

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

   WriteLine(0, "month,event_date_E,D_date_used,P_date_used,close_P,close_D,sp_ret_pct,sp_sign,sp_fallback,mismatch_day");
   WriteLine(1, "symbol,month,event_date_E,year,mismatch_day,p_1200,p_1400,p_1500,p_1555,p_1605,p_1700,p_1800,p_2000,sp_sign");
   WriteLine(2, "symbol,setup,follow,n_events,n_setup_zero_excluded,mean_score_pips,sd_pips,z,z_trim,n_pos,n_neg,n_zero,"
                "hit_rate_pct,direction,years_in_sample,years_matching,years_required,years_ok,cost_bar,cost_ok,z_ok,"
                "trim_warn,combo_pair_ok,candidate,cell_in_majority");
   WriteLine(3, "symbol,setup,follow,year,n_events,mean_score_pips,matches_overall_sign");
   WriteLine(4, "setup,follow,pairs_reversion,pairs_continuation,majority_direction,pairs_z_ok_in_majority,combo_pair_ok");
   WriteLine(5, "symbol,slice,n_events,mean_score_pips,sd_pips,z,z_trim,n_pos,n_neg,n_zero,hit_rate_pct,direction,"
                "years_in_sample,years_matching,years_required,years_ok,cost_bar,cost_ok,z_ok,trim_warn,slice_pair_ok,candidate");
   WriteLine(6, "symbol,slice,year,n_events,mean_score_pips,matches_overall_sign");
   WriteLine(7, "slice,pairs_positive,pairs_negative,pairs_z_ok_positive,slice_pair_ok");
   WriteLine(8, "symbol,events_expected,missing_bar,no_sp_sign,events_used_A,events_used_B");
   for(int i = 0; i < N_FILES; i++)
      FileFlush(g_h[i]);
   return true;
}

void WriteEventsFile()
{
   for(int e = 0; e < N_EVENTS; e++)
   {
      const bool has = g_eHasSp[e];
      WriteLine(0, MonthLabel(g_eE[e]) + "," + FormatDate(g_eE[e]) + "," +
                   (g_eDu[e] > 0 ? FormatDate(g_eDu[e]) : "NA") + "," +
                   (g_ePu[e] > 0 ? FormatDate(g_ePu[e]) : "NA") + "," +
                   NumOrNan(g_ePu[e] > 0, g_eClP[e], g_spDigits) + "," +
                   NumOrNan(g_eDu[e] > 0, g_eClD[e], g_spDigits) + "," +
                   NumOrNan(has, g_eRet[e], 4) + "," + IntegerToString(g_eSign[e]) + "," +
                   YN(g_eFb[e]) + "," + YN(g_eMis[e]));
      g_rowsEvents++;
   }
   FileFlush(g_h[0]);
}

// Raw rows and skip counts of one finished pair.
void WritePairOutputs(const int p)
{
   const string sym = PAIRS[p];
   const int digits = g_pairs[p].digits;

   for(int k = 0; k < g_nUsed; k++)
   {
      const int ev = g_uEv[k];
      string line = sym + "," + MonthLabel(g_eE[ev]) + "," + FormatDate(g_eE[ev]) + "," +
                    IntegerToString(YEAR_BASE + g_eYi[ev]) + "," + YN(g_eMis[ev]);
      for(int b = 0; b < N_BOUND; b++)
         line += "," + DoubleToString(g_uPx[k * N_BOUND + b], digits);
      line += "," + IntegerToString(g_eSign[ev]);
      WriteLine(1, line);
      g_rowsRaw++;
   }
   g_expRaw += g_nUsed;

   WriteLine(8, sym + "," + IntegerToString(N_EVENTS) + "," + IntegerToString(g_pairs[p].nMissing) + "," +
                IntegerToString(g_pairs[p].nNoSign) + "," + IntegerToString(g_pairs[p].nUsedA) + "," +
                IntegerToString(g_pairs[p].nUsedB));
   g_rowsSkips++;

   FileFlush(g_h[1]);
   FileFlush(g_h[8]);
}

// Cells, by-year, combos and slices: written once all pairs are in.
void WriteResultFiles()
{
   //--- Test A
   for(int ci = 0; ci < N_CELLS_A; ci++)
   {
      const CellRes c = g_cellsA[ci];
      const bool okMean = (c.n > 0);
      WriteLine(2, PAIRS[c.pair] + "," + SETUP_NAME[c.setup] + "," + FOLLOW_NAME[c.follow] + "," +
                   IntegerToString(c.n) + "," + IntegerToString(c.nSetupZero) + "," +
                   NumOrNan(okMean, c.mean, 6) + "," + NumOrNan(c.zDef, c.sd, 6) + "," +
                   NumOrNan(c.zDef, c.z, 4) + "," + NumOrNan(c.trimDef, c.zTrim, 4) + "," +
                   IntegerToString(c.nPos) + "," + IntegerToString(c.nNeg) + "," + IntegerToString(c.nZero) + "," +
                   NumOrNan(okMean, c.hitRate, 2) + "," + DirTextA(c.dir) + "," +
                   IntegerToString(c.yearsInSample) + "," + IntegerToString(c.yearsMatching) + "," +
                   IntegerToString(c.yearsRequired) + "," + YN(c.yearsOk) + "," +
                   DoubleToString(COST_BAR[c.pair], 2) + "," + YN(c.costOk) + "," + YN(c.zPass) + "," +
                   YN(c.trimWarn) + "," + YN(c.comboOk) + "," + YN(c.candidate) + "," + YN(c.inMajority));
      g_rowsACells++;
      for(int y = 0; y < N_YEARS; y++)
      {
         if(c.yrN[y] <= 0)
            continue;
         WriteLine(3, PAIRS[c.pair] + "," + SETUP_NAME[c.setup] + "," + FOLLOW_NAME[c.follow] + "," +
                      IntegerToString(YEAR_BASE + y) + "," + IntegerToString(c.yrN[y]) + "," +
                      DoubleToString(c.yrSum[y] / (double)c.yrN[y], 6) + "," + YN(YearMatches(c, y)));
         g_rowsAYear++;
         g_expAYear++;
      }
   }
   for(int gi = 0; gi < N_COMBO; gi++)
   {
      const ComboRes k = g_combos[gi];
      WriteLine(4, SETUP_NAME[k.setup] + "," + FOLLOW_NAME[k.follow] + "," + IntegerToString(k.nRev) + "," +
                   IntegerToString(k.nCont) + "," + MajorityText(k.majority) + "," + IntegerToString(k.nZinMaj) + "," +
                   YN(k.ok));
      g_rowsACombos++;
   }

   //--- Test B
   for(int ci = 0; ci < N_CELLS_B; ci++)
   {
      const CellRes c = g_cellsB[ci];
      const bool okMean = (c.n > 0);
      WriteLine(5, PAIRS[c.pair] + "," + SLICE_NAME[c.follow] + "," + IntegerToString(c.n) + "," +
                   NumOrNan(okMean, c.mean, 6) + "," + NumOrNan(c.zDef, c.sd, 6) + "," +
                   NumOrNan(c.zDef, c.z, 4) + "," + NumOrNan(c.trimDef, c.zTrim, 4) + "," +
                   IntegerToString(c.nPos) + "," + IntegerToString(c.nNeg) + "," + IntegerToString(c.nZero) + "," +
                   NumOrNan(okMean, c.hitRate, 2) + "," + DirTextB(c.dir) + "," +
                   IntegerToString(c.yearsInSample) + "," + IntegerToString(c.yearsMatching) + "," +
                   IntegerToString(c.yearsRequired) + "," + YN(c.yearsOk) + "," +
                   DoubleToString(COST_BAR[c.pair], 2) + "," + YN(c.costOk) + "," + YN(c.zPass) + "," +
                   YN(c.trimWarn) + "," + YN(c.comboOk) + "," + YN(c.candidate));
      g_rowsBCells++;
      for(int y = 0; y < N_YEARS; y++)
      {
         if(c.yrN[y] <= 0)
            continue;
         WriteLine(6, PAIRS[c.pair] + "," + SLICE_NAME[c.follow] + "," + IntegerToString(YEAR_BASE + y) + "," +
                      IntegerToString(c.yrN[y]) + "," + DoubleToString(c.yrSum[y] / (double)c.yrN[y], 6) + "," +
                      YN(YearMatches(c, y)));
         g_rowsBYear++;
         g_expBYear++;
      }
   }
   for(int k = 0; k < N_SLICE; k++)
   {
      WriteLine(7, SLICE_NAME[k] + "," + IntegerToString(g_slices[k].nPos) + "," + IntegerToString(g_slices[k].nNeg) + "," +
                   IntegerToString(g_slices[k].nZpos) + "," + YN(g_slices[k].ok));
      g_rowsBSlices++;
   }
   for(int i = 0; i < N_FILES; i++)
      FileFlush(g_h[i]);
}


//+------------------------------------------------------------------+
//| ProcessPair - load one pair year by year, collect the boundary   |
//| opens of every event, then compute its Test A and Test B cells.  |
//+------------------------------------------------------------------+
void ProcessPair(const int p)
{
   const string sym = PAIRS[p];

   ArrayResize(g_uEv, 0);
   ArrayResize(g_uPx, 0);
   g_nUsed = 0;
   g_pairs[p].nMissing = 0;
   g_pairs[p].nNoSign  = 0;
   g_pairs[p].nUsedA   = 0;
   g_pairs[p].nUsedB   = 0;

   bool canLoad = true;
   if(!ForceSync(sym))
   {
      g_pairs[p].status = "LOAD_FAILED";
      AddPairIssue(p, "M1 series did not synchronise within " + IntegerToString(InpLoadTimeoutSec) +
                      " s; every event is logged MISSING_BAR");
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

   for(int yi = 0; yi < N_YEARS; yi++)
   {
      if(IsStopped())
      {
         g_stopped = true;
         return;
      }

      const ulong chunkStart = GetTickCount64();
      MqlRates rates[];
      int n = 0;
      bool beforeHistory = false;
      datetime from = (yi == 0) ? MakeDate(2021, 4, 1) : g_yStart[yi];
      datetime to = g_yStart[yi + 1] - 1;
      if(to > g_rangeEnd)
         to = g_rangeEnd;

      if(canLoad)
      {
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
            Print("FATAL: ", sym, " ", YEAR_BASE + yi, " returned a bar after the OOS limit (", FormatDT(lastTime), "). Discarded.");
            g_pairs[p].status = "LOAD_FAILED";
            AddPairIssue(p, "FATAL: a bar after the OOS limit was returned (" + FormatDT(lastTime) + "); data discarded");
            ArrayFree(rates);
            n = 0;
            canLoad = false;
         }
      }

      if(n > 0)
      {
         // Independent recount: every bar inside the requested range, times ascending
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
            AddPairIssue(p, IntegerToString(YEAR_BASE + yi) + ": recount differs from the copy count or times not ascending");
         }
         g_pairs[p].bars += n;
      }

      //--- The events of this year
      for(int ev = 0; ev < N_EVENTS; ev++)
      {
         if(g_eYi[ev] != yi)
            continue;

         double px8[N_BOUND];
         string missing = "";
         for(int b = 0; b < N_BOUND; b++)
         {
            px8[b] = 0.0;
            bool present = false;
            if(n > 0)
            {
               const datetime t = g_eBound[ev * N_BOUND + b];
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
            g_out[p][ev] = 1;
            g_pairs[p].nMissing++;
            Print("   SKIP ", sym, " ", FormatDate(g_eE[ev]), " MISSING_BAR (", missing, ")");
            continue;
         }

         const int u = g_nUsed;
         ArrayResize(g_uEv, u + 1, 64);
         ArrayResize(g_uPx, (u + 1) * N_BOUND, 512);
         g_uEv[u] = ev;
         for(int b = 0; b < N_BOUND; b++)
            g_uPx[u * N_BOUND + b] = px8[b];
         g_nUsed++;
         g_pairs[p].nUsedA++;

         if(g_eSign[ev] == 0)
         {
            g_out[p][ev] = 2;
            g_pairs[p].nNoSign++;
            Print("   NO_SP_SIGN ", sym, " ", FormatDate(g_eE[ev]), " (used in Test A only)");
         }
         else
         {
            g_out[p][ev] = 0;
            g_pairs[p].nUsedB++;
         }
      }

      ArrayFree(rates);
      Print("   ", sym, " ", YEAR_BASE + yi, ": ", n, " M1 bars", (beforeHistory ? " (before the server first date, not copied)" : ""),
            "   events used so far ", g_nUsed, "  (", (long)(GetTickCount64() - chunkStart) / 1000, " s)");
   }

   g_pairs[p].nUsedA = g_nUsed;

   //--- Plausibility of every boundary price (check only; nothing is skipped because of it)
   int bad = 0;
   for(int k = 0; k < g_nUsed; k++)
   {
      for(int b = 0; b < N_BOUND; b++)
      {
         const double px = g_uPx[k * N_BOUND + b];
         if(px <= 0.0 || px < PLAUS_LO[p] || px > PLAUS_HI[p])
         {
            bad++;
            if(ArraySize(g_priceBadText) < 12)
            {
               const int sz = ArraySize(g_priceBadText);
               ArrayResize(g_priceBadText, sz + 1);
               g_priceBadText[sz] = sym + " " + FormatDate(g_eE[g_uEv[k]]) + " " + BOUND_NAME[b] + "=" +
                                    DoubleToString(px, g_pairs[p].digits) + " outside " +
                                    DoubleToString(PLAUS_LO[p], 2) + ".." + DoubleToString(PLAUS_HI[p], 2);
            }
         }
      }
   }
   g_pairs[p].priceBad = bad;

   WritePairOutputs(p);

   //--- Hand-check text (EURUSD): first five used events
   if(p == 0)
   {
      ArrayResize(g_hcLines, 0);
      const int nShow = MathMin(HC_EVENTS, g_nUsed);
      for(int k = 0; k < nShow; k++)
      {
         const int ev = g_uEv[k];
         string line = FormatDate(g_eE[ev]) + "  prices:";
         for(int b = 0; b < N_BOUND; b++)
            line += " " + BOUND_NAME[b] + "=" + DoubleToString(g_uPx[k * N_BOUND + b], g_pairs[p].digits);
         line += "  | close_P=" + (g_ePu[ev] > 0 ? DoubleToString(g_eClP[ev], g_spDigits) : "NA") +
                 " close_D=" + (g_eDu[ev] > 0 ? DoubleToString(g_eClD[ev], g_spDigits) : "NA") +
                 " sp_sign=" + IntegerToString(g_eSign[ev]);
         line += "  | Test B slice moves (USD pips) -> score:";
         for(int s = 0; s < N_SLICE; s++)
         {
            const double mv = UsdMovePips(p, g_uPx[k * N_BOUND + SLICE_FROM[s]], g_uPx[k * N_BOUND + SLICE_TO[s]]);
            if(g_eSign[ev] == 0)
               line += " " + SLICE_NAME[s] + "=" + DoubleToString(mv, 2) + "->n/a";
            else
               line += " " + SLICE_NAME[s] + "=" + DoubleToString(mv, 2) + "->" +
                       DoubleToString((mv == 0.0 ? 0.0 : -(double)g_eSign[ev] * mv), 2);
         }
         const double sm = UsdMovePips(p, g_uPx[k * N_BOUND + SETUP_FROM[2]], g_uPx[k * N_BOUND + SETUP_TO]);
         const double fm = UsdMovePips(p, g_uPx[k * N_BOUND + FOLLOW_FROM[1]], g_uPx[k * N_BOUND + FOLLOW_TO[1]]);
         if(sm == 0.0)
            line += "  | Test A S1H x F1H: setup move 0, event excluded from this cell";
         else
            line += "  | Test A S1H x F1H score = -sign(" + DoubleToString(sm, 2) + ") x " + DoubleToString(fm, 2) + " = " +
                    DoubleToString(((sm > 0.0) ? -1.0 : 1.0) * fm, 2);
         const int sz = ArraySize(g_hcLines);
         ArrayResize(g_hcLines, sz + 1);
         g_hcLines[sz] = line;
      }
   }

   ComputePairCellsA(p);
   ComputePairCellsB(p);
   g_pairs[p].done = true;
}


//+------------------------------------------------------------------+
//| Experts-tab output                                               |
//+------------------------------------------------------------------+
void PrintEventTable()
{
   Print("---------------- THE 45 EVENTS ----------------");
   Print("month | E | D (used) | P (used) | close_P | close_D | sp_ret_pct | sp_sign | fallback | mismatch");
   int nFb = 0;
   for(int e = 0; e < N_EVENTS; e++)
   {
      Print(MonthLabel(g_eE[e]), " | ", FormatDate(g_eE[e]), " | ",
            (g_eDu[e] > 0 ? FormatDate(g_eDu[e]) : "NA"), " | ", (g_ePu[e] > 0 ? FormatDate(g_ePu[e]) : "NA"), " | ",
            NumOrNan(g_ePu[e] > 0, g_eClP[e], g_spDigits), " | ", NumOrNan(g_eDu[e] > 0, g_eClD[e], g_spDigits), " | ",
            NumOrNan(g_eHasSp[e], g_eRet[e], 4), " | ", g_eSign[e], " | ", YN(g_eFb[e]), " | ", YN(g_eMis[e]));
      if(g_eFb[e])
         nFb++;
   }
   Print("Events using the S&P fallback: ", nFb, "  (about 5 expected: 2021-06 P, 2022-05 D, 2024-04 P, 2024-11 D, 2024-12 P; printed, not a pass/fail)");
   for(int e = 0; e < N_EVENTS; e++)
   {
      if(!g_eFb[e])
         continue;
      Print("   FALLBACK ", MonthLabel(g_eE[e]), ": D requested ", FormatDate(g_eD[e]), " used ",
            (g_eDu[e] > 0 ? FormatDate(g_eDu[e]) : "NONE"), "; P requested ", FormatDate(g_eP[e]), " used ",
            (g_ePu[e] > 0 ? FormatDate(g_ePu[e]) : "NONE"));
   }
   Print("-----------------------------------------------");
}

void PrintComboTable()
{
   Print("---------------- TEST A COMBO TABLE (12 combos: >= 5 of 7 pairs in one direction and >= 1 of them at |z| >= ",
         DoubleToString(InpZBarA, 2), ") ----------------");
   Print("setup | follow | pairs_reversion | pairs_continuation | majority | pairs_z_ok_in_majority | combo_pair_ok");
   for(int gi = 0; gi < N_COMBO; gi++)
   {
      const ComboRes k = g_combos[gi];
      Print(SETUP_NAME[k.setup], " | ", FOLLOW_NAME[k.follow], " | ", k.nRev, " | ", k.nCont, " | ",
            MajorityText(k.majority), " | ", k.nZinMaj, " | ", YN(k.ok));
   }
   Print("--------------------------------------------------------------------------------------------------");
}

void PrintCellTableA()
{
   Print("---------------- TEST A: 84 CELLS (pair, setup, follow) ----------------");
   Print("pair setup follow | n | setup0 | mean | sd | z | z_trim | dir | years m/req | cost_bar | flags");
   for(int ci = 0; ci < N_CELLS_A; ci++)
   {
      const CellRes c = g_cellsA[ci];
      string flags = "z:" + YN(c.zPass) + " yrs:" + YN(c.yearsOk) + " cost:" + YN(c.costOk) +
                     " combo:" + YN(c.comboOk) + " maj:" + YN(c.inMajority);
      if(c.trimWarn) flags += " TRIM_WARN";
      if(c.candidate) flags += " CANDIDATE";
      Print(PAIRS[c.pair], " ", SETUP_NAME[c.setup], " ", FOLLOW_NAME[c.follow], " | ", c.n, " | ", c.nSetupZero,
            " | ", NumOrNan(c.n > 0, c.mean, 4), " | ", NumOrNan(c.zDef, c.sd, 3), " | ", NumOrNan(c.zDef, c.z, 3),
            " | ", NumOrNan(c.trimDef, c.zTrim, 3), " | ", DirTextA(c.dir),
            " | ", c.yearsMatching, "/", c.yearsRequired, " | ", DoubleToString(COST_BAR[c.pair], 2), " | ", flags);
   }
   Print("------------------------------------------------------------------------");
}

void PrintSliceTable()
{
   Print("---------------- TEST B SLICE TABLE (5 slices: >= 5 of 7 pairs with a positive mean and >= 1 of them at z >= ",
         DoubleToString(InpZBarB, 2), ") ----------------");
   Print("slice | pairs_positive | pairs_negative | pairs_z_ok_positive | slice_pair_ok");
   for(int k = 0; k < N_SLICE; k++)
      Print(SLICE_NAME[k], " | ", g_slices[k].nPos, " | ", g_slices[k].nNeg, " | ", g_slices[k].nZpos, " | ", YN(g_slices[k].ok));
   Print("--------------------------------------------------------------------------------------------------");
}

void PrintCellTableB()
{
   Print("---------------- TEST B: 35 CELLS (pair, slice) ----------------");
   Print("pair slice | n | mean | sd | z | z_trim | dir | years m/req | cost_bar | flags");
   for(int ci = 0; ci < N_CELLS_B; ci++)
   {
      const CellRes c = g_cellsB[ci];
      string flags = "z:" + YN(c.zPass) + " yrs:" + YN(c.yearsOk) + " cost:" + YN(c.costOk) + " slice:" + YN(c.comboOk);
      if(c.trimWarn) flags += " TRIM_WARN";
      if(c.candidate) flags += " CANDIDATE";
      Print(PAIRS[c.pair], " ", SLICE_NAME[c.follow], " | ", c.n, " | ", NumOrNan(c.n > 0, c.mean, 4), " | ",
            NumOrNan(c.zDef, c.sd, 3), " | ", NumOrNan(c.zDef, c.z, 3), " | ", NumOrNan(c.trimDef, c.zTrim, 3),
            " | ", DirTextB(c.dir), " | ", c.yearsMatching, "/", c.yearsRequired, " | ",
            DoubleToString(COST_BAR[c.pair], 2), " | ", flags);
   }
   Print("----------------------------------------------------------------");
}

void PrintCandidates()
{
   Print("---------------- TEST A CANDIDATE CELLS ----------------");
   int count = 0;
   for(int ci = 0; ci < N_CELLS_A; ci++)
   {
      const CellRes c = g_cellsA[ci];
      if(!c.candidate)
         continue;
      count++;
      Print("CANDIDATE A: ", PAIRS[c.pair], " ", SETUP_NAME[c.setup], " x ", FOLLOW_NAME[c.follow], "  n=", c.n,
            "  mean=", DoubleToString(c.mean, 4), " pips  z=", DoubleToString(c.z, 3), "  ", DirTextA(c.dir),
            "  years ", c.yearsMatching, "/", c.yearsRequired, "  cost bar ", DoubleToString(COST_BAR[c.pair], 2),
            "  cell_in_majority=", YN(c.inMajority), (c.trimWarn ? "  TRIM_WARN" : ""));
   }
   if(count == 0)
      Print("none");
   Print("---------------- TEST B CANDIDATE CELLS ----------------");
   count = 0;
   for(int ci = 0; ci < N_CELLS_B; ci++)
   {
      const CellRes c = g_cellsB[ci];
      if(!c.candidate)
         continue;
      count++;
      Print("CANDIDATE B: ", PAIRS[c.pair], " ", SLICE_NAME[c.follow], "  n=", c.n,
            "  mean=", DoubleToString(c.mean, 4), " pips  z=", DoubleToString(c.z, 3), "  ", DirTextB(c.dir),
            "  years ", c.yearsMatching, "/", c.yearsRequired, "  cost bar ", DoubleToString(COST_BAR[c.pair], 2),
            (c.trimWarn ? "  TRIM_WARN" : ""));
   }
   if(count == 0)
      Print("none");
   Print("A candidate is a lead, not an edge. With 45 events only big effects can show up.");
   Print("--------------------------------------------------------");
}

void PrintSkipTable()
{
   Print("---------------- EVENT COUNTS PER PAIR ----------------");
   Print("pair | expected | MISSING_BAR | NO_SP_SIGN (A only) | used_A | used_B | status");
   for(int p = 0; p < N_PAIRS; p++)
      Print(PAIRS[p], " | ", N_EVENTS, " | ", g_pairs[p].nMissing, " | ", g_pairs[p].nNoSign, " | ", g_pairs[p].nUsedA,
            " | ", g_pairs[p].nUsedB, " | ", g_pairs[p].status);
   Print("-------------------------------------------------------");
}


//+------------------------------------------------------------------+
//| Validation checks (printed at the end of the run)                |
//+------------------------------------------------------------------+
void PrintChecks()
{
   Print("---------------- CHECKS ----------------");

   //--- A. OOS seal on all 8 symbols
   datetime overallMax = g_spMaxRead;
   bool     oosOk      = (g_spMaxRead <= OOS_LAST_ALLOWED);
   for(int p = 0; p < N_PAIRS; p++)
   {
      if(g_pairs[p].maxRead > overallMax) overallMax = g_pairs[p].maxRead;
      if(g_pairs[p].maxRead > OOS_LAST_ALLOWED) oosOk = false;
      if(g_pairs[p].maxRead > 0)
         Print(PAIRS[p], " max bar time READ = ", FormatDT(g_pairs[p].maxRead),
               "  (limit ", TimeToString(OOS_LAST_ALLOWED, TIME_DATE | TIME_SECONDS), ")  -> ",
               (g_pairs[p].maxRead <= OOS_LAST_ALLOWED ? "PASS" : "FAIL"));
   }
   if(g_spMaxRead > 0)
      Print(INDEX_SYMBOL, " max bar time READ = ", FormatDT(g_spMaxRead),
            "  (limit ", TimeToString(OOS_LAST_ALLOWED, TIME_DATE | TIME_SECONDS), ")  -> ",
            (g_spMaxRead <= OOS_LAST_ALLOWED ? "PASS" : "FAIL"));
   Print("OOS seal (all 8 symbols): overall max bar time READ = ", (overallMax > 0 ? FormatDT(overallMax) : "n/a"),
         "  limit = ", TimeToString(OOS_LAST_ALLOWED, TIME_DATE | TIME_SECONDS),
         "  -> ", (oosOk && overallMax <= OOS_LAST_ALLOWED ? "PASS" : "FAIL"));

   //--- B. Time conversion and events
   Print("Time-conversion self-test (", g_selfTestCount, " vectors, run at start-up)  -> ", (g_selfTestOk ? "PASS" : "FAIL"));
   Print("Mismatch classification: state-based vs explicit date rule, events that disagree: ", g_calDisagree,
         "  -> ", (g_calDisagree == 0 ? "PASS" : "FAIL"));
   Print("Every boundary falls on its London date in server time: ", g_boundDateBad, " exceptions  -> ",
         (g_boundDateBad == 0 ? "PASS" : "FAIL"));
   Print("Every E is the last Monday-Friday of its month: ", g_lastWdBad, " exceptions  -> ", (g_lastWdBad == 0 ? "PASS" : "FAIL"));
   Print("D is always before E and P is always in the previous month: ", g_dpBad, " exceptions  -> ", (g_dpBad == 0 ? "PASS" : "FAIL"));
   const bool endsOk = (g_eE[0] == MakeDate(2021, 4, 30) && g_eE[N_EVENTS - 1] == MakeDate(2024, 12, 31));
   Print("First event ", FormatDate(g_eE[0]), ", last event ", FormatDate(g_eE[N_EVENTS - 1]), " (expected 2021.04.30 and 2024.12.31)  -> ",
         (endsOk ? "PASS" : "FAIL"));
   Print("Events per year: 2021 = ", g_evYear[0], ", 2022 = ", g_evYear[1], ", 2023 = ", g_evYear[2], ", 2024 = ", g_evYear[3],
         "  (expected 9, 12, 12, 12)  -> ", ((g_evYear[0] == 9 && g_evYear[1] == 12 && g_evYear[2] == 12 && g_evYear[3] == 12) ? "PASS" : "FAIL"));

   //--- C. 45 events accounted for per pair
   int dayBad = 0;
   for(int p = 0; p < N_PAIRS; p++)
   {
      if(!g_pairs[p].done)
         continue;
      int c0 = 0, c1 = 0, c2 = 0;
      for(int e = 0; e < N_EVENTS; e++)
      {
         if(g_out[p][e] == 0) c0++;
         else if(g_out[p][e] == 1) c1++;
         else c2++;
      }
      const bool ok = (c0 + c1 + c2 == N_EVENTS && c1 == g_pairs[p].nMissing && c2 == g_pairs[p].nNoSign &&
                       c0 == g_pairs[p].nUsedB && g_pairs[p].nUsedA == c0 + c2 &&
                       g_pairs[p].nUsedB + g_pairs[p].nMissing + g_pairs[p].nNoSign == N_EVENTS);
      if(!ok)
      {
         dayBad++;
         Print("  ERROR: ", PAIRS[p], " events: used_B ", g_pairs[p].nUsedB, " + missing ", g_pairs[p].nMissing,
               " + no sign ", g_pairs[p].nNoSign, " != ", N_EVENTS);
      }
   }
   Print("45 events accounted for per pair (used + missing + no sign): ", dayBad, " errors  -> ", (dayBad == 0 ? "PASS" : "FAIL"));

   //--- D. Row counts
   Print("Test A cell rows: ", g_rowsACells, " (expected ", N_CELLS_A, ")  -> ", (g_rowsACells == N_CELLS_A ? "PASS" : "FAIL"));
   Print("Test A combo rows: ", g_rowsACombos, " (expected ", N_COMBO, ")  -> ", (g_rowsACombos == N_COMBO ? "PASS" : "FAIL"));
   Print("Test B cell rows: ", g_rowsBCells, " (expected ", N_CELLS_B, ")  -> ", (g_rowsBCells == N_CELLS_B ? "PASS" : "FAIL"));
   Print("Test B slice rows: ", g_rowsBSlices, " (expected ", N_SLICE, ")  -> ", (g_rowsBSlices == N_SLICE ? "PASS" : "FAIL"));

   //--- E. Two-way agreement, yearly sums
   int agreeBad = 0, yrSumBad = 0;
   for(int ci = 0; ci < N_CELLS_A; ci++)
   {
      long ys = 0;
      for(int y = 0; y < N_YEARS; y++)
         ys += g_cellsA[ci].yrN[y];
      if(ys != g_cellsA[ci].n) yrSumBad++;
      if(!g_cellsA[ci].agree) agreeBad++;
   }
   for(int ci = 0; ci < N_CELLS_B; ci++)
   {
      long ys = 0;
      for(int y = 0; y < N_YEARS; y++)
         ys += g_cellsB[ci].yrN[y];
      if(ys != g_cellsB[ci].n) yrSumBad++;
      if(!g_cellsB[ci].agree) agreeBad++;
   }
   Print("Mean and variance: two-pass vs Welford agree to ", DoubleToString(AGREE_TOL, 10), " for every cell (A and B): ",
         agreeBad, " disagree  -> ", (agreeBad == 0 ? "PASS" : "FAIL"));
   Print("Sum of yearly event counts equals n for every cell (A and B): ", yrSumBad, " errors  -> ", (yrSumBad == 0 ? "PASS" : "FAIL"));

   //--- F. CSV row counts
   long usedExpected = 0;
   int  pairsDone = 0;
   for(int p = 0; p < N_PAIRS; p++)
   {
      usedExpected += g_pairs[p].nUsedA;
      if(g_pairs[p].done) pairsDone++;
   }
   Print("CSV rows: events ", g_rowsEvents, " expected ", N_EVENTS, "  -> ", (g_rowsEvents == N_EVENTS ? "PASS" : "FAIL"));
   Print("CSV rows: raw ", g_rowsRaw, " expected ", usedExpected, "  -> ", (g_rowsRaw == usedExpected ? "PASS" : "FAIL"));
   Print("CSV rows: A byyear ", g_rowsAYear, " expected ", g_expAYear, "  -> ", (g_rowsAYear == g_expAYear ? "PASS" : "FAIL"));
   Print("CSV rows: B byyear ", g_rowsBYear, " expected ", g_expBYear, "  -> ", (g_rowsBYear == g_expBYear ? "PASS" : "FAIL"));
   Print("CSV rows: skips ", g_rowsSkips, " expected ", pairsDone, "  -> ", (g_rowsSkips == pairsDone ? "PASS" : "FAIL"));

   //--- G. Prices positive and plausible (FX boundaries, US500 closes)
   int totalPriceBad = 0;
   for(int p = 0; p < N_PAIRS; p++)
      totalPriceBad += g_pairs[p].priceBad;
   int spBad = 0;
   for(int e = 0; e < N_EVENTS; e++)
   {
      if(g_eDu[e] > 0 && (g_eClD[e] <= 0.0 || g_eClD[e] < SP_PLAUS_LO || g_eClD[e] > SP_PLAUS_HI)) spBad++;
      if(g_ePu[e] > 0 && (g_eClP[e] <= 0.0 || g_eClP[e] < SP_PLAUS_LO || g_eClP[e] > SP_PLAUS_HI)) spBad++;
   }
   Print("FX boundary prices positive and plausible: ", totalPriceBad, " outside  -> ", (totalPriceBad == 0 ? "PASS" : "FAIL"));
   Print("US500 closes positive and inside ", DoubleToString(SP_PLAUS_LO, 0), "..", DoubleToString(SP_PLAUS_HI, 0), ": ",
         spBad, " outside  -> ", (spBad == 0 ? "PASS" : "FAIL"));
   for(int i = 0; i < ArraySize(g_priceBadText); i++)
      Print("   ", g_priceBadText[i]);

   //--- H. Recount of bars
   int recountBad = 0;
   for(int p = 0; p < N_PAIRS; p++)
      if(!g_pairs[p].recountOk) recountBad++;
   if(!g_spRecountOk) recountBad++;
   Print("Bars returned vs independent recount (every copy, 8 symbols): ", recountBad, " differ  -> ", (recountBad == 0 ? "PASS" : "FAIL"));
   Print("Day-of-week formula agrees with MT5 date functions  -> ", (CheckDayOfWeekFormula() ? "PASS" : "FAIL"));

   //--- I. Hand-check (EURUSD)
   Print("---------------- HAND-CHECK EURUSD: first ", HC_EVENTS, " events (USD pips; EURUSD s = -1) ----------------");
   if(ArraySize(g_hcLines) == 0)
      Print("   no EURUSD event available");
   for(int i = 0; i < ArraySize(g_hcLines); i++)
      Print("   ", g_hcLines[i]);

   const CellRes hc = g_cellsB[0 * N_SLICE + 1];                    // EURUSD, FWIN
   Print("Full Test B cell computation EURUSD FWIN: n = ", hc.n, ", sum = ", DoubleToString(hc.sum, 6),
         ", mean = ", DoubleToString(hc.mean, 6), ", sd = ", DoubleToString(hc.sd, 6), ", z = ", DoubleToString(hc.z, 4));
   Print("   second method (Welford): mean = ", DoubleToString(hc.meanW, 6), ", sd = ", DoubleToString(hc.sdW, 6),
         "   z = mean / (sd / sqrt(n)) = ", DoubleToString(hc.mean, 6), " / (", DoubleToString(hc.sd, 6), " / sqrt(", hc.n, "))");
   Print("   scoreB = -sp_sign x usd_move; positive = RULE. n_pos ", hc.nPos, ", n_neg ", hc.nNeg, ", n_zero ", hc.nZero,
         ", hit rate ", DoubleToString(hc.hitRate, 2), "%");

   //--- J. Server-time conversion for every mismatch event
   Print("---------------- MISMATCH EVENTS: London -> server conversion ----------------");
   int nMis = 0;
   for(int e = 0; e < N_EVENTS; e++)
   {
      if(!g_eMis[e])
         continue;
      nMis++;
      string line = "   " + FormatDate(g_eE[e]) + " (UK and US in different DST states):";
      for(int b = 0; b < N_BOUND; b++)
         line += " " + BOUND_LABEL[b] + "->" + TimeToString(g_eBound[e * N_BOUND + b], TIME_MINUTES);
      Print(line);
   }
   if(nMis == 0)
      Print("   none");
   else
      Print("   ", nMis, " mismatch events (about 4 expected: 2022-10-31, 2023-10-31, 2024-03-29, 2024-10-31)");

   //--- K. ATTENTION (flag only)
   Print("---------------- ATTENTION ----------------");
   int attention = 0;
   if(StringLen(g_spIssues) > 0 || !g_spOk)
   {
      attention++;
      Print("*** ATTENTION: ", INDEX_SYMBOL, ": ", (StringLen(g_spIssues) > 0 ? g_spIssues : "not loaded"));
   }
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
      if(g_pairs[p].nMissing > 0)
      {
         attention++;
         Print("*** ATTENTION: ", PAIRS[p], " has ", g_pairs[p].nMissing, " MISSING_BAR events");
      }
   }
   for(int e = 0; e < N_EVENTS; e++)
   {
      if(!g_eHasSp[e] || g_eSign[e] == 0)
      {
         attention++;
         Print("*** ATTENTION: NO_SP_SIGN for ", FormatDate(g_eE[e]), " (excluded from Test B only)");
      }
   }
   for(int ci = 0; ci < N_CELLS_A; ci++)
      if(g_cellsA[ci].trimWarn)
      {
         attention++;
         Print("*** ATTENTION: TRIM_WARN A ", PAIRS[g_cellsA[ci].pair], " ", SETUP_NAME[g_cellsA[ci].setup], " x ",
               FOLLOW_NAME[g_cellsA[ci].follow], "  z=", DoubleToString(g_cellsA[ci].z, 3), "  trimmed z=",
               NumOrNan(g_cellsA[ci].trimDef, g_cellsA[ci].zTrim, 3));
      }
   for(int ci = 0; ci < N_CELLS_B; ci++)
      if(g_cellsB[ci].trimWarn)
      {
         attention++;
         Print("*** ATTENTION: TRIM_WARN B ", PAIRS[g_cellsB[ci].pair], " ", SLICE_NAME[g_cellsB[ci].follow],
               "  z=", DoubleToString(g_cellsB[ci].z, 3), "  trimmed z=", NumOrNan(g_cellsB[ci].trimDef, g_cellsB[ci].zTrim, 3));
      }
   if(attention == 0)
      Print("No ATTENTION conditions were raised.");
   if(g_stopped)
      Print("*** The run was stopped before every symbol finished; cells of unfinished pairs are empty and the pair rules are INCOMPLETE.");
   Print("Nothing was filled, repaired or moved. These lines only flag. No pass/fail decision is made on the data.");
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
   Print("FX Month-End Event Study v1.00 | M1 | MEASUREMENT ONLY, NO TRADING | Test A 84 cells, Test B 35 cells");
   Print("All timestamps are raw broker SERVER time as returned by MT5, unless a line says London.");

   g_rangeEnd = D'2024.12.31 23:59:59';
   if(g_rangeEnd > OOS_LAST_ALLOWED)
      g_rangeEnd = OOS_LAST_ALLOWED;
   Print("Events: last weekday of each month, 2021-04 to 2024-12 (", N_EVENTS, " per pair).  Clamp ",
         TimeToString(OOS_LAST_ALLOWED, TIME_DATE | TIME_SECONDS));

   if(InpLoadTimeoutSec < 1)
   {
      Print("ERROR: InpLoadTimeoutSec must be 1 or more. Aborting.");
      return;
   }
   if(InpZBarA <= 0.0 || InpZBarB <= 0.0)
   {
      Print("ERROR: the z bars must be positive. Aborting.");
      return;
   }
   if(MathAbs(InpZBarA - 3.43) > 1.0e-12)
      Print("WARNING: InpZBarA is ", DoubleToString(InpZBarA, 4), ", not the pre-registered 3.43.");
   if(MathAbs(InpZBarB - 3.19) > 1.0e-12)
      Print("WARNING: InpZBarB is ", DoubleToString(InpZBarB, 4), ", not the pre-registered 3.19.");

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

   if(!BuildEvents())
      return;
   if(g_calDisagree > 0 || g_boundDateBad > 0 || g_lastWdBad > 0 || g_dpBad > 0)
   {
      Print("ERROR: event calendar checks failed (mismatch disagreements ", g_calDisagree, ", boundaries off their date ",
            g_boundDateBad, ", E not last weekday ", g_lastWdBad, ", D/P problems ", g_dpBad, "). Aborting before any history is read.");
      return;
   }
   Print("Events built: ", N_EVENTS, "  first ", FormatDate(g_eE[0]), "  last ", FormatDate(g_eE[N_EVENTS - 1]));

   //--- Pair set-up
   ArrayResize(g_pairs, N_PAIRS);
   ArrayResize(g_cellsA, N_CELLS_A);
   ArrayResize(g_cellsB, N_CELLS_B);
   ArrayResize(g_combos, N_COMBO);
   ArrayResize(g_slices, N_SLICE);
   for(int p = 0; p < N_PAIRS; p++)
   {
      g_pairs[p].symbol      = PAIRS[p];
      g_pairs[p].status      = "OK";
      g_pairs[p].issues      = "";
      g_pairs[p].firstServer = 0;
      g_pairs[p].maxRead     = 0;
      g_pairs[p].bars        = 0;
      g_pairs[p].recountOk   = true;
      g_pairs[p].nMissing    = 0;
      g_pairs[p].nNoSign     = 0;
      g_pairs[p].nUsedA      = 0;
      g_pairs[p].nUsedB      = 0;
      g_pairs[p].priceBad    = 0;
      g_pairs[p].done        = false;

      ResetLastError();
      if(!SymbolSelect(PAIRS[p], true))
      {
         Print("ERROR: symbol ", PAIRS[p], " could not be found or selected (error ", GetLastError(),
               "). The cells are fixed, so the run is aborted. Check the exact broker name.");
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
            InitCell(g_cellsA[p * (N_SETUP * N_FOLLOW) + s * N_FOLLOW + f], p, s, f);
      for(int k = 0; k < N_SLICE; k++)
         InitCell(g_cellsB[p * N_SLICE + k], p, 0, k);
      for(int e = 0; e < N_EVENTS; e++)
         g_out[p][e] = 1;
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
   for(int k = 0; k < N_SLICE; k++)
   {
      g_slices[k].slice = k;
      g_slices[k].nPos = 0;
      g_slices[k].nNeg = 0;
      g_slices[k].nZpos = 0;
      g_slices[k].ok = false;
   }

   Print("Pairs (", N_PAIRS, "): EURUSD, GBPUSD, AUDUSD, NZDUSD, USDJPY, USDCAD, USDCHF   direction symbol: ", INDEX_SYMBOL);
   Print("Cost bars (pips, fixed): EURUSD 1.05, GBPUSD 1.50, AUDUSD 1.20, NZDUSD 1.65, USDJPY 1.82, USDCAD 1.68, USDCHF 1.25");
   Print("Bars: Test A |z| >= ", DoubleToString(InpZBarA, 2), "; Test B z >= ", DoubleToString(InpZBarB, 2),
         ". Years rule ", YEARS_REQUIRED, " of ", N_YEARS, ". Trim = ceil(n/100) events with the largest |score|.");
   Print("Terminal 'Max bars in chart' (TERMINAL_MAXBARS) = ", TerminalInfoInteger(TERMINAL_MAXBARS));

   if(!OpenOutputs(BuildStamp()))
      return;

   //--- Stage 1: the S&P sign
   Print("======== US500 stage: ", INDEX_SYMBOL, "  (elapsed ", (long)(GetTickCount64() - scriptStart) / 1000, " s) ========");
   LoadUs500();
   Print(INDEX_SYMBOL, ": 23:00 closes collected ", g_nSp, "  M1 bars ", g_spBars,
         "  max time read ", (g_spMaxRead > 0 ? FormatDT(g_spMaxRead) : "n/a"));
   ComputeEventSp();
   WriteEventsFile();
   PrintEventTable();

   //--- Stage 2: one pair at a time
   int pairsDone = 0;
   for(int p = 0; p < N_PAIRS; p++)
   {
      if(IsStopped())
      {
         g_stopped = true;
         Print("Script stopped by the user. Finished pairs are already in the raw and skips files.");
         break;
      }
      const ulong pairStart = GetTickCount64();
      Print("======== [", p + 1, "/", N_PAIRS, "] ", PAIRS[p], "  (elapsed ", (long)(GetTickCount64() - scriptStart) / 1000, " s) ========");
      ProcessPair(p);
      if(g_pairs[p].done)
      {
         pairsDone++;
         Print(PAIRS[p], ": ", g_pairs[p].status, "  events used A ", g_pairs[p].nUsedA, " B ", g_pairs[p].nUsedB,
               "  missing ", g_pairs[p].nMissing, "  M1 bars ", g_pairs[p].bars,
               "  max time read ", (g_pairs[p].maxRead > 0 ? FormatDT(g_pairs[p].maxRead) : "n/a"));
      }
      Print("======== ", PAIRS[p], " finished in ", (long)(GetTickCount64() - pairStart) / 1000,
            " s  (run total ", (long)(GetTickCount64() - scriptStart) / 1000, " s) ========");
   }

   ComputeCombosAndSlices();
   WriteResultFiles();
   CloseOutputs();

   PrintSkipTable();
   PrintComboTable();
   PrintCellTableA();
   PrintSliceTable();
   PrintCellTableB();
   PrintCandidates();
   PrintChecks();

   int candA = 0, candB = 0, comboOk = 0, sliceOk = 0;
   for(int ci = 0; ci < N_CELLS_A; ci++)
      if(g_cellsA[ci].candidate) candA++;
   for(int ci = 0; ci < N_CELLS_B; ci++)
      if(g_cellsB[ci].candidate) candB++;
   for(int gi = 0; gi < N_COMBO; gi++)
      if(g_combos[gi].ok) comboOk++;
   for(int k = 0; k < N_SLICE; k++)
      if(g_slices[k].ok) sliceOk++;
   Print("SUMMARY: pairs finished ", pairsDone, " of ", N_PAIRS, ". Test A: combos passing the pair rule ", comboOk,
         " of ", N_COMBO, ", CANDIDATE cells ", candA, ". Test B: slices passing the pair rule ", sliceOk, " of ", N_SLICE,
         ", CANDIDATE cells ", candB);
   for(int i = 0; i < N_FILES; i++)
      Print("CSV: ", g_fileNames[i]);
   Print("Location: ", TerminalInfoString(TERMINAL_DATA_PATH), "\\MQL5\\Files\\");
   Print("Total run time: ", (long)(GetTickCount64() - scriptStart) / 1000, " s");
   Print("==================================================================");
}
//+------------------------------------------------------------------+
