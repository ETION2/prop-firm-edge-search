//+------------------------------------------------------------------+
//|  MR_ME_CMO_ST2.mq5                                               |
//|  Stage 2 Signal Test — Version 2 — BB Pierce + CMO Gate          |
//|  MR+ME Strategy                                                  |
//|                                                                  |
//|  BUILDS ON: MR_ME_VD_ST2.mq5 (S2 V1 — VD killed)              |
//|                                                                  |
//|  WHAT CHANGES FROM S2 V1:                                        |
//|    - CalcVD() removed entirely                                   |
//|    - VD_FLOOR input removed                                      |
//|    + CalcCMO(): Chande Momentum Oscillator on M5 closes          |
//|    + CMO_LEN input: CMO lookback (swept; default 5 M5 bars)     |
//|    + CMO_THRESH input: gate threshold (fixed Phase 1;            |
//|                         swept Phase 2; default 10)               |
//|    + g_primedGate: tracks whether gate has armed in ARMED state  |
//|    + g_prevCMO / g_prevCMOValid: bar-to-bar CMO tracking        |
//|    - ARMED entry trigger: CMO 2-part gate (replaces VD absorb)  |
//|    - MAGIC updated to 20250603                                   |
//|                                                                  |
//|  WHAT STAYS THE SAME AS S2 V1:                                   |
//|    - 3-state FSM: IDLE(0) / ARMED(1) / LOCKED(3)               |
//|    - H1 BB pierce detection via bar high/low (not close)        |
//|    - Walk-and-stay on new extremes (reset anchor + barCount)    |
//|    - ARMED_EXPIRY: swept (M5 bars). Expiry → LOCKED (cooldown) |
//|    - LOCKED → IDLE: !tradeActive AND M5 close inside bands      |
//|    - ATR-based SL with 5-pip floor, fixed TP, no trailing       |
//|    - OnTester: WR × PF | 30-trade floor | no PF gate            |
//|    - All filters OFF (signal testing mode)                       |
//|                                                                  |
//|  FSM (3-state, CMO gate lives in ARMED):                        |
//|    IDLE  → ARMED:             H1 BB pierce (bar high/low)        |
//|    ARMED → ARMED (extreme):   new extreme — update anchor, reset |
//|                                barCount and primedGate, stay     |
//|    ARMED → ARMED (gate arm):  CMO crosses below -THRESH (bull)   |
//|                               or above +THRESH (bear)            |
//|                               → primedGate = true, stay ARMED   |
//|    ARMED → LOCKED (entry):    gate armed AND CMO crosses above   |
//|                               +THRESH (bull) / below -THRESH     |
//|                               (bear) on bar close                |
//|    ARMED → LOCKED (expired):  ARMED_EXPIRY bars, no CMO signal  |
//|                               → cooldown, no trade               |
//|    LOCKED → IDLE:             !tradeActive AND M5 close inside   |
//|                               H1 BB bands                        |
//|                                                                  |
//|  CMO GATE LOGIC (example: bull setup, price pierced lower BB):  |
//|    Gate arm:  cmo < -CMO_THRESH → primedGate = true             |
//|               (confirms downward momentum was present)           |
//|    Gate fire: primedGate AND prevCMO < +CMO_THRESH              |
//|                            AND cmo >= +CMO_THRESH               |
//|               (upward cross through threshold → entry signal)   |
//|    Gate resets on new extreme (walk-and-stay).                  |
//|    CMO can arm and fire across non-consecutive bars.             |
//|                                                                  |
//|  CMO CALCULATION:                                                |
//|    Over CMO_LEN M5 closes: sum positive and negative changes.   |
//|    CMO = 100 × (sumUp − sumDown) / (sumUp + sumDown)           |
//|    Range −100 to +100. Source: CalcCMO() from MR_ME_Module5.   |
//|                                                                  |
//|  SWEPT INPUTS (Phase 1):                                         |
//|    CMO_LEN {3,5,7,10,14} × ARMED_EXPIRY {5–30 step 1}          |
//|    at TP {1.1, 1.5, 2.0, 2.5} → 4 documents                   |
//|    CMO_THRESH fixed at 10 for Phase 1.                          |
//|  SWEPT INPUTS (Phase 2): CMO_THRESH {5,10,15,20,25}            |
//|  FIXED INPUTS: ATR_LEN=14, ATR_MULT=0.15, ATR_MIN_PIPS=5.0    |
//|                BB_LEN=34 [locked S1], BB_MULT=2.5 [locked S1]  |
//|                                                                  |
//|  OnTester: WR × PF when trades >= 30, else 0.                  |
//|            Set criterion to "Custom max".                         |
//|                                                                  |
//|  S2 V2 PROCEED / KILL THRESHOLDS (apply manually post-sweep):  |
//|    PF >= 1.2  → proceed to Stage 3                              |
//|    PF 1.1–1.2 → soft hold — review cluster stability            |
//|    PF < 1.1   → CMO not contributing; reassess signal           |
//|  Reference: S1 baseline PF = 0.976 | S2 V1 peak PF = 0.9096   |
//+------------------------------------------------------------------+
#property copyright "MR+ME Signal Test Stage 2 V2"
#property version   "1.00"

