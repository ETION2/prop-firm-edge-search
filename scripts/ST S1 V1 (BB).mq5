//+------------------------------------------------------------------+
//|  MR_ME_BB_ST5.mq5                                                |
//|  Stage 1 Reworked — BB Close-Pierce (H12/M15)                   |
//|  MR+ME Strategy                                                  |
//|                                                                  |
//|  BUILDS ON: MR_ME_ATR_ST4.mq5 (Stage 2 v3 ATR Contraction,      |
//|             H12/M30 — killed)                                    |
//|                                                                  |
//|  ARCHITECTURE (H12/M15):                                         |
//|    BB handle:           PERIOD_H12                               |
//|    ATR handle:          PERIOD_H12  (SL buffer only)             |
//|    Bar detection + OHLC: PERIOD_M15                              |
//|    Pierce: M15 bar CLOSE vs H12 BB (pos 1 = last closed H12 bar)|
//|    Entry:  3 consecutive M15 reversal bars                       |
//|    LOCKED→IDLE: !tradeActive AND M15 barClose inside H12 bands   |
//|                                                                  |
//|  CHANGES FROM STAGE 2 v3 (ATR Contraction, H12/M30):            |
//|    TF:          M30 → M15 (execution timeframe)                  |
//|    Pierce:      wick vs H12 BB → M15 bar CLOSE vs H12 BB        |
//|    Entry gate:  ATR contraction → 3 consecutive reversal bars    |
//|    TP:          fixed R-multiple → TP_SIGMA_TARGET × σ from      |
//|                 H12 midline, computed from BB at entry moment;   |
//|                 static thereafter (not R-based, no slippage adj) |
//|    Removed:     SIG_ATR_LEN, ATR_PCTILE, g_atrRef, g_hSigATR   |
//|    Added:       N_CONFIRM_BARS=3 (fixed), TP_SIGMA_TARGET        |
//|    MAGIC:       → 20261003                                        |
//|                                                                  |
//|  PIERCE DEFINITION:                                              |
//|    An M15 bar that CLOSES beyond the H12 BB outer band           |
//|    constitutes a valid pierce. Wick-beyond-band on M15 is NOT    |
//|    sufficient — the bar must settle (close) beyond the band.     |
//|      BEAR setup (short): M15 barClose > H12_BB_UPPER             |
//|      BULL setup (long):  M15 barClose < H12_BB_LOWER             |
//|                                                                  |
//|  FSM (3-state):                                                  |
//|    IDLE  → ARMED:           M15 barClose beyond H12 BB          |
//|                              capture pierce bar M15 extremes      |
//|    ARMED → ARMED (extreme): M15 bar extends to new wick extreme  |
//|                              update extremeHigh/Low, reset timer  |
//|                              and consecCount                      |
//|    ARMED → LOCKED (entry):  g_consecCount >= N_CONFIRM_BARS      |
//|                              compute and lock g_tpPrice;          |
//|                              place order at N+1 M15 bar open     |
//|    ARMED → LOCKED (expiry): g_armedTimer >= ARMED_EXPIRY         |
//|                              cooldown, no trade                   |
//|    LOCKED → IDLE:           !tradeActive AND M15 close inside    |
//|                              H12 bands; full state clear          |
//|                                                                  |
//|  PRIORITY in ARMED (per closed M15 bar, highest first):         |
//|    1. newExtreme — update anchor, reset timer + consecCount;     |
//|                    cannot fire entry on same bar; return          |
//|    2. Entry      — g_consecCount >= N_CONFIRM_BARS → LOCKED      |
//|    3. Expiry     — g_armedTimer  >= ARMED_EXPIRY  → LOCKED       |
//|    4. Default    — update consecCount, increment armedTimer       |
//|                                                                  |
//|  TP CALCULATION (computed at entry, static for life of trade):   |
//|    σ = (H12_BB_UPPER − H12_midline) / BB_MULT                   |
//|    BEAR: g_tpPrice = H12_midline + TP_SIGMA_TARGET × σ           |
//|    BULL: g_tpPrice = H12_midline − TP_SIGMA_TARGET × σ           |
//|    Note: σ = raw standard deviation of H12 price.                |
//|    TP_SIGMA_TARGET < BB_MULT required — otherwise TP at or       |
//|    beyond outer band (invalid). Rejected in OnInit.              |
//|    Runs: 0.50 / 0.75 / 1.00 / 1.25 (one value set per run)      |
//|                                                                  |
//|  SL (walk-and-stay during ARMED, fixed at entry):               |
//|    Anchor = most extreme M15 wick in ARMED window                |
//|    Buffer = H12 ATR × ATR_MULT, floor = ATR_MIN_PIPS × point    |
//|    BEAR: g_sl = g_extremeHigh + atr_buffer                       |
//|    BULL: g_sl = g_extremeLow  − atr_buffer                       |
//|    Anchor walks outward on new extremes; never tightens.         |
//|    Fixed at entry (no modification after LOCKED).                |
//|                                                                  |
//|  SWEPT Phase 1:  BB_LEN  start=15 step=2  stop=25 → 6 values    |
//|                  BB_MULT start=1.50 step=0.25 stop=2.50 → 5 val  |
//|                  Combos per run: 6 × 5 = 30                      |
//|                  4 separate runs: TP_SIGMA_TARGET =               |
//|                    Run A=0.50 / Run B=0.75 / Run C=1.00 /        |
//|                    Run D=1.25                                     |
//|                  Total: 120 combos                                |
//|                                                                  |
//|  LOCKED for S1 (do not sweep):                                   |
//|    N_CONFIRM_BARS = 3  (fixed; will be replaced by S2/S3)        |
//|    ARMED_EXPIRY   = 10 M15 bars                                  |
//|    ATR_LEN        = 14 (H12, SL buffer only)                     |
//|    ATR_MULT       = 0.25                                          |
//|    ATR_MIN_PIPS   = 6.0 pips (empirical floor from H12/M30 run)  |
//|                                                                  |
//|  OnTester: WR × PF when trades >= 50, else 0.                    |
//|            Set criterion to "Custom max".                         |
//|                                                                  |
//|  IS PERIOD:  01 Jan 2015 – 31 Dec 2024                          |
//|  OOS PERIOD: 01 Jan 2025 – present (SEALED — do not touch)       |
//+------------------------------------------------------------------+
#property copyright "MR+ME Signal Test Stage 1 Reworked (BB Close-Pierce) — H12/M15"
#property version   "5.00"

