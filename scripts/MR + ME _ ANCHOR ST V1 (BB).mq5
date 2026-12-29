//+------------------------------------------------------------------+
//|  MR_ME_BB_ST1.mq5                                                |
//|  Stage 1 Signal Test — BB Pierce Anchor (BB-only)                |
//|  MR+ME Strategy                                                  |
//|                                                                  |
//|  STRIPPED FROM: MR_ME_Module5.mq5 (confirmed baseline)          |
//|  REMOVED:  VD logic, CMO logic, PRIMED state                    |
//|            All filters (SMA, band-walk, consolidation)           |
//|            Notifications (SendNotification)                      |
//|            Breakeven logic                                        |
//|            ScanHistory (live warm-up, not needed for tester)     |
//|            PF_GATE (no PF floor in signal testing)               |
//|                                                                  |
//|  FSM (3-state):                                                  |
//|    IDLE  → ARMED:          H1 BB pierce on closed M5 bar         |
//|    ARMED → ARMED:          new extreme — update anchor, reset cnt |
//|    ARMED → LOCKED (entry): first reversal candle                 |
//|                            bull setup: close > open              |
//|                            bear setup: close < open              |
//|                            doji (close == open) skipped          |
//|    ARMED → LOCKED (expire):ARMED_EXPIRY bars, no reversal bar    |
//|    LOCKED → IDLE:          !tradeActive AND barClose inside bands |
//|                                                                  |
//|  ENTRY:  bar N+1 open — order placed at current ask/bid          |
//|          when reversal bar N is confirmed on new M5 tick          |
//|  SL:     slAnchor ± max(ATR_14 × ATR_MULT, ATR_MIN_PIPS)        |
//|          anchored to ARMED extreme, STATIC through LOCKED         |
//|  TP:     fixed at TP_R_MULT × rDist — no trailing, no BE        |
//|                                                                  |
//|  SWEEP:  BB_LEN, BB_MULT, TP_R_MULT (test 1.1 / 1.5 / 2.0)    |
//|  FIXED:  ARMED_EXPIRY=24, ATR_LEN=14, ATR_MULT=0.15,            |
//|          ATR_MIN_PIPS=10.0 (AUDUSD floor)                        |
//|                                                                  |
//|  OnTester: WR × PF when trades ≥ 30, else 0.                    |
//|            No PF floor. Set criterion to "Custom max".           |
//|                                                                  |
//|  CONFIRMED BUG FIXES (carried from baseline):                    |
//|    - MQL_TESTER (not MQL5_TESTER)                                |
//|    - ResultOrder() (not ResultPosition())                         |
//|    - ATR pip floor in PlaceOrder()                                |
//|    - TP recalculated from confirmed fill price                    |
//+------------------------------------------------------------------+
#property copyright "MR+ME Signal Test Stage 1"
#property version   "1.00"

#include <Trade\Trade.mqh>

//--- State constants (STATE_PRIMED removed — not used in Stage 1)
#define STATE_IDLE    0
#define STATE_ARMED   1
#define STATE_LOCKED  3

//=== Inputs: Bollinger Bands (SWEPT) ================================
input group "=== Bollinger Bands [SWEPT] ==="
input int    BB_LEN  = 20;   // BB Length (H1 bars)      [default: 20]
input double BB_MULT = 2.0;  // BB Multiplier (sigma)    [default: 2.0]

//=== Inputs: State Machine (FIXED at Stage 1) =======================
input group "=== State Machine [FIXED — do not sweep] ==="
input int    ARMED_EXPIRY = 24;  // ARMED timeout (M5 bars) — safety guardrail

//=== Inputs: Exit Engine (SWEPT) ====================================
input group "=== Exit Engine [SWEPT] ==="
input double TP_R_MULT = 1.5;  // Take profit (× R)  [test: 1.1 / 1.5 / 2.0]