#include <Trade\Trade.mqh>

//--- State constants (STATE_PRIMED not used in Stage 2)
#define STATE_IDLE    0
#define STATE_ARMED   1
#define STATE_LOCKED  3


//=== Inputs: Bollinger Bands (LOCKED from S1) =======================
input group "=== Bollinger Bands [LOCKED — S1] ==="
input int    BB_LEN  = 34;   // BB Length (H1 bars)    [locked: 34]
input double BB_MULT = 2.5;  // BB Multiplier (sigma)  [locked: 2.5]

//=== Inputs: State Machine (SWEPT Phase 1) ==========================
input group "=== State Machine [SWEPT Phase 1] ==="
input int    ARMED_EXPIRY = 15;   // ARMED timeout (M5 bars)   [sweep: 5–30 step 1]
input int    CMO_LEN      = 5;    // CMO lookback (M5 bars)    [sweep: {3,5,7,10,14}]
input int    CMO_THRESH   = 10;   // CMO gate threshold (+/-)  [fixed Ph1: 10 | swept Ph2: 5–25]

//=== Inputs: Exit Engine (SWEPT discrete then fine) =================
input group "=== Exit Engine [SWEPT] ==="
input double TP_R_MULT = 1.5;  // Take profit (x R) [discrete: 1.1 / 1.5 / 2.0 / 2.5]

//=== Inputs: SL Buffer (FIXED in Stage 2) ===========================
input group "=== SL Buffer [FIXED — do not sweep] ==="
input int    ATR_LEN      = 14;   // ATR length (M5 bars) — Wilder standard
input double ATR_MULT     = 0.15; // ATR multiplier for SL buffer
input double ATR_MIN_PIPS = 5.0;  // Minimum SL floor (pips) [5.0 in S2, was 10.0 in S1]

//=== Inputs: Risk & Sizing ==========================================
input group "=== Risk & Sizing ==="
input double ACCOUNT_RISK = 100.0;  // Risk per trade ($ USD)
input double MAX_LOT_CAP  = 2.75;   // Maximum lot size cap

//=== Inputs: System =================================================
input group "=== System ==="
input int  MAGIC       = 20250603;  // Order identifier (ST2 V2)
input bool VERBOSE_BAR = false;     // Bar-level debug logging


//--- Indicator handles
int g_bbHandle  = INVALID_HANDLE;
int g_atrHandle = INVALID_HANDLE;

//--- Bar tracking
datetime g_lastM5Time = 0;
bool     g_scanDone   = false;

//--- CMO tracking (bar-to-bar, updated every tick after FSM)
double g_prevCMO      = 0.0;
bool   g_prevCMOValid = false;

