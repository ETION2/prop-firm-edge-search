//+------------------------------------------------------------------+
//|  MR_ME_BB_ST2.mq5                                                |
//|  Stage 1 Signal Test — BB Pierce Anchor (BB-only)                |
//|  MR+ME Strategy · D1/M30 Architecture                            |
//|                                                                  |
//|  REBUILT FROM: MR_ME_BB_ST1.mq5 (H1/M5 baseline)               |
//|  ARCHITECTURE CHANGE: M5 execution → M30, H1 anchor → D1        |
//|                                                                  |
//|  REMOVED (same as ST1):                                          |
//|    VD logic, CMO logic, PRIMED state                             |
//|    All filters (SMA, band-walk, consolidation, ADX)              |
//|    Notifications, breakeven logic, ScanHistory, PF_GATE          |
//|                                                                  |
//|  FSM (3-state):                                                  |
//|    IDLE  → ARMED:          D1 BB wick pierce on closed M30 bar  |
//|                            bar LOW  < D1 lower band (bull setup) |
//|                            bar HIGH > D1 upper band (bear setup) |
//|    ARMED → ARMED:          new extreme — update anchor, reset cnt|
//|    ARMED → LOCKED (entry): first reversal candle                 |
//|                            bull setup: close > open              |
//|                            bear setup: close < open              |
//|                            doji (close == open) skipped          |
//|    ARMED → LOCKED (expire):ARMED_EXPIRY M30 bars, no reversal   |
//|    LOCKED → IDLE:          !tradeActive AND barClose inside bands |
//|                                                                  |
//|  PIERCE:  M30 bar wick vs D1 BB (position 1 = last closed D1)   |
//|           D1 bands are fixed for the entire trading day          |
//|  ENTRY:   bar N+1 open — order placed at current ask/bid        |
//|           when reversal bar N is confirmed on new M30 tick       |
//|  SL:      slAnchor ± max(D1_ATR14 × ATR_MULT, ATR_MIN_PIPS)    |
//|           slAnchor = most extreme M30 wick in ARMED window       |
//|           Static through entire LOCKED state — no trailing       |
//|  TP:      fixed at TP_R_MULT × rDist — no trailing, no BE      |
//|                                                                  |
//|  SWEEP:   BB_LEN (10–40, step 2), BB_MULT (1.5–3.0, step 0.25) |
//|  TP RUNS: 1.1 / 1.4 / 1.7 / 2.0 / 2.3 — 5 separate passes    |
//|  FIXED:   ARMED_EXPIRY=48, ATR_LEN=14, ATR_MULT=0.15,          |
//|           ATR_MIN_PIPS=10.0                                      |
//|                                                                  |
//|  OnTester: WR × PF when trades ≥ 50, else 0.                   |
//|            No PF floor. Set criterion to "Custom max".          |
//|                                                                  |
//|  IS PERIOD:  01 Jan 2015 – 31 Dec 2024                         |
//|  OOS PERIOD: 01 Jan 2025 – present (DO NOT TOUCH until S3 done)|
//|                                                                  |
//|  BUG FIXES CARRIED FROM ST1 BASELINE:                           |
//|    - MQL_TESTER (not MQL5_TESTER)                               |
//|    - ResultOrder() (not ResultPosition())                        |
//|    - ATR pip floor applied in PlaceOrder()                       |
//|    - TP recalculated from confirmed fill price (slippage safe)   |
//+------------------------------------------------------------------+
#property copyright "MR+ME Signal Test Stage 1 v2 — D1/M30"
#property version   "2.00"

#include <Trade\Trade.mqh>

//--- State constants
#define STATE_IDLE    0
#define STATE_ARMED   1
#define STATE_LOCKED  3

//=== Inputs: Bollinger Bands (SWEPT) ================================
input group "=== Bollinger Bands [SWEPT] ==="
input int    BB_LEN  = 20;   // BB Length (D1 bars)        [sweep: 10–40, step 2]
input double BB_MULT = 2.0;  // BB Multiplier (sigma)      [sweep: 1.5–3.0, step 0.25]

//=== Inputs: State Machine (FIXED at Stage 1) =======================
input group "=== State Machine [FIXED — do not sweep] ==="
input int    ARMED_EXPIRY = 48;  // ARMED timeout (M30 bars) ≈ 24h — safety guardrail only
                                  // barCount resets on every new extreme, so expiry only
                                  // accumulates during flat directionless price action.

