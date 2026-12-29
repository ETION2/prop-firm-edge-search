//+------------------------------------------------------------------+
//|  MR_ME_Module3.mq5                                               |
//|  Module 3 — State Machine (FSM)                                  |
//|  AUDUSD MR+ME Strategy                                           |
//|                                                                  |
//|  PURPOSE:                                                        |
//|  Implements the full 4-state FSM derived directly from the       |
//|  AUDUSD MR+ME Pine Script. Prints every state transition to the  |
//|  Experts tab for cross-validation against TradingView labels.    |
//|                                                                  |
//|  STATES:                                                         |
//|    0 = IDLE   — waiting for BB pierce                            |
//|    1 = ARMED  — waiting for VD absorption                        |
//|    2 = PRIMED — waiting for CMO cross (with gate)                |
//|    3 = LOCKED — waiting for M5 close inside H1 bands             |
//|                                                                  |
//|  TRANSITIONS:                                                    |
//|    IDLE   → ARMED  : BB pierce (low < H1_lower or high > H1_upper)|
//|    ARMED  → ARMED  : new extreme past sl_anchor (SL reset)       |
//|    ARMED  → PRIMED : VD absorption signal                        |
//|    ARMED  → LOCKED : timer expired (ARMED_EXPIRY bars)           |
//|    PRIMED → ARMED  : regression (new extreme past sl_anchor)     |
//|    PRIMED → LOCKED : CMO gate open + CMO cross ±5 (ENTRY SIGNAL) |
//|    PRIMED → LOCKED : timer expired (PRIMED_EXPIRY bars)          |
//|    LOCKED → IDLE   : M5 close re-enters H1 BB bands              |
//|                                                                  |
//|  ABSORPTION NAMING:                                              |
//|    "Bearish Absorption" (VD_ABS_BULL) = bullish candle + bearish |
//|     volume (delta < 0). Sellers tried to push down, buyers won.  |
//|     This is the BUY setup signal used in the BULL FSM path.      |
//|    "Bullish Absorption" (VD_ABS_BEAR) = bearish candle + bullish |
//|     volume (delta > 0). Buyers tried to push up, sellers won.    |
//|     This is the SELL setup signal used in the BEAR FSM path.     |
//|                                                                  |
//|  ENTRY EXECUTION:                                                |
//|    Entry signal fires on bar N (CMO cross bar).                  |
//|    Actual order goes in at the OPEN of bar N+1.                  |
//|    Module 4 will add the OrderSend logic here.                   |
//|                                                                  |
//|  WHAT THIS MODULE DOES NOT DO:                                   |
//|    - No order placement (Module 4)                               |
//|    - No SMA / band-walking / consolidation filters (Module 5)    |
//|    - No lot sizing or breakeven logic (Module 4)                 |
//|                                                                  |
//|  VALIDATION GUIDE:                                               |
//|    [IDLE→ARMED BULL/BEAR]  ↔  TV orange "ARMED" label            |
//|    [ARMED: SL RESET]       ↔  TV orange "RESET" label            |
//|    [ARMED→PRIMED]          ↔  TV blue "PRIMED" label             |
//|    [ARMED→LOCKED EXPIRED]  ↔  TV red "EXPIRED" label             |
//|    [PRIMED: GATE ON]       ↔  (no TV label — internal check)     |
//|    [PRIMED→ARMED REGRESS]  ↔  TV orange "REGRESS→ARM" label      |
//|    [PRIMED→LOCKED ENTRY]   ↔  TV green "ENTRY SIGNAL" badge      |
//|    [PRIMED→LOCKED EXPIRED] ↔  TV red "EXPIRED" label             |
//|    [LOCKED→IDLE]           ↔  TV gray "RESET→IDLE" label         |
//|                                                                  |
//|  NOTE: You will see MORE ARMED events than TV because filters     |
//|  (SMA, band-walking) are not applied yet. This is expected.      |
//+------------------------------------------------------------------+
#property copyright "MR+ME Module 3"
#property version   "1.00"

//─── State Constants ─────────────────────────────────────────────────
#define STATE_IDLE   0
#define STATE_ARMED  1
#define STATE_PRIMED 2
#define STATE_LOCKED 3

