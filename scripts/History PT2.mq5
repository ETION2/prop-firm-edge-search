//+------------------------------------------------------------------+
//|  CryptoFirstBar.mq5                                              |
//|  First-bar and per-year completeness report for crypto CFDs      |
//|  (SCRIPT). Reads bar TIMES and COUNTS only. No prices, no        |
//|  indicators, no trading, no chart changes.                       |
//|                                                                  |
//|  v2.00: adds a per-calendar-year completeness table and the      |
//|         longest clean stretch per symbol (spec: "Crypto History  |
//|         Check Handoff"). Fixes to v1.00:                         |
//|         - the "Max bars in chart" hint is printed only if that   |
//|           setting is actually low;                               |
//|         - a first-bar offset under 48 hours is now OK with a     |
//|           note; MISMATCH only for 48 hours or more.              |
//|         Loading, symbol list, OOS clamp and cross-check are      |
//|         unchanged. The per-year counts come from the SAME array  |
//|         of H1 bar times the cross-check copy already loads, so   |
//|         there is no extra loading.                               |
//|                                                                  |
//|  SERVER TIME                                                     |
//|    All times are broker SERVER time exactly as MT5 returns them. |
//|    No timezone or DST correction is applied.                     |
//|                                                                  |
//|  PER SYMBOL (as v1.00)                                           |
//|    1. SymbolSelect.                                              |
//|    2. Local first date (SERIES_FIRSTDATE) read before any copy.  |
//|    3. Small CopyTime ending at the clamp to force sync; wait for |
//|       SERIES_SYNCHRONIZED.                                       |
//|    4. Server first date (SERIES_SERVER_FIRSTDATE). After the     |
//|       clamp = NO_IS_DATA, nothing else is read.                  |
//|    5. Cross-check: CopyTime of ALL H1 bar times from the        |
//|       cross-check start to the clamp.                            |
//|                                                                  |
//|  STATUS (one value per row; the first that applies wins and      |
//|  every problem is still listed in the issues column)             |
//|    NOT_FOUND > LOAD_FAILED > NO_IS_DATA > MISMATCH > OK          |
//|    First-bar offset (server first vs first copied bar):          |
//|      same clock hour            -> OK                            |
//|      under 48 hours             -> OK, note "first-bar offset N h"|
//|      48 hours or more, or the server date unavailable            |
//|                                 -> retried once, then MISMATCH   |
//|                                                                  |
//|  PER CALENDAR YEAR (from the year of the first bar to the clamp  |
//|  year; bars counted by OPEN time in server time)                 |
//|    expected hours: real calendar hours. The first year counts    |
//|      from the first bar; the last year ends at the clamp.        |
//|    weekday = Monday-Friday, weekend = Saturday and Sunday        |
//|      (server-time day of week).                                  |
//|    cov_total = bars / expected_total, cov_weekday, cov_weekend   |
//|      likewise. All percentages are rounded to one decimal, and   |
//|      the ROUNDED value is the one compared with every cut-off,   |
//|      so what you see in the table is what decided.               |
//|    mode: 24/7     if cov_weekend >= InpModeWeekendHighPct        |
//|          WEEKDAY  if cov_weekend <  InpModeWeekendLowPct         |
//|          MIXED    otherwise                                      |
//|          n/a      if the year has no expected weekend hours      |
//|    clean: Y if mode is 24/7 and cov_total >= InpCleanPct, or     |
//|           mode is WEEKDAY and cov_weekday >= InpCleanPct.        |
//|           MIXED and n/a years are never clean. The first-bar     |
//|           year is partial, so it is never clean.                 |
//|                                                                  |
//|  OOS SEAL                                                        |
//|    Range end is hard-clamped to 2024.12.31 23:59:59 in code.     |
//|    Every copy ends at the clamp. The maximum bar time read is    |
//|    printed per symbol and checked.                               |
//|                                                                  |
//|  No selection, no ranking, no pass/fail labels on the data.      |
//|                                                                  |
//|  OUTPUT (MQL5/Files)                                             |
//|    crypto_history_summary_<YYYYMMDD_HHMM>.csv  (one row/symbol)  |
//|    crypto_history_byyear_<YYYYMMDD_HHMM>.csv                     |
//|      (one row per symbol per year, first-bar year to clamp year; |
//|       only for symbols with a complete copy: OK or MISMATCH)     |
//|  Rows are appended as each symbol finishes.                      |
//+------------------------------------------------------------------+
#property copyright "Crypto history check"
#property version   "2.00"
#property description "First-bar and per-year completeness report for crypto symbols. No trading."
#property script_show_inputs

//--- Hard OOS limit: no bar opened after this time may be read.
const datetime OOS_LAST_ALLOWED = D'2024.12.31 23:59:59';

#define SYNC_PROBE_DAYS   30     // size of the small sync copy, ending at the clamp
#define MAX_YEARS         40     // maximum calendar years between the cross-check start and the clamp
#define OFFSET_LIMIT_HRS  48     // first-bar offset of this many hours or more = MISMATCH


//=== Inputs ==========================================================
input group "=== Symbols (comma separated, exact broker names) ==="
input string   InpSymbolList = "BTCUSD,DASHUSD,ETHUSD,LTCUSD,XRPUSD,XMRUSD,NEOUSD,ADAUSD,DOTUSD,DOGEUSD,SOLUSD,AVAUSD,BCHUSD,ETCUSD,BNBUSD,SANUSD,LNKUSD,NERUSD,ALGUSD,ICPUSD,AAVUSD,BARUSD,GALUSD,GRTUSD,IMXUSD,MANUSD,VECUSD,XLMUSD,UNIUSD,XTZUSD";   // Symbol list

input group "=== Range (end is clamped to 2024.12.31 23:59:59) ==="
input datetime InpCrossCheckFrom = D'2010.01.01 00:00';     // Cross-check copy starts here
input datetime InpRangeEnd       = D'2024.12.31 23:59:59';  // Range end

input group "=== Per-year completeness cut-offs (percent) ==="
input double   InpCleanPct             = 99.0;   // A year is clean at this coverage or higher
input double   InpModeWeekendHighPct   = 80.0;   // Weekend coverage at or above this = 24/7
input double   InpModeWeekendLowPct    = 5.0;    // Weekend coverage below this = WEEKDAY

input group "=== Housekeeping ==="
input int      InpLoadTimeoutSec  = 60;     // Max seconds to wait per step (sync, full copy) per symbol
input bool     InpListOtherCrypto = true;   // Log crypto symbols on the terminal that are not in the list


//=== Reference: counts from the previous run (regression check) ======
const string REG_SYMBOL[9] = {"BTCUSD", "ETHUSD", "XRPUSD", "DOGEUSD", "BCHUSD", "ETCUSD", "AAVUSD", "GRTUSD", "MANUSD"};
const long   REG_BARS[9]   = {25283, 24260, 25504, 24027, 63623, 63594, 35020, 34996, 35020};