//=== Inputs: Exit Engine (ONE VALUE PER RUN) ========================
input group "=== Exit Engine [set per run — do not sweep here] ==="
input double TP_R_MULT = 1.5;  // Take profit (× R)  [runs: 1.1 / 1.4 / 1.7 / 2.0 / 2.3]

//=== Inputs: SL Buffer (FIXED at Stage 1) ===========================
input group "=== SL Buffer [FIXED — do not sweep] ==="
input int    ATR_LEN      = 14;    // D1 ATR period (Wilder standard)
input double ATR_MULT     = 0.15;  // D1 ATR multiplier for SL buffer
                                    // D1 ATR on AUDUSD ≈ 50–80 pips → buffer ≈ 7.5–12 pips
input double ATR_MIN_PIPS = 10.0;  // Minimum SL buffer floor (pips)

//=== Inputs: Risk & Sizing ==========================================
input group "=== Risk & Sizing ==="
input double ACCOUNT_RISK = 100.0;  // Risk per trade ($ USD)
input double MAX_LOT_CAP  = 2.75;   // Maximum lot size cap

//=== Inputs: System =================================================
input group "=== System ==="
input int  MAGIC       = 20260921;  // Order identifier (ST2 D1/M30)
input bool VERBOSE_BAR = false;     // Bar-level debug logging


//--- Indicator handles
int g_bbHandle  = INVALID_HANDLE;
int g_atrHandle = INVALID_HANDLE;

//--- Bar tracking (M30)
datetime g_lastM30Time = 0;
bool     g_scanDone    = false;