#include <Trade\Trade.mqh>

//--- State constants
#define STATE_IDLE    0
#define STATE_ARMED   1
#define STATE_LOCKED  3


//=== Inputs: Bollinger Bands (SWEPT Phase 1) ========================
input group "=== Bollinger Bands [SWEPT Phase 1] ==="
input int    BB_LEN  = 20;    // BB Length (H12 bars)   [Ph1: start=15 step=2 stop=25]
input double BB_MULT = 2.00;  // BB Multiplier (sigma)  [Ph1: start=1.50 step=0.25 stop=2.50]


//=== Inputs: Exit Engine (ONE VALUE PER RUN) ========================
input group "=== Exit Engine [set per run — do not sweep here] ==="
input double TP_SIGMA_TARGET = 0.75;
    // TP at this many σ from H12 midline, toward midline.
    // σ = (H12_BB_UPPER − H12_midline) / BB_MULT  (= raw H12 std dev)
    // BEAR: g_tpPrice = H12_midline + TP_SIGMA_TARGET × σ
    // BULL: g_tpPrice = H12_midline − TP_SIGMA_TARGET × σ
    // Runs: 0.50 / 0.75 / 1.00 / 1.25
    // Constraint: TP_SIGMA_TARGET < BB_MULT (validated in OnInit)


//=== Inputs: Entry Confirmation (FIXED for S1) ======================
input group "=== Entry Confirmation [FIXED for S1 — do not sweep] ==="
input int    N_CONFIRM_BARS = 3;    // Consecutive M15 reversal bars to enter
                                     // [fixed; replaced by S2/S3 signals]
input int    ARMED_EXPIRY   = 10;   // ARMED timeout (M15 bars from last extreme)
                                     // [fixed for S1; swept from S2 onward]


