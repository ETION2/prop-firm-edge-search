//+------------------------------------------------------------------+
//|  MR_ME_ATR_ST4.mq5                                               |
//|  Stage 2 v3 Signal Test — BB Pierce + ATR Contraction (H12/M30)  |
//|  MR+ME Strategy                                                  |
//|                                                                  |
//|  BUILDS ON: MR_ME_BB_ST2.mq5  (Stage 1 — BB only, H12/M30)     |
//|             MR_ME_CMO_ST3.mq5 (Stage 2 v1 — CMO Gate, killed)   |
//|             MR_ME_STALL_ST3.mq5 (Stage 2 v2 — Stall Gate, killed)|
//|                                                                  |
//|  ARCHITECTURE UNCHANGED FROM STAGE 1 (H12/M30):                 |
//|    BB + H12 ATR handles:    PERIOD_H12                           |
//|    Signal ATR handle:       PERIOD_M30                           |
//|    Bar detection + OHLC:    PERIOD_M30                           |
//|    Pierce: M30 bar wick vs H12 BB (position 1 = last closed H12) |
//|    LOCKED→IDLE: !tradeActive AND M30 barClose inside H12 bands   |
//|                                                                  |
//|  CHANGES FROM STAGE 2 v2 (Stall Gate):                          |
//|    Entry trigger: N_BARS stall count →                           |
//|                   ATR contraction dual condition                  |
//|    New global:    g_atrRef — M30 ATR at IDLE→ARMED (pierce bar)  |
//|                  Pinned at pierce; NEVER updated on new extremes. |
//|    g_barCount:    Role reduced to ARMED_EXPIRY clock only.       |
//|                  Was also stall counter in v2; now expiry only.  |
//|    ARMED_EXPIRY:  Structurally unreachable in v2 (fixed 48).    |
//|                  Genuinely functional in v3 — swept Phase 1.     |
//|    Removed:       N_BARS input; stall gate logic.                |
//|    Added:         SIG_ATR_LEN, ATR_PCTILE inputs.               |
//|    New handle:    g_hSigATR — iATR(_Symbol, PERIOD_M30,          |
//|                  SIG_ATR_LEN). Entirely separate from            |
//|                  g_atrHandle (H12, SL buffer). Do not conflate.  |
//|    ATR_MIN_PIPS:  4.5 (carried from Stage 2 v2)                  |
//|    MAGIC:         → 20261001                                     |
//|                                                                  |
//|  ATR NAMING — TWO SEPARATE INSTRUMENTS:                          |
//|    g_atrHandle (H12): iATR(H12, ATR_LEN=14)  — SL buffer only   |
//|    g_hSigATR   (M30): iATR(M30, SIG_ATR_LEN) — signal only      |
//|    Different timeframes, different roles, different handles.      |
//|                                                                  |
//|  ATR CONTRACTION GATE:                                           |
//|    g_atrRef is captured once at IDLE→ARMED (the pierce bar).     |
//|    It represents the energy level of the M30 pierce impulse.     |
//|    While ARMED, on each closed non-extreme M30 bar:              |
//|      entry fires when: g_atrRef > 0.0                            |
//|                    AND currentSigATR <= ATR_PCTILE × g_atrRef    |
//|    This is a regime-normalised contraction check — the threshold  |
//|    scales proportionally to the volatility at the time of the    |
//|    pierce, not a fixed absolute level.                            |
//|                                                                  |
//|    Bull setup (lower H12 BB pierce):                             |
//|      Extreme: barLow < g_slAnchor                                |
//|               → extend anchor, reset barCount; g_atrRef unchanged|
//|      Entry:   NOT extreme                                         |
//|               AND g_atrRef > 0.0                                  |
//|               AND currentSigATR <= ATR_PCTILE × g_atrRef         |
//|               → LOCKED, entry at N+1 M30 bar open               |
//|      Timeout: barCount >= ARMED_EXPIRY → LOCKED (no trade)       |
//|               cooldown; await close inside H12 bands → IDLE      |
//|      Default: barCount++, stay ARMED                             |
//|                                                                  |
//|    Bear setup (upper H12 BB pierce):                             |
//|      Extreme: barHigh > g_slAnchor                               |
//|               → extend anchor, reset barCount; g_atrRef unchanged|
//|      Entry:   NOT extreme                                         |
//|               AND g_atrRef > 0.0                                  |
//|               AND currentSigATR <= ATR_PCTILE × g_atrRef         |
//|               → LOCKED, entry at N+1 M30 bar open               |
//|      Timeout: barCount >= ARMED_EXPIRY → LOCKED (no trade)       |
//|               cooldown; await close inside H12 bands → IDLE      |
//|      Default: barCount++, stay ARMED                             |
//|                                                                  |
//|  FSM (3-state):                                                  |
//|    IDLE  → ARMED:            M30 wick vs H12 BB (pos 1)         |
//|                              capture g_atrRef = M30 ATR (pos 1)  |
//|    ARMED → ARMED (extreme):  update slAnchor, reset barCount     |
//|                              g_atrRef NOT updated                 |
//|    ARMED → LOCKED (entry):   NOT extreme AND ATR contracted       |
//|                              entry at N+1 M30 bar open           |
//|    ARMED → LOCKED (expired): ARMED_EXPIRY bars, no gate fire     |
//|                              cooldown, no trade                   |
//|    LOCKED → IDLE:            !tradeActive AND M30 barClose       |
//|                              inside H12 BB bands                  |
//|                              clears g_atrRef                      |
//|                                                                  |
//|  PRIORITY in ARMED (per M30 bar, highest first):                 |
//|    1. newExtreme — update slAnchor, reset barCount; stop          |
//|    2. ATR entry  — !extreme AND g_atrRef > 0.0 AND               |
//|                    currentSigATR <= ATR_PCTILE × g_atrRef         |
//|                    → LOCKED, entry at N+1                         |
//|    3. Expiry     — barCount >= ARMED_EXPIRY → LOCKED (no trade)  |
//|    4. Default    — barCount++, stay ARMED                         |
//|                                                                  |
//|  SWEPT Phase 1:  SIG_ATR_LEN  start=3 step=2 stop=13            |
//|                    → {3,5,7,9,11,13} (6 values)                  |
//|                  ARMED_EXPIRY start=12 step=12 stop=72           |
//|                    → {12,24,36,48,60,72} (6 values)              |
//|                  4 TP runs: 1.1 / 1.4 / 1.7 / 2.0               |
//|                  ATR_PCTILE fixed at 0.70                         |
//|                  Combos per run: 6 × 6 = 36                       |
//|  SWEPT Phase 2:  ATR_PCTILE {0.50, 0.60, 0.70, 0.80, 0.90}      |
//|                  SIG_ATR_LEN + ARMED_EXPIRY locked from Phase 1   |
//|                  TP at best from Phase 1 (or repeat 4 runs)       |
//|  SWEPT Phase 3:  TP {1.1, 1.4, 1.7, 2.0} (one run each)         |
//|                  All signal params locked from Phases 1+2         |
//|  SWEPT Phase 4:  SIG_ATR_LEN × ARMED_EXPIRY at locked TP         |
//|                  Confirm Phase 1 result holds at final TP         |
//|                                                                  |
//|  LOCKED FROM STAGE 1 (do not re-sweep):                          |
//|    BB_LEN=14, BB_MULT=1.50, ATR_LEN=14, ATR_MULT=0.15            |
//|                                                                  |
//|  OnTester: WR × PF when trades >= 50, else 0.                    |
//|            Set criterion to "Custom max".                         |
//|                                                                  |
//|  IS PERIOD:  01 Jan 2015 – 31 Dec 2024                          |
//|  OOS PERIOD: 01 Jan 2025 – present (DO NOT TOUCH until done)     |
//+------------------------------------------------------------------+
#property copyright "MR+ME Signal Test Stage 2 v3 (ATR Contraction) — H12/M30"
#property version   "4.00"