//--- FSM state
int    g_state     = STATE_IDLE;
int    g_direction = 0;       // +1 = bull setup (lower pierce), -1 = bear setup (upper pierce)
double g_slAnchor  = 0.0;    // most extreme M30 wick seen during ARMED window
int    g_barCount  = 0;       // M30 bars elapsed since last new extreme in ARMED window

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
//  CalcLots
//  Dollar-risk sizing. Fully TF-agnostic — unchanged from ST1.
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
//  SL anchored to most extreme M30 wick in ARMED window + D1 ATR buffer.
//  TP fixed at TP_R_MULT × rDist. Recalculated from confirmed fill.
//  Unchanged from ST1 except SL buffer is now derived from D1 ATR.
//+------------------------------------------------------------------+
void PlaceOrder(string ts, double slBuffer)
{
    if(g_tradeActive)
    {
        Print(ts, "  [ORDER BLOCKED] trade already active — skipping");
        return;
    }

    // Apply D1 ATR minimum pip floor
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
              ? g_trade.Buy (lots, _Symbol, ask, sl, tp, "BB_ST2 Long")
              : g_trade.Sell(lots, _Symbol, bid, sl, tp, "BB_ST2 Short");

    if(ok)
    {
        g_tradeActive    = true;
        g_tradeDirection = g_direction;
        g_ticket         = g_trade.ResultOrder();     // ST1 fix: ResultOrder() not ResultPosition()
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
//  FindExitPrice
//  Unchanged from ST1 — TF-agnostic deal history scan.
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
//  Exit detection only. BE logic removed (no trailing in signal test).
//  Unchanged from ST1 — TF-agnostic.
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
//  ProcessFSM — 3-state BB-only machine
//
//  Pierce:    M30 bar wick (LOW/HIGH) vs D1 BB (position 1).
//  slAnchor:  most extreme M30 wick seen in ARMED window.
//  Priority:  newExtreme beats reversalBar — a bar making a new
//             extreme never triggers entry regardless of its close.
//  barCount:  resets on every new extreme; expiry only accumulates
//             during flat directionless price with no new extremes.
//
//  Parameters d1Upper / d1Lower are from last CLOSED D1 bar
//  (CopyBuffer position 1). They are fixed for the full trading day.
//
//  Returns true only when a reversal bar fires and a trade should
//  be placed at bar N+1 open.
//+------------------------------------------------------------------+
bool ProcessFSM(string ts,
                double barHigh,  double barLow,
                double barOpen,  double barClose,
                double d1Upper,  double d1Lower)
{
    // Pierce: M30 bar wick crosses D1 band
    bool pierceBull   = (d1Lower > 0.0 && barLow  < d1Lower);
    bool pierceBear   = (d1Upper > 0.0 && barHigh > d1Upper);

    // Reversal: 30min bar closes in MR direction (non-doji)
    bool reversalBull = (barClose > barOpen);
    bool reversalBear = (barClose < barOpen);

    bool entryFired   = false;

    //-- LOCKED -------------------------------------------------------
    if(g_state == STATE_LOCKED)
    {
        // Reset when: (1) no active trade AND (2) price returned inside D1 bands
        bool closeInside = (d1Lower > 0.0 && d1Upper > 0.0) &&
                           (barClose > d1Lower) && (barClose < d1Upper);

        if(closeInside && !g_tradeActive)
        {
            if(VERBOSE_BAR)
                Print(ts, "  [LOCKED→IDLE]  no trade, M30 close inside D1 bands");
            g_state     = STATE_IDLE;
            g_direction = 0;
            g_slAnchor  = 0.0;
            g_barCount  = 0;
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
            g_state     = STATE_ARMED;
            if(VERBOSE_BAR)
                Print(ts, "  [IDLE→ARMED BULL]  SL_anchor=",
                      DoubleToString(g_slAnchor, 5),
                      "  D1_lower=", DoubleToString(d1Lower, 5));
        }
        else if(pierceBear)
        {
            g_direction = -1;
            g_slAnchor  = barHigh;   // anchor = pierce bar M30 high (wick)
            g_barCount  = 0;
            g_state     = STATE_ARMED;
            if(VERBOSE_BAR)
                Print(ts, "  [IDLE→ARMED BEAR]  SL_anchor=",
                      DoubleToString(g_slAnchor, 5),
                      "  D1_upper=", DoubleToString(d1Upper, 5));
        }
        return false;
    }

    //-- ARMED --------------------------------------------------------
    if(g_state == STATE_ARMED)
    {
        bool newExtreme = (g_direction ==  1 && barLow  < g_slAnchor) ||
                          (g_direction == -1 && barHigh > g_slAnchor);

        bool reversalBar = (g_direction ==  1 && reversalBull) ||
                           (g_direction == -1 && reversalBear);

        if(newExtreme)
        {
            // New extreme: update anchor, reset barCount, stay ARMED
            // This prevents expiry from accumulating during extension legs
            double newAnchor = (g_direction == 1) ? barLow : barHigh;
            if(VERBOSE_BAR)
                Print(ts, "  [ARMED: EXTREME]  old=", DoubleToString(g_slAnchor, 5),
                      " → new=", DoubleToString(newAnchor, 5),
                      "  bar=", g_barCount, "/", ARMED_EXPIRY);
            g_slAnchor = newAnchor;
            g_barCount = 0;
        }
        else if(reversalBar)
        {
            // First reversal bar that is not a new extreme → entry trigger
            string dirStr = (g_direction == 1) ? "BULL" : "BEAR";
            Print(ts, "  [ARMED→LOCKED]  *** REVERSAL BAR ", dirStr,
                  " — entry at next M30 bar open ***");
            Print(ts, "    anchor=", DoubleToString(g_slAnchor, 5),
                  "  close=",       DoubleToString(barClose, 5),
                  "  open=",        DoubleToString(barOpen, 5),
                  "  bar=",         g_barCount, "/", ARMED_EXPIRY);
            g_state    = STATE_LOCKED;
            entryFired = true;
        }
        else if(g_barCount >= ARMED_EXPIRY)
        {
            // Timeout: no new extreme and no reversal bar for ARMED_EXPIRY M30 bars
            // Move to LOCKED with no trade — await band containment before IDLE
            if(VERBOSE_BAR)
                Print(ts, "  [ARMED→LOCKED]  EXPIRED (", ARMED_EXPIRY,
                      " M30 bars ≈ 24h) — no reversal bar, no entry");
            g_state = STATE_LOCKED;
        }
        else
        {
            g_barCount++;
            if(VERBOSE_BAR)
                Print(ts, "  [ARMED]  bar=", g_barCount, "/", ARMED_EXPIRY,
                      "  anchor=", DoubleToString(g_slAnchor, 5),
                      "  dir=",    (g_direction == 1 ? "BULL" : "BEAR"));
        }
    }

    return entryFired;
}


//+------------------------------------------------------------------+
//  OnInit
//+------------------------------------------------------------------+
int OnInit()
{
    // D1 Bollinger Bands — buffer 0: middle, 1: upper, 2: lower
    g_bbHandle  = iBands(_Symbol, PERIOD_D1, BB_LEN, 0, BB_MULT, PRICE_CLOSE);
    // D1 ATR — for SL buffer proportionate to daily volatility
    g_atrHandle = iATR(_Symbol, PERIOD_D1, ATR_LEN);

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
    Print("MR+ME — Stage 1 Signal Test v2 (BB Pierce Only) | ", _Symbol, " M30");
    Print("Anchor TF: D1  |  Pierce: M30 bar wick vs D1 BB (position 1)");
    Print("BB: ", BB_LEN, " / ", DoubleToString(BB_MULT, 2),
          "  D1 ATR: ", ATR_LEN, " × ", DoubleToString(ATR_MULT, 2),
          " (floor: ", DoubleToString(ATR_MIN_PIPS, 1), " pips)",
          "  TP: ", DoubleToString(TP_R_MULT, 2), "R");
    Print("ARMED_EXPIRY: ", ARMED_EXPIRY, " M30 bars (≈ 24h) — fixed guardrail");
    Print("Filters: ALL OFF");
    Print("OnTester: WR × PF | min 50 trades | no PF floor");
    Print("IS period: 01 Jan 2015 – 31 Dec 2024");
    Print("Optimize criterion: Custom max");
    if(MQLInfoInteger(MQL_TESTER))   // ST1 fix: MQL_TESTER not MQL5_TESTER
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
        // This EA is intended for tester use only.
    }

    //-- Fetch D1 BB from last CLOSED D1 bar (position 1) ------------
    // Buffer 1 = upper band, buffer 2 = lower band (MT5 iBands standard)
    // Position 1 = yesterday's confirmed D1 bar — fixed reference for the day.
    double bbU[1], bbL[1];
    if(CopyBuffer(g_bbHandle, 1, 1, 1, bbU) < 1 ||
       CopyBuffer(g_bbHandle, 2, 1, 1, bbL) < 1)
    {
        Print("WARN: D1 BB copy failed at ", TimeToString(closedBarTime));
        return;
    }
    double d1Upper = bbU[0];
    double d1Lower = bbL[0];

    //-- Fetch D1 ATR from last CLOSED D1 bar (position 1) -----------
    double atrBuf[1];
    if(CopyBuffer(g_atrHandle, 0, 1, 1, atrBuf) < 1)
    {
        Print("WARN: D1 ATR copy failed at ", TimeToString(closedBarTime));
        return;
    }
    double slBuffer = atrBuf[0] * ATR_MULT;
    // ATR_MIN_PIPS floor applied inside PlaceOrder()

    //-- Fetch closed M30 bar OHLC (position 1 = last closed M30 bar)
    double barHigh  = iHigh (_Symbol, PERIOD_M30, 1);
    double barLow   = iLow  (_Symbol, PERIOD_M30, 1);
    double barOpen  = iOpen (_Symbol, PERIOD_M30, 1);
    double barClose = iClose(_Symbol, PERIOD_M30, 1);

    string ts = TimeToString(closedBarTime, TIME_DATE | TIME_MINUTES);

    //-- Trade management: exit detection (called before FSM) ---------
    // Setting g_tradeActive=false here allows LOCKED→IDLE to fire
    // on the same bar the trade closes if price is also inside bands.
    CheckPositionStatus(ts);

    //-- FSM ----------------------------------------------------------
    bool entryFired = ProcessFSM(ts,
                                  barHigh, barLow,
                                  barOpen, barClose,
                                  d1Upper, d1Lower);

    //-- Place order at bar N+1 open if entry fired -------------------
    if(entryFired && !g_tradeActive)
        PlaceOrder(ts, slBuffer);
}


//+------------------------------------------------------------------+
//  OnTester — custom optimisation criterion
//
//  Returns WR × PF when total trades ≥ 50, else 0.
//  Minimum of 50 trades reflects D1 signal frequency (~2–6/month).
//  Over the 10-year IS period, restrictive parameter combinations
//  (wide bands, long periods) may fall below 50 — those sets return 0.
//
//  NO PF floor — sub-1.0 results are valid for Stage 1 inspection.
//  The optimiser maximises across the full surface including
//  negative-edge territory. Inspect the full distribution;
//  do not rely on the optimiser to filter bad results.
//
//  Pass/fail criteria (applied manually after each TP run):
//    PF cluster ≥ 0.90          → proceed to Stage 2
//    PF cluster 0.85–0.90       → soft concern, review entry structure
//    PF cluster < 0.85          → kill condition for this pair / anchor TF
//
//  "PF cluster" = contiguous region of BB_LEN × BB_MULT combinations
//  meeting threshold, visible across the majority of TP runs.
//  A single isolated peak is not a cluster.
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