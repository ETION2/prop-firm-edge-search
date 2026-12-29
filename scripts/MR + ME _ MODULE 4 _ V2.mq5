//+------------------------------------------------------------------+
//|  MR_ME_Module4.mq5                                               |
//|  Module 4 — Risk Engine + Execution                              |
//|  AUDUSD MR+ME Strategy                                           |
//|                                                                  |
//|  WHAT THIS ADDS ON TOP OF MODULE 3:                              |
//|    - Lot sizing: $-risk / (SL_distance × point_value)            |
//|    - OrderSend at bar N+1 open via CTrade (MQL5 standard lib)    |
//|    - SL set from sl_anchor ± sl_buffer at entry time             |
//|    - TP set from entry ± TP_R_MULT × 1R at entry time            |
//|    - Breakeven: SL moves to entry once bar high/low hits BE level |
//|    - Exit detection + R-multiple log when position closes         |
//|    - Strategy Tester compatible (scan skipped in tester mode)     |
//|                                                                  |
//|  BREAKEVEN DESIGN NOTE:                                          |
//|    BE_R_MULT > TP_R_MULT means TP fires before BE ever triggers. |
//|    e.g. TP=1.1R, BE=10R → BE is dormant. This is intentional    |
//|    and matches the current Pine Script live default.              |
//|    Set BE_R_MULT < TP_R_MULT during optimisation if you want     |
//|    BE to be an active exit mechanism.                             |
//|                                                                  |
//|  ENTRY TIMING:                                                   |
//|    CMO cross fires on bar N (PRIMED→LOCKED).                     |
//|    PlaceOrder() is called on the same tick — which is the        |
//|    first tick of bar N+1 (its open). Fill price = Ask/Bid at     |
//|    that moment. In Open Prices Only Strategy Tester mode this     |
//|    equals exactly bar N+1's open price.                          |
//|                                                                  |
//|  WHAT THIS MODULE DOES NOT ADD:                                  |
//|    - SMA / band-walking / consolidation filters (Module 5)        |
//|    - OnTester() optimisation criterion (Module 5)                 |
//|                                                                  |
//|  VALIDATION — STRATEGY TESTER STEPS:                             |
//|    1. View → Strategy Tester (Ctrl+R)                            |
//|    2. Expert: MR_ME_Module4                                      |
//|    3. Symbol: AUDUSD   Timeframe: M5                             |
//|    4. Date: 2025.01.01 → 2026.03.31 (full IS) or shorter window  |
//|       for quick sanity check                                      |
//|    5. Modelling: Open Prices Only (fastest, sufficient for now)   |
//|    6. Deposit: 10000 USD   Leverage: as per FTMO                  |
//|    7. Click Start                                                 |
//|    8. Check: Trades tab (entries/exits), Journal tab (Print logs) |
//|                                                                  |
//|  WHAT TO LOOK FOR IN TRADES TAB:                                 |
//|    - Direction matches signal (LONG on BULL, SHORT on BEAR)       |
//|    - SL price = sl_anchor ± sl_buffer (check Journal for anchor)  |
//|    - TP price = entry ± 1.1 × |entry - SL|                       |
//|    - Lot size ≈ $100 / (SL_pips × $10/pip/lot) for sanity        |
//|    - More trades than TV (expected: no filters yet)               |
//+------------------------------------------------------------------+
#property copyright "MR+ME Module 4"
#property version   "1.00"

#include <Trade\Trade.mqh>

//─── State Constants ─────────────────────────────────────────────────
#define STATE_IDLE   0
#define STATE_ARMED  1
#define STATE_PRIMED 2
#define STATE_LOCKED 3

//─── Inputs: FSM layer (identical to Module 3) ───────────────────────
input int    BB_LEN        = 22;
input double BB_MULT       = 2.2;
input int    ATR_LEN       = 14;
input double ATR_MULT      = 0.15;
input int    SMA_LEN       = 6;
input int    CMO_LEN       = 5;
input double VD_FLOOR      = 13.0;
input int    ARMED_EXPIRY  = 8;
input int    PRIMED_EXPIRY = 7;
input int    SCAN_DAYS     = 2;
input bool   VERBOSE_BAR   = false;