//--- FSM state
int    g_state     = STATE_IDLE;
int    g_direction = 0;       // +1 = bull setup (lower pierce), -1 = bear setup (upper pierce)
double g_slAnchor  = 0.0;    // most extreme price seen during ARMED window
int    g_barCount  = 0;       // bars elapsed since last extreme in ARMED
bool   g_primedGate = false;  // true once CMO has crossed the arm threshold in ARMED

//--- Trade management
CTrade g_trade;
bool   g_tradeActive    = false;
ulong  g_ticket         = 0;
int    g_tradeDirection = 0;
double g_entryPrice     = 0.0;
double g_slPrice        = 0.0;
double g_tpPrice        = 0.0;
double g_rDist          = 0.0;


//+------------------------------------------------------------------+
//  StateName
//+------------------------------------------------------------------+
string StateName(int s)
{
    switch(s)
    {
        case STATE_IDLE:   return "IDLE";
        case STATE_ARMED:  return "ARMED";
        case STATE_LOCKED: return "LOCKED";
        default:           return "UNKNOWN";
    }
}


//+------------------------------------------------------------------+
//  CalcCMO — Chande Momentum Oscillator at last closed M5 bar
//
//  start_pos = 1: last closed bar; start_pos = 2: bar before that.
//  cmo_length: number of M5 bars used in CMO calculation.
//
//  Logic: for each of the last cmo_length bar-to-bar close changes,
//  sums positive changes (sumUp) and absolute negative changes (sumDown).
//  CMO = 100 × (sumUp − sumDown) / (sumUp + sumDown).
//  Returns 0.0 if total movement is zero or data unavailable.
//
//  Source: CalcCMO() from MR_ME_Module5.mq5 (confirmed baseline).
//+------------------------------------------------------------------+
double CalcCMO(int start_pos, int cmo_length)
{
    int count = cmo_length + 1;   // need one extra close for bar-to-bar diff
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
//  CalcLots — identical to S1 / S2 V1
//+------------------------------------------------------------------+
double CalcLots(double entryPrice, double slPrice)
{
    double slDist     = MathAbs(entryPrice - slPrice);
    double point      = SymbolInfoDouble(_Symbol, SYMBOL_POINT);
    double tickSize   = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);
    double tickValue  = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_VALUE);
    double pointValue = tickValue * (point / tickSize);
    double slPoints   = slDist / point;

    if(slPoints <= 0.0 || pointValue <= 0.0)
    {
        Print("ERROR CalcLots: slPoints=", slPoints,
              "  pointValue=", pointValue);
        return 0.0;
    }

    double rawLots = ACCOUNT_RISK / (slPoints * pointValue);
    double lots    = MathFloor(rawLots * 100.0) / 100.0;
    lots           = MathMin(lots, MAX_LOT_CAP);
    lots           = MathMax(lots, SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN));
    return lots;
}


