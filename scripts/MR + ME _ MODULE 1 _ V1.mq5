//+------------------------------------------------------------------+
//|  MR_ME_Module1.mq5                                               |
//|  Module 1 — Data Layer Verification                              |
//|  AUDUSD MR+ME Strategy                                           |
//|                                                                  |
//|  PURPOSE:                                                        |
//|  Attach to AUDUSD M5 chart. On every M5 bar close, fetches and  |
//|  prints all MTF data values to the Experts tab.                  |
//|  Use this to cross-reference against TradingView before moving   |
//|  to signal detection in Module 2.                                |
//|                                                                  |
//|  WHAT THIS MODULE FETCHES:                                       |
//|    - H1 Bollinger Bands (upper / basis / lower)                  |
//|    - H1 ATR + calculated SL buffer                               |
//|    - D1 SMA + D1 close (for SMA filter direction check)          |
//|    - H1 close + %B (foundation for band-walking filter)          |
//|    - 5x M1 sub-bars within the M5 bar (foundation for VD delta)  |
//|                                                                  |
//|  WHAT THIS MODULE DOES NOT DO:                                   |
//|    - No signals, no FSM, no orders. Read-only.                   |
//+------------------------------------------------------------------+
#property copyright "MR+ME Module 1"
#property version   "1.00"

//─── Inputs ──────────────────────────────────────────────────────────
// Match these to the Pine Script defaults for AUDUSD MR+ME
input int    BB_LEN     = 22;    // BB Length (1H bars)
input double BB_MULT    = 2.2;   // BB Multiplier
input int    ATR_LEN    = 14;    // ATR Length (1H bars)
input double ATR_MULT   = 0.15;  // ATR Multiplier (for SL buffer calc)
input int    SMA_LEN    = 6;     // Daily SMA Length (calendar days)
input bool   VERBOSE_M1 = false; // true = print each M1 bar individually

//─── Indicator Handles ───────────────────────────────────────────────
// Created once in OnInit(), released in OnDeinit()
// Handles are references to built-in indicator calculations —
// you call CopyBuffer() to pull values from them on each bar.
int g_bbHandle  = INVALID_HANDLE;  // H1 Bollinger Bands
int g_atrHandle = INVALID_HANDLE;  // H1 ATR
int g_smaHandle = INVALID_HANDLE;  // D1 SMA

//─── Bar Tracking ────────────────────────────────────────────────────
// Stores the open time of the last seen M5 bar.
// When iTime(M5, 0) changes, a new bar has opened = previous bar closed.
datetime g_lastM5Time = 0;


//+------------------------------------------------------------------+
//|  OnInit                                                          |
//|  Runs once when EA is first attached to the chart.               |
//|  Creates indicator handles — equivalent to declaring indicators   |
//|  in Pine Script at the top level.                                |
//+------------------------------------------------------------------+
int OnInit()
{
    // iBands(symbol, timeframe, period, shift, deviation, applied_price)
    // PERIOD_H1 = fetch H1 data even though EA is on M5 chart
    g_bbHandle = iBands(_Symbol, PERIOD_H1, BB_LEN, 0, BB_MULT, PRICE_CLOSE);

    // iATR(symbol, timeframe, period)
    g_atrHandle = iATR(_Symbol, PERIOD_H1, ATR_LEN);

    // iMA(symbol, timeframe, period, ma_shift, ma_method, applied_price)
    g_smaHandle = iMA(_Symbol, PERIOD_D1, SMA_LEN, 0, MODE_SMA, PRICE_CLOSE);

    // Validate all three handles were created successfully
    if(g_bbHandle  == INVALID_HANDLE ||
       g_atrHandle == INVALID_HANDLE ||
       g_smaHandle == INVALID_HANDLE)
    {
        Print("ERROR: One or more indicator handles failed to create.");
        Print("  Check that ", _Symbol, " is available and you have a data connection.");
        return(INIT_FAILED);
    }

    Print("══════════════════════════════════════════");
    Print("MR+ME Module 1: Data Layer | ", _Symbol, " M5");
    Print("BB:", BB_LEN, "/", DoubleToString(BB_MULT, 1),
          "  ATR:", ATR_LEN, "x", DoubleToString(ATR_MULT, 2),
          "  SMA:", SMA_LEN, "D");
    Print("Waiting for next M5 bar close...");
    Print("══════════════════════════════════════════");
    return(INIT_SUCCEEDED);
}


//+------------------------------------------------------------------+
//|  OnDeinit                                                        |
//|  Runs once when EA is removed from the chart.                    |
//|  Always release handles to free memory.                          |
//+------------------------------------------------------------------+
void OnDeinit(const int reason)
{
    if(g_bbHandle  != INVALID_HANDLE) IndicatorRelease(g_bbHandle);
    if(g_atrHandle != INVALID_HANDLE) IndicatorRelease(g_atrHandle);
    if(g_smaHandle != INVALID_HANDLE) IndicatorRelease(g_smaHandle);
}