//─── Inputs: Risk engine (NEW in Module 4) ───────────────────────────
input group "=== Risk Engine ==="
input double ACCOUNT_RISK = 100.0;  // Risk per trade (USD)
input double MAX_LOT_CAP  = 2.75;   // Hard lot size cap
input double TP_R_MULT    = 1.1;    // Take profit (× R from entry)
input double BE_R_MULT    = 10.0;   // Breakeven trigger (× R from entry)
                                    // Set > TP_R_MULT to disable BE
input int    MAGIC        = 20250101; // EA magic number (unique per pair)

//─── Indicator Handles ───────────────────────────────────────────────
int g_bbHandle  = INVALID_HANDLE;
int g_atrHandle = INVALID_HANDLE;
int g_smaHandle = INVALID_HANDLE;

//─── Bar Tracking ────────────────────────────────────────────────────
datetime g_lastM5Time = 0;
bool     g_scanDone   = false;

//─── CMO Tracking ────────────────────────────────────────────────────
double g_prevCMO      = 0.0;
bool   g_prevCMOValid = false;

//─── FSM State (identical to Module 3) ───────────────────────────────
int    g_state       = STATE_IDLE;
int    g_direction   = 0;
double g_slAnchor    = 0.0;
int    g_barCount    = 0;
bool   g_primedGate  = false;
bool   g_entrySignal = false;

//─── Trade Management (NEW) ──────────────────────────────────────────
CTrade g_trade;

bool   g_tradeActive    = false;
ulong  g_ticket         = 0;       // position ID returned by OrderSend
int    g_tradeDirection = 0;       // direction of the open trade
double g_entryPrice     = 0.0;     // actual fill price
double g_slPrice        = 0.0;     // current SL (moves on BE)
double g_tpPrice        = 0.0;     // take profit price (fixed)
double g_rDist          = 0.0;     // 1R in price units (|entry - initial SL|)
bool   g_beActive       = false;   // true once SL has moved to entry


//+------------------------------------------------------------------+
//  StateName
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
//  CalcCMO — Chande Momentum Oscillator at a given M5 bar position
//  start_pos=1: last closed bar; start_pos=2: bar before that, etc.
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
        double change = closes[i] - closes[i + 1];
        if(change > 0.0) sumUp   +=  change;
        else             sumDown += -change;
    }
    double total = sumUp + sumDown;
    return (total > 0.0) ? 100.0 * (sumUp - sumDown) / total : 0.0;
}