//=== Data structures =================================================

// One output row = one requested symbol.
struct SymbolRow
{
   string   symbol;
   string   status;          // OK, NOT_FOUND, LOAD_FAILED, MISMATCH, NO_IS_DATA
   datetime firstServer;     // SERIES_SERVER_FIRSTDATE, 0 = not available
   datetime firstLocal;      // SERIES_FIRSTDATE read before any copy, 0 = not available
   datetime firstCopy;       // earliest time returned by the cross-check copy, 0 = none
   datetime lastIn;          // last bar time returned (always <= clamp), 0 = none
   long     bars;            // H1 bars returned from the cross-check start to the clamp
   double   years;           // calendar years from the first bar to the clamp
   string   issues;          // free text, empty if none
   datetime maxRead;         // latest bar time read for this symbol, 0 = none read
   bool     recountOk;       // independent recount of the times equals the copy count

   // Raw per-year counts from the cross-check copy. Index = calendar year - g_yearBase.
   long     rBars[MAX_YEARS];
   long     rWd[MAX_YEARS];  // bars on Monday-Friday
   long     rWe[MAX_YEARS];  // bars on Saturday-Sunday

   // Per-year table slice and clean-stretch summary
   bool     yearsBuilt;      // per-year rows exist for this symbol
   int      yearRowStart;    // first index in g_years
   int      yearRowCount;
   int      cleanStart;      // first calendar year of the longest clean run (0 = none)
   int      cleanEnd;
   int      cleanLen;
   long     cleanBars;
   string   cleanMode;
   int      cleanTotal;      // clean years in total, even if not consecutive
};

// One row of the per-year table (one symbol, one calendar year).
struct YearRow
{
   int    symIdx;
   int    year;
   bool   firstYear;         // the year of the first bar (partial, never clean)
   bool   fullYear;          // expected hours cover the whole calendar year
   long   bars;
   long   wd;
   long   we;
   long   expTotal;
   long   expWd;
   long   expWe;
   double covTotal;          // percent, rounded to 1 decimal
   double covWd;
   double covWe;
   bool   covWdOk;           // false if there are no expected weekday hours
   bool   covWeOk;           // false if there are no expected weekend hours
   string mode;              // 24/7, WEEKDAY, MIXED, n/a
   bool   clean;
};


//=== Global state (g_ prefix) ========================================
string      g_symList[];
SymbolRow   g_rows[];
YearRow     g_years[];
datetime    g_rangeEnd = 0;              // clamped
int         g_yearBase = 0;              // calendar year of the cross-check start
int         g_nYears   = 0;              // calendar years from g_yearBase to the clamp year
datetime    g_yearStart[];               // Jan 1 00:00 of each year; one extra entry = Jan 1 after the last year
int         g_rowsWritten      = 0;
int         g_yearRowsWritten  = 0;
int         g_hSummary = INVALID_HANDLE;
int         g_hByYear  = INVALID_HANDLE;


//+------------------------------------------------------------------+
//| Small helpers                                                    |
//+------------------------------------------------------------------+
string FormatTime(const datetime t)
{
   return TimeToString(t, TIME_DATE | TIME_MINUTES);
}

// Time as text, or "n/a" when it is not available.
string FormatTimeOrNa(const datetime t)
{
   if(t <= 0) return "n/a";
   return FormatTime(t);
}

// Append a problem to a row's issues text.
void AddRowIssue(SymbolRow &row, const string text)
{
   if(StringLen(row.issues) > 0)
      row.issues += "; ";
   row.issues += text;
}

// Two times are "the same H1 bar" if they fall in the same clock hour.
bool SameHourBar(const datetime a, const datetime b)
{
   const long ha = (long)a - ((long)a % 3600);
   const long hb = (long)b - ((long)b % 3600);
   return (ha == hb);
}

// Day of week of a server time: 0 = Sunday ... 6 = Saturday (same numbering as MqlDateTime).
// 1970.01.01 was a Thursday (4). Plain integer maths, no struct call per bar.
int DayOfWeekOf(const datetime t)
{
   return (int)((((long)t / 86400) + 4) % 7);
}

bool IsWeekend(const datetime t)
{
   const int dow = DayOfWeekOf(t);
   return (dow == 0 || dow == 6);
}

// Round a percentage to one decimal.
double Round1(const double v)
{
   return MathRound(v * 10.0) / 10.0;
}

// Percentage text with one decimal, or "nan".
string PctOrNan(const bool ok, const double v)
{
   if(!ok) return "nan";
   return DoubleToString(v, 1);
}

// Jan 1 00:00 of a calendar year.
datetime YearStartOf(const int year)
{
   MqlDateTime dt;
   dt.year = year;
   dt.mon  = 1;
   dt.day  = 1;
   dt.hour = 0;
   dt.min  = 0;
   dt.sec  = 0;
   return StructToTime(dt);
}

int YearOfTime(const datetime t)
{
   MqlDateTime dt;
   TimeToStruct(t, dt);
   return dt.year;
}

void InitRow(SymbolRow &row, const string symbol)
{
   row.symbol      = symbol;
   row.status      = "OK";
   row.firstServer = 0;
   row.firstLocal  = 0;
   row.firstCopy   = 0;
   row.lastIn      = 0;
   row.bars        = 0;
   row.years       = 0.0;
   row.issues      = "";
   row.maxRead     = 0;
   row.recountOk   = true;
   for(int y = 0; y < MAX_YEARS; y++)
   {
      row.rBars[y] = 0;
      row.rWd[y]   = 0;
      row.rWe[y]   = 0;
   }
   row.yearsBuilt   = false;
   row.yearRowStart = 0;
   row.yearRowCount = 0;
   row.cleanStart   = 0;
   row.cleanEnd     = 0;
   row.cleanLen     = 0;
   row.cleanBars    = 0;
   row.cleanMode    = "n/a";
   row.cleanTotal   = 0;
}


//+------------------------------------------------------------------+
//| ParseSymbolList - names are used exactly as typed. Empty entries |
//| and duplicates are dropped with a message.                       |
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
//| ForceSync - make the terminal build and synchronise the H1       |
//| series. A SMALL copy that ends at the clamp is used, so no bar   |
//| from 2025 onward is touched. Repeats until SERIES_SYNCHRONIZED   |
//| is true or the timeout is hit. Never waits for a tick.           |
//+------------------------------------------------------------------+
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
      CopyTime(sym, PERIOD_H1, probeFrom, g_rangeEnd, probe);
      if(SeriesInfoInteger(sym, PERIOD_H1, SERIES_SYNCHRONIZED) != 0)
         return true;

      if(GetTickCount64() - startTick > limitMs)
         return false;
      Sleep(500);
   }
   return false;
}