//─── Inputs ──────────────────────────────────────────────────────────
input int    BB_LEN        = 22;    // BB Length (H1 bars)
input double BB_MULT       = 2.2;   // BB Multiplier
input int    ATR_LEN       = 14;    // ATR Length (H1 bars)
input double ATR_MULT      = 0.15;  // ATR Multiplier (SL buffer)
input int    SMA_LEN       = 6;     // Daily SMA Length
input int    CMO_LEN       = 5;     // CMO Length (M5 bars)
input double VD_FLOOR      = 13.0;  // VD Absorption Min Delta %
input int    ARMED_EXPIRY  = 8;     // ARMED timer (M5 bars)
input int    PRIMED_EXPIRY = 7;     // PRIMED timer (M5 bars)
input int    SCAN_DAYS     = 2;     // History scan depth (calendar days)
input bool   VERBOSE_BAR   = false; // Print per-bar count while ARMED/PRIMED

//─── Indicator Handles ───────────────────────────────────────────────
int g_bbHandle  = INVALID_HANDLE;
int g_atrHandle = INVALID_HANDLE;
int g_smaHandle = INVALID_HANDLE;

//─── Bar Tracking ────────────────────────────────────────────────────
datetime g_lastM5Time = 0;
bool     g_scanDone   = false;

//─── CMO Tracking (live crossover detection) ─────────────────────────
double g_prevCMO      = 0.0;
bool   g_prevCMOValid = false;

//─── FSM State (live) ────────────────────────────────────────────────
int    g_state       = STATE_IDLE;
int    g_direction   = 0;      // 1 = BULL, -1 = BEAR
double g_slAnchor    = 0.0;
int    g_barCount    = 0;
bool   g_primedGate  = false;
bool   g_entrySignal = false;  // true on the CMO cross bar; order at next bar open


//+------------------------------------------------------------------+
//  StateName — readable label for a state integer
//+------------------------------------------------------------------+
string StateName(int s)
{
    switch(s)
    {
        case STATE_IDLE:   return "IDLE";
        case STATE_ARMED:  return "ARMED";
        case STATE_PRIMED: return "PRIMED";
        case STATE_LOCKED: return "LOCKED";
        default:           return "UNKNOWN";
    }
}


//+------------------------------------------------------------------+
//  CalcCMO
//  Computes Chande Momentum Oscillator at a given M5 bar position.
//
//  start_pos = 1 → last closed M5 bar
//  start_pos = 2 → bar before that, etc.
//
//  Formula: 100 × (sumUp − sumDown) / (sumUp + sumDown)
//  where sumUp/sumDown are sum of positive/negative bar-to-bar changes
//  over cmo_length bars, each change = closes[i] − closes[i+1].
//+------------------------------------------------------------------+
double CalcCMO(int start_pos, int cmo_length)
{
    int count = cmo_length + 1;
    double closes[];
    ArraySetAsSeries(closes, true);
    if(CopyClose(_Symbol, PERIOD_M5, start_pos, count, closes) < count)
        return 0.0;

    double sumUp = 0.0, sumDown = 0.0;
    for(int i = 0; i < cmo_length; i++)
    {
        double change = closes[i] - closes[i + 1]; // newer minus older
        if(change > 0.0) sumUp   +=  change;
        else             sumDown += -change;
    }
    double total = sumUp + sumDown;
    return (total > 0.0) ? 100.0 * (sumUp - sumDown) / total : 0.0;
}


//+------------------------------------------------------------------+
//  CalcVD
//  Computes volume delta for the 5 M1 sub-bars within a single M5 bar.
//
//  m5BarTime:     open time of the closed M5 bar
//  m5NextBarTime: open time of the bar AFTER it (= m5BarTime + 300s)
//  out_ratio:     output — |totalDelta| / totalVol × 100 (percentage)
//
//  Returns: raw delta (negative = net sell pressure, positive = net buy)
//
//  Absorption signals derived from this:
//    Bearish Absorption (BUY setup): candleBull && delta < 0 && ratio >= floor
//    Bullish Absorption (SELL setup): candleBear && delta > 0 && ratio >= floor
//+------------------------------------------------------------------+
double CalcVD(datetime m5BarTime, datetime m5NextBarTime, double &out_ratio)
{
    datetime m1RangeEnd = m5NextBarTime - 60; // last M1 bar's open time

    MqlRates m1Rates[];
    double totalDelta = 0.0;
    long   totalVol   = 0;

    int m1Count = CopyRates(_Symbol, PERIOD_M1, m5BarTime, m1RangeEnd, m1Rates);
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
    out_ratio = (totalVol > 0) ? MathAbs(totalDelta) / (double)totalVol * 100.0 : 0.0;
    return totalDelta;
}


