//+------------------------------------------------------------------+
//|  MR_ME_Module2.mq5                                               |
//|  Module 2 — Signal Detection                                     |
//|  AUDUSD MR+ME Strategy                                           |
//|                                                                  |
//|  ADDS ON TOP OF MODULE 1:                                        |
//|    - BB Pierce  (wick through H1 band → IDLE→ARMED trigger)      |
//|    - VD Absorption (M1-based delta ratio → ARMED→PRIMED trigger) |
//|    - CMO calculation + raw entry crossovers                      |
//|      (PRIMED→LOCKED trigger; gate logic added in Module 3)       |
//|    - Startup scan: on first bar close, prints every bar in the   |
//|      last SCAN_DAYS where any signal fired — no waiting required  |
//|                                                                  |
//|  HOW TO VERIFY:                                                  |
//|  1. Attach to AUDUSD M5 chart. Startup scan runs on next bar.    |
//|  2. BB Pierce:  find a SCAN output with BB_PIERCE_BULL/BEAR.     |
//|     Go to TV M5 chart, find that timestamp. Was the wick through |
//|     the H1 band? Does TV show an ARMED label at that bar?        |
//|  3. VD Absorption: enable "Show VD Absorption Markers" in the    |
//|     Pine script inputs on TV. Compare those timestamps to SCAN   |
//|     VD_ABS_BULL/BEAR outputs.                                    |
//|  4. CMO: enable "Show Signal Values in Data Window" in Pine      |
//|     inputs. Compare the CMO value shown vs what MT5 prints.      |
//+------------------------------------------------------------------+
#property copyright "MR+ME Module 2"
#property version   "1.00"

//─── Inputs (Module 1, unchanged) ────────────────────────────────────
input int    BB_LEN     = 22;
input double BB_MULT    = 2.2;
input int    ATR_LEN    = 14;
input double ATR_MULT   = 0.15;
input int    SMA_LEN    = 6;
input bool   VERBOSE_M1 = false;  // true = print individual M1 bars per close

//─── Inputs (Module 2) ───────────────────────────────────────────────
input int    CMO_LEN    = 5;     // CMO length (5M bars) — Pine default AUDUSD MR+ME
input double VD_FLOOR   = 13.0;  // VD absorption floor % — Pine default AUDUSD MR+ME
input int    SCAN_DAYS  = 2;     // Days of history to scan on startup

//─── Indicator Handles ───────────────────────────────────────────────
int g_bbHandle  = INVALID_HANDLE;
int g_atrHandle = INVALID_HANDLE;
int g_smaHandle = INVALID_HANDLE;

//─── Bar Tracking ────────────────────────────────────────────────────
datetime g_lastM5Time = 0;

//─── Module 2: CMO State ─────────────────────────────────────────────
// CMO crossover needs the previous bar's value.
// Initialised by ScanHistory() before live processing begins.
double g_prevCMO      = 0.0;
bool   g_prevCMOValid = false;
bool   g_scanDone     = false;


//+------------------------------------------------------------------+
//|  CalcCMO                                                         |
//|  Computes the Chande Momentum Oscillator at bar position         |
//|  start_pos using cmo_length bars.                                |
//|                                                                  |
//|  Exact match to Pine formula:                                    |
//|    momm    = ta.change(close)          (close - close[1])        |
//|    cmo_m1  = momm >= 0 ? momm : 0     (up moves)                |
//|    cmo_m2  = momm >= 0 ? 0 : -momm    (down moves, positive)    |
//|    chandeMO = 100*(sum(cmo_m1,N) - sum(cmo_m2,N))               |
//|                   / (sum(cmo_m1,N) + sum(cmo_m2,N))             |
//+------------------------------------------------------------------+
double CalcCMO(int start_pos, int cmo_length)
{
    int count = cmo_length + 1;  // need N+1 closes to compute N changes
    double closes[];
    ArraySetAsSeries(closes, true);
    // closes[0] = bar at start_pos (most recent), closes[count-1] = oldest
    if(CopyClose(_Symbol, PERIOD_M5, start_pos, count, closes) < count)
        return 0.0;  // insufficient history

    double sumUp = 0.0, sumDown = 0.0;
    for(int i = 0; i < cmo_length; i++)
    {
        // closes[i] is newer, closes[i+1] is older
        double change = closes[i] - closes[i + 1];
        if(change > 0.0) sumUp   +=  change;
        else             sumDown += -change;  // keep positive
    }

    double total = sumUp + sumDown;
    return (total > 0.0) ? 100.0 * (sumUp - sumDown) / total : 0.0;
}


