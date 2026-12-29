//+------------------------------------------------------------------+
//|  MR_ME_CMO_ST3.mq5                                               |
//|  Stage 2 Signal Test — BB Pierce + CMO Gate (H12/M30)            |
//|  MR+ME Strategy                                                  |
//|                                                                  |
//|  BUILDS ON: MR_ME_BB_ST2.mq5 (Stage 1 — BB only, H12/M30)      |
//|                                                                  |
//|  ARCHITECTURE UNCHANGED FROM STAGE 1 (H12/M30):                 |
//|    BB and ATR indicator handles: PERIOD_H12                      |
//|    Bar detection + OHLC reads: PERIOD_M30                        |
//|    Pierce: M30 bar wick vs H12 BB (position 1 = last closed H12) |
//|    LOCKED→IDLE: M30 barClose back inside H12 BB bands            |
//|                                                                  |
//|  CHANGES FROM STAGE 1 (H12/M30 BB-only baseline):               |
//|    Entry trigger:  first reversal bar → CMO gate fire            |
//|    ATR_MIN_PIPS:   6.0 → 3.0  (CMO gate confirms directional     |
//|                   intent before entry; price has already begun   |
//|                   reversing so the noise-buffer rationale for    |
//|                   the 6.0 floor no longer applies — 3.0 is a    |
//|                   true safety net only, not operative)           |
//|    ARMED_EXPIRY:   fixed 48 bars → SWEPT {5–30 step 1}          |
//|    CMO_LEN, CMO_THRESH: added (see sweep below)                  |
//|    BB defaults:    14/1.50 (locked from H12/M30 Stage 1)         |
//|    MAGIC:          → 20260929                                    |
//|                                                                  |
//|  CMO GATE — OPTION C:                                            |
//|    Gate ARM is evaluated ONLY at the pierce bar (IDLE→ARMED)     |
//|    and at each new-extreme bar (walk-and-stay). It cannot arm    |
//|    on a regular (non-extreme) ARMED bar. This enforces that      |
//|    extreme price and confirming momentum must co-exist at the    |
//|    same moment the setup is recognised.                          |
//|                                                                  |
//|    Bull setup (lower H12 BB pierce):                             |
//|      ARM:  at pierce/extreme bar, cmo < -CMO_THRESH              |
//|            → primedGate = true                                   |
//|      FIRE: on any subsequent non-extreme ARMED bar,              |
//|            primedGate == true                                    |
//|            AND prevCMO < +CMO_THRESH AND cmo >= +CMO_THRESH      |
//|            → transition to LOCKED, entry at N+1 M30 bar open    |
//|                                                                  |
//|    Bear setup (upper H12 BB pierce):                             |
//|      ARM:  at pierce/extreme bar, cmo > +CMO_THRESH              |
//|            → primedGate = true                                   |
//|      FIRE: on any subsequent non-extreme ARMED bar,              |
//|            primedGate == true                                    |
//|            AND prevCMO > -CMO_THRESH AND cmo <= -CMO_THRESH      |
//|            → transition to LOCKED, entry at N+1 M30 bar open    |
//|                                                                  |
//|    CMO formula: 100 × (sumUp − sumDown) / (sumUp + sumDown)     |
//|    Calculated from CMO_LEN M30 bar close-to-close changes.       |
//|                                                                  |
//|  FSM (3-state, Option C gate):                                   |
//|    IDLE  → ARMED:            M30 bar wick vs H12 BB (pos 1)      |
//|                              primedGate evaluated at pierce bar  |
//|    ARMED → ARMED (extreme):  update slAnchor, reset barCount,    |
//|                              re-evaluate primedGate from CMO     |
//|    ARMED → LOCKED (entry):   primedGate=true AND CMO fires       |
//|                              entry at N+1 M30 bar open           |
//|    ARMED → LOCKED (expired): ARMED_EXPIRY M30 bars, no signal    |
//|                              cooldown, no trade                   |
//|    LOCKED → IDLE:            !tradeActive AND M30 barClose       |
//|                              inside H12 BB bands                 |
//|                                                                  |
//|  PRIORITY in ARMED (per M30 bar, highest first):                 |
//|    1. newExtreme — update slAnchor, reset barCount,              |
//|                    re-eval primedGate; stop here for this bar    |
//|    2. CMO fire   — primedGate AND CMO crosses fire threshold     |
//|                    → LOCKED, entry at N+1                        |
//|    3. Expiry     — barCount >= ARMED_EXPIRY → LOCKED (no trade)  |
//|    4. Default    — barCount++, stay ARMED                        |
//|    NOTE: gate ARM only occurs at pierce/extreme (steps 1 / IDLE  |
//|    transition). It never sets primedGate on a regular ARMED bar. |
//|                                                                  |
//|  SWEPT Phase 1:  CMO_LEN {3,5,7,10,14} M30 bars                 |
//|                  ARMED_EXPIRY {5–30, step 1} M30 bars            |
//|                  4 TP runs: 1.1 / 1.4 / 1.7 / 2.0              |
//|                  CMO_THRESH fixed at 10                          |
//|                  Combos per run: 5 × 26 = 130                   |
//|  SWEPT Phase 2:  CMO_THRESH {5, 10, 15, 20, 25}                 |
//|  SWEPT Phase 3:  TP {1.1, 1.4, 1.7, 2.0} (one run each)        |
//|  SWEPT Phase 4:  Robustness — full IS + sub-period review        |
//|                  (no new sweeping; pass/hold/kill decision only) |
//|                                                                  |
//|  LOCKED FROM STAGE 1 (do not re-sweep):                         |
//|    BB_LEN=14, BB_MULT=1.50, ATR_LEN=14, ATR_MULT=0.15           |
//|                                                                  |
//|  OnTester: WR × PF when trades ≥ 50, else 0.                   |
//|            Set criterion to "Custom max".                        |
//|                                                                  |
//|  IS PERIOD:  01 Jan 2015 – 31 Dec 2024                         |
//|  OOS PERIOD: 01 Jan 2025 – present (DO NOT TOUCH until S3 done)|
//+------------------------------------------------------------------+
#property copyright "MR+ME Signal Test Stage 2 (CMO Gate) v3 — H12/M30"
#property version   "3.00"