//=== Inputs: SL Buffer (FIXED) ======================================
input group "=== SL Buffer [FIXED — do not sweep] ==="
input int    ATR_LEN      = 14;    // H12 ATR period (SL buffer only)
input double ATR_MULT     = 0.25;  // H12 ATR multiplier for SL buffer
input double ATR_MIN_PIPS = 6.0;   // Minimum SL buffer floor (pips)
                                    // Empirical floor from H12/M30 testing


//=== Inputs: Risk & Sizing ==========================================
input group "=== Risk & Sizing ==="
input double ACCOUNT_RISK = 100.0;  // Risk per trade ($ USD)
input double MAX_LOT_CAP  = 2.75;   // Maximum lot size cap


//=== Inputs: System =================================================
input group "=== System ==="
input int  MAGIC       = 20261003;  // Order magic number (BB Close-Pierce ST5 H12/M15)
input bool VERBOSE_BAR = false;     // Bar-level debug logging


//--- Indicator handles
int g_bbHandle  = INVALID_HANDLE;   // H12 Bollinger Bands (mid=0, upper=1, lower=2)
int g_atrHandle = INVALID_HANDLE;   // H12 ATR (SL buffer only)

//--- Bar tracking (M15)
datetime g_lastM15Time = 0;
bool     g_scanDone    = false;

//--- FSM state
int    g_state       = STATE_IDLE;
int    g_direction   = 0;      // +1 = bull setup (lower pierce), -1 = bear setup (upper pierce)
double g_extremeHigh = 0.0;    // most extreme M15 high wick in ARMED window (bear SL anchor)
double g_extremeLow  = 0.0;    // most extreme M15 low  wick in ARMED window (bull SL anchor)
int    g_consecCount = 0;      // consecutive reversal M15 bars accumulated
int    g_armedTimer  = 0;      // M15 bars since last new extreme (ARMED_EXPIRY clock)
double g_tpPrice     = 0.0;    // static TP price, computed at entry from H12 BB; cleared at LOCKED→IDLE

//--- Trade management
CTrade g_trade;
bool   g_tradeActive    = false;
ulong  g_ticket         = 0;
int    g_tradeDirection = 0;
double g_entryPrice     = 0.0;
double g_slPrice        = 0.0;
double g_rDist          = 0.0;
// Note: g_tpPrice is shared between FSM and trade management.
// It is set in ProcessFSM on entry fire, used in PlaceOrder and
// CheckPositionStatus, and cleared only at LOCKED→IDLE in ProcessFSM.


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
//  CalcLots — dollar-risk sizing. Unchanged from prior EAs.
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
//  SL anchored to most extreme M15 wick in ARMED window + ATR buffer.
//  TP is g_tpPrice — pre-computed from H12 BB σ structure at entry.
//  TP is a price level, not R-based. Not adjusted for slippage.
//+------------------------------------------------------------------+
void PlaceOrder(string ts, double slBuffer)
{
    if(g_tradeActive)
    {
        Print(ts, "  [ORDER BLOCKED] trade already active — skipping");
        return;
    }

    // Apply ATR_MIN_PIPS floor to buffer
    double pipFloor = ATR_MIN_PIPS * _Point * 10.0;
    slBuffer = MathMax(slBuffer, pipFloor);

    double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
    double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);

    // Entry estimate: ask for long, bid for short (bar N+1 open proxy)
    double entryEst = (g_direction == 1) ? ask : bid;

    // SL: most extreme M15 wick in ARMED window, buffer applied outward
    // BULL: SL below g_extremeLow;  BEAR: SL above g_extremeHigh
    double sl = (g_direction == 1) ? g_extremeLow  - slBuffer
                                   : g_extremeHigh + slBuffer;

    double rDist = MathAbs(entryEst - sl);
    if(rDist < _Point)
    {
        Print(ts, "  [ORDER ERROR] rDist too small (",
              DoubleToString(rDist, 5), ") — skipping");
        return;
    }

    // Sanity check: TP must be on the profit side of entry
    // BULL: TP should be above entry (reverting upward)
    // BEAR: TP should be below entry (reverting downward)
    bool tpValid = (g_direction == 1) ? (g_tpPrice > entryEst)
                                      : (g_tpPrice < entryEst);
    if(!tpValid)
    {
        Print(ts, "  [ORDER ERROR] TP on wrong side of entry — skipping.",
              "  dir=",       g_direction,
              "  entryEst=",  DoubleToString(entryEst, 5),
              "  g_tpPrice=", DoubleToString(g_tpPrice, 5));
        return;
    }

    double lots = CalcLots(entryEst, sl);
    if(lots <= 0.0)
    {
        Print(ts, "  [ORDER ERROR] lot size 0 — skipping");
        return;
    }

    bool ok = (g_direction == 1)
              ? g_trade.Buy (lots, _Symbol, ask, sl, g_tpPrice, "BB_ST5 Long")
              : g_trade.Sell(lots, _Symbol, bid, sl, g_tpPrice, "BB_ST5 Short");

    if(ok)
    {
        g_tradeActive    = true;
        g_tradeDirection = g_direction;
        g_ticket         = g_trade.ResultOrder();
        g_entryPrice     = g_trade.ResultPrice();
        if(g_entryPrice < _Point && PositionSelectByTicket(g_ticket))
            g_entryPrice = PositionGetDouble(POSITION_PRICE_OPEN);
        g_slPrice = sl;

        // rDist from confirmed fill (for exit log R-calculation)
        g_rDist = MathAbs(g_entryPrice - g_slPrice);

        // TP is NOT adjusted for slippage — it is a σ-based price level,
        // not a distance from entry. The broker TP was set correctly.

        double slPips = g_rDist / (_Point * 10.0);
        double tpPips = MathAbs(g_tpPrice - g_entryPrice) / (_Point * 10.0);
        Print(ts, "  [ENTRY ", (g_direction == 1 ? "LONG" : "SHORT"), "]",
              "  fill=",      DoubleToString(g_entryPrice, 5),
              "  SL=",        DoubleToString(g_slPrice, 5),
              "  TP=",        DoubleToString(g_tpPrice, 5),
              "  SL_pips=",   DoubleToString(slPips, 1),
              "  TP_pips=",   DoubleToString(tpPips, 1),
              "  RR=",        DoubleToString(tpPips / MathMax(slPips, 0.001), 2),
              "  SL_buf=",    DoubleToString(slBuffer / (_Point * 10.0), 2), "pips",
              "  lots=",      DoubleToString(lots, 2),
              "  ticket=",    g_ticket);
    }
    else
    {
        Print(ts, "  [ORDER FAILED]  retcode=", g_trade.ResultRetcode(),
              "  ", g_trade.ResultComment());
    }
}