//+------------------------------------------------------------------+
//|  ScanHistory                                                     |
//|  Runs once on first bar close after EA attach.                   |
//|  Iterates the last scan_bars M5 bars (oldest → newest) and       |
//|  prints any bar where BB pierce, VD absorption, or CMO           |
//|  crossover fired. Also initialises g_prevCMO for live use.       |
//+------------------------------------------------------------------+
void ScanHistory(int scan_bars)
{
    Print("════════════════════════════════════════");
    Print("STARTUP SCAN | last ", scan_bars, " M5 bars (~", SCAN_DAYS, " days)");
    Print("════════════════════════════════════════");

    //── Pre-copy M5 close array ──────────────────────────────────────
    // Needs scan_bars + CMO_LEN + 1 values:
    //   scan_bars:   one close per bar being scanned
    //   CMO_LEN + 1: extra closes for CMO calculation at the oldest bar
    int closeCount = scan_bars + CMO_LEN + 1;
    double allCloses[];
    ArraySetAsSeries(allCloses, true);
    // allCloses[i] = close of M5 bar at MT5 position (i+1)
    // allCloses[0] = last closed bar, allCloses[scan_bars-1] = oldest scanned bar
    if(CopyClose(_Symbol, PERIOD_M5, 1, closeCount, allCloses) < closeCount)
    { Print("SCAN ERROR: Not enough M5 close history. Reduce SCAN_DAYS."); return; }

    //── Pre-copy M5 OHLC ─────────────────────────────────────────────
    // Needed for: BB pierce (High, Low) and VD candle direction (Open, Close)
    double histHigh[], histLow[], histOpen[], histClose[];
    ArraySetAsSeries(histHigh,  true);
    ArraySetAsSeries(histLow,   true);
    ArraySetAsSeries(histOpen,  true);
    ArraySetAsSeries(histClose, true);
    if(CopyHigh (_Symbol, PERIOD_M5, 1, scan_bars, histHigh)  < scan_bars ||
       CopyLow  (_Symbol, PERIOD_M5, 1, scan_bars, histLow)   < scan_bars ||
       CopyOpen (_Symbol, PERIOD_M5, 1, scan_bars, histOpen)  < scan_bars ||
       CopyClose(_Symbol, PERIOD_M5, 1, scan_bars, histClose) < scan_bars)
    { Print("SCAN ERROR: Failed to copy M5 OHLC history."); return; }

    //── Pre-copy H1 BB values ─────────────────────────────────────────
    // Copy from position 0 (including forming H1 bar) so that
    // index [h1Pos + 1] correctly accesses the last CLOSED H1 bar
    // at the time of each historical M5 bar.
    int h1Count = scan_bars / 12 + 100;  // generous upper bound
    double histH1BBU[], histH1BBL[];
    ArraySetAsSeries(histH1BBU, true);
    ArraySetAsSeries(histH1BBL, true);
    // histH1BBU[pos] = H1 BB upper at H1 MT5 position pos
    if(CopyBuffer(g_bbHandle, 1, 0, h1Count, histH1BBU) < h1Count ||
       CopyBuffer(g_bbHandle, 2, 0, h1Count, histH1BBL) < h1Count)
    { Print("SCAN ERROR: Failed to copy H1 BB history."); return; }

    //── Scan loop: oldest bar first (i = scan_bars-1) → newest (i = 0) ─
    // Array index i maps to MT5 bar position (i+1):
    //   i = scan_bars-1  → oldest (MT5 position scan_bars)
    //   i = 0            → last closed bar (MT5 position 1)
    double prevCMO      = 0.0;
    bool   prevCMOValid = false;
    int    sigCount     = 0;

    for(int i = scan_bars - 1; i >= 0; i--)
    {
        //── CMO at this bar ───────────────────────────────────────────
        // allCloses[i] = close at position i+1 (this bar)
        // allCloses[i+j] and allCloses[i+j+1] give the j-th change
        double sumUp = 0.0, sumDown = 0.0;
        for(int j = 0; j < CMO_LEN; j++)
        {
            double change = allCloses[i + j] - allCloses[i + j + 1];
            if(change > 0.0) sumUp   +=  change;
            else             sumDown += -change;
        }
        double total = sumUp + sumDown;
        double cmo   = (total > 0.0) ? 100.0 * (sumUp - sumDown) / total : 0.0;

        //── H1 BB values at time of this M5 bar ──────────────────────
        // iBarShift finds the H1 bar whose period contains this M5 bar's time.
        // That H1 bar was FORMING at this M5 bar's time.
        // The last CLOSED H1 bar is therefore at h1Pos + 1.
        datetime m5BarTime = iTime(_Symbol, PERIOD_M5, i + 1);
        int h1Pos = iBarShift(_Symbol, PERIOD_H1, m5BarTime, false);
        double h1Upper = (h1Pos >= 0 && h1Pos + 1 < h1Count) ? histH1BBU[h1Pos + 1] : 0.0;
        double h1Lower = (h1Pos >= 0 && h1Pos + 1 < h1Count) ? histH1BBL[h1Pos + 1] : 0.0;

        //── BB Pierce signals ─────────────────────────────────────────
        bool sig_bull_pierce = (h1Lower > 0 && histLow[i]  < h1Lower);
        bool sig_bear_pierce = (h1Upper > 0 && histHigh[i] > h1Upper);

        //── VD Absorption for this M5 bar ─────────────────────────────
        // Get the M1 sub-bars that formed this M5 bar.
        // This bar opened at m5BarTime.
        // The bar that opened AFTER it is at MT5 position i (one less).
        // The last M1 bar within our M5 bar opened at (next bar open - 60s).
        datetime m5NextBarTime = iTime(_Symbol, PERIOD_M5, i);
        datetime m1RangeEnd    = m5NextBarTime - 60;

        MqlRates m1Rates[];
        double totalDelta = 0.0;
        long   totalVol   = 0;
        int m1Count = CopyRates(_Symbol, PERIOD_M1, m5BarTime, m1RangeEnd, m1Rates);
        if(m1Count > 0)
        {
            for(int k = 0; k < m1Count; k++)
            {
                double dir = (m1Rates[k].close > m1Rates[k].open) ?  1.0 :
                             (m1Rates[k].close < m1Rates[k].open) ? -1.0 : 0.0;
                totalDelta += dir * (double)m1Rates[k].tick_volume;
                totalVol   += m1Rates[k].tick_volume;
            }
        }
        double deltaRatioPct = (totalVol > 0) ? MathAbs(totalDelta) / (double)totalVol * 100.0 : 0.0;
        bool candleBull = (histClose[i] > histOpen[i]);
        bool candleBear = (histClose[i] < histOpen[i]);

        bool sig_abs_bull = candleBull && (totalDelta < 0) && (deltaRatioPct >= VD_FLOOR);
        bool sig_abs_bear = candleBear && (totalDelta > 0) && (deltaRatioPct >= VD_FLOOR);

        //── CMO Crossovers ────────────────────────────────────────────
        bool sig_cmo_bull = prevCMOValid && (prevCMO <  5.0) && (cmo >=  5.0);
        bool sig_cmo_bear = prevCMOValid && (prevCMO > -5.0) && (cmo <= -5.0);

        //── Print if any signal fired ─────────────────────────────────
        if(sig_bull_pierce || sig_bear_pierce ||
           sig_abs_bull    || sig_abs_bear    ||
           sig_cmo_bull    || sig_cmo_bear)
        {
            string ts  = TimeToString(m5BarTime, TIME_DATE | TIME_MINUTES);
            string msg = "SCAN  " + ts + " |";
            if(sig_bull_pierce) msg += " BB_PIERCE_BULL";
            if(sig_bear_pierce) msg += " BB_PIERCE_BEAR";
            if(sig_abs_bull)    msg += " VD_ABS_BULL(" + DoubleToString(deltaRatioPct, 1) + "%)";
            if(sig_abs_bear)    msg += " VD_ABS_BEAR(" + DoubleToString(deltaRatioPct, 1) + "%)";
            if(sig_cmo_bull)    msg += " CMO_CROSS_BULL";
            if(sig_cmo_bear)    msg += " CMO_CROSS_BEAR";
            msg += " | CMO:" + DoubleToString(cmo, 1);
            Print(msg);
            sigCount++;
        }

        // Advance CMO tracker
        prevCMO      = cmo;
        prevCMOValid = true;
    }

    // Initialise live CMO tracking from the scan's final (most recent) bar
    g_prevCMO      = prevCMO;
    g_prevCMOValid = prevCMOValid;

    Print("SCAN COMPLETE | ", sigCount, " signal bars found");
    Print("════════════════════════════════════════");
}