#include <Trade\Trade.mqh>

//--- State constants
#define STATE_IDLE    0
#define STATE_ARMED   1
#define STATE_LOCKED  3


//=== Inputs: Bollinger Bands (LOCKED from Stage 1) ==================
input group "=== Bollinger Bands [LOCKED — H12/M30 Stage 1] ==="
input int    BB_LEN  = 14;    // BB Length (H12 bars)        [locked: 14]
input double BB_MULT = 1.50;  // BB Multiplier (sigma)       [locked: 1.50]


//=== Inputs: CMO Gate + State Machine (SWEPT Phase 1) ===============
input group "=== CMO Gate & State Machine [SWEPT Phase 1] ==="
input int    CMO_LEN      = 5;   // CMO lookback (M30 bars)   [sweep: {3,5,7,10,14}]
input int    CMO_THRESH   = 10;  // CMO gate threshold (+/-)  [fixed Ph1: 10 | swept Ph2: {5,10,15,20,25}]
input int    ARMED_EXPIRY = 15;  // ARMED timeout (M30 bars)  [sweep: 5–30 step 1]
                                  // barCount resets on every new extreme — expiry only
                                  // accumulates during flat directionless price action.


//=== Inputs: Exit Engine (ONE VALUE PER RUN) ========================
input group "=== Exit Engine [set per run — do not sweep here] ==="
input double TP_R_MULT = 1.7;  // Take profit (× R)  [runs: 1.1 / 1.4 / 1.7 / 2.0]


//=== Inputs: SL Buffer (FIXED at Stage 2) ===========================
input group "=== SL Buffer [FIXED — do not sweep] ==="
input int    ATR_LEN      = 14;   // H12 ATR period (Wilder standard)
input double ATR_MULT     = 0.15; // H12 ATR multiplier for SL buffer
                                   // H12 ATR on AUDUSD ≈ 25–45 pips → buffer ≈ 3.75–6.75 pips