//+------------------------------------------------------------------+
//| LoadAllTimes - the independent cross-check copy: every H1 bar    |
//| time from the cross-check start to the clamp. Repeats until the  |
//| count has stopped growing AND the series is synchronized, or the |
//| timeout is hit. timedOut is set if the timeout ended the wait.   |
//+------------------------------------------------------------------+
int LoadAllTimes(const string sym, datetime &times[], bool &timedOut)
{
   ArraySetAsSeries(times, false);                 // oldest bar at index 0
   timedOut = false;

   const ulong limitMs   = (ulong)InpLoadTimeoutSec * 1000;
   const ulong startTick = GetTickCount64();

   int copied      = 0;
   int prevCount   = -1;
   int stableReads = 0;

   while(!IsStopped())
   {
      ResetLastError();
      copied = CopyTime(sym, PERIOD_H1, InpCrossCheckFrom, g_rangeEnd, times);
      const bool synced = (SeriesInfoInteger(sym, PERIOD_H1, SERIES_SYNCHRONIZED) != 0);

      if(copied > 0 && copied == prevCount)
         stableReads++;
      else
         stableReads = 0;
      prevCount = copied;

      if(stableReads >= 2 && synced)
         return copied;                            // stable and synchronized

      if(GetTickCount64() - startTick > limitMs)
      {
         timedOut = true;
         return copied;
      }
      Sleep(500);
   }
   return copied;
}


//+------------------------------------------------------------------+
//| CountYearBars - split the returned bar times by calendar year    |
//| and by weekday / weekend. The times are in ascending order, so   |
//| one pointer walks through the year boundaries once.              |
//+------------------------------------------------------------------+
void CountYearBars(const datetime &times[], const int n, SymbolRow &row)
{
   for(int y = 0; y < MAX_YEARS; y++)
   {
      row.rBars[y] = 0;
      row.rWd[y]   = 0;
      row.rWe[y]   = 0;
   }

   int yi = 0;                                     // current year index
   for(int i = 0; i < n; i++)
   {
      const datetime t = times[i];
      while(yi + 1 < g_nYears && t >= g_yearStart[yi + 1])
         yi++;

      row.rBars[yi]++;
      if(IsWeekend(t))
         row.rWe[yi]++;
      else
         row.rWd[yi]++;
   }
}


//+------------------------------------------------------------------+
//| MeasureSymbol - one full pass: server first date, cross-check    |
//| copy, then fill the row's measured fields. Called once, and once |
//| more only if the first pass shows a mismatch.                    |
//| Returns the number of times copied (<= 0 means none).            |
//+------------------------------------------------------------------+
int MeasureSymbol(const string sym, SymbolRow &row, bool &timedOut, bool &oosViolation)
{
   oosViolation = false;

   row.firstServer = (datetime)SeriesInfoInteger(sym, PERIOD_H1, SERIES_SERVER_FIRSTDATE);

   datetime times[];
   const int n = LoadAllTimes(sym, times, timedOut);

   row.firstCopy = 0;
   row.lastIn    = 0;
   row.bars      = 0;
   row.years     = 0.0;
   row.maxRead   = 0;
   row.recountOk = true;
   for(int y = 0; y < MAX_YEARS; y++)
   {
      row.rBars[y] = 0;
      row.rWd[y]   = 0;
      row.rWe[y]   = 0;
   }

   if(n <= 0)
      return n;

   // OOS safety net: the copy ends at the clamp, so this must never fire.
   const datetime lastTime = times[n - 1];
   row.maxRead = lastTime;
   if(lastTime > OOS_LAST_ALLOWED)
   {
      oosViolation = true;
      return n;
   }

   row.firstCopy = times[0];
   row.lastIn    = lastTime;
   row.bars      = n;
   row.years     = (double)((long)g_rangeEnd - (long)row.firstCopy) / (365.25 * 86400.0);

   // Independent recount of the returned times (inside first..clamp)
   long recount = 0;
   for(int i = 0; i < n; i++)
   {
      if(times[i] >= row.firstCopy && times[i] <= g_rangeEnd)
         recount++;
   }
   row.recountOk = (recount == (long)n);

   // Per-year counts from the same array
   CountYearBars(times, n, row);

   ArrayFree(times);
   return n;
}


//+------------------------------------------------------------------+
//| ExpectedHours - real calendar hours in [startT, endExcl), split  |
//| into weekday (Mon-Fri) and weekend (Sat-Sun) by server time.     |
//| Both ends are on hour boundaries.                                |
//+------------------------------------------------------------------+
void ExpectedHours(const datetime startT, const datetime endExcl,
                   long &total, long &wd, long &we)
{
   total = 0;
   wd    = 0;
   we    = 0;
   for(datetime t = startT; t < endExcl; t += 3600)
   {
      total++;
      if(IsWeekend(t))
         we++;
      else
         wd++;
   }
}