//+------------------------------------------------------------------+
int OnInit()
{
    g_bbHandle  = iBands(_Symbol, PERIOD_H1, BB_LEN, 0, BB_MULT, PRICE_CLOSE);
    g_atrHandle = iATR(_Symbol, PERIOD_H1, ATR_LEN);
    g_smaHandle = iMA(_Symbol, PERIOD_D1, SMA_LEN, 0, MODE_SMA, PRICE_CLOSE);

    if(g_bbHandle  == INVALID_HANDLE ||
       g_atrHandle == INVALID_HANDLE ||
       g_smaHandle == INVALID_HANDLE)
    {
        Print("ERROR: Indicator handle creation failed.");
        return(INIT_FAILED);
    }

    Print("══════════════════════════════════════════");
    Print("MR+ME Module 2: Signals | ", _Symbol, " M5");
    Print("BB:", BB_LEN, "/", DoubleToString(BB_MULT, 1),
          "  CMO:", CMO_LEN,
          "  VD floor:", DoubleToString(VD_FLOOR, 1), "%",
          "  Scan:", SCAN_DAYS, " days");
    Print("Startup scan runs on next M5 bar close.");
    Print("══════════════════════════════════════════");
    return(INIT_SUCCEEDED);
}


//+------------------------------------------------------------------+
void OnDeinit(const int reason)
{
    if(g_bbHandle  != INVALID_HANDLE) IndicatorRelease(g_bbHandle);
    if(g_atrHandle != INVALID_HANDLE) IndicatorRelease(g_atrHandle);
    if(g_smaHandle != INVALID_HANDLE) IndicatorRelease(g_smaHandle);
}