//+------------------------------------------------------------------+
//  FindExitPrice — unchanged from prior EAs (TF-agnostic).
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
//
//  Clears trade globals when position is found closed.
//  Does NOT clear g_tpPrice — that is FSM state, not trade state.
//  FSM handles g_tpPrice clearance on LOCKED→IDLE transition.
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
            Print(ts, "  [EXIT] Position closed (exit price not in history)");
        }

        // Clear trade globals. FSM remains in LOCKED state.
        // g_tpPrice intentionally NOT cleared here — retained for FSM use
        // until LOCKED→IDLE transition confirms close inside H12 bands.
        g_tradeActive    = false;
        g_ticket         = 0;
        g_tradeDirection = 0;
        g_entryPrice     = 0.0;
        g_slPrice        = 0.0;
        g_rDist          = 0.0;
    }
}


//+------------------------------------------------------------------+
//  ProcessFSM — 3-state BB Close-Pierce (H12/M15)
//
//  Pierce definition: M15 barClose beyond H12 BB outer band.
//  (Last closed H12 bar used for band values: CopyBuffer pos 1.)
//
//  ARMED anchors:
//    g_extremeHigh: most extreme M15 HIGH wick in ARMED window (BEAR SL)
//    g_extremeLow:  most extreme M15 LOW  wick in ARMED window (BULL SL)
//    Both initialised from pierce bar on IDLE→ARMED.
//    Only the directionally-relevant anchor is walked in ARMED.
//    Both cleared on LOCKED→IDLE.
//
//  TP computation (on entry fire only):
//    σ = (h12Upper − h12Mid) / BB_MULT
//    BEAR: g_tpPrice = h12Mid + TP_SIGMA_TARGET × σ
//    BULL: g_tpPrice = h12Mid − TP_SIGMA_TARGET × σ
//    Values read from pos 1 (last closed H12 bar) at moment of entry.
//    g_tpPrice is static thereafter.
//
//  g_armedTimer increments only in the default branch (Priority 4).
//  It resets to 0 on every new extreme (Priority 1).
//  It does NOT increment when entry or expiry fires.
//
//  Returns true only when entry fires (trade should be placed).
//+------------------------------------------------------------------+
bool ProcessFSM(string ts,
                double barHigh,  double barLow,
                double barOpen,  double barClose,
                double h12Upper, double h12Lower, double h12Mid,
                double slBuffer)
{
    // Pierce detection: M15 bar CLOSE vs H12 BB outer bands
    bool pierceBear = (h12Upper > 0.0 && barClose > h12Upper);  // SHORT setup
    bool pierceBull = (h12Lower > 0.0 && barClose < h12Lower);  // LONG setup

    bool entryFired = false;

    //-- LOCKED -------------------------------------------------------
    if(g_state == STATE_LOCKED)
    {
        // Return to IDLE when: no active trade AND M15 close back inside H12 bands.
        // Covers both genuine entries (trade closed, price normalised) and
        // expired setups (no trade placed, price normalised).
        bool closeInside = (h12Lower > 0.0 && h12Upper > 0.0) &&
                           (barClose > h12Lower) && (barClose < h12Upper);

        if(closeInside && !g_tradeActive)
        {
            if(VERBOSE_BAR)
                Print(ts, "  [LOCKED→IDLE]  M15 close inside H12 bands, no active trade");

            // Full state clear — all FSM variables reset explicitly
            g_state       = STATE_IDLE;
            g_direction   = 0;
            g_extremeHigh = 0.0;
            g_extremeLow  = 0.0;
            g_consecCount = 0;
            g_armedTimer  = 0;
            g_tpPrice     = 0.0;
        }
        return false;
    }

    //-- IDLE ---------------------------------------------------------
    if(g_state == STATE_IDLE)
    {
        if(pierceBear)
        {
            // M15 bar closed above H12 upper band → BEAR setup (short)
            g_direction   = -1;
            g_extremeHigh = barHigh;   // seed SL anchor with pierce bar M15 high
            g_extremeLow  = barLow;    // also capture low (completeness)
            g_consecCount = 0;
            g_armedTimer  = 0;
            g_state       = STATE_ARMED;
            if(VERBOSE_BAR)
                Print(ts, "  [IDLE→ARMED BEAR]",
                      "  M15_close=",  DoubleToString(barClose, 5),
                      "  H12_upper=",  DoubleToString(h12Upper, 5),
                      "  extremeH=",   DoubleToString(g_extremeHigh, 5));
        }
        else if(pierceBull)
        {
            // M15 bar closed below H12 lower band → BULL setup (long)
            g_direction   = 1;
            g_extremeLow  = barLow;    // seed SL anchor with pierce bar M15 low
            g_extremeHigh = barHigh;   // also capture high (completeness)
            g_consecCount = 0;
            g_armedTimer  = 0;
            g_state       = STATE_ARMED;
            if(VERBOSE_BAR)
                Print(ts, "  [IDLE→ARMED BULL]",
                      "  M15_close=",  DoubleToString(barClose, 5),
                      "  H12_lower=",  DoubleToString(h12Lower, 5),
                      "  extremeL=",   DoubleToString(g_extremeLow, 5));
        }
        return false;
    }

    //-- ARMED --------------------------------------------------------
    if(g_state == STATE_ARMED)
    {
        // PRIORITY 1: New extreme wick
        // BEAR: new M15 high beyond current anchor (price pushing further above band)
        // BULL: new M15 low  below current anchor (price pushing further below band)
        bool newExtreme = (g_direction == -1 && barHigh > g_extremeHigh) ||
                          (g_direction ==  1 && barLow  < g_extremeLow);

        if(newExtreme)
        {
            // Walk-and-stay: extend SL anchor outward, reset timer and consecCount.
            // A bar setting a new extreme cannot simultaneously fire the entry gate.
            double prevAnchor = (g_direction == -1) ? g_extremeHigh : g_extremeLow;
            if(g_direction == -1) g_extremeHigh = barHigh;
            else                  g_extremeLow  = barLow;
            double newAnchor = (g_direction == -1) ? g_extremeHigh : g_extremeLow;

            g_armedTimer  = 0;
            g_consecCount = 0;

            if(VERBOSE_BAR)
                Print(ts, "  [ARMED: EXTREME]",
                      "  dir=",     (g_direction == 1 ? "BULL" : "BEAR"),
                      "  anchor: ", DoubleToString(prevAnchor, 5),
                      " → ",        DoubleToString(newAnchor, 5),
                      "  timer=0 (reset)  consec=0 (reset)");
            return false;  // early exit — extreme bars cannot fire entry
        }

        // Non-extreme bar — update consecutive count, then evaluate gates.

        // Reversal bar definition:
        //   BEAR setup: bearish candle (close < open) confirms downward momentum
        //   BULL setup: bullish candle (close > open) confirms upward momentum
        bool reversalBar = (g_direction == -1) ? (barClose < barOpen)
                                               : (barClose > barOpen);
        if(reversalBar)
            g_consecCount++;
        else
            g_consecCount = 0;   // any adverse bar resets the streak

        // PRIORITY 2: Entry gate
        if(g_consecCount >= N_CONFIRM_BARS)
        {
            // Compute TP from H12 BB structure at this exact moment.
            // σ = raw standard deviation of H12 price (= band half-width / BB_MULT)
            // BEAR: TP is above midline but below entry (partial reversion target)
            // BULL: TP is below midline but above entry (partial reversion target)
            double sigma = (h12Upper - h12Mid) / BB_MULT;
            if(g_direction == -1)
                g_tpPrice = h12Mid + TP_SIGMA_TARGET * sigma;
            else
                g_tpPrice = h12Mid - TP_SIGMA_TARGET * sigma;

            string dirStr = (g_direction == 1) ? "BULL" : "BEAR";
            Print(ts, "  [ARMED→LOCKED]  *** ENTRY GATE FIRED ", dirStr,
                  " — ", N_CONFIRM_BARS, " consecutive reversal bars ***");
            Print(ts, "    consec=",     g_consecCount,
                  "  H12_mid=",   DoubleToString(h12Mid, 5),
                  "  H12_upper=", DoubleToString(h12Upper, 5),
                  "  sigma=",     DoubleToString(sigma, 5),
                  "  TP_sig=",    DoubleToString(TP_SIGMA_TARGET, 2),
                  "  g_tpPrice=", DoubleToString(g_tpPrice, 5),
                  "  anchor=",    (g_direction == -1 ? DoubleToString(g_extremeHigh, 5)
                                                     : DoubleToString(g_extremeLow, 5)),
                  "  timer=",     g_armedTimer, "/", ARMED_EXPIRY);
            g_state    = STATE_LOCKED;
            entryFired = true;
            return entryFired;
        }

        // PRIORITY 3: Expiry — ARMED_EXPIRY M15 bars elapsed since last extreme,
        // no entry gate fired. Price failed to reverse in time.
        // Transition to LOCKED (cooldown) — no trade placed.
        if(g_armedTimer >= ARMED_EXPIRY)
        {
            if(VERBOSE_BAR)
                Print(ts, "  [ARMED→LOCKED]  EXPIRED (", ARMED_EXPIRY,
                      " M15 bars from last extreme, no entry) — cooldown",
                      "  consec=", g_consecCount, "/", N_CONFIRM_BARS);
            g_state = STATE_LOCKED;
            return false;
        }

        // PRIORITY 4: Default — nothing decisive this bar.
        // Increment timer; consecCount already updated above.
        g_armedTimer++;
        if(VERBOSE_BAR)
        {
            Print(ts, "  [ARMED]",
                  "  dir=",     (g_direction == 1 ? "BULL" : "BEAR"),
                  "  timer=",   g_armedTimer, "/", ARMED_EXPIRY,
                  "  consec=",  g_consecCount, "/", N_CONFIRM_BARS,
                  "  bar=",     (reversalBar ? "REV" : "adv"),
                  "  anchor=",  (g_direction == -1 ? DoubleToString(g_extremeHigh, 5)
                                                   : DoubleToString(g_extremeLow, 5)));
        }
    }

    return entryFired;
}