input double ATR_MIN_PIPS = 3.0;  // Minimum SL buffer floor (pips)
                                   // Reduced from Stage 1 value of 6.0: CMO gate confirms
                                   // directional intent before entry fires — price has already
                                   // begun moving in the reversal direction, so the original
                                   // noise-buffer rationale no longer applies. 3.0 pips is a
                                   // true safety net only (H12 ATR × 0.15 almost always exceeds
                                   // 3.0 pips on AUDUSD; floor is rarely operative).


//=== Inputs: Risk & Sizing ==========================================
input group "=== Risk & Sizing ==="
input double ACCOUNT_RISK = 100.0;  // Risk per trade ($ USD)
input double MAX_LOT_CAP  = 2.75;   // Maximum lot size cap


//=== Inputs: System =================================================
input group "=== System ==="
input int  MAGIC       = 20260929;  // Order identifier (CMO ST2 H12/M30)
input bool VERBOSE_BAR = false;     // Bar-level debug logging


//--- Indicator handles
int g_bbHandle  = INVALID_HANDLE;
int g_atrHandle = INVALID_HANDLE;

//--- Bar tracking (M30)
datetime g_lastM30Time = 0;
bool     g_scanDone    = false;

//--- CMO history (bar-to-bar tracking; updated AFTER FSM call each bar)
double g_prevCMO      = 0.0;
bool   g_prevCMOValid = false;