//=== Inputs: SL Buffer (FIXED at Stage 1) ===========================
input group "=== SL Buffer [FIXED — do not sweep] ==="
input int    ATR_LEN      = 14;    // ATR length (H1 bars)  [Wilder standard]
input double ATR_MULT     = 0.15;  // ATR multiplier for SL buffer
input double ATR_MIN_PIPS = 10.0;  // Minimum SL floor (pips)

//=== Inputs: Risk & Sizing ==========================================
input group "=== Risk & Sizing ==="
input double ACCOUNT_RISK = 100.0;  // Risk per trade ($ USD)
input double MAX_LOT_CAP  = 2.75;   // Maximum lot size cap

//=== Inputs: System =================================================
input group "=== System ==="
input int  MAGIC       = 20250601;  // Order identifier (ST1)
input bool VERBOSE_BAR = false;     // Bar-level debug logging


//--- Indicator handles
int g_bbHandle  = INVALID_HANDLE;
int g_atrHandle = INVALID_HANDLE;

//--- Bar tracking
datetime g_lastM5Time = 0;
bool     g_scanDone   = false;

//--- FSM state
int    g_state     = STATE_IDLE;
int    g_direction = 0;       // +1 = bull setup (lower pierce), -1 = bear setup (upper pierce)
double g_slAnchor  = 0.0;    // most extreme price seen during ARMED window
int    g_barCount  = 0;       // bars elapsed in current ARMED window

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
//  CalcLots — identical to baseline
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
//  SL anchored to ARMED extreme + ATR buffer (pip floor applied).
//  TP fixed at TP_R_MULT × rDist — no trailing, no BE.
//  Carries confirmed bug fixes from baseline.
//+------------------------------------------------------------------+
void PlaceOrder(string ts, double slBuffer)
{
    if(g_tradeActive)
    {
        Print(ts, "  [ORDER BLOCKED] trade already active — skipping");
        return;
    }

    // Apply ATR minimum pip floor (baseline fix — mirrors max(h1_atr*mult, pip_floor) in TV)
    double pipFloor = ATR_MIN_PIPS * _Point * 10.0;
    slBuffer = MathMax(slBuffer, pipFloor);

    double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
    double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);

    // Entry estimate: ask for long, bid for short (bar N+1 open proxy)
    double entryEst = (g_direction == 1) ? ask : bid;

    // SL: anchor is most extreme price in ARMED window, buffer applied outward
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
              ? g_trade.Buy (lots, _Symbol, ask, sl, tp, "BB_ST1 Long")
              : g_trade.Sell(lots, _Symbol, bid, sl, tp, "BB_ST1 Short");

    if(ok)
    {
        g_tradeActive    = true;
        g_tradeDirection = g_direction;
        g_ticket         = g_trade.ResultOrder();         // baseline fix: ResultOrder() not ResultPosition()
        g_entryPrice     = g_trade.ResultPrice();
        if(g_entryPrice < _Point && PositionSelectByTicket(g_ticket))
            g_entryPrice = PositionGetDouble(POSITION_PRICE_OPEN);
        g_slPrice        = sl;

        // Recalculate TP from confirmed fill price (handles slippage)
        g_rDist   = MathAbs(g_entryPrice - g_slPrice);
        g_tpPrice = (g_direction == 1) ? g_entryPrice + TP_R_MULT * g_rDist
                                        : g_entryPrice - TP_R_MULT * g_rDist;

        // Adjust if fill differed from estimate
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
//  FindExitPrice — identical to baseline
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
//  CheckPositionStatus — exit detection only
//  BE logic removed (no trailing in signal test).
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

        // Reset trade globals — FSM will handle LOCKED→IDLE on next bar check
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
//  IDLE: no trade, price inside bands.
//  ARMED: tracking extension leg after BB pierce.
//  LOCKED: trade active, OR setup expired (no entry), awaiting reset.
//
//  Priority in ARMED: newExtreme beats reversalBar.
//  A bar that makes a new extreme AND closes in direction
//  is treated as an extreme update, NOT an entry signal.
//
//  Returns true only when a reversal bar fires and trade should
//  be placed on bar N+1 open.
//+------------------------------------------------------------------+
bool ProcessFSM(string ts,
                double barHigh,  double barLow,
                double barOpen,  double barClose,
                double h1Upper,  double h1Lower)
{
    bool pierceBull   = (h1Lower > 0.0 && barLow  < h1Lower);
    bool pierceBear   = (h1Upper > 0.0 && barHigh > h1Upper);
    bool reversalBull = (barClose > barOpen);  // first bull candle = entry signal for lower-pierce setup
    bool reversalBear = (barClose < barOpen);  // first bear candle = entry signal for upper-pierce setup
    bool entryFired   = false;

    //-- LOCKED -------------------------------------------------------
    if(g_state == STATE_LOCKED)
    {
        // Both conditions required for reset:
        // (1) No active trade — TP/SL hit, or no trade was ever placed (expiry path)
        // (2) Price has returned inside H1 BB bands
        bool closeInside = (h1Lower > 0.0 && h1Upper > 0.0) &&
                           (barClose > h1Lower) && (barClose < h1Upper);

        if(closeInside && !g_tradeActive)
        {
            if(VERBOSE_BAR)
                Print(ts, "  [LOCKED→IDLE]  no trade, price inside bands");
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
            g_slAnchor  = barLow;    // initial anchor = pierce bar low
            g_barCount  = 0;
            g_state     = STATE_ARMED;
            if(VERBOSE_BAR)
                Print(ts, "  [IDLE→ARMED BULL]  SL_anchor=",
                      DoubleToString(g_slAnchor, 5),
                      "  H1_lower=", DoubleToString(h1Lower, 5));
        }
        else if(pierceBear)
        {
            g_direction = -1;
            g_slAnchor  = barHigh;   // initial anchor = pierce bar high
            g_barCount  = 0;
            g_state     = STATE_ARMED;
            if(VERBOSE_BAR)
                Print(ts, "  [IDLE→ARMED BEAR]  SL_anchor=",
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

        // Reversal bar: closes in MR direction (not a doji)
        bool reversalBar = (g_direction ==  1 && reversalBull) ||
                           (g_direction == -1 && reversalBear);

        if(newExtreme)
        {
            // New extreme takes priority over reversal — update anchor, stay ARMED
            double newAnchor = (g_direction == 1) ? barLow : barHigh;
            if(VERBOSE_BAR)
                Print(ts, "  [ARMED: EXTREME]  old=", DoubleToString(g_slAnchor, 5),
                      " → new=", DoubleToString(newAnchor, 5),
                      "  bar=", g_barCount, "/", ARMED_EXPIRY);
            g_slAnchor = newAnchor;
            g_barCount = 0;  // reset count on new extreme
        }
        else if(reversalBar)
        {
            // Entry trigger: first reversal candle that is not a new extreme
            string dirStr = (g_direction == 1) ? "BULL" : "BEAR";
            Print(ts, "  [ARMED→LOCKED]  *** REVERSAL BAR ", dirStr,
                  " — entry at next bar open ***");
            Print(ts, "    anchor=", DoubleToString(g_slAnchor, 5),
                  "  close=",       DoubleToString(barClose, 5),
                  "  open=",        DoubleToString(barOpen, 5),
                  "  bar=",         g_barCount, "/", ARMED_EXPIRY);
            g_state    = STATE_LOCKED;
            entryFired = true;
        }
        else if(g_barCount >= ARMED_EXPIRY)
        {
            // Timeout: no reversal bar appeared in ARMED_EXPIRY bars
            // Move to LOCKED with no trade — await band containment before IDLE
            if(VERBOSE_BAR)
                Print(ts, "  [ARMED→LOCKED]  EXPIRED (", ARMED_EXPIRY,
                      " bars) — no reversal bar, no entry");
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
    // H1 Bollinger Bands — buffer 0: middle, 1: upper, 2: lower
    g_bbHandle  = iBands(_Symbol, PERIOD_H1, BB_LEN, 0, BB_MULT, PRICE_CLOSE);
    // H1 ATR — for SL buffer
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
    Print("MR+ME — Stage 1 Signal Test (BB Pierce Only) | ", _Symbol, " M5");
    Print("BB: ", BB_LEN, " / ", DoubleToString(BB_MULT, 2),
          "  ATR: ", ATR_LEN, " × ", DoubleToString(ATR_MULT, 2),
          " (floor: ", DoubleToString(ATR_MIN_PIPS, 1), " pips)",
          "  TP: ", DoubleToString(TP_R_MULT, 2), "R");
    Print("ARMED_EXPIRY: ", ARMED_EXPIRY, " bars (fixed)");
    Print("Filters: ALL OFF");
    Print("OnTester: WR × PF | min 30 trades | no PF floor");
    Print("Optimize criterion: Custom max");
    if(MQLInfoInteger(MQL_TESTER))  // baseline fix: MQL_TESTER not MQL5_TESTER
        Print("MODE: Strategy Tester — FSM starts IDLE on first bar");
    else
        Print("MODE: Live/Demo — FSM starts IDLE on first M5 bar (no historical scan)");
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
    //-- M5 bar close detection (identical to baseline) ---------------
    datetime currentM5Time = iTime(_Symbol, PERIOD_M5, 0);
    if(currentM5Time == g_lastM5Time) return;

    datetime closedBarTime = g_lastM5Time;
    g_lastM5Time = currentM5Time;
    if(closedBarTime == 0) return;  // first tick — no closed bar yet

    //-- One-time init flag -------------------------------------------
    if(!g_scanDone)
    {
        g_scanDone = true;
        // Strategy Tester: FSM starts from IDLE — no historical scan needed.
        // Live mode would require a warm-up scan; not implemented in ST1
        // as this EA is intended only for tester use.
    }

    //-- Fetch H1 BB (last CLOSED H1 bar = position 1) ---------------
    // Buffer 1 = upper band, buffer 2 = lower band (MT5 iBands standard)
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

    //-- Fetch closed M5 bar OHLC (position 1 = last closed bar) -----
    double barHigh  = iHigh (_Symbol, PERIOD_M5, 1);
    double barLow   = iLow  (_Symbol, PERIOD_M5, 1);
    double barOpen  = iOpen (_Symbol, PERIOD_M5, 1);
    double barClose = iClose(_Symbol, PERIOD_M5, 1);

    string ts = TimeToString(closedBarTime, TIME_DATE | TIME_MINUTES);

    //-- Trade management: exit detection (called before FSM) ---------
    // Setting g_tradeActive=false here allows LOCKED→IDLE to fire
    // on the same bar the trade closes, if price is also inside bands.
    CheckPositionStatus(ts);

    //-- FSM ----------------------------------------------------------
    bool entryFired = ProcessFSM(ts,
                                  barHigh, barLow,
                                  barOpen, barClose,
                                  h1Upper, h1Lower);

    //-- Place order at bar N+1 open if entry fired -------------------
    if(entryFired && !g_tradeActive)
        PlaceOrder(ts, slBuffer);
}


//+------------------------------------------------------------------+
//  OnTester — custom optimisation criterion
//
//  Returns WR × PF when total trades ≥ 30, else 0.
//  NO PF floor — sub-1.0 results are valid for Stage 1 inspection.
//  The optimizer maximises across the full surface including
//  negative-edge territory. Inspect the full distribution; do not
//  rely on the optimizer to filter bad results for you.
//
//  Pass/fail criteria (applied manually after run):
//    PF cluster ≥ 0.90  → proceed to Stage 2
//    PF cluster 0.75–0.90 → soft concern, review entry definition
//    PF cluster < 0.75  → kill condition for this pair
//+------------------------------------------------------------------+
double OnTester()
{
    double totalTrades  = TesterStatistics(STAT_TRADES);
    double profitTrades = TesterStatistics(STAT_PROFIT_TRADES);
    double pf           = TesterStatistics(STAT_PROFIT_FACTOR);

    if(totalTrades < 30.0) return 0.0;  // statistical floor — discard under-sampled sets

    double wr = profitTrades / totalTrades;
    return wr * pf;
}