//+------------------------------------------------------------------+
//  PlaceOrder — entry at bar N+1 open (current ask/bid at call time)
//  SL anchored to ARMED extreme (g_slAnchor) + ATR buffer.
//  TP fixed at TP_R_MULT × rDist from entry. No trailing, no BE.
//  Label updated: CMO_ST2 Long / CMO_ST2 Short.
//+------------------------------------------------------------------+
void PlaceOrder(string ts, double slBuffer)
{
    if(g_tradeActive)
    {
        Print(ts, "  [ORDER BLOCKED] trade already active — skipping");
        return;
    }

    // ATR minimum pip floor
    double pipFloor = ATR_MIN_PIPS * _Point * 10.0;
    slBuffer = MathMax(slBuffer, pipFloor);

    double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
    double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);

    double entryEst = (g_direction == 1) ? ask : bid;

    double sl = (g_direction == 1) ? g_slAnchor - slBuffer
                                   : g_slAnchor + slBuffer;

    double rDist = MathAbs(entryEst - sl);
    if(rDist < _Point)
    {
        Print(ts, "  [ORDER ERROR] rDist too small (",
              DoubleToString(rDist, 5), ") — skipping");
        return;
    }

    double tp   = (g_direction == 1) ? entryEst + TP_R_MULT * rDist
                                     : entryEst - TP_R_MULT * rDist;
    double lots = CalcLots(entryEst, sl);
    if(lots <= 0.0)
    {
        Print(ts, "  [ORDER ERROR] lot size 0 — skipping");
        return;
    }

    bool ok = (g_direction == 1)
              ? g_trade.Buy (lots, _Symbol, ask, sl, tp, "CMO_ST2 Long")
              : g_trade.Sell(lots, _Symbol, bid, sl, tp, "CMO_ST2 Short");

    if(ok)
    {
        g_tradeActive    = true;
        g_tradeDirection = g_direction;
        g_ticket         = g_trade.ResultOrder();
        g_entryPrice     = g_trade.ResultPrice();
        if(g_entryPrice < _Point && PositionSelectByTicket(g_ticket))
            g_entryPrice = PositionGetDouble(POSITION_PRICE_OPEN);
        g_slPrice        = sl;

        // Recalculate TP from confirmed fill (handles slippage)
        g_rDist   = MathAbs(g_entryPrice - g_slPrice);
        g_tpPrice = (g_direction == 1) ? g_entryPrice + TP_R_MULT * g_rDist
                                        : g_entryPrice - TP_R_MULT * g_rDist;

        if(MathAbs(g_tpPrice - tp) > _Point)
            g_trade.PositionModify(g_ticket, g_slPrice, g_tpPrice);

        double slPips = g_rDist / (_Point * 10.0);
        Print(ts, "  [ENTRY ", (g_direction == 1 ? "LONG" : "SHORT"), "]",
              "  fill=",    DoubleToString(g_entryPrice, 5),
              "  SL=",      DoubleToString(g_slPrice, 5),
              "  TP=",      DoubleToString(g_tpPrice, 5),
              "  1R=",      DoubleToString(g_rDist, 5),
              "  SL_pips=", DoubleToString(slPips, 1),
              "  SL_buf=",  DoubleToString(slBuffer / (_Point * 10.0), 2), "pips",
              "  lots=",    DoubleToString(lots, 2),
              "  ticket=",  g_ticket);
    }
    else
    {
        Print(ts, "  [ORDER FAILED]  retcode=", g_trade.ResultRetcode(),
              "  ", g_trade.ResultComment());
    }
}


//+------------------------------------------------------------------+
//  FindExitPrice — identical to S1 / S2 V1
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
//  CheckPositionStatus — exit detection only. No trailing / no BE.
//  Identical to S1 / S2 V1.
//+------------------------------------------------------------------+
void CheckPositionStatus(string ts)
{
    if(!g_tradeActive) return;

    if(!PositionSelectByTicket(g_ticket))
    {
        double exitPrice = FindExitPrice();
        if(exitPrice > 0.0)
        {
            double exitR = (g_rDist > 0.0) ?
                           (exitPrice - g_entryPrice) * g_tradeDirection / g_rDist : 0.0;
            bool isTP    = (g_tradeDirection == 1)
                           ? exitPrice >= g_tpPrice - _Point * 2
                           : exitPrice <= g_tpPrice + _Point * 2;
            string reason = isTP ? "TP EXIT" : "SL EXIT";

            Print(ts, "  [EXIT ", reason, "]",
                  "  @ ",  DoubleToString(exitPrice, 5),
                  "  R=",  DoubleToString(exitR, 2),
                  "  (", (exitR >= 0.0 ? "+" : ""),
                  DoubleToString(exitR * 100.0, 0), "% of 1R)");
        }
        else
        {
            Print(ts, "  [EXIT] Position closed (exit price not found in history)");
        }

        // Reset trade globals — FSM handles LOCKED→IDLE on next bar
        g_tradeActive    = false;
        g_ticket         = 0;
        g_tradeDirection = 0;
        g_entryPrice     = 0.0;
        g_slPrice        = 0.0;
        g_tpPrice        = 0.0;
        g_rDist          = 0.0;
    }
}