//+------------------------------------------------------------------+
//  ProcessFSM
//  Runs a single closed M5 bar through the 4-state machine.
//  All bar data is passed as parameters — identical call path for
//  both ScanHistory (historical) and OnTick (live).
//
//  Uses and modifies the LIVE globals (g_state, g_direction, etc.)
//  directly. ScanHistory saves/restores these around its loop.
//
//  Returns true if an entry signal fired on this bar (PRIMED→LOCKED
//  via CMO cross). The actual order goes in at the NEXT bar's open.
//+------------------------------------------------------------------+
bool ProcessFSM(string ts,
                double barHigh,   double barLow,
                double barOpen,   double barClose,
                double h1Upper,   double h1Lower,
                double cmo,
                double prevCMO,   bool   prevCMOValid,
                double totalDelta, double deltaRatio)
{
    // ── Derived signals ─────────────────────────────────────────────
    bool pierce_bull = (h1Lower > 0.0 && barLow  < h1Lower);
    bool pierce_bear = (h1Upper > 0.0 && barHigh > h1Upper);

    bool candleBull = (barClose > barOpen);
    bool candleBear = (barClose < barOpen);

    // Bearish Absorption = bullish candle + bearish (net sell) volume → BUY setup
    // Bullish Absorption = bearish candle + bullish (net buy) volume  → SELL setup
    bool sig_abs_bull = candleBull && (totalDelta < 0.0) && (deltaRatio >= VD_FLOOR);
    bool sig_abs_bear = candleBear && (totalDelta > 0.0) && (deltaRatio >= VD_FLOOR);

    // CMO cross past ±5 (requires a valid previous bar for comparison)
    bool sig_cmo_bull = prevCMOValid && (prevCMO <  5.0) && (cmo >=  5.0);
    bool sig_cmo_bear = prevCMOValid && (prevCMO > -5.0) && (cmo <= -5.0);

    bool entryFired = false;

    // ── LOCKED ──────────────────────────────────────────────────────
    // Exit condition: M5 bar close re-enters the H1 BB bands.
    // Note: LOCKED is checked first (not in the else-if chain below)
    // so a pierce on the same bar as reset is handled next tick.
    if(g_state == STATE_LOCKED)
    {
        bool closeInside = (h1Lower > 0.0 && h1Upper > 0.0) &&
                           (barClose > h1Lower) && (barClose < h1Upper);
        if(closeInside)
        {
            Print(ts, "  [LOCKED→IDLE]  M5 closed inside bands");
            g_state      = STATE_IDLE;
            g_direction  = 0;
            g_slAnchor   = 0.0;
            g_barCount   = 0;
            g_primedGate = false;
        }
        return false; // No entry fires from LOCKED
    }

    // ── IDLE ─────────────────────────────────────────────────────────
    else if(g_state == STATE_IDLE)
    {
        if(pierce_bull)
        {
            g_direction  = 1;
            g_slAnchor   = barLow;
            g_barCount   = 0;
            g_state      = STATE_ARMED;
            Print(ts, "  [IDLE→ARMED BULL]  SL_anchor=", DoubleToString(g_slAnchor, 5));
        }
        else if(pierce_bear)
        {
            g_direction  = -1;
            g_slAnchor   = barHigh;
            g_barCount   = 0;
            g_state      = STATE_ARMED;
            Print(ts, "  [IDLE→ARMED BEAR]  SL_anchor=", DoubleToString(g_slAnchor, 5));
        }
    }

    // ── ARMED ────────────────────────────────────────────────────────
    else if(g_state == STATE_ARMED)
    {
        // Priority 1: new extreme beyond sl_anchor → reset anchor, restart timer
        bool newExtreme = (g_direction ==  1 && barLow  < g_slAnchor) ||
                          (g_direction == -1 && barHigh > g_slAnchor);

        // Priority 2: absorption signal → advance to PRIMED
        bool absSignal  = (g_direction ==  1 && sig_abs_bull) ||
                          (g_direction == -1 && sig_abs_bear);

        if(newExtreme)
        {
            double newAnchor = (g_direction == 1) ? barLow : barHigh;
            Print(ts, "  [ARMED: SL RESET]  old=", DoubleToString(g_slAnchor, 5),
                  " → new=", DoubleToString(newAnchor, 5),
                  "  bar=", g_barCount, "/", ARMED_EXPIRY);
            g_slAnchor  = newAnchor;
            g_barCount  = 0;
        }
        else if(absSignal)
        {
            // Label clarification: VD_ABS_BULL = Bearish Absorption (BUY), VD_ABS_BEAR = Bullish Absorption (SELL)
            string absLabel = (g_direction == 1) ? "BearishAbs(VD_ABS_BULL)" : "BullishAbs(VD_ABS_BEAR)";
            Print(ts, "  [ARMED→PRIMED]  ", absLabel, "=", DoubleToString(deltaRatio, 1), "%",
                  "  bar=", g_barCount, "/", ARMED_EXPIRY);
            g_state      = STATE_PRIMED;
            g_barCount   = 0;
            g_primedGate = false;
        }
        else if(g_barCount >= ARMED_EXPIRY)
        {
            Print(ts, "  [ARMED→LOCKED]  EXPIRED (", ARMED_EXPIRY, "/", ARMED_EXPIRY, " bars)");
            g_state = STATE_LOCKED;
        }
        else
        {
            g_barCount++;
            if(VERBOSE_BAR)
                Print(ts, "  [ARMED]  bar=", g_barCount, "/", ARMED_EXPIRY,
                      "  SL=", DoubleToString(g_slAnchor, 5),
                      "  CMO=", DoubleToString(cmo, 1));
        }
    }

    // ── PRIMED ───────────────────────────────────────────────────────
    else if(g_state == STATE_PRIMED)
    {
        // Gate update: CMO must dip past ±5 before the entry cross fires.
        // For BULL: CMO must go below -5 (pullback) before crossing back above +5.
        // For BEAR: CMO must go above +5 (pullback) before crossing back below -5.
        if(!g_primedGate)
        {
            if(g_direction ==  1 && cmo < -5.0)
            {
                g_primedGate = true;
                Print(ts, "  [PRIMED: GATE ON]  CMO dipped to ", DoubleToString(cmo, 1),
                      "  (gate open — now watching for CMO cross above +5)");
            }
            else if(g_direction == -1 && cmo > 5.0)
            {
                g_primedGate = true;
                Print(ts, "  [PRIMED: GATE ON]  CMO rose to ", DoubleToString(cmo, 1),
                      "  (gate open — now watching for CMO cross below -5)");
            }
        }

        // Priority 1: regression (new extreme) → back to ARMED
        bool newExtreme = (g_direction ==  1 && barLow  < g_slAnchor) ||
                          (g_direction == -1 && barHigh > g_slAnchor);

        // Priority 2: CMO entry cross with gate — fires entry signal
        bool cmoEntry   = g_primedGate &&
                          ((g_direction ==  1 && sig_cmo_bull) ||
                           (g_direction == -1 && sig_cmo_bear));

        if(newExtreme)
        {
            double newAnchor = (g_direction == 1) ? barLow : barHigh;
            Print(ts, "  [PRIMED→ARMED]  REGRESSION  new_extreme=", DoubleToString(newAnchor, 5),
                  "  bar=", g_barCount, "/", PRIMED_EXPIRY);
            g_slAnchor   = newAnchor;
            g_barCount   = 0;
            g_state      = STATE_ARMED;
            g_primedGate = false;
        }
        else if(cmoEntry)
        {
            string dirStr = (g_direction == 1) ? "BULL" : "BEAR";
            Print(ts, "  [PRIMED→LOCKED]  *** ENTRY SIGNAL ", dirStr, " ***");
            Print(ts, "    SL_anchor=", DoubleToString(g_slAnchor, 5),
                  "  CMO=", DoubleToString(cmo, 1),
                  "  bar=", g_barCount, "/", PRIMED_EXPIRY);
            Print(ts, "    >>> Order placed at OPEN of NEXT bar <<<");
            g_state     = STATE_LOCKED;
            entryFired  = true;
        }
        else if(g_barCount >= PRIMED_EXPIRY)
        {
            Print(ts, "  [PRIMED→LOCKED]  EXPIRED (", PRIMED_EXPIRY, "/", PRIMED_EXPIRY, " bars)");
            g_state = STATE_LOCKED;
        }
        else
        {
            g_barCount++;
            if(VERBOSE_BAR)
                Print(ts, "  [PRIMED]  bar=", g_barCount, "/", PRIMED_EXPIRY,
                      "  gate=", (g_primedGate ? "OPEN" : "WAITING"),
                      "  CMO=", DoubleToString(cmo, 1));
        }
    }

    return entryFired;
}