//+------------------------------------------------------------------+
//  OnInit
//+------------------------------------------------------------------+
int OnInit()
{
    // Validate TP_SIGMA_TARGET — must be strictly less than BB_MULT.
    // TP_SIGMA_TARGET >= BB_MULT places TP at or beyond the outer band,
    // which is invalid for a mean-reversion target (TP would be on the
    // wrong side of the outer band relative to entry).
    if(TP_SIGMA_TARGET >= BB_MULT)
    {
        Print("ERROR OnInit: TP_SIGMA_TARGET (",
              DoubleToString(TP_SIGMA_TARGET, 2),
              ") >= BB_MULT (",
              DoubleToString(BB_MULT, 2),
              "). TP would be at or beyond the outer band — invalid.",
              " Reduce TP_SIGMA_TARGET or increase BB_MULT.");
        return(INIT_PARAMETERS_INCORRECT);
    }

    // H12 Bollinger Bands — buffer 0: middle, 1: upper, 2: lower
    g_bbHandle  = iBands(_Symbol, PERIOD_H12, BB_LEN, 0, BB_MULT, PRICE_CLOSE);
    // H12 ATR — SL buffer only; not involved in pierce or entry logic
    g_atrHandle = iATR(_Symbol, PERIOD_H12, ATR_LEN);

    if(g_bbHandle  == INVALID_HANDLE ||
       g_atrHandle == INVALID_HANDLE)
    {
        Print("ERROR OnInit: Indicator handle creation failed",
              "  BB=",  g_bbHandle,
              "  ATR=", g_atrHandle);
        return(INIT_FAILED);
    }

    g_trade.SetExpertMagicNumber(MAGIC);
    g_trade.SetDeviationInPoints(10);
    g_trade.SetTypeFilling(ORDER_FILLING_RETURN);

    Print("══════════════════════════════════════════════════════════");
    Print("MR+ME — Stage 1 Reworked (BB Close-Pierce) | ", _Symbol, " M15");
    Print("Anchor TF: H12  |  Pierce: M15 bar CLOSE vs H12 BB (pos 1)");
    Print("BB: ", BB_LEN, " / ", DoubleToString(BB_MULT, 2),
          "  [Ph1 sweep: BB_LEN 15→25 step 2 | BB_MULT 1.50→2.50 step 0.25]");
    Print("Entry: ", N_CONFIRM_BARS, " consecutive M15 reversal bars  [FIXED]");
    Print("ARMED_EXPIRY: ", ARMED_EXPIRY, " M15 bars from last extreme  [FIXED]");
    Print("TP: σ-based | TP_SIGMA_TARGET=", DoubleToString(TP_SIGMA_TARGET, 2),
          "  [runs: 0.50 / 0.75 / 1.00 / 1.25]");
    Print("  σ = (H12_BB_UPPER − H12_mid) / BB_MULT  =  raw H12 std dev");
    Print("  BEAR: g_tpPrice = H12_mid + ", DoubleToString(TP_SIGMA_TARGET, 2), " × σ");
    Print("  BULL: g_tpPrice = H12_mid − ", DoubleToString(TP_SIGMA_TARGET, 2), " × σ");
    Print("SL: walk-and-stay M15 wick anchor | ATR_LEN=", ATR_LEN,
          "  ATR_MULT=", DoubleToString(ATR_MULT, 2),
          "  ATR_MIN_PIPS=", DoubleToString(ATR_MIN_PIPS, 1));
    Print("Risk: $", DoubleToString(ACCOUNT_RISK, 0),
          " per trade  |  MAX_LOT_CAP=", DoubleToString(MAX_LOT_CAP, 2));
    Print("MAGIC: ", MAGIC);
    Print("OnTester: WR × PF | min 50 trades | criterion: Custom max");
    Print("Pass threshold: PF > 1.00 (stable plateau)");
    Print("Kill threshold: PF ≤ 0.95, no improvement over prior 0.95 baseline");
    Print("IS period: 01 Jan 2015 – 31 Dec 2024");
    if(MQLInfoInteger(MQL_TESTER))
        Print("MODE: Strategy Tester — FSM starts IDLE on first M15 bar");
    else
        Print("MODE: Live/Demo — FSM starts IDLE on first M15 bar (no historical scan)");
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
    //-- M15 bar close detection --------------------------------------
    datetime currentM15Time = iTime(_Symbol, PERIOD_M15, 0);
    if(currentM15Time == g_lastM15Time) return;

    datetime closedBarTime = g_lastM15Time;
    g_lastM15Time = currentM15Time;
    if(closedBarTime == 0) return;  // first tick — no closed bar yet

    if(!g_scanDone)
    {
        g_scanDone = true;
        // Strategy Tester: FSM starts IDLE on first M15 bar.
        // No historical state scan required.
    }

    //-- Fetch H12 BB from last CLOSED H12 bar (position 1) ----------
    // Buffer 0 = middle (SMA), 1 = upper band, 2 = lower band
    double bbMid[1], bbU[1], bbL[1];
    if(CopyBuffer(g_bbHandle, 0, 1, 1, bbMid) < 1 ||
       CopyBuffer(g_bbHandle, 1, 1, 1, bbU)   < 1 ||
       CopyBuffer(g_bbHandle, 2, 1, 1, bbL)   < 1)
    {
        Print("WARN OnTick: H12 BB copy failed at ", TimeToString(closedBarTime));
        return;
    }
    double h12Mid   = bbMid[0];
    double h12Upper = bbU[0];
    double h12Lower = bbL[0];

    //-- Fetch H12 ATR from last CLOSED H12 bar (position 1) ---------
    // Used for SL buffer only.
    double atrBuf[1];
    if(CopyBuffer(g_atrHandle, 0, 1, 1, atrBuf) < 1)
    {
        Print("WARN OnTick: H12 ATR copy failed at ", TimeToString(closedBarTime));
        return;
    }
    double slBuffer = atrBuf[0] * ATR_MULT;
    // ATR_MIN_PIPS floor applied inside PlaceOrder()

    //-- Fetch closed M15 bar OHLC (position 1 = last closed M15 bar)
    double barHigh  = iHigh (_Symbol, PERIOD_M15, 1);
    double barLow   = iLow  (_Symbol, PERIOD_M15, 1);
    double barOpen  = iOpen (_Symbol, PERIOD_M15, 1);
    double barClose = iClose(_Symbol, PERIOD_M15, 1);

    string ts = TimeToString(closedBarTime, TIME_DATE | TIME_MINUTES);

    //-- Trade management: exit detection (called before FSM) ---------
    // Clearing g_tradeActive before ProcessFSM lets LOCKED→IDLE fire
    // on the same bar a trade closes, if price is also inside H12 bands.
    CheckPositionStatus(ts);

    //-- FSM ----------------------------------------------------------
    bool entryFired = ProcessFSM(ts,
                                  barHigh, barLow, barOpen, barClose,
                                  h12Upper, h12Lower, h12Mid,
                                  slBuffer);

    //-- Place order at bar N+1 open if entry gate fired --------------
    if(entryFired && !g_tradeActive)
        PlaceOrder(ts, slBuffer);
}