//+------------------------------------------------------------------+
//  ProcessFSM — 3-state CMO gate machine
//
//  IDLE:   waiting for H1 BB pierce on M5 bar high/low.
//  ARMED:  tracking extension leg. 2-part CMO gate running.
//  LOCKED: trade active, OR setup expired/cooldown. Awaiting reset.
//
//  Priority in ARMED (top = highest):
//    1. newExtreme    — walk-and-stay: update anchor, reset barCount,
//                       reset primedGate, stay ARMED
//    2. [gate arm]    — side effect only: if CMO crosses arm threshold
//                       and gate not yet armed, set primedGate=true
//    3. cmoEntry      — CMO fire: gate armed AND CMO crosses fire
//                       threshold → ARMED → LOCKED, entry at N+1
//    4. expiry        — ARMED_EXPIRY elapsed → LOCKED (no trade)
//    5. default       — barCount++, stay ARMED
//
//  A bar making a new extreme resets the gate and stays ARMED.
//  The gate arm (step 2) is a flag-only side effect within the same
//  bar evaluation as steps 3–5; gate arm and gate fire cannot both
//  trigger on the same bar (arm requires CMO on one side of zero,
//  fire requires CMO on the other).
//
//  Returns true only when CMO gate fires and a trade should be
//  placed at bar N+1 open.
//+------------------------------------------------------------------+
bool ProcessFSM(string ts,
                double barHigh,     double barLow,
                double barOpen,     double barClose,
                double h1Upper,     double h1Lower,
                double cmo,
                double prevCMO,     bool   prevCMOValid)
{
    bool pierceBull = (h1Lower > 0.0 && barLow  < h1Lower);
    bool pierceBear = (h1Upper > 0.0 && barHigh > h1Upper);

    // CMO cross signals — use CMO_THRESH input (default 10, swept Phase 2)
    double thresh = (double)CMO_THRESH;
    bool sig_cmo_bull = prevCMOValid && (prevCMO <  thresh) && (cmo >=  thresh);
    bool sig_cmo_bear = prevCMOValid && (prevCMO > -thresh) && (cmo <= -thresh);

    bool entryFired = false;

    //-- LOCKED -------------------------------------------------------
    if(g_state == STATE_LOCKED)
    {
        // Both conditions required for reset to IDLE:
        // (1) No active trade (TP/SL hit, or expiry path — no trade placed)
        // (2) M5 bar closed inside H1 BB bands
        bool closeInside = (h1Lower > 0.0 && h1Upper > 0.0) &&
                           (barClose > h1Lower) && (barClose < h1Upper);

        if(closeInside && !g_tradeActive)
        {
            if(VERBOSE_BAR)
                Print(ts, "  [LOCKED→IDLE]  no trade, M5 close inside bands");
            g_state      = STATE_IDLE;
            g_direction  = 0;
            g_slAnchor   = 0.0;
            g_barCount   = 0;
            g_primedGate = false;
        }
        return false;
    }

    //-- IDLE ---------------------------------------------------------
    if(g_state == STATE_IDLE)
    {
        if(pierceBull)
        {
            g_direction  = 1;
            g_slAnchor   = barLow;   // initial anchor = pierce bar low
            g_barCount   = 0;
            g_primedGate = false;
            g_state      = STATE_ARMED;
            if(VERBOSE_BAR)
                Print(ts, "  [IDLE→ARMED BULL]  anchor=",
                      DoubleToString(g_slAnchor, 5),
                      "  H1_lower=", DoubleToString(h1Lower, 5));
        }
        else if(pierceBear)
        {
            g_direction  = -1;
            g_slAnchor   = barHigh;  // initial anchor = pierce bar high
            g_barCount   = 0;
            g_primedGate = false;
            g_state      = STATE_ARMED;
            if(VERBOSE_BAR)
                Print(ts, "  [IDLE→ARMED BEAR]  anchor=",
                      DoubleToString(g_slAnchor, 5),
                      "  H1_upper=", DoubleToString(h1Upper, 5));
        }
        return false;
    }

    //-- ARMED --------------------------------------------------------
    if(g_state == STATE_ARMED)
    {
        bool newExtreme = (g_direction ==  1 && barLow  < g_slAnchor) ||
                          (g_direction == -1 && barHigh > g_slAnchor);

        if(newExtreme)
        {
            // Walk-and-stay: highest priority.
            // New extreme resets anchor, timer, and CMO gate.
            // A bar making a new extreme cannot simultaneously fire the gate.
            double newAnchor = (g_direction == 1) ? barLow : barHigh;
            if(VERBOSE_BAR)
                Print(ts, "  [ARMED: EXTREME]  old=", DoubleToString(g_slAnchor, 5),
                      " -> new=", DoubleToString(newAnchor, 5),
                      "  bar=", g_barCount, "/", ARMED_EXPIRY,
                      "  gate_reset");
            g_slAnchor   = newAnchor;
            g_barCount   = 0;
            g_primedGate = false;
        }
        else
        {
            // Gate arm check — side effect only, sets primedGate flag.
            // Gate can arm and fire on different bars; arm here, fire below.
            if(!g_primedGate)
            {
                if(g_direction ==  1 && cmo < -thresh)
                {
                    g_primedGate = true;
                    if(VERBOSE_BAR)
                        Print(ts, "  [ARMED: GATE ARM BULL]  CMO=", DoubleToString(cmo, 1),
                              " < -", CMO_THRESH,
                              " — waiting for cross above +", CMO_THRESH);
                }
                else if(g_direction == -1 && cmo > thresh)
                {
                    g_primedGate = true;
                    if(VERBOSE_BAR)
                        Print(ts, "  [ARMED: GATE ARM BEAR]  CMO=", DoubleToString(cmo, 1),
                              " > +", CMO_THRESH,
                              " — waiting for cross below -", CMO_THRESH);
                }
            }

            // CMO gate fire check
            bool cmoEntry = g_primedGate &&
                            ((g_direction ==  1 && sig_cmo_bull) ||
                             (g_direction == -1 && sig_cmo_bear));

            if(cmoEntry)
            {
                // CMO cross through threshold: entry fires at N+1 open
                string dirStr = (g_direction == 1) ? "BULL" : "BEAR";
                Print(ts, "  [ARMED→LOCKED]  *** CMO GATE FIRED ", dirStr,
                      " — entry at next bar open ***");
                Print(ts, "    CMO=",    DoubleToString(cmo, 1),
                      "  prevCMO=", DoubleToString(prevCMO, 1),
                      "  THRESH=±", CMO_THRESH,
                      "  anchor=",  DoubleToString(g_slAnchor, 5),
                      "  bar=",     g_barCount, "/", ARMED_EXPIRY);
                g_state    = STATE_LOCKED;
                entryFired = true;
            }
            else if(g_barCount >= ARMED_EXPIRY)
            {
                // Timeout: ARMED_EXPIRY bars elapsed since last extreme, no CMO signal.
                // Move to LOCKED with no trade — await band containment before IDLE.
                if(VERBOSE_BAR)
                    Print(ts, "  [ARMED→LOCKED]  EXPIRED (", ARMED_EXPIRY,
                          " bars, no CMO signal) — cooldown, no entry");
                g_state = STATE_LOCKED;
            }
            else
            {
                // Default: nothing decisive this bar, advance counter.
                g_barCount++;
                if(VERBOSE_BAR)
                    Print(ts, "  [ARMED]  bar=", g_barCount, "/", ARMED_EXPIRY,
                          "  anchor=",  DoubleToString(g_slAnchor, 5),
                          "  dir=",     (g_direction == 1 ? "BULL" : "BEAR"),
                          "  CMO=",     DoubleToString(cmo, 1),
                          "  gate=",    (g_primedGate ? "ARMED" : "WAITING"));
            }
        }
    }

    return entryFired;
}