//+------------------------------------------------------------------+
void OnTick()
{
    //─── Bar close detection ─────────────────────────────────────────
    datetime currentM5Time = iTime(_Symbol, PERIOD_M5, 0);
    if(currentM5Time == g_lastM5Time) return;

    datetime closedBarTime = g_lastM5Time;
    g_lastM5Time = currentM5Time;
    if(closedBarTime == 0) return;

    //─── Startup scan (runs once on first bar close after attach) ────
    if(!g_scanDone)
    {
        // 2 days × 24 hours × 12 bars/hour = conservative upper bound
        // MT5 will return fewer bars during off-market hours — that's fine
        ScanHistory(SCAN_DAYS * 24 * 12);
        g_scanDone = true;
        // Note: g_prevCMO is now set to the CMO of the just-closed bar (closedBarTime).
        // The live CMO crossover check below will fire for the NEXT bar close.
    }

    //─── MODULE 1: Fetch MTF data ────────────────────────────────────

    // H1 BB (buffer: 0=basis, 1=upper, 2=lower | start_pos=1: last closed H1 bar)
    double bbU[1], bbM[1], bbL[1];
    if(CopyBuffer(g_bbHandle, 1, 1, 1, bbU) < 1 ||
       CopyBuffer(g_bbHandle, 0, 1, 1, bbM) < 1 ||
       CopyBuffer(g_bbHandle, 2, 1, 1, bbL) < 1)
    { Print("WARN: BB copy failed at ", TimeToString(closedBarTime)); return; }

    // H1 ATR
    double atrBuf[1];
    if(CopyBuffer(g_atrHandle, 0, 1, 1, atrBuf) < 1)
    { Print("WARN: ATR copy failed"); return; }
    double h1Atr  = atrBuf[0];
    double slBuf  = h1Atr * ATR_MULT;
    double slPips = slBuf / (_Point * 10.0);

    // D1 SMA
    double smaBuf[1];
    if(CopyBuffer(g_smaHandle, 0, 1, 1, smaBuf) < 1)
    { Print("WARN: SMA copy failed"); return; }

    // D1 Close (last closed daily bar, start_pos=1)
    double d1CloseBuf[1];
    if(CopyClose(_Symbol, PERIOD_D1, 1, 1, d1CloseBuf) < 1)
    { Print("WARN: D1 close copy failed"); return; }

    // H1 Close (last closed H1 bar, start_pos=1)
    double h1CloseBuf[1];
    if(CopyClose(_Symbol, PERIOD_H1, 1, 1, h1CloseBuf) < 1)
    { Print("WARN: H1 close copy failed"); return; }

    double h1Upper = bbU[0], h1Basis = bbM[0], h1Lower = bbL[0];
    double d1Sma   = smaBuf[0];
    double d1Close = d1CloseBuf[0];
    double h1Close = h1CloseBuf[0];
    double bandWidth = h1Upper - h1Lower;
    double pctB      = (bandWidth > 0.0) ? (h1Close - h1Lower) / bandWidth : 0.5;

    // M1 sub-bars (5 bars within the closed M5 bar, for VD delta)
    datetime m1RangeEnd = currentM5Time - 60;
    MqlRates m1Rates[];
    int m1Count = CopyRates(_Symbol, PERIOD_M1, closedBarTime, m1RangeEnd, m1Rates);

    double totalDelta = 0.0;
    long   totalVol   = 0;
    if(m1Count > 0)
    {
        for(int i = 0; i < m1Count; i++)
        {
            double dir = (m1Rates[i].close > m1Rates[i].open) ?  1.0 :
                         (m1Rates[i].close < m1Rates[i].open) ? -1.0 : 0.0;
            totalDelta += dir * (double)m1Rates[i].tick_volume;
            totalVol   += m1Rates[i].tick_volume;
        }
    }
    double deltaRatioPct = (totalVol > 0) ? MathAbs(totalDelta) / (double)totalVol * 100.0 : 0.0;
    string deltaDir      = (totalDelta > 0) ? "BUY" : (totalDelta < 0) ? "SELL" : "FLAT";

    //─── MODULE 2: Signals ───────────────────────────────────────────

    // Closed M5 bar's own OHLC
    double barHigh[1], barLow[1], barOpen[1], barClose[1];
    if(CopyHigh (_Symbol, PERIOD_M5, 1, 1, barHigh)  < 1 ||
       CopyLow  (_Symbol, PERIOD_M5, 1, 1, barLow)   < 1 ||
       CopyOpen (_Symbol, PERIOD_M5, 1, 1, barOpen)  < 1 ||
       CopyClose(_Symbol, PERIOD_M5, 1, 1, barClose) < 1)
    { Print("WARN: M5 OHLC copy failed"); return; }

    //── BB Pierce ────────────────────────────────────────────────────
    // Wick (not just close) must pierce the H1 band.
    // Pine: sig_extreme_bull = barstate.isconfirmed and (low < h1_lower)
    bool sig_extreme_bull = (barLow[0]  < h1Lower);
    bool sig_extreme_bear = (barHigh[0] > h1Upper);

    //── VD Absorption ────────────────────────────────────────────────
    // Bullish absorption: candle CLOSED UP + net SELL delta + ratio >= floor
    //   Sellers tried to push down, bulls absorbed them → demand evidence
    // Bearish absorption: candle CLOSED DOWN + net BUY delta + ratio >= floor
    //   Buyers tried to push up, bears absorbed them → supply evidence
    // Pine: sig_absorption_bull = isconfirmed and delta_valid and delta_pct_met
    //                             and (close > open) and (intrabar_delta < 0)
    bool candleBull   = (barClose[0] > barOpen[0]);
    bool candleBear   = (barClose[0] < barOpen[0]);
    bool sig_abs_bull = candleBull && (totalDelta < 0) && (deltaRatioPct >= VD_FLOOR);
    bool sig_abs_bear = candleBear && (totalDelta > 0) && (deltaRatioPct >= VD_FLOOR);

    //── CMO ──────────────────────────────────────────────────────────
    // Compute CMO at the just-closed bar (MT5 position 1)
    double cmoOld = g_prevCMO;  // save BEFORE updating, for print clarity
    double cmo    = CalcCMO(1, CMO_LEN);

    // Raw crossover: CMO crosses above +5 (bull) or below -5 (bear)
    // NOTE: primed_cmo_gate (must first dip to -5 before crossing +5) is
    // FSM logic. Added in Module 3. These are the raw signal events only.
    // Pine: sig_cmo_entry_bull = isconfirmed and ta.crossover(chandeMO, 5.0)
    bool sig_cmo_entry_bull = g_prevCMOValid && (g_prevCMO <  5.0) && (cmo >=  5.0);
    bool sig_cmo_entry_bear = g_prevCMOValid && (g_prevCMO > -5.0) && (cmo <= -5.0);

    // Update for next bar
    g_prevCMO      = cmo;
    g_prevCMOValid = true;

    //─── PRINT ───────────────────────────────────────────────────────
    string ts = TimeToString(closedBarTime, TIME_DATE | TIME_MINUTES);

    Print("══ ", ts, " ══════════════════════════");
    Print("H1BB  U:", DoubleToString(h1Upper, 5),
               "  M:", DoubleToString(h1Basis, 5),
               "  L:", DoubleToString(h1Lower, 5));
    Print("M5    O:", DoubleToString(barOpen[0],  5),
               "  H:", DoubleToString(barHigh[0], 5),
               "  L:", DoubleToString(barLow[0],  5),
               "  C:", DoubleToString(barClose[0],5));
    Print("ATR:", DoubleToString(h1Atr, 5),
          "  SL_BUF:", DoubleToString(slBuf, 5),
          " (", DoubleToString(slPips, 1), " pips)");
    Print("D1SMA:", DoubleToString(d1Sma, 5),
          "  D1C:", DoubleToString(d1Close, 5),
          "  LongOK:", (d1Close < d1Sma ? "Y" : "N"),
          "  ShortOK:", (d1Close > d1Sma ? "Y" : "N"));
    Print("H1C:", DoubleToString(h1Close, 5), "  %B:", DoubleToString(pctB, 3));
    Print("VD(", m1Count, " M1)  D:", DoubleToString(totalDelta, 0),
          "  V:", totalVol,
          "  %:", DoubleToString(deltaRatioPct, 1),
          "  ", deltaDir);
    Print("CMO:", DoubleToString(cmo, 2),
          "  prev:", DoubleToString(cmoOld, 2));

    // Signal summary — printed on every bar so you can see what's NOT firing too
    string sigLine = "SIGS:";
    sigLine += "  pierce=";
    sigLine += (sig_extreme_bull ? "BULL" : sig_extreme_bear ? "BEAR" : "N");
    sigLine += "  abs=";
    if(sig_abs_bull)  sigLine += "BULL(" + DoubleToString(deltaRatioPct, 1) + "%)";
    else if(sig_abs_bear) sigLine += "BEAR(" + DoubleToString(deltaRatioPct, 1) + "%)";
    else              sigLine += "N";
    sigLine += "  cmo_cross=";
    sigLine += (sig_cmo_entry_bull ? "BULL" : sig_cmo_entry_bear ? "BEAR" : "N");
    Print(sigLine);

    // Prominent alert lines when signals actually fire
    if(sig_extreme_bull)    Print(">>> BB_PIERCE_BULL <<<");
    if(sig_extreme_bear)    Print(">>> BB_PIERCE_BEAR <<<");
    if(sig_abs_bull)        Print(">>> VD_ABS_BULL (", DoubleToString(deltaRatioPct, 1), "%) <<<");
    if(sig_abs_bear)        Print(">>> VD_ABS_BEAR (", DoubleToString(deltaRatioPct, 1), "%) <<<");
    if(sig_cmo_entry_bull)  Print(">>> CMO_CROSS_BULL <<<");
    if(sig_cmo_entry_bear)  Print(">>> CMO_CROSS_BEAR <<<");

    // Optional: individual M1 bar breakdown
    if(VERBOSE_M1 && m1Count > 0)
    {
        for(int i = 0; i < m1Count; i++)
        {
            double dir = (m1Rates[i].close > m1Rates[i].open) ?  1.0 :
                         (m1Rates[i].close < m1Rates[i].open) ? -1.0 : 0.0;
            Print("  [M1+", i, "min] ",
                  TimeToString(m1Rates[i].time, TIME_MINUTES),
                  "  O:", DoubleToString(m1Rates[i].open,  5),
                  "  C:", DoubleToString(m1Rates[i].close, 5),
                  "  V:", m1Rates[i].tick_volume,
                  (dir > 0 ? "  +" : dir < 0 ? "  -" : "  0"));
        }
    }
}