//+------------------------------------------------------------------+
//  ScanHistory
//  Runs the full FSM on the last SCAN_DAYS of closed M5 bars.
//  Prints every state transition so you can cross-reference against
//  TradingView labels without waiting for live signals.
//
//  At the end of the scan, the live FSM globals (g_state, g_direction,
//  g_slAnchor, g_barCount, g_primedGate, g_prevCMO) are seeded from
//  the final state of the scan so live processing continues seamlessly.
//+------------------------------------------------------------------+
void ScanHistory()
{
    Print("════════════════════════════════════════════");
    Print("MR+ME Module 3 | FSM Scan | ", _Symbol, " M5");
    Print("ARMED:", ARMED_EXPIRY, "  PRIMED:", PRIMED_EXPIRY,
          "  CMO:", CMO_LEN, "  VD:", DoubleToString(VD_FLOOR, 1), "%",
          "  Scan:", SCAN_DAYS, " days");
    Print("NOTE: Filters (SMA, band-walk) not yet applied → expect extra ARMED events vs TV");
    Print("════════════════════════════════════════════");

    int scan_bars = SCAN_DAYS * 288; // 288 M5 bars per day

    // Pre-copy M5 OHLC. Extra bars for CMO lookback at oldest edge.
    MqlRates m5Rates[];
    ArraySetAsSeries(m5Rates, true);
    int totalNeeded = scan_bars + CMO_LEN + 5;
    int copied = CopyRates(_Symbol, PERIOD_M5, 1, totalNeeded, m5Rates);
    if(copied < CMO_LEN + 5)
    {
        Print("ERROR: Not enough M5 bars for scan (got ", copied, ")");
        return;
    }
    if(copied < totalNeeded)
    {
        Print("WARN: Only ", copied, " M5 bars available — reducing scan window");
        scan_bars = MathMax(0, copied - CMO_LEN - 5);
    }

    // Pre-copy H1 BB buffers. 200 H1 bars covers ~8 days of lookback.
    int h1Count = 200;
    double histH1BBU[], histH1BBL[];
    ArraySetAsSeries(histH1BBU, true);
    ArraySetAsSeries(histH1BBL, true);
    if(CopyBuffer(g_bbHandle, 1, 0, h1Count, histH1BBU) < h1Count ||
       CopyBuffer(g_bbHandle, 2, 0, h1Count, histH1BBL) < h1Count)
    {
        Print("ERROR: H1 BB copy failed in scan. Still warming up?");
        return;
    }

    // ── Local FSM state for the scan ────────────────────────────────
    // We do NOT call ProcessFSM here to avoid touching live globals
    // mid-scan. Instead we replicate the same logic with local vars,
    // then copy the final state into the live globals at the end.
    int    sc_state      = STATE_IDLE;
    int    sc_direction  = 0;
    double sc_slAnchor   = 0.0;
    int    sc_barCount   = 0;
    bool   sc_primedGate = false;
    double sc_prevCMO    = 0.0;
    bool   sc_prevCMOValid = false;

    int entryCount = 0;

    // Iterate oldest-to-newest.
    // In an ArraySetAsSeries=true array, index 0 = newest (pos 1 from MT5).
    // So scan_bars-1 = oldest bar in our window, 0 = most recent closed bar.
    for(int i = scan_bars - 1; i >= 0; i--)
    {
        datetime m5BarTime     = m5Rates[i].time;
        datetime m5NextBarTime = (i > 0) ? m5Rates[i-1].time : (m5Rates[i].time + 300);
        string   ts            = "[SCAN] " + TimeToString(m5BarTime, TIME_DATE | TIME_MINUTES);

        //── CMO ──────────────────────────────────────────────────────
        double sumUp = 0.0, sumDown = 0.0;
        for(int j = 0; j < CMO_LEN; j++)
        {
            if(i + j + 1 >= copied) break; // guard against array edge
            double change = m5Rates[i + j].close - m5Rates[i + j + 1].close;
            if(change > 0.0) sumUp   +=  change;
            else             sumDown += -change;
        }
        double total = sumUp + sumDown;
        double cmo   = (total > 0.0) ? 100.0 * (sumUp - sumDown) / total : 0.0;

        //── H1 BB at this M5 bar's time ──────────────────────────────
        // iBarShift finds the H1 bar that was FORMING at m5BarTime.
        // +1 gives the last CLOSED H1 bar (lookahead_off equivalent).
        int h1Pos = iBarShift(_Symbol, PERIOD_H1, m5BarTime, false);
        double h1Upper = (h1Pos >= 0 && (h1Pos + 1) < h1Count) ? histH1BBU[h1Pos + 1] : 0.0;
        double h1Lower = (h1Pos >= 0 && (h1Pos + 1) < h1Count) ? histH1BBL[h1Pos + 1] : 0.0;

        //── VD ───────────────────────────────────────────────────────
        datetime m1RangeEnd = m5NextBarTime - 60;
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
        double deltaRatio = (totalVol > 0) ? MathAbs(totalDelta) / (double)totalVol * 100.0 : 0.0;

        //── Derived signals ───────────────────────────────────────────
        bool pierce_bull  = (h1Lower > 0.0 && m5Rates[i].low  < h1Lower);
        bool pierce_bear  = (h1Upper > 0.0 && m5Rates[i].high > h1Upper);
        bool candleBull   = (m5Rates[i].close > m5Rates[i].open);
        bool candleBear   = (m5Rates[i].close < m5Rates[i].open);
        bool sig_abs_bull = candleBull && (totalDelta < 0.0) && (deltaRatio >= VD_FLOOR);
        bool sig_abs_bear = candleBear && (totalDelta > 0.0) && (deltaRatio >= VD_FLOOR);
        bool sig_cmo_bull = sc_prevCMOValid && (sc_prevCMO <  5.0) && (cmo >=  5.0);
        bool sig_cmo_bear = sc_prevCMOValid && (sc_prevCMO > -5.0) && (cmo <= -5.0);

        //── FSM logic (mirrors ProcessFSM using sc_* local vars) ──────

        if(sc_state == STATE_LOCKED)
        {
            bool closeInside = (h1Lower > 0.0 && h1Upper > 0.0) &&
                               (m5Rates[i].close > h1Lower) && (m5Rates[i].close < h1Upper);
            if(closeInside)
            {
                Print(ts, "  [LOCKED→IDLE]  M5 closed inside bands");
                sc_state      = STATE_IDLE;
                sc_direction  = 0;
                sc_slAnchor   = 0.0;
                sc_barCount   = 0;
                sc_primedGate = false;
            }
        }
        else if(sc_state == STATE_IDLE)
        {
            if(pierce_bull)
            {
                sc_direction = 1;
                sc_slAnchor  = m5Rates[i].low;
                sc_barCount  = 0;
                sc_state     = STATE_ARMED;
                Print(ts, "  [IDLE→ARMED BULL]  SL_anchor=", DoubleToString(sc_slAnchor, 5));
            }
            else if(pierce_bear)
            {
                sc_direction = -1;
                sc_slAnchor  = m5Rates[i].high;
                sc_barCount  = 0;
                sc_state     = STATE_ARMED;
                Print(ts, "  [IDLE→ARMED BEAR]  SL_anchor=", DoubleToString(sc_slAnchor, 5));
            }
        }
        else if(sc_state == STATE_ARMED)
        {
            bool newExtreme = (sc_direction ==  1 && m5Rates[i].low  < sc_slAnchor) ||
                              (sc_direction == -1 && m5Rates[i].high > sc_slAnchor);
            bool absSignal  = (sc_direction ==  1 && sig_abs_bull) ||
                              (sc_direction == -1 && sig_abs_bear);

            if(newExtreme)
            {
                double newAnchor = (sc_direction == 1) ? m5Rates[i].low : m5Rates[i].high;
                Print(ts, "  [ARMED: SL RESET]  old=", DoubleToString(sc_slAnchor, 5),
                      " → new=", DoubleToString(newAnchor, 5),
                      "  bar=", sc_barCount, "/", ARMED_EXPIRY);
                sc_slAnchor = newAnchor;
                sc_barCount = 0;
            }
            else if(absSignal)
            {
                string absLabel = (sc_direction == 1) ? "BearishAbs(VD_ABS_BULL)" : "BullishAbs(VD_ABS_BEAR)";
                Print(ts, "  [ARMED→PRIMED]  ", absLabel, "=", DoubleToString(deltaRatio, 1), "%",
                      "  bar=", sc_barCount, "/", ARMED_EXPIRY);
                sc_state      = STATE_PRIMED;
                sc_barCount   = 0;
                sc_primedGate = false;
            }
            else if(sc_barCount >= ARMED_EXPIRY)
            {
                Print(ts, "  [ARMED→LOCKED]  EXPIRED (", ARMED_EXPIRY, "/", ARMED_EXPIRY, " bars)");
                sc_state = STATE_LOCKED;
            }
            else
            {
                sc_barCount++;
            }
        }
        else if(sc_state == STATE_PRIMED)
        {
            if(!sc_primedGate)
            {
                if(sc_direction ==  1 && cmo < -5.0)
                {
                    sc_primedGate = true;
                    Print(ts, "  [PRIMED: GATE ON]  CMO=", DoubleToString(cmo, 1),
                          "  (watching for CMO cross above +5)");
                }
                else if(sc_direction == -1 && cmo > 5.0)
                {
                    sc_primedGate = true;
                    Print(ts, "  [PRIMED: GATE ON]  CMO=", DoubleToString(cmo, 1),
                          "  (watching for CMO cross below -5)");
                }
            }

            bool newExtreme = (sc_direction ==  1 && m5Rates[i].low  < sc_slAnchor) ||
                              (sc_direction == -1 && m5Rates[i].high > sc_slAnchor);
            bool cmoEntry   = sc_primedGate &&
                              ((sc_direction ==  1 && sig_cmo_bull) ||
                               (sc_direction == -1 && sig_cmo_bear));

            if(newExtreme)
            {
                double newAnchor = (sc_direction == 1) ? m5Rates[i].low : m5Rates[i].high;
                Print(ts, "  [PRIMED→ARMED]  REGRESSION  new_extreme=",
                      DoubleToString(newAnchor, 5),
                      "  bar=", sc_barCount, "/", PRIMED_EXPIRY);
                sc_slAnchor   = newAnchor;
                sc_barCount   = 0;
                sc_state      = STATE_ARMED;
                sc_primedGate = false;
            }
            else if(cmoEntry)
            {
                string dirStr = (sc_direction == 1) ? "BULL" : "BEAR";
                Print(ts, "  [PRIMED→LOCKED]  *** ENTRY SIGNAL ", dirStr, " ***");
                Print(ts, "    SL_anchor=", DoubleToString(sc_slAnchor, 5),
                      "  CMO=", DoubleToString(cmo, 1),
                      "  bar=", sc_barCount, "/", PRIMED_EXPIRY);
                Print(ts, "    >>> Order at open of NEXT bar <<<");
                sc_state = STATE_LOCKED;
                entryCount++;
            }
            else if(sc_barCount >= PRIMED_EXPIRY)
            {
                Print(ts, "  [PRIMED→LOCKED]  EXPIRED (", PRIMED_EXPIRY, "/", PRIMED_EXPIRY, " bars)");
                sc_state = STATE_LOCKED;
            }
            else
            {
                sc_barCount++;
            }
        }

        // Advance CMO tracker for next bar's crossover detection
        sc_prevCMO      = cmo;
        sc_prevCMOValid = true;

    } // end scan loop

    // ── Seed live globals from final scan state ──────────────────────
    // The next live bar that comes in will continue from this exact point.
    g_state      = sc_state;
    g_direction  = sc_direction;
    g_slAnchor   = sc_slAnchor;
    g_barCount   = sc_barCount;
    g_primedGate = sc_primedGate;
    g_prevCMO    = sc_prevCMO;
    g_prevCMOValid = sc_prevCMOValid;

    Print("════════════════════════════════════════════");
    Print("SCAN COMPLETE | ", entryCount, " entry signal(s) in scan window");
    Print("Live FSM seeded:  state=", StateName(g_state),
          "  dir=", g_direction,
          "  bar=", g_barCount, "/",
          (g_state == STATE_ARMED ? ARMED_EXPIRY : PRIMED_EXPIRY),
          "  gate=", (g_primedGate ? "OPEN" : "CLOSED"));
    Print("════════════════════════════════════════════");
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
        Print("ERROR: Indicator handle creation failed");
        return(INIT_FAILED);
    }

    Print("══════════════════════════════════════════");
    Print("MR+ME Module 3: FSM | ", _Symbol, " M5");
    Print("BB:", BB_LEN, "/", DoubleToString(BB_MULT, 1),
          "  CMO:", CMO_LEN,
          "  VD:", DoubleToString(VD_FLOOR, 1), "%",
          "  ARMED:", ARMED_EXPIRY,
          "  PRIMED:", PRIMED_EXPIRY);
    Print("Scan + FSM initialisation runs on next M5 bar close.");
    Print("══════════════════════════════════════════");
    return(INIT_SUCCEEDED);
}