//+------------------------------------------------------------------+
//  OnInit
//+------------------------------------------------------------------+
int OnInit()
{
    // H1 Bollinger Bands — buffer 0: middle, 1: upper, 2: lower
    g_bbHandle  = iBands(_Symbol, PERIOD_H1, BB_LEN, 0, BB_MULT, PRICE_CLOSE);
    // H1 ATR — for SL buffer calculation
    g_atrHandle = iATR(_Symbol, PERIOD_H1, ATR_LEN);

    if(g_bbHandle  == INVALID_HANDLE ||
       g_atrHandle == INVALID_HANDLE)
    {
        Print("ERROR: Indicator handle creation failed",
              "  BB=",  g_bbHandle,
              "  ATR=", g_atrHandle);
        return(INIT_FAILED);
    }

    g_trade.SetExpertMagicNumber(MAGIC);
    g_trade.SetDeviationInPoints(10);
    g_trade.SetTypeFilling(ORDER_FILLING_RETURN);

    Print("══════════════════════════════════════════════════════════");
    Print("MR+ME — Stage 2 V2 Signal Test (BB + CMO Gate) | ", _Symbol, " M5");
    Print("BB: ", BB_LEN, " / ", DoubleToString(BB_MULT, 2),
          "  ATR: ", ATR_LEN, " x ", DoubleToString(ATR_MULT, 2),
          " (floor: ", DoubleToString(ATR_MIN_PIPS, 1), " pips)",
          "  TP: ", DoubleToString(TP_R_MULT, 2), "R");
    Print("CMO_LEN: ", CMO_LEN, " M5 bars [swept]",
          "  CMO_THRESH: ±", CMO_THRESH, " [fixed Ph1 / swept Ph2]",
          "  ARMED_EXPIRY: ", ARMED_EXPIRY, " M5 bars [swept]");
    Print("Filters: ALL OFF (signal testing mode)");
    Print("OnTester: WR x PF | min 30 trades | no PF gate");
    Print("Optimize criterion: Custom max");
    Print("Proceed threshold: PF >= 1.2 | Hold: 1.1-1.2 | Kill: < 1.1");
    if(MQLInfoInteger(MQL_TESTER))
        Print("MODE: Strategy Tester — FSM starts IDLE on first bar");
    else
        Print("MODE: Live/Demo — FSM starts IDLE on first M5 bar");
    Print("══════════════════════════════════════════════════════════");

    return(INIT_SUCCEEDED);
}


