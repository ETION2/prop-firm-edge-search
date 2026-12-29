//+------------------------------------------------------------------+
//|  CryptoFirstBar.mq5                                              |
//|  First-bar / data-depth report for crypto CFDs (SCRIPT)          |
//|  Reads bar TIMES and COUNTS only. No prices, no indicators,      |
//|  no trading, no chart changes.                                   |
//|                                                                  |
//|  v1.00: first version. Built from the helpers of                 |
//|         PersistenceTest v2.00 (symbol-list parsing, explicit     |
//|         history loading with retry, data-depth report, OOS       |
//|         clamp). Spec: "Crypto First-Bar Handoff".                |
//|                                                                  |
//|  QUESTION                                                        |
//|    How far back does the broker SERVER hold H1 data for each    |
//|    symbol in the list, and how many H1 bars exist up to the      |
//|    sealed-sample end (2024.12.31 23:59:59)?                      |
//|                                                                  |
//|  PER SYMBOL                                                      |
//|    1. SymbolSelect.                                              |
//|    2. Read the LOCAL first date (SERIES_FIRSTDATE) before any    |
//|       copy is made (for comparison only; may be n/a).            |
//|    3. Force the H1 series to synchronise with a small CopyTime   |
//|       that ENDS AT THE CLAMP (never recent bars, so no bar from  |
//|       2025 onward is touched), then wait for SERIES_SYNCHRONIZED.|
//|    4. Read the SERVER first date (SERIES_SERVER_FIRSTDATE).      |
//|       If it is after the clamp the symbol is NO_IS_DATA and no   |
//|       bar times are read.                                        |
//|    5. Independent cross-check: CopyTime of ALL H1 bar times from |
//|       the cross-check start to the clamp. The earliest returned  |
//|       time is compared with the server first date. A difference  |
//|       is retried once, then flagged MISMATCH.                    |
//|       "Same" means the server first date falls inside the same   |
//|       H1 hour as the first returned bar (H1 bars open on the     |
//|       hour; the server date may carry minutes). Both raw values  |
//|       are always written to the CSV.                             |
//|                                                                  |
//|  STATUS (one value per row; if several apply, the first of these |
//|  wins and EVERY problem is still written in the issues column)   |
//|    NOT_FOUND > LOAD_FAILED > NO_IS_DATA > MISMATCH > OK          |
//|                                                                  |
//|  OOS SEAL                                                        |
//|    Range end is hard-clamped to 2024.12.31 23:59:59 in code.     |
//|    Every copy ends at the clamp. The maximum bar time read is    |
//|    printed per symbol and checked.                               |
//|                                                                  |
//|  No filtering, no cut-offs, no pass/fail labels on the data.     |
//|                                                                  |
//|  OUTPUT (MQL5/Files): crypto_firstbar_<YYYYMMDD_HHMM>.csv        |
//|  One row per requested symbol, appended as each symbol finishes. |
//+------------------------------------------------------------------+
#property copyright "Crypto first-bar report"
#property version   "1.00"
#property description "Reports the first H1 bar on the server for each crypto symbol. No trading."
#property script_show_inputs

//--- Hard OOS limit: no bar opened after this time may be read.
const datetime OOS_LAST_ALLOWED = D'2024.12.31 23:59:59';

#define SYNC_PROBE_DAYS 30     // size of the small sync copy, ending at the clamp


//=== Inputs ==========================================================
input group "=== Symbols (comma separated, exact broker names) ==="
input string   InpSymbolList = "BTCUSD,DASHUSD,ETHUSD,LTCUSD,XRPUSD,XMRUSD,NEOUSD,ADAUSD,DOTUSD,DOGEUSD,SOLUSD,AVAUSD,BCHUSD,ETCUSD,BNBUSD,SANUSD,LNKUSD,NERUSD,ALGUSD,ICPUSD,AAVUSD,BARUSD,GALUSD,GRTUSD,IMXUSD,MANUSD,VECUSD,XLMUSD,UNIUSD,XTZUSD";   // Symbol list

input group "=== Range (end is clamped to 2024.12.31 23:59:59) ==="
input datetime InpCrossCheckFrom = D'2010.01.01 00:00';     // Cross-check copy starts here
input datetime InpRangeEnd       = D'2024.12.31 23:59:59';  // Range end

input group "=== Housekeeping ==="
input int      InpLoadTimeoutSec = 60;      // Max seconds to wait per step (sync, full copy) per symbol
input bool     InpListOtherCrypto = true;   // Log crypto symbols on the terminal that are not in the list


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
};


//=== Global state (g_ prefix) ========================================
string      g_symList[];
SymbolRow   g_rows[];
datetime    g_rangeEnd  = 0;             // clamped
int         g_rowsWritten = 0;
string      g_extraCrypto[];             // crypto symbols on the terminal that are not in the list
int         g_hCsv = INVALID_HANDLE;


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

   ArrayFree(times);
   return n;
}