//--- FSM state
int    g_state      = STATE_IDLE;
int    g_direction  = 0;       // +1 = bull setup (lower pierce), -1 = bear setup (upper pierce)
double g_slAnchor   = 0.0;     // most extreme M30 wick seen during ARMED window
int    g_barCount   = 0;       // M30 bars elapsed since last new extreme in ARMED window
bool   g_primedGate = false;   // true when ARM condition was met at pierce/extreme bar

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
//  CalcCMO — Chande Momentum Oscillator on M30 closes
//
//  start_pos = 1: last closed M30 bar.
//  cmo_length:    number of M30 bars used in calculation.
//
//  Requires cmo_length + 1 closes (one extra for bar-to-bar diff).
//  Sums positive close-to-close changes (sumUp) and absolute negative
//  close-to-close changes (sumDown) over cmo_length bars.
//  CMO = 100 × (sumUp − sumDown) / (sumUp + sumDown).
//  Returns 0.0 if total movement is zero or data unavailable.
//
//  NOTE: CMO is computed entirely on PERIOD_M30 — this does not
//  change between D1/M30 and H12/M30 architectures.
//+------------------------------------------------------------------+
double CalcCMO(int start_pos, int cmo_length)
{
    int    count = cmo_length + 1;   // one extra close for first diff
    double closes[];
    ArraySetAsSeries(closes, true);
    if(CopyClose(_Symbol, PERIOD_M30, start_pos, count, closes) < count)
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
//  CalcLots — dollar-risk sizing. Unchanged from Stage 1.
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
//  PlaceOrder
//  Entry at bar N+1 open (current ask/bid at time of call).
//  SL anchored to most extreme M30 wick in ARMED window + H12 ATR buffer.
//  TP fixed at TP_R_MULT × rDist. Recalculated from confirmed fill.
//+------------------------------------------------------------------+
void PlaceOrder(string ts, double slBuffer)
{
    if(g_tradeActive)
    {
        Print(ts, "  [ORDER BLOCKED] trade already active — skipping");
        return;
    }

    // Apply H12 ATR minimum pip floor
    double pipFloor = ATR_MIN_PIPS * _Point * 10.0;
    slBuffer = MathMax(slBuffer, pipFloor);

    double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
    double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);

    // Entry estimate: ask for long, bid for short (bar N+1 open proxy)
    double entryEst = (g_direction == 1) ? ask : bid;

    // SL: anchor is most extreme M30 wick in ARMED window, buffer applied outward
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
              ? g_trade.Buy (lots, _Symbol, ask, sl, tp, "CMO_ST3 Long")
              : g_trade.Sell(lots, _Symbol, bid, sl, tp, "CMO_ST3 Short");

    if(ok)
    {
        g_tradeActive    = true;
        g_tradeDirection = g_direction;
        g_ticket         = g_trade.ResultOrder();
        g_entryPrice     = g_trade.ResultPrice();
        if(g_entryPrice < _Point && PositionSelectByTicket(g_ticket))
            g_entryPrice = PositionGetDouble(POSITION_PRICE_OPEN);
        g_slPrice        = sl;

        // Recalculate TP from confirmed fill price (handles slippage)
        g_rDist   = MathAbs(g_entryPrice - g_slPrice);
        g_tpPrice = (g_direction == 1) ? g_entryPrice + TP_R_MULT * g_rDist
                                        : g_entryPrice - TP_R_MULT * g_rDist;

        // Adjust TP on broker if fill differed from estimate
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
//  FindExitPrice — unchanged from Stage 1 (TF-agnostic).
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
//  Unchanged from Stage 1.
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

        // Reset trade globals — FSM handles LOCKED→IDLE on next bar check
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
//  ProcessFSM — 3-state BB + CMO gate machine (Option C)
//
//  Pierce: M30 bar wick (LOW/HIGH) vs H12 BB (position 1).
//  slAnchor: most extreme M30 wick seen in ARMED window.
//  Priority: newExtreme has highest priority — a bar making a new
//            extreme cannot simultaneously fire the CMO gate.
//  barCount: resets on every new extreme; expiry only accumulates
//            during flat directionless price with no new extremes.
//
//  CMO gate (Option C):
//    primedGate is set/re-evaluated ONLY at pierce bars (IDLE→ARMED)
//    and at new-extreme bars (walk-and-stay). It is never set on a
//    regular (non-extreme) ARMED bar — that is the Option C rule.
//    A cross can still occur many bars after arming; the gate stays
//    armed as long as no new extreme resets it.
//
//  Parameters h12Upper / h12Lower are from last CLOSED H12 bar
//  (CopyBuffer position 1). Valid for the current 12-hour period.
//
//  cmo is the CMO value for the just-closed M30 bar (CalcCMO pos 1).
//  prevCMO / prevCMOValid carry the previous bar's reading.
//
//  Returns true only when the CMO gate fires and a trade should be
//  placed at bar N+1 open.
//+------------------------------------------------------------------+
bool ProcessFSM(string ts,
                double barHigh,     double barLow,
                double barOpen,     double barClose,
                double h12Upper,    double h12Lower,
                double cmo,
                double prevCMO,     bool   prevCMOValid)
{
    // Pierce: M30 bar wick crosses H12 band
    bool pierceBull = (h12Lower > 0.0 && barLow  < h12Lower);
    bool pierceBear = (h12Upper > 0.0 && barHigh > h12Upper);

    // CMO cross signals — symmetric around CMO_THRESH
    double thresh = (double)CMO_THRESH;
    // Bull fire: CMO crossed from below +thresh to at/above +thresh
    bool sig_cmo_bull = prevCMOValid && (prevCMO <  thresh) && (cmo >=  thresh);
    // Bear fire: CMO crossed from above -thresh to at/below -thresh
    bool sig_cmo_bear = prevCMOValid && (prevCMO > -thresh) && (cmo <= -thresh);

    bool entryFired = false;

    //-- LOCKED -------------------------------------------------------
    if(g_state == STATE_LOCKED)
    {
        // Reset when: (1) no active trade AND (2) M30 close inside H12 bands
        bool closeInside = (h12Lower > 0.0 && h12Upper > 0.0) &&
                           (barClose > h12Lower) && (barClose < h12Upper);

        if(closeInside && !g_tradeActive)
        {
            if(VERBOSE_BAR)
                Print(ts, "  [LOCKED→IDLE]  no trade, M30 close inside H12 bands");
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
            g_direction = 1;
            g_slAnchor  = barLow;    // anchor = pierce bar M30 low (wick)
            g_barCount  = 0;
            // Option C: evaluate gate ARM at the pierce bar immediately
            g_primedGate = (cmo < -thresh);
            g_state     = STATE_ARMED;
            if(VERBOSE_BAR)
                Print(ts, "  [IDLE→ARMED BULL]  SL_anchor=",
                      DoubleToString(g_slAnchor, 5),
                      "  H12_lower=", DoubleToString(h12Lower, 5),
                      "  CMO=",       DoubleToString(cmo, 1),
                      "  gate_primed=", (g_primedGate ? "YES" : "NO"));
        }
        else if(pierceBear)
        {
            g_direction = -1;
            g_slAnchor  = barHigh;   // anchor = pierce bar M30 high (wick)
            g_barCount  = 0;
            // Option C: evaluate gate ARM at the pierce bar immediately
            g_primedGate = (cmo > thresh);
            g_state     = STATE_ARMED;
            if(VERBOSE_BAR)
                Print(ts, "  [IDLE→ARMED BEAR]  SL_anchor=",
                      DoubleToString(g_slAnchor, 5),
                      "  H12_upper=", DoubleToString(h12Upper, 5),
                      "  CMO=",       DoubleToString(cmo, 1),
                      "  gate_primed=", (g_primedGate ? "YES" : "NO"));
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
            // New extreme: walk-and-stay — highest priority in ARMED.
            // Update anchor, reset barCount, re-evaluate gate ARM.
            // A bar making a new extreme cannot simultaneously fire the gate.
            double newAnchor = (g_direction == 1) ? barLow : barHigh;
            if(VERBOSE_BAR)
                Print(ts, "  [ARMED: EXTREME]  old=", DoubleToString(g_slAnchor, 5),
                      " → new=", DoubleToString(newAnchor, 5),
                      "  bar=", g_barCount, "/", ARMED_EXPIRY);
            g_slAnchor = newAnchor;
            g_barCount = 0;
            // Option C: re-evaluate gate at the new extreme bar (reset first, then arm if qualifies)
            g_primedGate = (g_direction == 1) ? (cmo < -thresh) : (cmo > thresh);
            if(VERBOSE_BAR)
                Print(ts, "  [ARMED: EXTREME GATE EVAL]  CMO=", DoubleToString(cmo, 1),
                      "  thresh=±", CMO_THRESH,
                      "  gate_primed=", (g_primedGate ? "YES" : "NO"));
        }
        else
        {
            // Non-extreme ARMED bar.
            // Option C: gate ARM does not run here — primedGate is fixed from
            // pierce/extreme bars only. Only gate FIRE and expiry are checked.

            // CMO gate fire — requires prior ARM and CMO cross in reversal direction
            bool cmoEntry = g_primedGate &&
                            ((g_direction ==  1 && sig_cmo_bull) ||
                             (g_direction == -1 && sig_cmo_bear));

            if(cmoEntry)
            {
                string dirStr = (g_direction == 1) ? "BULL" : "BEAR";
                Print(ts, "  [ARMED→LOCKED]  *** CMO GATE FIRED ", dirStr,
                      " — entry at next M30 bar open ***");
                Print(ts, "    CMO=",     DoubleToString(cmo, 1),
                      "  prevCMO=",  DoubleToString(prevCMO, 1),
                      "  THRESH=±",  CMO_THRESH,
                      "  anchor=",   DoubleToString(g_slAnchor, 5),
                      "  bar=",      g_barCount, "/", ARMED_EXPIRY);
                g_state    = STATE_LOCKED;
                entryFired = true;
            }
            else if(g_barCount >= ARMED_EXPIRY)
            {
                // Timeout: ARMED_EXPIRY M30 bars elapsed since last extreme, no CMO gate fire.
                // Move to LOCKED with no trade — await H12 band containment before IDLE reset.
                if(VERBOSE_BAR)
                    Print(ts, "  [ARMED→LOCKED]  EXPIRED (", ARMED_EXPIRY,
                          " M30 bars, no CMO gate fire) — cooldown, no entry");
                g_state = STATE_LOCKED;
            }
            else
            {
                // Default: nothing decisive this bar.
                g_barCount++;
                if(VERBOSE_BAR)
                    Print(ts, "  [ARMED]  bar=", g_barCount, "/", ARMED_EXPIRY,
                          "  anchor=",      DoubleToString(g_slAnchor, 5),
                          "  dir=",         (g_direction == 1 ? "BULL" : "BEAR"),
                          "  CMO=",         DoubleToString(cmo, 1),
                          "  gate=",        (g_primedGate ? "ARMED" : "WAITING"),
                          "  fire_bull=",   (sig_cmo_bull ? "Y" : "n"),
                          "  fire_bear=",   (sig_cmo_bear ? "Y" : "n"));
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
    // H12 Bollinger Bands — buffer 0: middle, 1: upper, 2: lower
    g_bbHandle  = iBands(_Symbol, PERIOD_H12, BB_LEN, 0, BB_MULT, PRICE_CLOSE);
    // H12 ATR — for SL buffer proportionate to H12 volatility
    g_atrHandle = iATR(_Symbol, PERIOD_H12, ATR_LEN);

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
    Print("MR+ME — Stage 2 Signal Test v3 (BB + CMO Gate) | ", _Symbol, " M30");
    Print("Anchor TF: H12  |  Pierce: M30 bar wick vs H12 BB (position 1)");
    Print("BB: ", BB_LEN, " / ", DoubleToString(BB_MULT, 2),
          "  [LOCKED S1 H12/M30]");
    Print("H12 ATR: ", ATR_LEN, " × ", DoubleToString(ATR_MULT, 2),
          " (floor: ", DoubleToString(ATR_MIN_PIPS, 1), " pips",
          " — reduced from 6.0 to 3.0 per CMO gate confirmation logic)");
    Print("CMO_LEN: ", CMO_LEN, " M30 bars [swept]",
          "  CMO_THRESH: ±", CMO_THRESH, " [fixed Ph1 / swept Ph2]",
          "  ARMED_EXPIRY: ", ARMED_EXPIRY, " M30 bars [swept]");
    Print("TP: ", DoubleToString(TP_R_MULT, 2), "R  [runs: 1.1 / 1.4 / 1.7 / 2.0]");
    Print("CMO gate: Option C — arm at pierce/extreme only, fire on cross");
    Print("Filters: ALL OFF (signal testing mode)");
    Print("OnTester: WR × PF | min 50 trades | no PF floor");
    Print("Optimize criterion: Custom max");
    Print("Proceed: PF ≥ 1.20 | Hold: 1.10–1.20 | Kill: < 1.10");
    Print("IS period: 01 Jan 2015 – 31 Dec 2024");
    if(MQLInfoInteger(MQL_TESTER))
        Print("MODE: Strategy Tester — FSM starts IDLE on first M30 bar");
    else
        Print("MODE: Live/Demo — FSM starts IDLE on first M30 bar (no historical scan)");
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
    //-- M30 bar close detection --------------------------------------
    datetime currentM30Time = iTime(_Symbol, PERIOD_M30, 0);
    if(currentM30Time == g_lastM30Time) return;

    datetime closedBarTime = g_lastM30Time;
    g_lastM30Time = currentM30Time;
    if(closedBarTime == 0) return;  // first tick — no closed bar yet

    //-- One-time init flag -------------------------------------------
    if(!g_scanDone)
    {
        g_scanDone = true;
        // Strategy Tester: FSM starts from IDLE — no historical scan needed.
        // This EA is intended for tester use only (IS: 2015.01.01–2024.12.31).
    }

    //-- Fetch H12 BB from last CLOSED H12 bar (position 1) ----------
    // Buffer 1 = upper band, buffer 2 = lower band (MT5 iBands standard)
    // Position 1 = last confirmed H12 bar — valid for the current 12-hour period.
    double bbU[1], bbL[1];
    if(CopyBuffer(g_bbHandle, 1, 1, 1, bbU) < 1 ||
       CopyBuffer(g_bbHandle, 2, 1, 1, bbL) < 1)
    {
        Print("WARN: H12 BB copy failed at ", TimeToString(closedBarTime));
        return;
    }
    double h12Upper = bbU[0];
    double h12Lower = bbL[0];

    //-- Fetch H12 ATR from last CLOSED H12 bar (position 1) ---------
    double atrBuf[1];
    if(CopyBuffer(g_atrHandle, 0, 1, 1, atrBuf) < 1)
    {
        Print("WARN: H12 ATR copy failed at ", TimeToString(closedBarTime));
        return;
    }
    double slBuffer = atrBuf[0] * ATR_MULT;
    // ATR_MIN_PIPS floor applied inside PlaceOrder()

    //-- Fetch closed M30 bar OHLC (position 1 = last closed M30 bar)
    double barHigh  = iHigh (_Symbol, PERIOD_M30, 1);
    double barLow   = iLow  (_Symbol, PERIOD_M30, 1);
    double barOpen  = iOpen (_Symbol, PERIOD_M30, 1);
    double barClose = iClose(_Symbol, PERIOD_M30, 1);

    //-- CMO: calculated for the just-closed M30 bar (start_pos = 1) -
    // g_prevCMO / g_prevCMOValid carry the previous bar's reading for
    // cross detection. These are updated AFTER the FSM call below so
    // the FSM receives the correct prev/curr pair.
    double cmo = CalcCMO(1, CMO_LEN);

    string ts = TimeToString(closedBarTime, TIME_DATE | TIME_MINUTES);

    //-- Trade management: exit detection (called before FSM) ---------
    // Clearing g_tradeActive here lets LOCKED→IDLE fire on the same
    // bar a trade closes if price is also inside H12 bands.
    CheckPositionStatus(ts);

    //-- FSM ----------------------------------------------------------
    bool entryFired = ProcessFSM(ts,
                                  barHigh,    barLow,
                                  barOpen,    barClose,
                                  h12Upper,   h12Lower,
                                  cmo,
                                  g_prevCMO,  g_prevCMOValid);

    //-- Update CMO history for next bar (MUST be after FSM call) -----
    g_prevCMO      = cmo;
    g_prevCMOValid = true;

    //-- Place order at bar N+1 open if CMO gate fired ----------------
    if(entryFired && !g_tradeActive)
        PlaceOrder(ts, slBuffer);
}


//+------------------------------------------------------------------+
//  OnTester — custom optimisation criterion
//
//  Returns WR × PF when total trades ≥ 50, else 0.
//  The 50-trade floor ensures under-sampled parameter sets (tight
//  CMO_LEN, high threshold, short expiry) are discarded rather than
//  surfacing a falsely high WR × PF on a handful of lucky trades.
//  H12/M30 Stage 1 baseline produced 1,777 trades over the IS period
//  (~177/year, ~15/month). CMO gate filtering will reduce this;
//  parameter sets that fall below 50 over 10 years are too restrictive.
//
//  NO PF floor — full distribution visible for manual inspection.
//  Set criterion to "Custom max". Inspect the full heatmap surface;
//  do not rely on the optimiser to filter bad results.
//
//  Pass/Kill (applied manually after each TP run — Phase 1 output):
//    PF ≥ 1.20  across stable CMO_LEN × EXPIRY cluster → proceed
//    PF 1.10–1.20                                       → soft hold
//    PF < 1.10  across all combinations                 → kill
//
//  H12/M30 Stage 1 baseline reference (BB_LEN=14, BB_MULT=1.50):
//    TP=1.7R: PF=0.956 | Trades=1,777
//    (remaining TP values not individually recorded — above is the
//    locked reference point from Stage 1)
//+------------------------------------------------------------------+
double OnTester()
{
    double totalTrades  = TesterStatistics(STAT_TRADES);
    double profitTrades = TesterStatistics(STAT_PROFIT_TRADES);
    double pf           = TesterStatistics(STAT_PROFIT_FACTOR);

    if(totalTrades < 50.0) return 0.0;  // discard under-sampled parameter sets

    double wr = profitTrades / totalTrades;
    return wr * pf;
}