//+------------------------------------------------------------------+
//  OnDeinit
//+------------------------------------------------------------------+
void OnDeinit(const int reason)
{
    if(g_bbHandle  != INVALID_HANDLE) IndicatorRelease(g_bbHandle);
    if(g_atrHandle != INVALID_HANDLE) IndicatorRelease(g_atrHandle);
}


//+------------------------------------------------------------------+
//  OnTick
//+------------------------------------------------------------------+
void OnTick()
{
    //-- M5 bar close detection (identical to S1 / S2 V1) -------------
    datetime currentM5Time = iTime(_Symbol, PERIOD_M5, 0);
    if(currentM5Time == g_lastM5Time) return;

    datetime closedBarTime = g_lastM5Time;
    g_lastM5Time = currentM5Time;
    if(closedBarTime == 0) return;  // first tick — no closed bar yet

    //-- One-time init -------------------------------------------------
    if(!g_scanDone)
    {
        g_scanDone = true;
        // Strategy Tester: FSM starts from IDLE, no warm-up scan needed.
    }

    //-- Fetch H1 BB (last CLOSED H1 bar = position 1) ----------------
    // Buffer 1 = upper band, buffer 2 = lower band
    double bbU[1], bbL[1];
    if(CopyBuffer(g_bbHandle, 1, 1, 1, bbU) < 1 ||
       CopyBuffer(g_bbHandle, 2, 1, 1, bbL) < 1)
    {
        Print("WARN: H1 BB copy failed at ", TimeToString(closedBarTime));
        return;
    }
    double h1Upper = bbU[0];
    double h1Lower = bbL[0];

    //-- Fetch H1 ATR (SL buffer base) --------------------------------
    double atrBuf[1];
    if(CopyBuffer(g_atrHandle, 0, 1, 1, atrBuf) < 1)
    {
        Print("WARN: ATR copy failed at ", TimeToString(closedBarTime));
        return;
    }
    double slBuffer = atrBuf[0] * ATR_MULT;
    // ATR_MIN_PIPS floor applied inside PlaceOrder()

    //-- Fetch closed M5 bar OHLC (position 1 = last closed bar) ------
    double barHigh  = iHigh (_Symbol, PERIOD_M5, 1);
    double barLow   = iLow  (_Symbol, PERIOD_M5, 1);
    double barOpen  = iOpen (_Symbol, PERIOD_M5, 1);
    double barClose = iClose(_Symbol, PERIOD_M5, 1);

    //-- CMO: calculate for the just-closed M5 bar --------------------
    // start_pos=1 targets the last closed bar.
    // g_prevCMO / g_prevCMOValid carry the previous bar's reading.
    // Updated AFTER ProcessFSM so the FSM sees the correct prev/curr pair.
    double cmo = CalcCMO(1, CMO_LEN);

    string ts = TimeToString(closedBarTime, TIME_DATE | TIME_MINUTES);

    //-- Trade management: exit detection (before FSM) -----------------
    // Clears g_tradeActive before LOCKED state checks it,
    // allowing LOCKED→IDLE to fire on the same bar a trade closes.
    CheckPositionStatus(ts);

    //-- FSM -----------------------------------------------------------
    bool entryFired = ProcessFSM(ts,
                                  barHigh,       barLow,
                                  barOpen,       barClose,
                                  h1Upper,       h1Lower,
                                  cmo,
                                  g_prevCMO,     g_prevCMOValid);

    //-- Update CMO history for next bar (AFTER FSM call) -------------
    g_prevCMO      = cmo;
    g_prevCMOValid = true;

    //-- Place order at bar N+1 open if entry fired --------------------
    if(entryFired && !g_tradeActive)
        PlaceOrder(ts, slBuffer);
}