#include <Trade\Trade.mqh>

//--- State constants
#define STATE_IDLE    0
#define STATE_ARMED   1
#define STATE_LOCKED  3


//=== Inputs: Bollinger Bands (LOCKED from Stage 1) ==================
input group "=== Bollinger Bands [LOCKED — H12/M30 Stage 1] ==="
input int    BB_LEN  = 14;    // BB Length (H12 bars)        [locked: 14]
input double BB_MULT = 1.50;  // BB Multiplier (sigma)       [locked: 1.50]


//=== Inputs: ATR Contraction Signal =================================
input group "=== ATR Contraction Signal [SWEPT Phase 1 & 2] ==="
input int    SIG_ATR_LEN  = 13;    // M30 ATR lookback (bars)       [Ph1 sweep: start=3 step=2 stop=13]
input double ATR_PCTILE   = 0.70;  // Contraction threshold (ratio) [Ph1 fixed: 0.70 | Ph2 sweep: 0.50–0.90]
                                    // Entry fires when currentSigATR <= ATR_PCTILE × g_atrRef
                                    // Lower = more contraction required (fewer signals)
                                    // Higher = less contraction required (more signals, closer to S1)
input int    ARMED_EXPIRY = 72;    // ARMED timeout (M30 bars)      [Ph1 sweep: start=12 step=12 stop=72]
                                    // Resets to 0 on every new extreme wick.
                                    // Accumulates only on non-extreme bars.
                                    // Fires when choppy/band-riding price fails to contract ATR.