//+------------------------------------------------------------------+
//|  OnTick                                                          |
//|  Runs on every incoming price tick.                              |
//|  We only act on bar closes, so most ticks are ignored.           |
//+------------------------------------------------------------------+
void OnTick()
{
    //─────────────────────────────────────────────────────────────────
    //  BAR CLOSE DETECTION
    //  iTime(_Symbol, PERIOD_M5, 0) = open time of the currently
    //  forming M5 bar. When this changes, the previous bar just closed.
    //  This is the MQL5 equivalent of Pine's barstate.isconfirmed.
    //─────────────────────────────────────────────────────────────────
    datetime currentM5Time = iTime(_Symbol, PERIOD_M5, 0);

    // Same bar still forming — nothing to do, return immediately
    if(currentM5Time == g_lastM5Time) return;

    // A new bar just opened. Save what just closed, then update tracker.
    datetime closedBarTime = g_lastM5Time;
    g_lastM5Time = currentM5Time;

    // Very first tick ever — no previous bar exists yet, skip
    if(closedBarTime == 0) return;


    //─────────────────────────────────────────────────────────────────
    //  H1 BOLLINGER BANDS
    //
    //  CopyBuffer(handle, buffer_index, start_pos, count, array)
    //    buffer_index: 0 = basis (middle), 1 = upper, 2 = lower
    //    start_pos:    0 = currently forming H1 bar (incomplete — don't use)
    //                  1 = last fully CLOSED H1 bar  (this is what we want)
    //    count:        1  = we only want 1 value
    //
    //  This matches Pine's barmerge.lookahead_off behaviour — we only
    //  read a completed H1 bar's value, never a forming one.
    //─────────────────────────────────────────────────────────────────
    double bbU[1], bbM[1], bbL[1];

    if(CopyBuffer(g_bbHandle, 1, 1, 1, bbU) < 1 ||
       CopyBuffer(g_bbHandle, 0, 1, 1, bbM) < 1 ||
       CopyBuffer(g_bbHandle, 2, 1, 1, bbL) < 1)
    {
        // This can happen during warmup — not enough H1 history yet
        Print("WARN: BB copy failed at ", TimeToString(closedBarTime), " (still warming up?)");
        return;
    }

    double h1Upper = bbU[0];
    double h1Basis = bbM[0];
    double h1Lower = bbL[0];


    //─────────────────────────────────────────────────────────────────
    //  H1 ATR + SL BUFFER
    //
    //  Same pattern: buffer 0, start_pos 1 = last closed H1 bar.
    //  sl_buffer in Pine = max(h1_atr * atr_mult, pip_floor)
    //  We compute the ATR * mult part here; pip floor is 1 pip by
    //  default and rarely active, so omitted for now.
    //─────────────────────────────────────────────────────────────────
    double atrBuf[1];
    if(CopyBuffer(g_atrHandle, 0, 1, 1, atrBuf) < 1)
    { Print("WARN: ATR copy failed"); return; }

    double h1Atr  = atrBuf[0];
    double slBuf  = h1Atr * ATR_MULT;             // price units (e.g. 0.00012)
    double slPips = slBuf / (_Point * 10.0);      // convert to pips for readability


    //─────────────────────────────────────────────────────────────────
    //  D1 SMA (Daily SMA)
    //
    //  start_pos=1: skip today's still-forming daily bar.
    //  Pine equivalent: request.security(..., "D", ta.sma(close, d_sma_length),
    //                   gaps_on, lookahead_off) with fill-forward.
    //─────────────────────────────────────────────────────────────────
    double smaBuf[1];
    if(CopyBuffer(g_smaHandle, 0, 1, 1, smaBuf) < 1)
    { Print("WARN: SMA copy failed"); return; }

    double d1Sma = smaBuf[0];


    //─────────────────────────────────────────────────────────────────
    //  D1 CLOSE (last closed daily bar)
    //
    //  CopyClose(symbol, timeframe, start_pos, count, buffer)
    //  start_pos=1: skip today's forming daily bar, get yesterday's close.
    //
    //  Pine equivalent: request.security(..., "D", close, gaps_on, lookahead_off)
    //
    //  NOTE: The SMA filter in MR+ME compares D1 CLOSE vs D1 SMA —
    //  not the 5M close. This is a mean-reversion discount/premium check.
    //  Long OK  = d1_close < d1_sma  (price in discount below fair value)
    //  Short OK = d1_close > d1_sma  (price in premium above fair value)
    //─────────────────────────────────────────────────────────────────
    double d1CloseBuf[1];
    if(CopyClose(_Symbol, PERIOD_D1, 1, 1, d1CloseBuf) < 1)
    { Print("WARN: D1 close copy failed"); return; }

    double d1Close = d1CloseBuf[0];

    // Pre-compute SMA filter results for display
    bool smaLongOk  = (d1Close < d1Sma);  // buying discount
    bool smaShortOk = (d1Close > d1Sma);  // selling premium


    //─────────────────────────────────────────────────────────────────
    //  H1 CLOSE + %B  (for band-walking filter)
    //
    //  %B = (h1_close - h1_lower) / (h1_upper - h1_lower)
    //    0.0 = price at lower band
    //    1.0 = price at upper band
    //  Values >1 or <0 = price outside the bands entirely.
    //
    //  The band-walking filter uses this to detect when price is
    //  persistently hugging one band (trending), which suppresses
    //  counter-trend entries.
    //─────────────────────────────────────────────────────────────────
    double h1CloseBuf[1];
    if(CopyClose(_Symbol, PERIOD_H1, 1, 1, h1CloseBuf) < 1)
    { Print("WARN: H1 close copy failed"); return; }

    double h1Close   = h1CloseBuf[0];
    double bandWidth = h1Upper - h1Lower;
    double pctB      = (bandWidth > 0.0) ? (h1Close - h1Lower) / bandWidth : 0.5;


    //─────────────────────────────────────────────────────────────────
    //  M1 SUB-BARS (Volume Delta foundation)
    //
    //  The closed M5 bar opened at closedBarTime and ran for 5 minutes.
    //  Its 5 constituent M1 bars opened at:
    //    closedBarTime + 0 min
    //    closedBarTime + 1 min
    //    closedBarTime + 2 min
    //    closedBarTime + 3 min
    //    closedBarTime + 4 min
    //
    //  CopyRates with (start_time, stop_time) fetches all M1 bars
    //  whose open time falls within [start, stop] inclusive.
    //
    //  m1RangeEnd = currentM5Time - 60
    //             = closedBarTime + 4*60  (the last M1 bar's open time)
    //
    //  VD logic (Pine equivalent of ta.requestVolumeDelta("1")):
    //    For each M1 bar: direction = sign(close - open)
    //    contribution = direction * tick_volume
    //    totalDelta   = sum of contributions
    //    deltaRatio%  = |totalDelta| / totalVolume * 100
    //─────────────────────────────────────────────────────────────────
    datetime m1RangeEnd = currentM5Time - 60;  // = closedBarTime + 4*60

    MqlRates m1Rates[];  // dynamic array — CopyRates will resize it
    int m1Count = CopyRates(_Symbol, PERIOD_M1, closedBarTime, m1RangeEnd, m1Rates);

    double totalDelta = 0.0;
    long   totalVol   = 0;

    if(m1Count > 0)
    {
        for(int i = 0; i < m1Count; i++)
        {
            // Direction of each M1 bar
            double dir = (m1Rates[i].close > m1Rates[i].open) ?  1.0 :   // bullish
                         (m1Rates[i].close < m1Rates[i].open) ? -1.0 :   // bearish
                                                                  0.0;    // doji
            totalDelta += dir * (double)m1Rates[i].tick_volume;
            totalVol   += m1Rates[i].tick_volume;
        }
    }

    double deltaRatioPct = (totalVol > 0) ? MathAbs(totalDelta) / (double)totalVol * 100.0 : 0.0;
    string deltaDir      = (totalDelta > 0.0) ? "BUY"  :
                           (totalDelta < 0.0) ? "SELL" : "FLAT";


    //─────────────────────────────────────────────────────────────────
    //  PRINT OUTPUT
    //  All values printed together for one M5 bar close.
    //  Find this timestamp on TV to cross-reference.
    //─────────────────────────────────────────────────────────────────
    string ts = TimeToString(closedBarTime, TIME_DATE | TIME_MINUTES);

    Print("══ ", ts, " ══════════════════════════");
    Print("H1BB  U:", DoubleToString(h1Upper, 5),
               "  M:", DoubleToString(h1Basis, 5),
               "  L:", DoubleToString(h1Lower, 5));
    Print("ATR:", DoubleToString(h1Atr, 5),
          "  SL_BUF:", DoubleToString(slBuf, 5),
          " (", DoubleToString(slPips, 1), " pips)");
    Print("D1SMA:", DoubleToString(d1Sma, 5),
          "  D1C:", DoubleToString(d1Close, 5),
          "  LongOK(d1c<sma):", (smaLongOk  ? "Y" : "N"),
          "  ShortOK(d1c>sma):", (smaShortOk ? "Y" : "N"));
    Print("H1C:", DoubleToString(h1Close, 5),
          "  %B:", DoubleToString(pctB, 3));
    Print("VD(", m1Count, " M1bars)  Delta:", DoubleToString(totalDelta, 0),
          "  Vol:", totalVol,
          "  Ratio:", DoubleToString(deltaRatioPct, 1), "%",
          "  Dir:", deltaDir);

    // Optional: individual M1 bar breakdown (enable VERBOSE_M1 input)
    if(VERBOSE_M1 && m1Count > 0)
    {
        for(int i = 0; i < m1Count; i++)
        {
            double dir = (m1Rates[i].close > m1Rates[i].open) ?  1.0 :
                         (m1Rates[i].close < m1Rates[i].open) ? -1.0 : 0.0;
            string dirStr = (dir > 0) ? "+" : (dir < 0) ? "-" : "0";
            Print("  [M1+", i, "min] ",
                  TimeToString(m1Rates[i].time, TIME_MINUTES),
                  "  O:", DoubleToString(m1Rates[i].open,  5),
                  "  C:", DoubleToString(m1Rates[i].close, 5),
                  "  Vol:", m1Rates[i].tick_volume,
                  "  ", dirStr);
        }
    }
}