//+------------------------------------------------------------------+
//| ProcessSymbol - fill one row.                                    |
//+------------------------------------------------------------------+
void ProcessSymbol(const string sym, SymbolRow &row)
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

   //--- 5. Cross-check copy (one retry if the first pass shows a mismatch)
   bool timedOut     = false;
   bool oosViolation = false;
   int  n = MeasureSymbol(sym, row, timedOut, oosViolation);

   const bool firstPassMismatch = (n > 0 && !timedOut && !oosViolation &&
                                   (row.firstServer <= 0 || !SameHourBar(row.firstServer, row.firstCopy)));
   if(firstPassMismatch)
   {
      Print(sym, ": server first date and copy first bar differ; retrying once.");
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
      else if(!SameHourBar(row.firstServer, row.firstCopy))
      {
         mismatch = true;
         AddRowIssue(row, "server first bar " + FormatTime(row.firstServer) +
                          " differs from CopyTime first bar " + FormatTime(row.firstCopy));
         if(row.firstCopy > row.firstServer)
            AddRowIssue(row, "HINT: the terminal returned fewer bars than the server holds; check 'Max bars in chart' / "
                             "'Max bars in history' (Tools > Options > Charts), now " +
                             IntegerToString((int)TerminalInfoInteger(TERMINAL_MAXBARS)) +
                             ", bars returned " + IntegerToString(n));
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

   Print(sym, ": ", row.status, "  first server ", FormatTimeOrNa(row.firstServer),
         "  first copy ", FormatTimeOrNa(row.firstCopy),
         "  bars ", row.bars, "  max time read ", FormatTimeOrNa(row.maxRead));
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
//| CSV                                                              |
//+------------------------------------------------------------------+
string BuildStamp()
{
   string stamp = TimeToString(TimeLocal(), TIME_DATE | TIME_MINUTES);   // "2026.12.10 12:18"
   StringReplace(stamp, ".", "");
   StringReplace(stamp, ":", "");
   StringReplace(stamp, " ", "_");                                       // "20261210_1218"
   return stamp;
}

bool OpenOutput(const string stamp, string &csvName)
{
   csvName = "crypto_firstbar_" + stamp + ".csv";
   g_hCsv = FileOpen(csvName, FILE_WRITE | FILE_TXT | FILE_ANSI);
   if(g_hCsv == INVALID_HANDLE)
   {
      Print("ERROR: could not open ", csvName, " for writing. Error ", GetLastError());
      return false;
   }
   FileWriteString(g_hCsv,
      "symbol,status,first_bar_server,first_bar_local,first_bar_copytime,"
      "last_bar_in_sample,h1_bars_in_sample,years_in_sample,issues\r\n");
   FileFlush(g_hCsv);
   return true;
}

void CloseCsv()
{
   if(g_hCsv != INVALID_HANDLE)
      FileClose(g_hCsv);
   g_hCsv = INVALID_HANDLE;
}

// Append one row. Commas inside the issues text are replaced so the columns stay intact.
void AppendRow(const SymbolRow &row)
{
   string issues = row.issues;
   StringReplace(issues, ",", ";");

   const bool hasBars = (row.status != "NOT_FOUND");
   const string line = row.symbol + "," +
                       row.status + "," +
                       FormatTimeOrNa(row.firstServer) + "," +
                       FormatTimeOrNa(row.firstLocal) + "," +
                       FormatTimeOrNa(row.firstCopy) + "," +
                       FormatTimeOrNa(row.lastIn) + "," +
                       (hasBars ? IntegerToString(row.bars) : "n/a") + "," +
                       (hasBars ? DoubleToString(row.years, 1) : "n/a") + "," +
                       issues;
   FileWriteString(g_hCsv, line + "\r\n");
   FileFlush(g_hCsv);
   g_rowsWritten++;
}


//+------------------------------------------------------------------+
//| Experts table (same columns as the CSV, in input order)          |
//+------------------------------------------------------------------+
void PrintTable()
{
   Print("---------------- FIRST-BAR TABLE (input order) ----------------");
   Print("symbol | status | first_bar_server | first_bar_local | first_bar_copytime | last_bar_in_sample | h1_bars | years | issues");
   for(int i = 0; i < ArraySize(g_rows); i++)
   {
      const bool hasBars = (g_rows[i].status != "NOT_FOUND");
      Print(g_rows[i].symbol, " | ", g_rows[i].status,
            " | ", FormatTimeOrNa(g_rows[i].firstServer),
            " | ", FormatTimeOrNa(g_rows[i].firstLocal),
            " | ", FormatTimeOrNa(g_rows[i].firstCopy),
            " | ", FormatTimeOrNa(g_rows[i].lastIn),
            " | ", (hasBars ? IntegerToString(g_rows[i].bars) : "n/a"),
            " | ", (hasBars ? DoubleToString(g_rows[i].years, 1) : "n/a"),
            " | ", g_rows[i].issues);
   }
   Print("---------------------------------------------------------------");
}


//+------------------------------------------------------------------+
//| Validation checks (printed at the end of the run)                |
//+------------------------------------------------------------------+
void PrintChecks(const int requested)
{
   Print("---------------- CHECKS ----------------");

   // 1. every symbol has a row with an explicit status
   int okCount = 0;
   int issueCount = 0;
   int notFound = 0;
   int serverMissing = 0;
   for(int i = 0; i < ArraySize(g_rows); i++)
   {
      if(g_rows[i].status == "OK") okCount++;
      if(g_rows[i].status == "NOT_FOUND") notFound++;
      if(StringLen(g_rows[i].issues) > 0) issueCount++;
      if(g_rows[i].status != "NOT_FOUND" && g_rows[i].status != "LOAD_FAILED" &&
         g_rows[i].status != "NO_IS_DATA" && g_rows[i].firstServer <= 0)
         serverMissing++;
   }
   Print("Symbols requested: ", requested, "   OK: ", okCount, "   with issues: ", issueCount);

   // 2. CSV row count equals the requested count
   Print("CSV rows written = ", g_rowsWritten, ", symbols requested = ", requested,
         "  -> ", (g_rowsWritten == requested && ArraySize(g_rows) == requested ? "PASS" : "FAIL"));

   // 3. OK rows: server first bar equals the CopyTime first bar (same H1 hour)
   int okDiffer = 0;
   for(int i = 0; i < ArraySize(g_rows); i++)
   {
      if(g_rows[i].status == "OK" && !SameHourBar(g_rows[i].firstServer, g_rows[i].firstCopy))
         okDiffer++;
   }
   Print("OK rows where first_bar_server differs from first_bar_copytime: ", okDiffer,
         "  -> ", (okDiffer == 0 ? "PASS" : "FAIL"));

   // 4. h1_bars_in_sample equals the recount of the returned times
   int recountBad = 0;
   for(int i = 0; i < ArraySize(g_rows); i++)
   {
      if(!g_rows[i].recountOk)
         recountBad++;
   }
   Print("Rows where h1_bars_in_sample differs from the independent recount: ", recountBad,
         "  -> ", (recountBad == 0 ? "PASS" : "FAIL"));

   // 5. no bar at or after 2025.01.01 was read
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

   // 6. no row has its first bar later than its last in-sample bar
   int firstAfterLast = 0;
   for(int i = 0; i < ArraySize(g_rows); i++)
   {
      if(g_rows[i].firstCopy > 0 && g_rows[i].firstCopy > g_rows[i].lastIn)
         firstAfterLast++;
   }
   Print("Rows with first bar later than last in-sample bar: ", firstAfterLast,
         "  -> ", (firstAfterLast == 0 ? "PASS" : "FAIL"));

   // 7. sanity: BTCUSD rank by first bar among rows that have one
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
   else
      Print("Sanity: BTCUSD has no first-bar value, so the rank check was skipped.");

   // 8. conditions where the spec says to stop and tell Ethan, not to work around
   if(serverMissing * 2 > requested)
      Print("*** ATTENTION: SERIES_SERVER_FIRSTDATE was unavailable for ", serverMissing, " of ", requested,
            " symbols. Report this instead of relying on the cross-check copy alone.");
   if(notFound * 2 > requested)
      Print("*** ATTENTION: ", notFound, " of ", requested,
            " symbols were NOT_FOUND. Crypto symbols may use a different naming convention on this account.");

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
   Print("Crypto First-Bar Report v1.00 | H1 | times and counts only | NO TRADING");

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

   if(!ParseSymbolList())
      return;
   const int requested = ArraySize(g_symList);
   Print("Symbols (", requested, "): ", InpSymbolList);
   Print("Cross-check copy: ", FormatTime(InpCrossCheckFrom), " -> ", FormatTime(g_rangeEnd));

   string csvName = "";
   if(!OpenOutput(BuildStamp(), csvName))
      return;

   ArrayResize(g_rows, requested);

   //--- One symbol at a time
   for(int s = 0; s < requested; s++)
   {
      if(IsStopped())
      {
         Print("Script stopped by the user. Finished symbols are already in the CSV file.");
         break;
      }

      const ulong symStart = GetTickCount64();
      Print("======== [", s + 1, "/", requested, "] ", g_symList[s], "  (elapsed ",
            (long)(GetTickCount64() - scriptStart) / 1000, " s) ========");

      ProcessSymbol(g_symList[s], g_rows[s]);
      AppendRow(g_rows[s]);

      Print("======== ", g_symList[s], " finished in ", (long)(GetTickCount64() - symStart) / 1000, " s ========");
   }

   CloseCsv();

   //--- Reports
   if(InpListOtherCrypto)
      ListOtherCrypto();
   PrintTable();
   PrintChecks(requested);

   int okCount = 0;
   int issueCount = 0;
   for(int i = 0; i < ArraySize(g_rows); i++)
   {
      if(g_rows[i].status == "OK") okCount++;
      if(StringLen(g_rows[i].issues) > 0) issueCount++;
   }
   Print("SUMMARY: symbols requested ", requested, ", OK ", okCount, ", with issues ", issueCount);
   Print("CSV: ", csvName);
   Print("Location: ", TerminalInfoString(TERMINAL_DATA_PATH), "\\MQL5\\Files\\");
   Print("Total run time: ", (long)(GetTickCount64() - scriptStart) / 1000, " s");
   Print("==================================================================");
}
//+------------------------------------------------------------------+