//+------------------------------------------------------------------+
//  CalcVD — Volume delta from M1 sub-bars within one M5 bar
//  Returns raw delta; out_ratio = |delta|/volume × 100
//+------------------------------------------------------------------+
double CalcVD(datetime m5BarTime, datetime m5NextBarTime, double &out_ratio)
{
    datetime m1RangeEnd = m5NextBarTime - 60;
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
//  ProcessFSM — 4-state machine (identical to Module 3)
//  Returns true when PRIMED→LOCKED fires via CMO cross (entry bar N).
//  Order is placed immediately after this returns in OnTick (N+1 open).
//+------------------------------------------------------------------+
bool ProcessFSM(string ts,
                double barHigh,    double barLow,
                double barOpen,    double barClose,
                double h1Upper,    double h1Lower,
                double cmo,
                double prevCMO,    bool   prevCMOValid,
                double totalDelta, double deltaRatio)
{
    bool pierce_bull  = (h1Lower > 0.0 && barLow  < h1Lower);
    bool pierce_bear  = (h1Upper > 0.0 && barHigh > h1Upper);
    bool candleBull   = (barClose > barOpen);
    bool candleBear   = (barClose < barOpen);
    bool sig_abs_bull = candleBull && (totalDelta < 0.0) && (deltaRatio >= VD_FLOOR);
    bool sig_abs_bear = candleBear && (totalDelta > 0.0) && (deltaRatio >= VD_FLOOR);
    bool sig_cmo_bull = prevCMOValid && (prevCMO <  5.0) && (cmo >=  5.0);
    bool sig_cmo_bear = prevCMOValid && (prevCMO > -5.0) && (cmo <= -5.0);
    bool entryFired   = false;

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
        return false;
    }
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
    else if(g_state == STATE_ARMED)
    {
        bool newExtreme = (g_direction ==  1 && barLow  < g_slAnchor) ||
                          (g_direction == -1 && barHigh > g_slAnchor);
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
    else if(g_state == STATE_PRIMED)
    {
        if(!g_primedGate)
        {
            if(g_direction ==  1 && cmo < -5.0)
            {
                g_primedGate = true;
                Print(ts, "  [PRIMED: GATE ON]  CMO=", DoubleToString(cmo, 1),
                      "  (watching for CMO cross above +5)");
            }
            else if(g_direction == -1 && cmo > 5.0)
            {
                g_primedGate = true;
                Print(ts, "  [PRIMED: GATE ON]  CMO=", DoubleToString(cmo, 1),
                      "  (watching for CMO cross below -5)");
            }
        }

        bool newExtreme = (g_direction ==  1 && barLow  < g_slAnchor) ||
                          (g_direction == -1 && barHigh > g_slAnchor);
        bool cmoEntry   = g_primedGate &&
                          ((g_direction ==  1 && sig_cmo_bull) ||
                           (g_direction == -1 && sig_cmo_bear));

        if(newExtreme)
        {
            double newAnchor = (g_direction == 1) ? barLow : barHigh;
            Print(ts, "  [PRIMED→ARMED]  REGRESSION  new_extreme=",
                  DoubleToString(newAnchor, 5),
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
            Print(ts, "    >>> Placing order at current bar N+1 open <<<");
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
//  ScanHistory — identical to Module 3
//  Runs FSM on last SCAN_DAYS of history. Seeds live globals.
//  Skipped automatically in Strategy Tester mode.
//+------------------------------------------------------------------+
void ScanHistory()
{
    Print("════════════════════════════════════════════");
    Print("MR+ME Module 4 | FSM Scan | ", _Symbol, " M5");
    Print("ARMED:", ARMED_EXPIRY, "  PRIMED:", PRIMED_EXPIRY,
          "  CMO:", CMO_LEN, "  VD:", DoubleToString(VD_FLOOR, 1), "%",
          "  Scan:", SCAN_DAYS, " days");
    Print("════════════════════════════════════════════");

    int scan_bars  = SCAN_DAYS * 288;
    int totalNeeded = scan_bars + CMO_LEN + 5;

    MqlRates m5Rates[];
    ArraySetAsSeries(m5Rates, true);
    int copied = CopyRates(_Symbol, PERIOD_M5, 1, totalNeeded, m5Rates);
    if(copied < CMO_LEN + 5) { Print("ERROR: Not enough M5 bars for scan"); return; }
    if(copied < totalNeeded)  scan_bars = MathMax(0, copied - CMO_LEN - 5);

    int h1Count = 200;
    double histH1BBU[], histH1BBL[];
    ArraySetAsSeries(histH1BBU, true);
    ArraySetAsSeries(histH1BBL, true);
    if(CopyBuffer(g_bbHandle, 1, 0, h1Count, histH1BBU) < h1Count ||
       CopyBuffer(g_bbHandle, 2, 0, h1Count, histH1BBL) < h1Count)
    { Print("ERROR: H1 BB copy failed in scan"); return; }

    int    sc_state       = STATE_IDLE;
    int    sc_direction   = 0;
    double sc_slAnchor    = 0.0;
    int    sc_barCount    = 0;
    bool   sc_primedGate  = false;
    double sc_prevCMO     = 0.0;
    bool   sc_prevCMOValid = false;
    int    entryCount     = 0;

    for(int i = scan_bars - 1; i >= 0; i--)
    {
        datetime m5BarTime     = m5Rates[i].time;
        datetime m5NextBarTime = (i > 0) ? m5Rates[i-1].time : (m5Rates[i].time + 300);
        string   ts            = "[SCAN] " + TimeToString(m5BarTime, TIME_DATE | TIME_MINUTES);

        double sumUp = 0.0, sumDown = 0.0;
        for(int j = 0; j < CMO_LEN; j++)
        {
            if(i + j + 1 >= copied) break;
            double change = m5Rates[i + j].close - m5Rates[i + j + 1].close;
            if(change > 0.0) sumUp += change; else sumDown += -change;
        }
        double total = sumUp + sumDown;
        double cmo   = (total > 0.0) ? 100.0 * (sumUp - sumDown) / total : 0.0;

        int h1Pos = iBarShift(_Symbol, PERIOD_H1, m5BarTime, false);
        double h1Upper = (h1Pos >= 0 && (h1Pos + 1) < h1Count) ? histH1BBU[h1Pos + 1] : 0.0;
        double h1Lower = (h1Pos >= 0 && (h1Pos + 1) < h1Count) ? histH1BBL[h1Pos + 1] : 0.0;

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

        bool pierce_bull  = (h1Lower > 0.0 && m5Rates[i].low  < h1Lower);
        bool pierce_bear  = (h1Upper > 0.0 && m5Rates[i].high > h1Upper);
        bool candleBull   = (m5Rates[i].close > m5Rates[i].open);
        bool candleBear   = (m5Rates[i].close < m5Rates[i].open);
        bool sig_abs_bull = candleBull && (totalDelta < 0.0) && (deltaRatio >= VD_FLOOR);
        bool sig_abs_bear = candleBear && (totalDelta > 0.0) && (deltaRatio >= VD_FLOOR);
        bool sig_cmo_bull = sc_prevCMOValid && (sc_prevCMO <  5.0) && (cmo >=  5.0);
        bool sig_cmo_bear = sc_prevCMOValid && (sc_prevCMO > -5.0) && (cmo <= -5.0);

        if(sc_state == STATE_LOCKED)
        {
            bool closeInside = (h1Lower > 0.0 && h1Upper > 0.0) &&
                               (m5Rates[i].close > h1Lower) && (m5Rates[i].close < h1Upper);
            if(closeInside)
            {
                Print(ts, "  [LOCKED→IDLE]  M5 closed inside bands");
                sc_state = STATE_IDLE; sc_direction = 0; sc_slAnchor = 0.0;
                sc_barCount = 0; sc_primedGate = false;
            }
        }
        else if(sc_state == STATE_IDLE)
        {
            if(pierce_bull)
            {
                sc_direction = 1; sc_slAnchor = m5Rates[i].low;
                sc_barCount = 0; sc_state = STATE_ARMED;
                Print(ts, "  [IDLE→ARMED BULL]  SL_anchor=", DoubleToString(sc_slAnchor, 5));
            }
            else if(pierce_bear)
            {
                sc_direction = -1; sc_slAnchor = m5Rates[i].high;
                sc_barCount = 0; sc_state = STATE_ARMED;
                Print(ts, "  [IDLE→ARMED BEAR]  SL_anchor=", DoubleToString(sc_slAnchor, 5));
            }
        }
        else if(sc_state == STATE_ARMED)
        {
            bool newExtreme = (sc_direction == 1 && m5Rates[i].low  < sc_slAnchor) ||
                              (sc_direction ==-1 && m5Rates[i].high > sc_slAnchor);
            bool absSignal  = (sc_direction == 1 && sig_abs_bull) ||
                              (sc_direction ==-1 && sig_abs_bear);
            if(newExtreme)
            {
                double newA = (sc_direction == 1) ? m5Rates[i].low : m5Rates[i].high;
                Print(ts, "  [ARMED: SL RESET]  old=", DoubleToString(sc_slAnchor, 5),
                      " → new=", DoubleToString(newA, 5), "  bar=", sc_barCount, "/", ARMED_EXPIRY);
                sc_slAnchor = newA; sc_barCount = 0;
            }
            else if(absSignal)
            {
                string lbl = (sc_direction == 1) ? "BearishAbs(VD_ABS_BULL)" : "BullishAbs(VD_ABS_BEAR)";
                Print(ts, "  [ARMED→PRIMED]  ", lbl, "=", DoubleToString(deltaRatio, 1), "%",
                      "  bar=", sc_barCount, "/", ARMED_EXPIRY);
                sc_state = STATE_PRIMED; sc_barCount = 0; sc_primedGate = false;
            }
            else if(sc_barCount >= ARMED_EXPIRY)
            { Print(ts, "  [ARMED→LOCKED]  EXPIRED"); sc_state = STATE_LOCKED; }
            else sc_barCount++;
        }
        else if(sc_state == STATE_PRIMED)
        {
            if(!sc_primedGate)
            {
                if(sc_direction == 1 && cmo < -5.0)
                { sc_primedGate = true; Print(ts, "  [PRIMED: GATE ON]  CMO=", DoubleToString(cmo, 1)); }
                else if(sc_direction == -1 && cmo > 5.0)
                { sc_primedGate = true; Print(ts, "  [PRIMED: GATE ON]  CMO=", DoubleToString(cmo, 1)); }
            }

            bool newExtreme = (sc_direction == 1 && m5Rates[i].low  < sc_slAnchor) ||
                              (sc_direction ==-1 && m5Rates[i].high > sc_slAnchor);
            bool cmoEntry   = sc_primedGate &&
                              ((sc_direction == 1 && sig_cmo_bull) ||
                               (sc_direction ==-1 && sig_cmo_bear));

            if(newExtreme)
            {
                double newA = (sc_direction == 1) ? m5Rates[i].low : m5Rates[i].high;
                Print(ts, "  [PRIMED→ARMED]  REGRESSION  new_extreme=",
                      DoubleToString(newA, 5), "  bar=", sc_barCount, "/", PRIMED_EXPIRY);
                sc_slAnchor = newA; sc_barCount = 0;
                sc_state = STATE_ARMED; sc_primedGate = false;
            }
            else if(cmoEntry)
            {
                string dirStr = (sc_direction == 1) ? "BULL" : "BEAR";
                Print(ts, "  [PRIMED→LOCKED]  *** ENTRY SIGNAL ", dirStr, " ***");
                Print(ts, "    SL_anchor=", DoubleToString(sc_slAnchor, 5),
                      "  CMO=", DoubleToString(cmo, 1), "  bar=", sc_barCount, "/", PRIMED_EXPIRY);
                sc_state = STATE_LOCKED; entryCount++;
            }
            else if(sc_barCount >= PRIMED_EXPIRY)
            { Print(ts, "  [PRIMED→LOCKED]  EXPIRED"); sc_state = STATE_LOCKED; }
            else sc_barCount++;
        }

        sc_prevCMO = cmo; sc_prevCMOValid = true;
    }

    // Seed live globals
    g_state        = sc_state;
    g_direction    = sc_direction;
    g_slAnchor     = sc_slAnchor;
    g_barCount     = sc_barCount;
    g_primedGate   = sc_primedGate;
    g_prevCMO      = sc_prevCMO;
    g_prevCMOValid = sc_prevCMOValid;

    Print("════════════════════════════════════════════");
    Print("SCAN COMPLETE | ", entryCount, " entry signal(s)");
    Print("Live FSM: state=", StateName(g_state),
          "  dir=", g_direction, "  bar=", g_barCount,
          "  gate=", g_primedGate ? "OPEN" : "CLOSED");
    Print("════════════════════════════════════════════");
}


//+------------------------------------------------------------------+
//  CalcLots
//  Dollar-risk position sizing using MT5's tick value API.
//
//  Formula (works for all forex pairs):
//    point_value = tick_value × (point / tick_size)
//    sl_points   = |entry - sl| / point
//    raw_lots    = account_risk / (sl_points × point_value)
//    lots        = floor(raw_lots, 2dp)  capped to MAX_LOT_CAP
//+------------------------------------------------------------------+
double CalcLots(double entryPrice, double slPrice)
{
    double slDist     = MathAbs(entryPrice - slPrice);
    double point      = SymbolInfoDouble(_Symbol, SYMBOL_POINT);
    double tickSize   = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);
    double tickValue  = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_VALUE);
    double pointValue = tickValue * (point / tickSize); // value per 1-point move per 1 lot
    double slPoints   = slDist / point;

    if(slPoints <= 0.0 || pointValue <= 0.0)
    {
        Print("ERROR CalcLots: slPoints=", slPoints, " pointValue=", pointValue);
        return 0.0;
    }

    double rawLots = ACCOUNT_RISK / (slPoints * pointValue);
    double lots    = MathFloor(rawLots * 100.0) / 100.0;     // floor to 2dp (never round up risk)
    lots           = MathMin(lots, MAX_LOT_CAP);
    lots           = MathMax(lots, SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN));
    return lots;
}


//+------------------------------------------------------------------+
//  PlaceOrder
//  Called at bar N+1 open, immediately after entryFired=true.
//  Fill price = current Ask (buy) or Bid (sell) which equals the
//  open of N+1 in Open Prices Only Strategy Tester mode.
//
//  slBuffer: H1 ATR × ATR_MULT, fetched on bar N's close tick.
//+------------------------------------------------------------------+
void PlaceOrder(string ts, double slBuffer)
{
    if(g_tradeActive)
    {
        Print(ts, "  [ORDER BLOCKED] trade already active — skipping");
        return;
    }

    double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
    double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);

    // Entry price estimate (used for lot calc and TP; actual fill confirmed afterward)
    double entryEst = (g_direction == 1) ? ask : bid;

    // SL is placed beyond the extreme wick (sl_anchor) by sl_buffer
    double sl = (g_direction == 1) ? g_slAnchor - slBuffer
                                   : g_slAnchor + slBuffer;

    // 1R from estimated entry to SL
    double rDist = MathAbs(entryEst - sl);
    if(rDist < _Point)
    {
        Print(ts, "  [ORDER ERROR] rDist too small (", DoubleToString(rDist, 5), ") — skipping");
        return;
    }

    // TP from estimated entry
    double tp = (g_direction == 1) ? entryEst + TP_R_MULT * rDist
                                   : entryEst - TP_R_MULT * rDist;

    double lots = CalcLots(entryEst, sl);
    if(lots <= 0.0)
    {
        Print(ts, "  [ORDER ERROR] lot size 0 — skipping");
        return;
    }

    bool ok = (g_direction == 1) ? g_trade.Buy (lots, _Symbol, ask, sl, tp, "MR+ME Long")
                                 : g_trade.Sell(lots, _Symbol, bid, sl, tp, "MR+ME Short");

    if(ok)
    {
        g_tradeActive    = true;
        g_tradeDirection = g_direction;
        g_ticket         = g_trade.ResultOrder(); // Order ticket = position ID on netting accounts
        g_entryPrice     = g_trade.ResultPrice();    // actual fill price
        g_slPrice        = sl;

        // Recalculate R with actual fill (may differ slightly from estimate)
        g_rDist  = MathAbs(g_entryPrice - g_slPrice);
        g_tpPrice = (g_direction == 1) ? g_entryPrice + TP_R_MULT * g_rDist
                                        : g_entryPrice - TP_R_MULT * g_rDist;
        g_beActive = false;

        // Update TP on the broker side if fill differed from estimate
        if(MathAbs(g_tpPrice - tp) > _Point)
            g_trade.PositionModify(g_ticket, g_slPrice, g_tpPrice);

        double slPips = g_rDist / (_Point * 10.0);
        Print(ts, "  [ENTRY ", (g_direction == 1 ? "LONG" : "SHORT"), "]",
              "  fill=", DoubleToString(g_entryPrice, 5),
              "  SL=",   DoubleToString(g_slPrice, 5),
              "  TP=",   DoubleToString(g_tpPrice, 5),
              "  1R=",   DoubleToString(g_rDist, 5),
              "  SL_pips=", DoubleToString(slPips, 1),
              "  lots=",  DoubleToString(lots, 2),
              "  ticket=", g_ticket);
    }
    else
    {
        Print(ts, "  [ORDER FAILED]  retcode=", g_trade.ResultRetcode(),
              "  ", g_trade.ResultComment());
    }
}


//+------------------------------------------------------------------+
//  ModifySL — update the SL of the open position (used for BE)
//+------------------------------------------------------------------+
bool ModifySL(double newSL)
{
    if(!g_tradeActive) return false;
    bool ok = g_trade.PositionModify(g_ticket, newSL, g_tpPrice);
    if(!ok)
        Print("  [BE ERROR] PositionModify failed: ", g_trade.ResultRetcode());
    return ok;
}


//+------------------------------------------------------------------+
//  FindExitPrice — searches deal history for the closing deal of
//  position g_ticket. Returns 0 if not found.
//+------------------------------------------------------------------+
double FindExitPrice()
{
    if(!HistorySelect(0, TimeCurrent())) return 0.0;
    for(int i = HistoryDealsTotal() - 1; i >= 0; i--)
    {
        ulong deal = HistoryDealGetTicket(i);
        if(HistoryDealGetInteger(deal, DEAL_POSITION_ID) == (long)g_ticket &&
           (ENUM_DEAL_ENTRY)HistoryDealGetInteger(deal, DEAL_ENTRY) == DEAL_ENTRY_OUT)
        {
            return HistoryDealGetDouble(deal, DEAL_PRICE);
        }
    }
    return 0.0;
}


//+------------------------------------------------------------------+
//  CheckPositionStatus
//  Called every bar close while a trade is active.
//  1) Checks if breakeven level was reached on the closed bar.
//  2) Checks if the position has closed (TP or SL hit) and logs R.
//
//  barHigh / barLow: high and low of the CLOSED M5 bar (position 1).
//+------------------------------------------------------------------+
void CheckPositionStatus(string ts, double barHigh, double barLow)
{
    if(!g_tradeActive) return;

    // ── Breakeven check ─────────────────────────────────────────────
    // BE only fires if BE_R_MULT < TP_R_MULT (i.e., BE triggers first).
    // With defaults (BE=10.0, TP=1.1), this block never executes — by design.
    if(!g_beActive && BE_R_MULT < TP_R_MULT)
    {
        double beLevel = (g_tradeDirection == 1) ? g_entryPrice + BE_R_MULT * g_rDist
                                                  : g_entryPrice - BE_R_MULT * g_rDist;
        bool beTrigger = (g_tradeDirection == 1) ? barHigh >= beLevel
                                                  : barLow  <= beLevel;
        if(beTrigger)
        {
            if(ModifySL(g_entryPrice))
            {
                g_slPrice  = g_entryPrice;
                g_beActive = true;
                Print(ts, "  [BE]  SL moved to entry @ ", DoubleToString(g_entryPrice, 5),
                      "  (triggered at ", DoubleToString(BE_R_MULT, 1), "R)");
            }
        }
    }

    // ── Exit detection ───────────────────────────────────────────────
    // If the position ticket no longer exists, the trade has closed.
    if(!PositionSelectByTicket(g_ticket))
    {
        double exitPrice = FindExitPrice();
        if(exitPrice > 0.0)
        {
            double exitR = (g_rDist > 0) ?
                           (exitPrice - g_entryPrice) * g_tradeDirection / g_rDist : 0.0;
            bool   isTP  = (g_tradeDirection == 1) ? exitPrice >= g_tpPrice - _Point * 2
                                                    : exitPrice <= g_tpPrice + _Point * 2;
            string reason;
            if(g_beActive && !isTP) reason = "BE/SL EXIT";
            else if(isTP)           reason = "TP EXIT   ";
            else                    reason = "SL EXIT   ";

            Print(ts, "  [EXIT ", reason, "]",
                  "  @ ", DoubleToString(exitPrice, 5),
                  "  R=", DoubleToString(exitR, 2),
                  "  (", (exitR >= 0 ? "+" : ""), DoubleToString(exitR * 100.0, 0), "% of 1R)");
        }
        else
        {
            Print(ts, "  [EXIT] Position closed (exit price not found in history)");
        }

        // Reset trade state
        g_tradeActive    = false;
        g_beActive       = false;
        g_ticket         = 0;
        g_tradeDirection = 0;
        g_entryPrice     = 0.0;
        g_slPrice        = 0.0;
        g_tpPrice        = 0.0;
        g_rDist          = 0.0;
    }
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

    g_trade.SetExpertMagicNumber(MAGIC);
    g_trade.SetDeviationInPoints(10);       // max slippage = 1 pip
    g_trade.SetTypeFilling(ORDER_FILLING_FOK);

    Print("══════════════════════════════════════════");
    Print("MR+ME Module 4: Risk + Execution | ", _Symbol, " M5");
    Print("BB:", BB_LEN, "/", DoubleToString(BB_MULT, 1),
          "  CMO:", CMO_LEN,
          "  VD:", DoubleToString(VD_FLOOR, 1), "%",
          "  ARMED:", ARMED_EXPIRY,
          "  PRIMED:", PRIMED_EXPIRY);
    Print("Risk: $", DoubleToString(ACCOUNT_RISK, 0),
          "  TP:", DoubleToString(TP_R_MULT, 2), "R",
          "  BE:", DoubleToString(BE_R_MULT, 1), "R",
          "  MaxLot:", DoubleToString(MAX_LOT_CAP, 2));
    Print("BE active: ", (BE_R_MULT < TP_R_MULT ? "YES (fires before TP)" : "NO (BE_R > TP_R, TP fires first)"));
    if(MQLInfoInteger(MQL_TESTER))
        Print("MODE: Strategy Tester — history scan skipped, FSM starts from IDLE");
    else
        Print("MODE: Live/Demo chart — scan runs on next M5 bar close");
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
    if(closedBarTime == 0) return;

    //── History scan (live/demo mode only; skipped in Strategy Tester) ─
    if(!g_scanDone)
    {
        if(!MQLInfoInteger(MQL_TESTER))
        {
            ScanHistory();
            g_scanDone = true;
            // The scan already processed the bar that just closed (m5Rates[0]).
            // Return so we don't double-process it below.
            return;
        }
        g_scanDone = true; // Tester: skip scan, FSM starts IDLE
    }

    //── Fetch H1 BB (last closed H1 bar) ─────────────────────────────
    double bbU[1], bbL[1];
    if(CopyBuffer(g_bbHandle, 1, 1, 1, bbU) < 1 ||
       CopyBuffer(g_bbHandle, 2, 1, 1, bbL) < 1)
    { Print("WARN: BB copy failed"); return; }
    double h1Upper = bbU[0];
    double h1Lower = bbL[0];

    //── Fetch ATR → SL buffer ────────────────────────────────────────
    double atrBuf[1];
    if(CopyBuffer(g_atrHandle, 0, 1, 1, atrBuf) < 1)
    { Print("WARN: ATR copy failed"); return; }
    double slBuffer = atrBuf[0] * ATR_MULT;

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

    string ts = TimeToString(closedBarTime, TIME_DATE | TIME_MINUTES);

    //── Trade management: BE + exit check ────────────────────────────
    // Done BEFORE FSM so exit is detected before a new entry could fire.
    CheckPositionStatus(ts, barHigh, barLow);

    //── FSM ───────────────────────────────────────────────────────────
    bool entryFired = ProcessFSM(ts,
                                  barHigh,    barLow,
                                  barOpen,    barClose,
                                  h1Upper,    h1Lower,
                                  cmo,
                                  g_prevCMO,  g_prevCMOValid,
                                  totalDelta, deltaRatio);

    //── Place order if entry fired and no active trade ────────────────
    // We are currently at bar N+1's open. Fill price = Ask/Bid right now.
    if(entryFired && !g_tradeActive)
        PlaceOrder(ts, slBuffer);

    //── Advance CMO ───────────────────────────────────────────────────
    g_prevCMO      = cmo;
    g_prevCMOValid = true;
}