//+------------------------------------------------------------------+
//| BuildYearRows - the per-year table for one symbol, then its      |
//| longest clean stretch. Only for a complete copy (OK / MISMATCH): |
//| a partial history would give misleading coverage.                |
//+------------------------------------------------------------------+
void BuildYearRows(const int symIdx, SymbolRow &row)
{
   if(row.status != "OK" && row.status != "MISMATCH")
      return;
   if(row.firstCopy <= 0 || row.bars <= 0)
      return;

   const int firstYearIdx = YearOfTime(row.firstCopy) - g_yearBase;
   if(firstYearIdx < 0 || firstYearIdx >= g_nYears)
      return;

   row.yearsBuilt   = true;
   row.yearRowStart = ArraySize(g_years);
   row.yearRowCount = 0;

   for(int yi = firstYearIdx; yi < g_nYears; yi++)
   {
      YearRow yr;
      yr.symIdx    = symIdx;
      yr.year      = g_yearBase + yi;
      yr.firstYear = (yi == firstYearIdx);

      // Expected hours: the first year counts from the first bar; the last year ends at the clamp
      const datetime startT  = yr.firstYear ? row.firstCopy : g_yearStart[yi];
      datetime endExcl = g_yearStart[yi + 1];          // end of the year, or just after the clamp if that is earlier
      if(g_rangeEnd + 1 < endExcl)
         endExcl = g_rangeEnd + 1;
      yr.fullYear = (!yr.firstYear && endExcl == g_yearStart[yi + 1]);
      ExpectedHours(startT, endExcl, yr.expTotal, yr.expWd, yr.expWe);

      yr.bars = row.rBars[yi];
      yr.wd   = row.rWd[yi];
      yr.we   = row.rWe[yi];

      // Coverage, rounded to one decimal. The rounded value decides mode and clean.
      yr.covTotal = (yr.expTotal > 0) ? Round1(100.0 * (double)yr.bars / (double)yr.expTotal) : 0.0;
      yr.covWdOk  = (yr.expWd > 0);
      yr.covWeOk  = (yr.expWe > 0);
      yr.covWd    = yr.covWdOk ? Round1(100.0 * (double)yr.wd / (double)yr.expWd) : 0.0;
      yr.covWe    = yr.covWeOk ? Round1(100.0 * (double)yr.we / (double)yr.expWe) : 0.0;

      if(!yr.covWeOk)
         yr.mode = "n/a";
      else if(yr.covWe >= InpModeWeekendHighPct)
         yr.mode = "24/7";
      else if(yr.covWe < InpModeWeekendLowPct)
         yr.mode = "WEEKDAY";
      else
         yr.mode = "MIXED";

      yr.clean = false;
      if(!yr.firstYear)
      {
         if(yr.mode == "24/7" && yr.covTotal >= InpCleanPct)
            yr.clean = true;
         if(yr.mode == "WEEKDAY" && yr.covWdOk && yr.covWd >= InpCleanPct)
            yr.clean = true;
      }

      const int size = ArraySize(g_years);
      ArrayResize(g_years, size + 1);
      g_years[size] = yr;
      row.yearRowCount++;
   }

   //--- Longest run of consecutive clean years. Ties: the more recent run wins.
   int  bestStart = 0;
   int  bestEnd   = 0;
   int  bestLen   = 0;
   int  bestTies  = 0;
   int  curStart  = 0;
   int  curLen    = 0;
   for(int k = 0; k <= row.yearRowCount; k++)
   {
      const bool isClean = (k < row.yearRowCount) && g_years[row.yearRowStart + k].clean;
      if(isClean)
      {
         if(curLen == 0)
            curStart = g_years[row.yearRowStart + k].year;
         curLen++;
         row.cleanTotal++;
      }
      else
      {
         if(curLen > 0)
         {
            if(curLen > bestLen)
            {
               bestLen  = curLen;
               bestStart = curStart;
               bestEnd   = curStart + curLen - 1;
               bestTies  = 1;
            }
            else if(curLen == bestLen)
            {
               bestStart = curStart;                // tie: keep the more recent run
               bestEnd   = curStart + curLen - 1;
               bestTies++;
            }
         }
         curLen = 0;
      }
   }

   if(bestLen > 0)
   {
      row.cleanStart = bestStart;
      row.cleanEnd   = bestEnd;
      row.cleanLen   = bestLen;

      // Bars inside the stretch, and the mode(s) it contains, in year order
      string modes = "";
      string lastMode = "";
      for(int k = 0; k < row.yearRowCount; k++)
      {
         const YearRow yr = g_years[row.yearRowStart + k];
         if(yr.year < bestStart || yr.year > bestEnd)
            continue;
         row.cleanBars += yr.bars;
         if(yr.mode != lastMode)
         {
            modes += (StringLen(modes) > 0 ? ">" : "") + yr.mode;
            lastMode = yr.mode;
         }
      }
      row.cleanMode = modes;

      if(bestTies > 1)
         AddRowIssue(row, "tie for longest clean stretch (" + IntegerToString(bestTies) + " runs of " +
                          IntegerToString(bestLen) + " years); the most recent is reported");
   }
}


// True if the server first date is missing, or differs from the first copied bar by 48 hours or more.
bool IsRealMismatch(const SymbolRow &row)
{
   if(row.firstServer <= 0)
      return true;
   const long diffSec = MathAbs((long)row.firstServer - (long)row.firstCopy);
   return (diffSec >= (long)OFFSET_LIMIT_HRS * 3600);
}


//+------------------------------------------------------------------+
//| ProcessSymbol - fill one row.                                    |
//+------------------------------------------------------------------+
void ProcessSymbol(const int symIdx, const string sym, SymbolRow &row)
{
   InitRow(row, sym);

   //--- 1. Find / select the symbol
   ResetLastError();
   if(!SymbolSelect(sym, true))
   {
      row.status = "NOT_FOUND";
      AddRowIssue(row, "symbol not found or could not be selected on this terminal (error " +
                       IntegerToString(GetLastError()) + "); check the exact name and any suffix");
      Print("NOT_FOUND: ", sym);
      return;
   }

   //--- 2. Local first date, read BEFORE any copy (what the local cache held)
   row.firstLocal = (datetime)SeriesInfoInteger(sym, PERIOD_H1, SERIES_FIRSTDATE);

   //--- 3. Force synchronisation (small copy ending at the clamp)
   if(!ForceSync(sym))
   {
      row.status = "LOAD_FAILED";
      AddRowIssue(row, "H1 series did not synchronise within " + IntegerToString(InpLoadTimeoutSec) + " s");
      Print("LOAD_FAILED: ", sym, " (sync timeout)");
      return;
   }

   //--- 4. Server first date. After the clamp = no in-sample data; read nothing else.
   const datetime serverFirst = (datetime)SeriesInfoInteger(sym, PERIOD_H1, SERIES_SERVER_FIRSTDATE);
   if(serverFirst > g_rangeEnd)
   {
      row.firstServer = serverFirst;
      row.status      = "NO_IS_DATA";
      AddRowIssue(row, "first server bar " + FormatTime(serverFirst) +
                       " is after the 2024.12.31 clamp; no bar times read");
      Print("NO_IS_DATA: ", sym, " first server bar ", FormatTime(serverFirst));
      return;
   }

   //--- 5. Cross-check copy (one retry if the first pass looks like a real mismatch)
   bool timedOut     = false;
   bool oosViolation = false;
   int  n = MeasureSymbol(sym, row, timedOut, oosViolation);

   const bool firstPassMismatch = (n > 0 && !timedOut && !oosViolation && IsRealMismatch(row));
   if(firstPassMismatch)
   {
      Print(sym, ": server first date and copy first bar differ by 48 h or more (or the server date is missing); retrying once.");
      Sleep(2000);
      ForceSync(sym);
      n = MeasureSymbol(sym, row, timedOut, oosViolation);
   }

   //--- 6. Decide the status and collect every problem
   bool loadFailed = false;
   bool mismatch   = false;

   if(oosViolation)
   {
      loadFailed = true;
      AddRowIssue(row, "FATAL: a bar after the OOS limit was returned (" + FormatTime(row.maxRead) + "); row discarded");
      row.firstCopy = 0;
      row.lastIn    = 0;
      row.bars      = 0;
      row.years     = 0.0;
   }
   else if(n <= 0)
   {
      loadFailed = true;
      AddRowIssue(row, "no H1 bar times returned although the server first date is " + FormatTimeOrNa(row.firstServer));
   }
   else if(timedOut)
   {
      loadFailed = true;
      AddRowIssue(row, "cross-check copy timed out after " + IntegerToString(InpLoadTimeoutSec) +
                       " s; the values shown come from PARTIAL history");
   }

   if(n > 0 && !oosViolation)
   {
      if(row.firstServer <= 0)
      {
         mismatch = true;
         AddRowIssue(row, "server first date unavailable (SERIES_SERVER_FIRSTDATE returned 0)");
      }
      else
      {
         const long diffSec = MathAbs((long)row.firstServer - (long)row.firstCopy);
         const double offsetHours = (double)diffSec / 3600.0;
         if(diffSec >= (long)OFFSET_LIMIT_HRS * 3600)
         {
            mismatch = true;
            AddRowIssue(row, "server first bar " + FormatTime(row.firstServer) +
                             " differs from CopyTime first bar " + FormatTime(row.firstCopy) +
                             " by " + DoubleToString(offsetHours, 1) + " h");
            // Only point at the bar-count setting if it really is low compared with the bars returned
            const long maxBars = (long)TerminalInfoInteger(TERMINAL_MAXBARS);
            if(row.firstCopy > row.firstServer && maxBars < (long)n + (long)n / 10)
               AddRowIssue(row, "HINT: 'Max bars in chart' / 'Max bars in history' (Tools > Options > Charts) is " +
                                IntegerToString(maxBars) + ", close to the " + IntegerToString(n) + " bars returned");
         }
         else if(!SameHourBar(row.firstServer, row.firstCopy))
         {
            // Under 48 hours: still OK, with a note
            AddRowIssue(row, "first-bar offset " + DoubleToString(offsetHours, 1) + " h");
         }
      }
      if(row.firstCopy > row.lastIn)
         AddRowIssue(row, "first bar is later than the last in-sample bar");
      if(!row.recountOk)
         AddRowIssue(row, "recount of the returned times differs from the copy count");
   }

   if(loadFailed)
      row.status = "LOAD_FAILED";
   else if(mismatch)
      row.status = "MISMATCH";
   else
      row.status = "OK";

   //--- 7. Per-year table and clean stretch (complete copies only)
   BuildYearRows(symIdx, row);

   Print(sym, ": ", row.status, "  first server ", FormatTimeOrNa(row.firstServer),
         "  first copy ", FormatTimeOrNa(row.firstCopy),
         "  bars ", row.bars, "  max time read ", FormatTimeOrNa(row.maxRead));
   if(row.yearsBuilt)
   {
      if(row.cleanLen > 0)
         Print("   longest clean stretch: ", row.cleanStart, "-", row.cleanEnd, " (", row.cleanLen,
               " years, ", row.cleanBars, " bars, mode ", row.cleanMode, ");  clean years in total: ", row.cleanTotal);
      else
         Print("   no clean year (a clean year needs ", DoubleToString(InpCleanPct, 1), "% coverage; clean years in total: 0)");
   }
}