//+------------------------------------------------------------------+
//  OnTester — custom optimisation criterion
//
//  Returns WR × PF when total trades >= 30, else 0.
//  No PF floor — full distribution visible for manual inspection.
//
//  S2 V2 thresholds (apply manually post-sweep):
//    PF >= 1.2  → proceed to Stage 3 (next signal layer)
//    PF 1.1–1.2 → soft hold — review cluster stability and p-value
//    PF < 1.1   → CMO not contributing; reassess signal or thesis
//
//  References:
//    S1 baseline (BB pierce only): PF = 0.976 | Trades = 1,161
//    S2 V1 peak (VD absorption):   PF = 0.9096 | Trades = 289
//    Full baseline with CMO:        PF > 1.50 (target floor to beat)
//
//  Note: with CMO gate, trade count will be lower than S1 (two
//  timing constraints: ARMED_EXPIRY and CMO cross). If best cluster
//  falls below 50 trades, treat PF and WR as directional signals
//  only — statistical power is limited at low N.
//+------------------------------------------------------------------+
double OnTester()
{
    double totalTrades  = TesterStatistics(STAT_TRADES);
    double profitTrades = TesterStatistics(STAT_PROFIT_TRADES);
    double pf           = TesterStatistics(STAT_PROFIT_FACTOR);

    if(totalTrades < 30.0) return 0.0;  // statistical floor

    double wr = profitTrades / totalTrades;
    return wr * pf;
}