//=== Inputs: Exit Engine (ONE VALUE PER RUN) ========================
input group "=== Exit Engine [set per run — do not sweep here] ==="
input double TP_R_MULT = 1.7;  // Take profit (× R)  [runs: 1.1 / 1.4 / 1.7 / 2.0]


//=== Inputs: SL Buffer (FIXED) ======================================
input group "=== SL Buffer [FIXED — do not sweep] ==="
input int    ATR_LEN      = 14;   // H12 ATR period — SL buffer ONLY (not the signal ATR)
input double ATR_MULT     = 0.15; // H12 ATR multiplier for SL buffer
                                   // H12 ATR on AUDUSD ~ 25-45 pips → buffer ~ 3.75–6.75 pips
input double ATR_MIN_PIPS = 4.5;  // Minimum SL buffer floor (pips) — carried from Stage 2 v2


//=== Inputs: Risk & Sizing ==========================================
input group "=== Risk & Sizing ==="
input double ACCOUNT_RISK = 100.0;  // Risk per trade ($ USD)
input double MAX_LOT_CAP  = 2.75;   // Maximum lot size cap


//=== Inputs: System =================================================
input group "=== System ==="
input int  MAGIC       = 20261001;  // Order identifier (ATR Contraction ST4 H12/M30)
input bool VERBOSE_BAR = false;     // Bar-level debug logging


//--- Indicator handles
int g_bbHandle  = INVALID_HANDLE;   // H12 Bollinger Bands
int g_atrHandle = INVALID_HANDLE;   // H12 ATR (SL buffer)
int g_hSigATR   = INVALID_HANDLE;   // M30 ATR (ATR contraction signal)

//--- Bar tracking (M30)
datetime g_lastM30Time = 0;
bool     g_scanDone    = false;