void OnDeinit(const int reason)
{
    if(g_bbHandle  != INVALID_HANDLE) IndicatorRelease(g_bbHandle);
    if(g_atrHandle != INVALID_HANDLE) IndicatorRelease(g_atrHandle);
    if(g_smaHandle != INVALID_HANDLE) IndicatorRelease(g_smaHandle);
}


//+------------------------------------------------------------------+
void OnTick()
{
    //── Bar close detection ───────────────────────────────────────────
    datetime currentM5Time = iTime(_Symbol, PERIOD_M5, 0);
    if(currentM5Time == g_lastM5Time) return;

    datetime closedBarTime = g_lastM5Time;
    g_lastM5Time = currentM5Time;
    if(closedBarTime == 0) return; // First tick ever — no closed bar yet

    //── One-time history scan ─────────────────────────────────────────
    if(!g_scanDone)
    {
        ScanHistory();
        g_scanDone = true;
        // ProcessFSM will now continue from the seeded live state
        // The bar that JUST closed was already processed inside ScanHistory
        // (it is m5Rates[0], the most recent in the scan). Don't process again.
        return;
    }

    //── Fetch H1 BB (last closed H1 bar, start_pos=1) ─────────────────
    double bbU[1], bbL[1];
    if(CopyBuffer(g_bbHandle, 1, 1, 1, bbU) < 1 ||
       CopyBuffer(g_bbHandle, 2, 1, 1, bbL) < 1)
    { Print("WARN: BB copy failed"); return; }
    double h1Upper = bbU[0];
    double h1Lower = bbL[0];

    //── Fetch closed M5 bar OHLC ─────────────────────────────────────
    double barHigh  = iHigh (_Symbol, PERIOD_M5, 1);
    double barLow   = iLow  (_Symbol, PERIOD_M5, 1);
    double barOpen  = iOpen (_Symbol, PERIOD_M5, 1);
    double barClose = iClose(_Symbol, PERIOD_M5, 1);

    //── CMO ───────────────────────────────────────────────────────────
    double cmo = CalcCMO(1, CMO_LEN);

    //── VD ────────────────────────────────────────────────────────────
    double deltaRatio = 0.0;
    double totalDelta = CalcVD(closedBarTime, currentM5Time, deltaRatio);

    //── Run FSM ───────────────────────────────────────────────────────
    string ts = TimeToString(closedBarTime, TIME_DATE | TIME_MINUTES);

    bool entryFired = ProcessFSM(ts,
                                  barHigh,    barLow,
                                  barOpen,    barClose,
                                  h1Upper,    h1Lower,
                                  cmo,
                                  g_prevCMO,  g_prevCMOValid,
                                  totalDelta, deltaRatio);

    //── Entry signal handling ─────────────────────────────────────────
    // entryFired = true means this bar (N) is the CMO cross bar.
    // The trade enters at the OPEN of the next bar (N+1).
    // Module 4 will call OrderSend here.
    if(entryFired)
    {
        g_entrySignal = true;

        // Compute SL price for reference (Module 4 will actually place this)
        double atrBuf[1];
        double slBuffer = 0.0;
        if(CopyBuffer(g_atrHandle, 0, 1, 1, atrBuf) == 1)
            slBuffer = atrBuf[0] * ATR_MULT;

        double slPrice = (g_direction == 1) ? g_slAnchor - slBuffer
                                             : g_slAnchor + slBuffer;
        double slPips  = slBuffer / (_Point * 10.0);

        Print(ts, "  [ENTRY INFO]  dir=", (g_direction == 1 ? "LONG" : "SHORT"),
              "  SL_anchor=", DoubleToString(g_slAnchor, 5),
              "  SL_buffer=", DoubleToString(slPips, 1), "pips",
              "  SL_price=",  DoubleToString(slPrice, 5));
        Print(ts, "  [ENTRY INFO]  *** Module 4 will place the order here ***");
    }
    else
    {
        g_entrySignal = false;
    }

    //── Advance CMO for next bar's crossover detection ─────────────────
    g_prevCMO      = cmo;
    g_prevCMOValid = true;
}