//+------------------------------------------------------------------+
//| Crypto symbols on the terminal that are not in the input list    |
//| (informational: shows whether the list is complete).             |
//+------------------------------------------------------------------+
void ListOtherCrypto()
{
   Print("---------------- OTHER CRYPTO SYMBOLS ON THE TERMINAL (not in the list) ----------------");
   const int total = SymbolsTotal(false);          // false = every symbol the terminal knows
   int found = 0;
   for(int i = 0; i < total; i++)
   {
      const string name = SymbolName(i, false);
      string path = SymbolInfoString(name, SYMBOL_PATH);
      StringToLower(path);
      if(StringFind(path, "crypto") < 0)
         continue;

      bool inList = false;
      for(int j = 0; j < ArraySize(g_symList); j++)
      {
         if(g_symList[j] == name)
            inList = true;
      }
      if(inList)
         continue;

      found++;
      Print("INFO: crypto symbol not in the list: ", name, "   path: ", SymbolInfoString(name, SYMBOL_PATH));
   }
   if(found == 0)
      Print("None found (every terminal symbol whose path contains 'crypto' is in the list).");
   Print("Terminal symbols checked: ", total, "   crypto symbols not in the list: ", found);
   Print("-----------------------------------------------------------------------------------------");
}


//+------------------------------------------------------------------+
//| CSV output                                                       |
//+------------------------------------------------------------------+
string BuildStamp()
{
   string stamp = TimeToString(TimeLocal(), TIME_DATE | TIME_MINUTES);   // "2026.12.10 14:53"
   StringReplace(stamp, ".", "");
   StringReplace(stamp, ":", "");
   StringReplace(stamp, " ", "_");                                       // "20261210_1453"
   return stamp;
}

bool OpenOutputs(const string stamp, string &summaryName, string &byYearName)
{
   summaryName = "crypto_history_summary_" + stamp + ".csv";
   byYearName  = "crypto_history_byyear_"  + stamp + ".csv";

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
      "symbol,status,first_bar_server,first_bar_local,first_bar_copytime,"
      "last_bar_in_sample,h1_bars_in_sample,years_in_sample,"
      "longest_clean_start,longest_clean_end,longest_clean_years,bars_in_clean_stretch,"
      "mode_in_stretch,clean_years_total,issues\r\n");
   FileWriteString(g_hByYear,
      "symbol,year,bars,weekday_bars,weekend_bars,expected_total,expected_weekday,expected_weekend,"
      "cov_total,cov_weekday,cov_weekend,mode,clean\r\n");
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

// Append one summary row. Commas inside the issues text are replaced so the columns stay intact.
void AppendSummaryRow(const SymbolRow &row)
{
   string issues = row.issues;
   StringReplace(issues, ",", ";");

   const bool hasBars = (row.status != "NOT_FOUND");

   string cleanStart = "n/a";
   string cleanEnd   = "n/a";
   string cleanLen   = "n/a";
   string cleanBars  = "n/a";
   string cleanMode  = "n/a";
   string cleanTotal = "n/a";
   if(row.yearsBuilt)
   {
      cleanLen   = IntegerToString(row.cleanLen);
      cleanBars  = IntegerToString(row.cleanBars);
      cleanTotal = IntegerToString(row.cleanTotal);
      if(row.cleanLen > 0)
      {
         cleanStart = IntegerToString(row.cleanStart);
         cleanEnd   = IntegerToString(row.cleanEnd);
         cleanMode  = row.cleanMode;
      }
   }

   const string line = row.symbol + "," +
                       row.status + "," +
                       FormatTimeOrNa(row.firstServer) + "," +
                       FormatTimeOrNa(row.firstLocal) + "," +
                       FormatTimeOrNa(row.firstCopy) + "," +
                       FormatTimeOrNa(row.lastIn) + "," +
                       (hasBars ? IntegerToString(row.bars) : "n/a") + "," +
                       (hasBars ? DoubleToString(row.years, 1) : "n/a") + "," +
                       cleanStart + "," + cleanEnd + "," + cleanLen + "," + cleanBars + "," +
                       cleanMode + "," + cleanTotal + "," +
                       issues;
   FileWriteString(g_hSummary, line + "\r\n");
   FileFlush(g_hSummary);
   g_rowsWritten++;
}