//--- FSM state
int    g_state     = STATE_IDLE;
int    g_direction = 0;       // +1 = bull setup (lower pierce), -1 = bear setup (upper pierce)
double g_slAnchor  = 0.0;     // most extreme M30 wick seen during ARMED window (walk-and-stay)
int    g_barCount  = 0;       // M30 bars since last new extreme — ARMED_EXPIRY clock only
double g_atrRef    = 0.0;     // M30 ATR at IDLE→ARMED (pierce bar); pinned, never updated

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

    // Apply ATR_MIN_PIPS floor to the H12 ATR-derived buffer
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
              ? g_trade.Buy (lots, _Symbol, ask, sl, tp, "ATR_ST4 Long")
              : g_trade.Sell(lots, _Symbol, bid, sl, tp, "ATR_ST4 Short");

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
              "  fill=",     DoubleToString(g_entryPrice, 5),
              "  SL=",       DoubleToString(g_slPrice, 5),
              "  TP=",       DoubleToString(g_tpPrice, 5),
              "  1R=",       DoubleToString(g_rDist, 5),
              "  SL_pips=",  DoubleToString(slPips, 1),
              "  SL_buf=",   DoubleToString(slBuffer / (_Point * 10.0), 2), "pips",
              "  lots=",     DoubleToString(lots, 2),
              "  ticket=",   g_ticket);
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
//  ProcessFSM — 3-state BB + ATR Contraction gate (H12/M30)
//
//  Pierce: M30 bar wick (LOW/HIGH) vs H12 BB (position 1).
//  slAnchor: most extreme M30 wick seen in ARMED window (walk-and-stay).
//
//  ATR contraction gate:
//    g_atrRef captured once at IDLE→ARMED (the pierce bar). Pinned.
//    On each non-extreme ARMED bar: if currentSigATR <= ATR_PCTILE
//    × g_atrRef → entry fires. The check requires BOTH:
//      (1) the bar did not set a new extreme, AND
//      (2) the M30 ATR has contracted to the threshold fraction.
//    g_atrRef is NOT re-evaluated on new-extreme bars — it remains
//    pinned to the original pierce-bar energy level throughout.
//
//  g_barCount is the ARMED_EXPIRY clock only. It resets on every new
//  extreme (Priority 1) and increments in the default branch (Prio 4).
//  It is NOT an entry trigger — that role is ATR_PCTILE only.
//
//  ARMED_EXPIRY is genuinely reachable: price can stop making new
//  extremes (no resets) without ATR contracting enough to fire.
//  This corresponds to band-riding or choppy sideways action at the
//  extreme. Expiry correctly kills those setups.
//
//  h12Upper / h12Lower: from last CLOSED H12 bar (CopyBuffer pos 1).
//  currentSigATR: M30 ATR at pos 1 (just-closed M30 bar), from g_hSigATR.
//
//  Returns true only when the ATR gate fires and a trade should be
//  placed at bar N+1 open.
//+------------------------------------------------------------------+
bool ProcessFSM(string ts,
                double barHigh,      double barLow,
                double barOpen,      double barClose,
                double h12Upper,     double h12Lower,
                double currentSigATR)
{
    // Pierce detection: M30 bar wick crosses H12 band
    bool pierceBull = (h12Lower > 0.0 && barLow  < h12Lower);
    bool pierceBear = (h12Upper > 0.0 && barHigh > h12Upper);

    bool entryFired = false;

    //-- LOCKED -------------------------------------------------------
    if(g_state == STATE_LOCKED)
    {
        // Reset when: (1) no active trade AND (2) M30 close inside H12 bands.
        // Applies after both genuine entries (trade closed, price returned to mean)
        // and expired setups (no trade placed, price returned to mean).
        bool closeInside = (h12Lower > 0.0 && h12Upper > 0.0) &&
                           (barClose > h12Lower) && (barClose < h12Upper);

        if(closeInside && !g_tradeActive)
        {
            if(VERBOSE_BAR)
                Print(ts, "  [LOCKED→IDLE]  no trade, M30 close inside H12 bands");
            g_state     = STATE_IDLE;
            g_direction = 0;
            g_slAnchor  = 0.0;
            g_barCount  = 0;
            g_atrRef    = 0.0;   // clear reference — fresh capture on next pierce
        }
        return false;
    }

    //-- IDLE ---------------------------------------------------------
    if(g_state == STATE_IDLE)
    {
        if(pierceBull)
        {
            g_direction = 1;
            g_slAnchor  = barLow;           // anchor = pierce bar M30 low (wick)
            g_barCount  = 0;
            g_atrRef    = currentSigATR;    // pin M30 ATR at pierce bar — never updated after this
            g_state     = STATE_ARMED;
            if(VERBOSE_BAR)
                Print(ts, "  [IDLE→ARMED BULL]",
                      "  SL_anchor=",   DoubleToString(g_slAnchor, 5),
                      "  H12_lower=",   DoubleToString(h12Lower, 5),
                      "  g_atrRef=",    DoubleToString(g_atrRef, 6),
                      "  threshold=",   DoubleToString(ATR_PCTILE * g_atrRef, 6),
                      "  pctile=",      DoubleToString(ATR_PCTILE, 2));
        }
        else if(pierceBear)
        {
            g_direction = -1;
            g_slAnchor  = barHigh;          // anchor = pierce bar M30 high (wick)
            g_barCount  = 0;
            g_atrRef    = currentSigATR;    // pin M30 ATR at pierce bar — never updated after this
            g_state     = STATE_ARMED;
            if(VERBOSE_BAR)
                Print(ts, "  [IDLE→ARMED BEAR]",
                      "  SL_anchor=",   DoubleToString(g_slAnchor, 5),
                      "  H12_upper=",   DoubleToString(h12Upper, 5),
                      "  g_atrRef=",    DoubleToString(g_atrRef, 6),
                      "  threshold=",   DoubleToString(ATR_PCTILE * g_atrRef, 6),
                      "  pctile=",      DoubleToString(ATR_PCTILE, 2));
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
            // PRIORITY 1: New extreme — walk-and-stay.
            // Extend SL anchor to new wick extreme.
            // Reset ARMED_EXPIRY clock (g_barCount = 0).
            // g_atrRef is NOT updated — stays pinned to original pierce bar.
            // A bar making a new extreme cannot simultaneously fire the entry gate.
            double newAnchor = (g_direction == 1) ? barLow : barHigh;
            if(VERBOSE_BAR)
                Print(ts, "  [ARMED: EXTREME]",
                      "  anchor: ", DoubleToString(g_slAnchor, 5),
                      " → ",        DoubleToString(newAnchor, 5),
                      "  bar=",     g_barCount, "/", ARMED_EXPIRY,
                      "  atrRef=",  DoubleToString(g_atrRef, 6), " (unchanged)");
            g_slAnchor = newAnchor;
            g_barCount = 0;
            // g_atrRef intentionally not touched
        }
        else
        {
            // Non-extreme bar: evaluate entry gate and expiry.
            // g_barCount is checked BEFORE increment; only increments in default branch.

            // PRIORITY 2: ATR contraction entry — dual condition:
            //   (1) this bar did not make a new extreme (guaranteed by else branch), AND
            //   (2) M30 ATR has contracted to ATR_PCTILE fraction of pierce-bar ATR.
            bool atrContracted = (g_atrRef > 0.0) &&
                                 (currentSigATR <= ATR_PCTILE * g_atrRef);

            if(atrContracted)
            {
                string dirStr = (g_direction == 1) ? "BULL" : "BEAR";
                Print(ts, "  [ARMED→LOCKED]  *** ATR GATE FIRED ", dirStr,
                      " — entry at next M30 bar open ***");
                Print(ts, "    currentSigATR=", DoubleToString(currentSigATR, 6),
                      "  g_atrRef=",        DoubleToString(g_atrRef, 6),
                      "  threshold=",        DoubleToString(ATR_PCTILE * g_atrRef, 6),
                      "  pctile=",           DoubleToString(ATR_PCTILE, 2),
                      "  contraction=",      DoubleToString(currentSigATR / g_atrRef, 3),
                      "  anchor=",           DoubleToString(g_slAnchor, 5),
                      "  bar=",              g_barCount, "/", ARMED_EXPIRY);
                g_state    = STATE_LOCKED;
                entryFired = true;
            }
            else if(g_barCount >= ARMED_EXPIRY)
            {
                // PRIORITY 3: Timeout — ARMED_EXPIRY M30 bars elapsed since last extreme.
                // ATR has not contracted enough to fire the gate.
                // Likely band-riding or continued directional pressure without exhaustion.
                // Transition to LOCKED (cooldown) — no trade placed.
                // Awaits M30 close inside H12 bands before returning to IDLE.
                if(VERBOSE_BAR)
                    Print(ts, "  [ARMED→LOCKED]  EXPIRED (", ARMED_EXPIRY,
                          " M30 bars, no ATR gate fire) — cooldown, no entry",
                          "  currentSigATR=", DoubleToString(currentSigATR, 6),
                          "  g_atrRef=",      DoubleToString(g_atrRef, 6),
                          "  threshold=",     DoubleToString(ATR_PCTILE * g_atrRef, 6));
                g_state = STATE_LOCKED;
            }
            else
            {
                // PRIORITY 4: Default — nothing decisive this bar.
                g_barCount++;
                if(VERBOSE_BAR)
                    Print(ts, "  [ARMED]",
                          "  bar=",           g_barCount, "/", ARMED_EXPIRY,
                          "  anchor=",        DoubleToString(g_slAnchor, 5),
                          "  dir=",           (g_direction == 1 ? "BULL" : "BEAR"),
                          "  currentSigATR=", DoubleToString(currentSigATR, 6),
                          "  g_atrRef=",      DoubleToString(g_atrRef, 6),
                          "  threshold=",     DoubleToString(ATR_PCTILE * g_atrRef, 6),
                          "  contracted=",    (atrContracted ? "YES" : "no"));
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
    // H12 ATR — SL buffer proportionate to H12 volatility
    g_atrHandle = iATR(_Symbol, PERIOD_H12, ATR_LEN);
    // M30 ATR — ATR contraction signal gate (separate from H12 ATR above)
    g_hSigATR   = iATR(_Symbol, PERIOD_M30, SIG_ATR_LEN);

    if(g_bbHandle  == INVALID_HANDLE ||
       g_atrHandle == INVALID_HANDLE ||
       g_hSigATR   == INVALID_HANDLE)
    {
        Print("ERROR: Indicator handle creation failed",
              "  BB=",     g_bbHandle,
              "  H12ATR=", g_atrHandle,
              "  SigATR=", g_hSigATR);
        return(INIT_FAILED);
    }

    g_trade.SetExpertMagicNumber(MAGIC);
    g_trade.SetDeviationInPoints(10);
    g_trade.SetTypeFilling(ORDER_FILLING_RETURN);

    Print("══════════════════════════════════════════════════════════");
    Print("MR+ME — Stage 2 v3 Signal Test (BB + ATR Contraction) | ", _Symbol, " M30");
    Print("Anchor TF: H12  |  Pierce: M30 bar wick vs H12 BB (position 1)");
    Print("BB: ", BB_LEN, " / ", DoubleToString(BB_MULT, 2),
          "  [LOCKED S1 H12/M30]");
    Print("H12 ATR (SL buffer): len=", ATR_LEN,
          "  mult=", DoubleToString(ATR_MULT, 2),
          "  floor=", DoubleToString(ATR_MIN_PIPS, 1), " pips");
    Print("M30 ATR (signal):    SIG_ATR_LEN=", SIG_ATR_LEN,
          " [swept]  ATR_PCTILE=", DoubleToString(ATR_PCTILE, 2),
          " [fixed Ph1 / swept Ph2]  ARMED_EXPIRY=", ARMED_EXPIRY,
          " bars [swept]");
    Print("Gate: entry fires when !newExtreme AND currentSigATR <= ",
          DoubleToString(ATR_PCTILE, 2), " x g_atrRef");
    Print("TP: ", DoubleToString(TP_R_MULT, 2), "R  [runs: 1.1 / 1.4 / 1.7 / 2.0]");
    Print("Filters: ALL OFF (signal testing mode)");
    Print("OnTester: WR x PF | min 50 trades | criterion: Custom max");
    Print("Proceed: PF >= 1.20 | Hold: 1.10–1.20 | Kill: < 1.10");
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
    if(g_hSigATR   != INVALID_HANDLE) IndicatorRelease(g_hSigATR);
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
    }

    //-- Fetch H12 BB from last CLOSED H12 bar (position 1) ----------
    // Buffer 1 = upper band, buffer 2 = lower band (MT5 iBands standard)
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
    // Used for SL buffer calculation only — not the signal.
    double atrBuf[1];
    if(CopyBuffer(g_atrHandle, 0, 1, 1, atrBuf) < 1)
    {
        Print("WARN: H12 ATR copy failed at ", TimeToString(closedBarTime));
        return;
    }
    double slBuffer = atrBuf[0] * ATR_MULT;
    // ATR_MIN_PIPS floor applied inside PlaceOrder()

    //-- Fetch M30 ATR from last CLOSED M30 bar (position 1) ----------
    // Used for ATR contraction gate only — not the SL buffer.
    // This is the signal instrument: g_hSigATR on PERIOD_M30.
    double sigAtrBuf[1];
    if(CopyBuffer(g_hSigATR, 0, 1, 1, sigAtrBuf) < 1)
    {
        Print("WARN: M30 SigATR copy failed at ", TimeToString(closedBarTime));
        return;
    }
    double currentSigATR = sigAtrBuf[0];

    //-- Fetch closed M30 bar OHLC (position 1 = last closed M30 bar)
    double barHigh  = iHigh (_Symbol, PERIOD_M30, 1);
    double barLow   = iLow  (_Symbol, PERIOD_M30, 1);
    double barOpen  = iOpen (_Symbol, PERIOD_M30, 1);
    double barClose = iClose(_Symbol, PERIOD_M30, 1);

    string ts = TimeToString(closedBarTime, TIME_DATE | TIME_MINUTES);

    //-- Trade management: exit detection (called before FSM) ---------
    // Clearing g_tradeActive here lets LOCKED→IDLE fire on the same
    // bar a trade closes if price is also inside H12 bands.
    CheckPositionStatus(ts);

    //-- FSM ----------------------------------------------------------
    bool entryFired = ProcessFSM(ts,
                                  barHigh,       barLow,
                                  barOpen,       barClose,
                                  h12Upper,      h12Lower,
                                  currentSigATR);

    //-- Place order at bar N+1 open if ATR gate fired ----------------
    if(entryFired && !g_tradeActive)
        PlaceOrder(ts, slBuffer);
}


//+------------------------------------------------------------------+
//  OnTester — custom optimisation criterion
//
//  Returns WR × PF when total trades >= 50, else 0.
//  The 50-trade floor ensures under-sampled parameter sets (tight
//  contraction threshold, short expiry) are discarded rather than
//  surfacing a falsely high WR × PF on a handful of lucky trades.
//  H12/M30 Stage 1 baseline produced 1,777 trades over the IS period
//  (~177/year, ~15/month). ATR gate filtering will reduce this count;
//  parameter sets that fall below 50 over 10 years are too restrictive.
//
//  NO PF floor — full distribution visible for manual inspection.
//  Set criterion to "Custom max". Inspect full heatmap surface;
//  do not rely on the optimiser to filter bad results automatically.
//
//  Stage 1 baseline reference (BB_LEN=14, BB_MULT=1.50):
//    TP=1.7R: PF=0.956 | Trades=1,777
//  Stage 2 v2 (Stall Gate) best result: PF≈0.97, N_BARS=7 — killed.
//  ATR contraction must clear PF >= 1.10 to hold; >= 1.20 to pass.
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