//+------------------------------------------------------------------+
//  OnTester — custom optimisation criterion
//
//  Returns WR × PF when total trades >= 50, else 0.
//  The 50-trade floor discards under-sampled parameter sets (very
//  tight or very wide BB combos that fire rarely over 10 years).
//  H12/M30 prior baseline produced ~1,700+ trades on IS period.
//  M15 execution and close-pierce filter will reduce this; combos
//  below 50 trades over 10 years are too restrictive to be useful.
//
//  No PF floor applied here — full distribution visible for manual
//  inspection of heatmap surface. Do not rely on optimizer to filter.
//  Set criterion to "Custom max".
//
//  Prior baseline reference (H12/M30 wick-pierce):
//    PF ≈ 0.95 across all tested combos (Stage 1 H12/M30)
//  S1 pass threshold: PF > 1.00, stable plateau
//  S1 kill threshold: PF ≤ 0.95, no improvement over prior
//+------------------------------------------------------------------+
double OnTester()
{
    double totalTrades  = TesterStatistics(STAT_TRADES);
    double profitTrades = TesterStatistics(STAT_PROFIT_TRADES);
    double pf           = TesterStatistics(STAT_PROFIT_FACTOR);

    if(totalTrades < 50.0) return 0.0;

    double wr = profitTrades / totalTrades;
    return wr * pf;
}