// Append this symbol's per-year rows.
void AppendYearRows(const SymbolRow &row)
{
   if(!row.yearsBuilt)
      return;

   for(int k = 0; k < row.yearRowCount; k++)
   {
      const YearRow yr = g_years[row.yearRowStart + k];
      const string line = row.symbol + "," +
                          IntegerToString(yr.year) + "," +
                          IntegerToString(yr.bars) + "," +
                          IntegerToString(yr.wd) + "," +
                          IntegerToString(yr.we) + "," +
                          IntegerToString(yr.expTotal) + "," +
                          IntegerToString(yr.expWd) + "," +
                          IntegerToString(yr.expWe) + "," +
                          DoubleToString(yr.covTotal, 1) + "," +
                          PctOrNan(yr.covWdOk, yr.covWd) + "," +
                          PctOrNan(yr.covWeOk, yr.covWe) + "," +
                          yr.mode + "," +
                          (yr.clean ? "Y" : "N");
      FileWriteString(g_hByYear, line + "\r\n");
      g_yearRowsWritten++;
   }
   FileFlush(g_hByYear);
}


//+------------------------------------------------------------------+
//| Experts-tab output                                               |
//+------------------------------------------------------------------+
// Summary table, same columns as the CSV (input order).
void PrintTable()
{
   Print("---------------- FIRST-BAR AND CLEAN-STRETCH TABLE (input order) ----------------");
   Print("symbol | status | first_bar_server | first_bar_local | first_bar_copytime | last_bar_in_sample | h1_bars | years | clean_start | clean_end | clean_years | bars_in_stretch | mode | clean_total | issues");
   for(int i = 0; i < ArraySize(g_rows); i++)
   {
      const bool hasBars = (g_rows[i].status != "NOT_FOUND");
      string cleanStart = "n/a";
      string cleanEnd   = "n/a";
      string cleanLen   = "n/a";
      string cleanBars  = "n/a";
      string cleanMode  = "n/a";
      string cleanTotal = "n/a";
      if(g_rows[i].yearsBuilt)
      {
         cleanLen   = IntegerToString(g_rows[i].cleanLen);
         cleanBars  = IntegerToString(g_rows[i].cleanBars);
         cleanTotal = IntegerToString(g_rows[i].cleanTotal);
         if(g_rows[i].cleanLen > 0)
         {
            cleanStart = IntegerToString(g_rows[i].cleanStart);
            cleanEnd   = IntegerToString(g_rows[i].cleanEnd);
            cleanMode  = g_rows[i].cleanMode;
         }
      }
      Print(g_rows[i].symbol, " | ", g_rows[i].status,
            " | ", FormatTimeOrNa(g_rows[i].firstServer),
            " | ", FormatTimeOrNa(g_rows[i].firstLocal),
            " | ", FormatTimeOrNa(g_rows[i].firstCopy),
            " | ", FormatTimeOrNa(g_rows[i].lastIn),
            " | ", (hasBars ? IntegerToString(g_rows[i].bars) : "n/a"),
            " | ", (hasBars ? DoubleToString(g_rows[i].years, 1) : "n/a"),
            " | ", cleanStart, " | ", cleanEnd, " | ", cleanLen, " | ", cleanBars, " | ", cleanMode, " | ", cleanTotal,
            " | ", g_rows[i].issues);
   }
   Print("---------------------------------------------------------------------------------");
}

// One line per symbol: each year as YYYY:coverage with a mode suffix, and * if the year is clean.
//   no suffix = 24/7  (coverage of ALL hours)
//   w         = WEEKDAY (coverage of WEEKDAY hours, the figure that decides clean for that mode)
//   m         = MIXED  (coverage of ALL hours)
//   ?         = n/a    (coverage of ALL hours)
void PrintYearGrid()
{
   Print("---------------- COVERAGE BY YEAR (server time) ----------------");
   Print("Legend: YYYY:coverage%  | no suffix = 24/7 (all hours)  w = WEEKDAY (weekday hours)  m = MIXED (all hours)  ? = n/a  | * = clean (>= ",
         DoubleToString(InpCleanPct, 1), "%)  | the first-bar year is partial and is never clean");
   for(int i = 0; i < ArraySize(g_rows); i++)
   {
      if(!g_rows[i].yearsBuilt)
      {
         Print(g_rows[i].symbol, " (", g_rows[i].status, ": no per-year data)");
         continue;
      }

      string line = g_rows[i].symbol + " ";
      for(int k = 0; k < g_rows[i].yearRowCount; k++)
      {
         const YearRow yr = g_years[g_rows[i].yearRowStart + k];
         string suffix = "";
         double value  = yr.covTotal;
         if(yr.mode == "WEEKDAY")
         {
            suffix = "w";
            value  = yr.covWd;
         }
         else if(yr.mode == "MIXED")
            suffix = "m";
         else if(yr.mode == "n/a")
            suffix = "?";
         line += IntegerToString(yr.year) + ":" + DoubleToString(value, 1) + suffix + (yr.clean ? "*" : "") + " ";
      }
      Print(line);
   }
   Print("----------------------------------------------------------------");
}


//+------------------------------------------------------------------+
//| Validation checks (printed at the end of the run)                |
//+------------------------------------------------------------------+
void PrintChecks(const int requested)
{
   Print("---------------- CHECKS ----------------");

   //--- A. Regression against the previous run (exact match required)
   int regDiff     = 0;
   int regCompared = 0;
   for(int r = 0; r < 9; r++)
   {
      int idx = -1;
      for(int i = 0; i < ArraySize(g_rows); i++)
      {
         if(g_rows[i].symbol == REG_SYMBOL[r])
            idx = i;
      }
      if(idx < 0 || g_rows[idx].bars <= 0 || (g_rows[idx].status != "OK" && g_rows[idx].status != "MISMATCH"))
      {
         Print("Regression ", REG_SYMBOL[r], ": not compared (symbol not in this run, or no complete copy)");
         continue;
      }
      regCompared++;
      const bool match = (g_rows[idx].bars == REG_BARS[r]);
      if(!match)
         regDiff++;
      Print("Regression ", REG_SYMBOL[r], ": h1_bars_in_sample = ", g_rows[idx].bars,
            "  previous run = ", REG_BARS[r], "  -> ", (match ? "MATCH" : "DIFF"));
   }
   Print("Regression vs previous run: ", regCompared, " compared, ", regDiff, " differ  -> ",
         (regDiff == 0 ? "PASS" : "FAIL"));
   if(regDiff > 0)
      Print("*** ATTENTION: the bar counts differ from the previous run. Stop and report this before using any other result.");

   //--- B. Sum of yearly bars equals h1_bars_in_sample
   int sumBad = 0;
   for(int i = 0; i < ArraySize(g_rows); i++)
   {
      if(!g_rows[i].yearsBuilt)
         continue;
      long sum = 0;
      for(int y = 0; y < g_nYears; y++)
         sum += g_rows[i].rBars[y];
      if(sum != g_rows[i].bars)
      {
         sumBad++;
         Print("  ERROR: ", g_rows[i].symbol, " sum of yearly bars ", sum, " != h1_bars_in_sample ", g_rows[i].bars);
      }
   }
   Print("Sum of yearly bars equals h1_bars_in_sample for every symbol: ", sumBad, " errors  -> ", (sumBad == 0 ? "PASS" : "FAIL"));

   //--- C. weekday + weekend equals bars for every year
   int wdweBad    = 0;
   int fullYearBad = 0;
   int mixedYears  = 0;
   int gradedYears = 0;
   for(int k = 0; k < ArraySize(g_years); k++)
   {
      if(g_years[k].wd + g_years[k].we != g_years[k].bars)
         wdweBad++;
      if(g_years[k].fullYear)
      {
         const bool splitOk = (g_years[k].expWd + g_years[k].expWe == g_years[k].expTotal);
         const bool daysOk  = (g_years[k].expTotal == 8760 || g_years[k].expTotal == 8784);
         if(!splitOk || !daysOk)
            fullYearBad++;
      }
      if(!g_years[k].firstYear)
      {
         gradedYears++;
         if(g_years[k].mode == "MIXED")
            mixedYears++;
      }
   }
   Print("weekday_bars + weekend_bars equals bars for every symbol-year: ", wdweBad, " errors  -> ", (wdweBad == 0 ? "PASS" : "FAIL"));
   Print("Full years: expected_weekday + expected_weekend = expected_total, and total is 8760 or 8784: ",
         fullYearBad, " errors  -> ", (fullYearBad == 0 ? "PASS" : "FAIL"));

   //--- D. Worked check of expected hours for one symbol (BCHUSD if available, otherwise the first with years)
   int worked = -1;
   for(int i = 0; i < ArraySize(g_rows); i++)
   {
      if(g_rows[i].yearsBuilt && g_rows[i].symbol == "BCHUSD")
         worked = i;
   }
   if(worked < 0)
   {
      for(int i = 0; i < ArraySize(g_rows); i++)
      {
         if(g_rows[i].yearsBuilt) { worked = i; break; }
      }
   }
   if(worked >= 0)
   {
      for(int k = 0; k < g_rows[worked].yearRowCount; k++)
      {
         const YearRow yr = g_years[g_rows[worked].yearRowStart + k];
         if(!yr.fullYear)
            continue;
         Print("Worked check ", g_rows[worked].symbol, " ", yr.year, ": expected_total ", yr.expTotal,
               " = expected_weekday ", yr.expWd, " + expected_weekend ", yr.expWe,
               "  (", (yr.expWd + yr.expWe == yr.expTotal ? "adds up" : "DOES NOT ADD UP"), ")",
               "   bars ", yr.bars, " = weekday ", yr.wd, " + weekend ", yr.we);
         break;
      }
   }

   //--- E. Hand-check BCHUSD: yearly coverage and the overall figure
   int bch = -1;
   for(int i = 0; i < ArraySize(g_rows); i++)
   {
      if(g_rows[i].symbol == "BCHUSD" && g_rows[i].yearsBuilt)
         bch = i;
   }
   if(bch >= 0)
   {
      Print("Hand-check BCHUSD yearly coverage:");
      long barsAll = 0;
      long expAll  = 0;
      for(int k = 0; k < g_rows[bch].yearRowCount; k++)
      {
         const YearRow yr = g_years[g_rows[bch].yearRowStart + k];
         barsAll += yr.bars;
         expAll  += yr.expTotal;
         Print("   ", yr.year, "  bars ", yr.bars, " / expected ", yr.expTotal, " = ", DoubleToString(yr.covTotal, 1),
               "%  weekend ", PctOrNan(yr.covWeOk, yr.covWe), "%  mode ", yr.mode, "  clean ", (yr.clean ? "Y" : "N"));
      }
      Print("   overall: ", barsAll, " / ", expAll, " = ",
            DoubleToString(expAll > 0 ? 100.0 * (double)barsAll / (double)expAll : 0.0, 1),
            "%  (the earlier run showed about 99.7%)");
   }
   else
      Print("Hand-check BCHUSD: BCHUSD has no per-year data in this run, so it was skipped.");

   //--- F. Row counts
   long expectedYearRows = 0;
   for(int i = 0; i < ArraySize(g_rows); i++)
      expectedYearRows += g_rows[i].yearRowCount;
   Print("Summary CSV rows written = ", g_rowsWritten, ", symbols requested = ", requested,
         "  -> ", (g_rowsWritten == requested && ArraySize(g_rows) == requested ? "PASS" : "FAIL"));
   Print("By-year CSV rows written = ", g_yearRowsWritten, ", expected (one per symbol per year, first-bar year to clamp year) = ",
         expectedYearRows, "  -> ", (g_yearRowsWritten == expectedYearRows ? "PASS" : "FAIL"));

   //--- G. OOS seal and sanity (as v1.00)
   datetime overallMax = 0;
   bool     oosOk      = true;
   for(int i = 0; i < ArraySize(g_rows); i++)
   {
      if(g_rows[i].maxRead > overallMax) overallMax = g_rows[i].maxRead;
      if(g_rows[i].maxRead > OOS_LAST_ALLOWED) oosOk = false;
      if(g_rows[i].maxRead > 0)
         Print(g_rows[i].symbol, " max bar time READ = ", FormatTime(g_rows[i].maxRead),
               "  (limit ", TimeToString(OOS_LAST_ALLOWED, TIME_DATE | TIME_SECONDS), ")  -> ",
               (g_rows[i].maxRead <= OOS_LAST_ALLOWED ? "PASS" : "FAIL"));
   }
   Print("OOS seal: overall max bar time READ = ", FormatTimeOrNa(overallMax),
         "  limit = ", TimeToString(OOS_LAST_ALLOWED, TIME_DATE | TIME_SECONDS),
         "  -> ", (oosOk && overallMax <= OOS_LAST_ALLOWED ? "PASS" : "FAIL"));

   int recountBad = 0;
   int firstAfterLast = 0;
   int mismatchRows = 0;
   int offsetNotes = 0;
   for(int i = 0; i < ArraySize(g_rows); i++)
   {
      if(!g_rows[i].recountOk) recountBad++;
      if(g_rows[i].firstCopy > 0 && g_rows[i].firstCopy > g_rows[i].lastIn) firstAfterLast++;
      if(g_rows[i].status == "MISMATCH") mismatchRows++;
      if(StringFind(g_rows[i].issues, "first-bar offset") >= 0) offsetNotes++;
   }
   Print("Rows where h1_bars_in_sample differs from the independent recount: ", recountBad, "  -> ", (recountBad == 0 ? "PASS" : "FAIL"));
   Print("Rows with first bar later than last in-sample bar: ", firstAfterLast, "  -> ", (firstAfterLast == 0 ? "PASS" : "FAIL"));
   Print("First-bar offset: ", offsetNotes, " rows OK with a note (under ", OFFSET_LIMIT_HRS, " h), ",
         mismatchRows, " rows MISMATCH (", OFFSET_LIMIT_HRS, " h or more, or no server date)");

   int btcIdx = -1;
   for(int i = 0; i < ArraySize(g_rows); i++)
   {
      if(g_rows[i].symbol == "BTCUSD")
         btcIdx = i;
   }
   if(btcIdx >= 0 && g_rows[btcIdx].firstCopy > 0)
   {
      int rank  = 1;
      int total = 0;
      for(int i = 0; i < ArraySize(g_rows); i++)
      {
         if(g_rows[i].firstCopy <= 0)
            continue;
         total++;
         if(g_rows[i].firstCopy < g_rows[btcIdx].firstCopy)
            rank++;
      }
      Print("Sanity: BTCUSD first bar ", FormatTime(g_rows[btcIdx].firstCopy), " ranks ", rank, " of ", total,
            " by earliest first bar  -> ", (rank <= 3 ? "PASS (earliest or near-earliest)" : "REVIEW (not near-earliest)"));
   }

   //--- H. Things the spec says to report, not to fix
   Print("MIXED years (weekend coverage between ", DoubleToString(InpModeWeekendLowPct, 1), "% and ",
         DoubleToString(InpModeWeekendHighPct, 1), "%): ", mixedYears, " of ", gradedYears, " symbol-years (first-bar years excluded)");
   if(gradedYears > 0 && mixedYears * 10 > gradedYears)
      Print("*** ATTENTION: more than 10% of symbol-years are MIXED. The 24/7 and WEEKDAY cut-offs may not fit this data. Report this; do not change the cut-offs without checking.");

   int serverMissing = 0;
   int notFound = 0;
   for(int i = 0; i < ArraySize(g_rows); i++)
   {
      if(g_rows[i].status == "NOT_FOUND") notFound++;
      if(g_rows[i].status != "NOT_FOUND" && g_rows[i].status != "LOAD_FAILED" &&
         g_rows[i].status != "NO_IS_DATA" && g_rows[i].firstServer <= 0)
         serverMissing++;
   }
   if(serverMissing * 2 > requested)
      Print("*** ATTENTION: SERIES_SERVER_FIRSTDATE was unavailable for ", serverMissing, " of ", requested, " symbols.");
   if(notFound * 2 > requested)
      Print("*** ATTENTION: ", notFound, " of ", requested, " symbols were NOT_FOUND. Crypto symbols may use a different naming convention on this account.");

   Print("The script made no trading calls, set no indicators, and did not wait for a tick or touch a chart.");
   Print("----------------------------------------");
}


//+------------------------------------------------------------------+
//| Day-of-week formula check against MT5's own date functions.      |
//| The per-year split depends on DayOfWeekOf(), so verify it once.  |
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
//| OnStart - script entry point                                     |
//+------------------------------------------------------------------+
void OnStart()
{
   const ulong scriptStart = GetTickCount64();

   Print("==================================================================");
   Print("Crypto History Check v2.00 | H1 | times and counts only | NO TRADING");
   Print("All times are broker SERVER time as returned by MT5. No timezone or DST correction is applied.");

   //--- Clamp the end to the OOS limit
   g_rangeEnd = InpRangeEnd;
   if(g_rangeEnd > OOS_LAST_ALLOWED)
   {
      Print("WARNING: range end ", FormatTime(InpRangeEnd), " is beyond the sealed OOS limit. Clamped to ",
            TimeToString(OOS_LAST_ALLOWED, TIME_DATE | TIME_SECONDS), ".");
      g_rangeEnd = OOS_LAST_ALLOWED;
   }
   if(InpCrossCheckFrom >= g_rangeEnd)
   {
      Print("ERROR: cross-check start must be before the range end. Aborting.");
      return;
   }
   if(InpLoadTimeoutSec < 1)
   {
      Print("ERROR: InpLoadTimeoutSec must be 1 or more. Aborting.");
      return;
   }
   if(InpModeWeekendLowPct > InpModeWeekendHighPct)
   {
      Print("ERROR: the WEEKDAY cut-off (low) must not be above the 24/7 cut-off (high). Aborting.");
      return;
   }

   //--- Calendar years between the cross-check start and the clamp
   g_yearBase = YearOfTime(InpCrossCheckFrom);
   g_nYears   = YearOfTime(g_rangeEnd) - g_yearBase + 1;
   if(g_nYears < 1 || g_nYears > MAX_YEARS)
   {
      Print("ERROR: the range spans ", g_nYears, " calendar years; the limit is ", MAX_YEARS, ". Aborting.");
      return;
   }
   ArrayResize(g_yearStart, g_nYears + 1);
   for(int i = 0; i <= g_nYears; i++)
      g_yearStart[i] = YearStartOf(g_yearBase + i);

   if(!CheckDayOfWeekFormula())
   {
      Print("ERROR: the day-of-week formula disagrees with MT5's own date functions. Aborting.");
      return;
   }

   if(!ParseSymbolList())
      return;
   const int requested = ArraySize(g_symList);
   Print("Symbols (", requested, "): ", InpSymbolList);
   Print("Cross-check copy: ", FormatTime(InpCrossCheckFrom), " -> ", FormatTime(g_rangeEnd),
         "   calendar years covered: ", g_yearBase, " to ", g_yearBase + g_nYears - 1);
   Print("Clean year: coverage >= ", DoubleToString(InpCleanPct, 1), "%   mode 24/7 if weekend coverage >= ",
         DoubleToString(InpModeWeekendHighPct, 1), "%, WEEKDAY if < ", DoubleToString(InpModeWeekendLowPct, 1), "%, otherwise MIXED");

   string summaryName = "";
   string byYearName  = "";
   if(!OpenOutputs(BuildStamp(), summaryName, byYearName))
      return;

   ArrayResize(g_rows, requested);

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
      AppendSummaryRow(g_rows[s]);
      AppendYearRows(g_rows[s]);

      Print("======== ", g_symList[s], " finished in ", (long)(GetTickCount64() - symStart) / 1000, " s ========");
   }

   CloseOutputs();

   //--- Reports
   PrintYearGrid();
   if(InpListOtherCrypto)
      ListOtherCrypto();
   PrintTable();
   PrintChecks(requested);

   int okCount = 0;
   int issueCount = 0;
   int cleanCount = 0;
   for(int i = 0; i < ArraySize(g_rows); i++)
   {
      if(g_rows[i].status == "OK") okCount++;
      if(StringLen(g_rows[i].issues) > 0) issueCount++;
      if(g_rows[i].cleanLen >= 1) cleanCount++;
   }
   Print("SUMMARY: symbols requested ", requested, ", OK ", okCount, ", with issues ", issueCount,
         ", with a clean stretch of at least 1 year ", cleanCount);
   Print("Summary CSV: ", summaryName);
   Print("By-year CSV: ", byYearName);
   Print("Location: ", TerminalInfoString(TERMINAL_DATA_PATH), "\\MQL5\\Files\\");
   Print("Total run time: ", (long)(GetTickCount64() - scriptStart) / 1000, " s");
   Print("==================================================================");
}
//+------------------------------------------------------------------+
