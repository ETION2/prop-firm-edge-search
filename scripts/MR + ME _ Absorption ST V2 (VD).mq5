//+------------------------------------------------------------------+
//|  MR_ME_VD_ST2.mq5                                                |
//|  Stage 2 Signal Test — BB Pierce + Volume Delta Absorption       |
//|  MR+ME Strategy                                                  |
//|                                                                  |
//|  BUILDS ON: MR_ME_BB_ST1.mq5 (confirmed S1 baseline)           |
//|                                                                  |
//|  WHAT CHANGES FROM STAGE 1:                                      |
//|    + CalcVD(): M1 sub-bar volume decomposed into net delta        |
//|    + VD_FLOOR input: min |delta|/volume% (swept, default 13.0)  |
//|    + ARMED_EXPIRY: now swept (was fixed in S1 at 24 M5 bars)    |
//|    + ARMED entry trigger: VD absorption bar (not plain reversal) |
//|    + ATR_MIN_PIPS: 5.0 (reduced from S1's 10.0)                |
//|                                                                  |
//|  WHAT STAYS THE SAME AS STAGE 1:                                |
//|    - 3-state FSM: IDLE(0) / ARMED(1) / LOCKED(3)               |
//|    - H1 BB pierce detection via bar high/low (not close)        |
//|    - Walk-and-stay on new extremes (reset anchor + barCount)    |
//|    - LOCKED → IDLE: !tradeActive AND M5 close inside bands      |
//|    - ATR-based SL, fixed TP, no trailing, no BE                 |
//|    - OnTester: WR × PF | 30-trade floor | no PF gate            |
//|    - All filters OFF (signal testing mode)                       |
//|                                                                  |
//|  FSM (3-state):                                                  |
//|    IDLE  → ARMED:            H1 BB pierce (bar high/low)         |
//|    ARMED → ARMED:            new extreme — update anchor, reset  |
//|    ARMED → LOCKED (entry):   VD absorption bar confirmed:        |
//|                              bull setup: close > open            |
//|                                          net delta < 0           |
//|                                          |delta|/vol >= VD_FLOOR |
//|                              bear setup: close < open            |
//|                                          net delta > 0           |
//|                                          |delta|/vol >= VD_FLOOR |
//|    ARMED → LOCKED (expired): ARMED_EXPIRY bars, no absorption   |
//|    LOCKED → IDLE:            !tradeActive AND close inside bands  |
//|                                                                  |
//|  VD CALCULATION (per closed M5 bar):                            |
//|    5 M1 sub-bars: bullish close = +tick_volume (bullish delta)  |
//|                    bearish close = -tick_volume (bearish delta)  |
//|                    doji (close==open) = 0                        |
//|    Net delta = algebraic sum across all M1 sub-bars              |
//|    Ratio     = |net delta| / total tick_volume × 100 (%)        |
//|                                                                  |
//|  SWEPT INPUTS:                                                   |
//|    BB_LEN, BB_MULT, TP_R_MULT, VD_FLOOR, ARMED_EXPIRY          |
//|  FIXED INPUTS (do not sweep):                                    |
//|    ATR_LEN=14, ATR_MULT=0.15, ATR_MIN_PIPS=5.0                 |
//|                                                                  |
//|  OnTester: WR × PF when trades >= 30, else 0.                  |
//|            Set criterion to "Custom max".                         |
//|                                                                  |
//|  S2 PROCEED / KILL THRESHOLDS (apply manually post-sweep):      |
//|    PF >= 1.2  → proceed to Stage 3 (CMO layer)                  |
//|    PF 1.1–1.2 → soft hold — review cluster stability            |
//|    PF < 1.1   → try alternative signal; VD not contributing     |
//+------------------------------------------------------------------+
#property copyright "MR+ME Signal Test Stage 2"
#property version   "1.00"

#include <Trade\Trade.mqh>

//--- State constants (STATE_PRIMED not used in Stage 2)
#define STATE_IDLE    0
#define STATE_ARMED   1
#define STATE_LOCKED  3

//=== Inputs: Bollinger Bands (SWEPT) ================================
input group "=== Bollinger Bands [SWEPT] ==="
input int    BB_LEN  = 34;   // BB Length (H1 bars)      [S1 locked: 34]
input double BB_MULT = 2.5;  // BB Multiplier (sigma)    [S1 locked: 2.5 / sensitivity: 2.6]

//=== Inputs: State Machine (SWEPT in Stage 2) =======================
input group "=== State Machine [SWEPT] ==="
input int    ARMED_EXPIRY = 15;    // ARMED timeout (M5 bars)     [sweep: 5–30, step 5]
input double VD_FLOOR     = 13.0;  // Absorption: min delta % vol [sweep: 5.0–30.0, step 5]

//=== Inputs: Exit Engine (SWEPT) ====================================
input group "=== Exit Engine [SWEPT] ==="
input double TP_R_MULT = 1.5;  // Take profit (x R) [discrete: 1.1 / 1.5 / 2.0 / 2.5]

//=== Inputs: SL Buffer (FIXED in Stage 2) ===========================
input group "=== SL Buffer [FIXED — do not sweep] ==="
input int    ATR_LEN      = 14;   // ATR length (H1 bars)   [Wilder standard]
input double ATR_MULT     = 0.15; // ATR multiplier for SL buffer
input double ATR_MIN_PIPS = 5.0;  // Minimum SL floor (pips) [5.0 in S2, was 10.0 in S1]

//=== Inputs: Risk & Sizing ==========================================
input group "=== Risk & Sizing ==="
input double ACCOUNT_RISK = 100.0;  // Risk per trade ($ USD)
input double MAX_LOT_CAP  = 2.75;   // Maximum lot size cap

//=== Inputs: System =================================================
input group "=== System ==="
input int  MAGIC       = 20250602;  // Order identifier (ST2)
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
int    g_barCount  = 0;       // bars elapsed since last extreme in ARMED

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
//  CalcVD — Volume delta from M1 sub-bars within one M5 bar
//
//  m5BarTime:     open time of the closed M5 bar
//  m5NextBarTime: open time of the new current M5 bar
//  out_ratio:     |net delta| / total tick_volume * 100 (%)
//  Returns:       signed net delta
//                   positive = net bullish (buyers dominated volume)
//                   negative = net bearish (sellers dominated volume)
//
//  Logic: each M1 bar classified 100% by its close direction.
//  Tick volume used as proxy (no central exchange in Forex).
//  Matches CalcVD() in MR_ME_Module5.mq5 (confirmed baseline).
//+------------------------------------------------------------------+
double CalcVD(datetime m5BarTime, datetime m5NextBarTime, double &out_ratio)
{
    // Last M1 bar that closed inside this M5 bar ends one second before
    // the next M5 bar opens
    datetime m1RangeEnd = m5NextBarTime - 60;

    MqlRates m1Rates[];
    double   totalDelta = 0.0;
    long     totalVol   = 0;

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
//  CalcLots — identical to S1 baseline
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
//  PlaceOrder — identical logic to S1, label updated to VD_ST2
//  Entry at bar N+1 open (current ask/bid at time of call).
//  SL anchored to ARMED extreme + ATR buffer (pip floor applied).
//  TP fixed at TP_R_MULT x rDist — no trailing, no BE.
//+------------------------------------------------------------------+
void PlaceOrder(string ts, double slBuffer)
{
    if(g_tradeActive)
    {
        Print(ts, "  [ORDER BLOCKED] trade already active — skipping");
        return;
    }

    // ATR minimum pip floor — mirrors TV's max(h1_atr*mult, pip_floor)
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
              ? g_trade.Buy (lots, _Symbol, ask, sl, tp, "VD_ST2 Long")
              : g_trade.Sell(lots, _Symbol, bid, sl, tp, "VD_ST2 Short");

    if(ok)
    {
        g_tradeActive    = true;
        g_tradeDirection = g_direction;
        g_ticket         = g_trade.ResultOrder();   // confirmed fix: ResultOrder() not ResultPosition()
        g_entryPrice     = g_trade.ResultPrice();
        if(g_entryPrice < _Point && PositionSelectByTicket(g_ticket))
            g_entryPrice = PositionGetDouble(POSITION_PRICE_OPEN);
        g_slPrice        = sl;

        // Recalculate TP from confirmed fill price (handles slippage)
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
//  FindExitPrice — identical to S1 baseline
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
//  BE logic not present (no trailing in signal testing).
//  Identical to S1.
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
//  ProcessFSM — 3-state VD absorption machine
//
//  IDLE:   waiting for H1 BB pierce on M5 bar high/low.
//  ARMED:  tracking extension leg. Scanning for VD absorption bar.
//  LOCKED: trade active, OR setup expired. Awaiting band reset.
//
//  Priority in ARMED (top = highest):
//    1. newExtreme    — walk-and-stay: update anchor, reset barCount
//    2. absSignal     — entry fires: ARMED → LOCKED, trade placed N+1
//    3. expiry        — ARMED → LOCKED, no trade
//    4. default       — barCount++, stay ARMED
//
//  A bar that makes a new extreme cannot simultaneously be
//  an absorption bar: newExtreme has priority.
//
//  Returns true only when absSignal fires and a trade should be
//  placed at bar N+1 open.
//+------------------------------------------------------------------+
bool ProcessFSM(string ts,
                double barHigh,    double barLow,
                double barOpen,    double barClose,
                double h1Upper,    double h1Lower,
                double totalDelta, double deltaRatio)
{
    bool pierceBull  = (h1Lower > 0.0 && barLow  < h1Lower);
    bool pierceBear  = (h1Upper > 0.0 && barHigh > h1Upper);
    bool candleBull  = (barClose > barOpen);
    bool candleBear  = (barClose < barOpen);

    // VD absorption signals:
    // Bull: bar closes bullish despite net bearish volume — sellers failed to push lower
    // Bear: bar closes bearish despite net bullish volume — buyers failed to push higher
    bool sig_abs_bull = candleBull && (totalDelta < 0.0) && (deltaRatio >= VD_FLOOR);
    bool sig_abs_bear = candleBear && (totalDelta > 0.0) && (deltaRatio >= VD_FLOOR);

    bool entryFired  = false;

    //-- LOCKED -------------------------------------------------------
    if(g_state == STATE_LOCKED)
    {
        // Both conditions required for reset to IDLE:
        // (1) No active trade (TP/SL hit, or expiry path — no trade was placed)
        // (2) M5 bar closed inside H1 BB bands
        bool closeInside = (h1Lower > 0.0 && h1Upper > 0.0) &&
                           (barClose > h1Lower) && (barClose < h1Upper);

        if(closeInside && !g_tradeActive)
        {
            if(VERBOSE_BAR)
                Print(ts, "  [LOCKED→IDLE]  no trade, M5 close inside bands");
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
            g_slAnchor  = barLow;   // initial anchor = pierce bar low
            g_barCount  = 0;
            g_state     = STATE_ARMED;
            if(VERBOSE_BAR)
                Print(ts, "  [IDLE→ARMED BULL]  anchor=",
                      DoubleToString(g_slAnchor, 5),
                      "  H1_lower=", DoubleToString(h1Lower, 5));
        }
        else if(pierceBear)
        {
            g_direction = -1;
            g_slAnchor  = barHigh;  // initial anchor = pierce bar high
            g_barCount  = 0;
            g_state     = STATE_ARMED;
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

        bool absSignal  = (g_direction ==  1 && sig_abs_bull) ||
                          (g_direction == -1 && sig_abs_bear);

        if(newExtreme)
        {
            // Walk-and-stay: new extreme takes priority over everything.
            // Update anchor to new low/high, reset barCount, remain ARMED.
            double newAnchor = (g_direction == 1) ? barLow : barHigh;
            if(VERBOSE_BAR)
                Print(ts, "  [ARMED: EXTREME]  old=", DoubleToString(g_slAnchor, 5),
                      " -> new=", DoubleToString(newAnchor, 5),
                      "  bar=", g_barCount, "/", ARMED_EXPIRY);
            g_slAnchor = newAnchor;
            g_barCount = 0;
        }
        else if(absSignal)
        {
            // VD absorption confirmed: entry fires, order placed at N+1 open
            string dirStr  = (g_direction == 1) ? "BULL" : "BEAR";
            string absLabel = (g_direction == 1) ? "BullClose/BearDelta" : "BearClose/BullDelta";
            Print(ts, "  [ARMED->LOCKED]  *** VD ABSORPTION ", dirStr,
                  " — entry at next bar open ***");
            Print(ts, "    type=",     absLabel,
                  "  delta=",          DoubleToString(totalDelta, 0),
                  "  ratio=",          DoubleToString(deltaRatio, 1), "%",
                  "  VD_FLOOR=",       DoubleToString(VD_FLOOR, 1), "%",
                  "  anchor=",         DoubleToString(g_slAnchor, 5),
                  "  bar=",            g_barCount, "/", ARMED_EXPIRY);
            g_state    = STATE_LOCKED;
            entryFired = true;
        }
        else if(g_barCount >= ARMED_EXPIRY)
        {
            // Timeout: ARMED_EXPIRY bars elapsed since last extreme, no absorption
            // Move to LOCKED with no trade — await band containment before IDLE
            if(VERBOSE_BAR)
                Print(ts, "  [ARMED->LOCKED]  EXPIRED (", ARMED_EXPIRY,
                      " bars, no absorption) — no entry");
            g_state = STATE_LOCKED;
        }
        else
        {
            // Default: nothing happened this bar, advance counter
            g_barCount++;
            if(VERBOSE_BAR)
                Print(ts, "  [ARMED]  bar=", g_barCount, "/", ARMED_EXPIRY,
                      "  anchor=", DoubleToString(g_slAnchor, 5),
                      "  dir=",    (g_direction == 1 ? "BULL" : "BEAR"),
                      "  VD_ratio=", DoubleToString(deltaRatio, 1), "%",
                      "  VD_delta=", DoubleToString(totalDelta, 0));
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
    Print("MR+ME — Stage 2 Signal Test (BB + VD Absorption) | ", _Symbol, " M5");
    Print("BB: ", BB_LEN, " / ", DoubleToString(BB_MULT, 2),
          "  ATR: ", ATR_LEN, " x ", DoubleToString(ATR_MULT, 2),
          " (floor: ", DoubleToString(ATR_MIN_PIPS, 1), " pips)",
          "  TP: ", DoubleToString(TP_R_MULT, 2), "R");
    Print("ARMED_EXPIRY: ", ARMED_EXPIRY, " M5 bars [swept]",
          "  VD_FLOOR: ", DoubleToString(VD_FLOOR, 1), "% [swept]");
    Print("Filters: ALL OFF (signal testing mode)");
    Print("OnTester: WR x PF | min 30 trades | no PF gate");
    Print("Optimize criterion: Custom max");
    Print("Proceed threshold: PF >= 1.2 | Hold: 1.1-1.2 | Kill: < 1.1");
    if(MQLInfoInteger(MQL_TESTER))   // confirmed fix: MQL_TESTER not MQL5_TESTER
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
    //-- M5 bar close detection (identical to S1 baseline) ------------
    datetime currentM5Time = iTime(_Symbol, PERIOD_M5, 0);
    if(currentM5Time == g_lastM5Time) return;

    datetime closedBarTime = g_lastM5Time;
    g_lastM5Time = currentM5Time;
    if(closedBarTime == 0) return;  // first tick — no closed bar yet

    //-- One-time init -------------------------------------------------
    if(!g_scanDone)
    {
        g_scanDone = true;
        // Strategy Tester: FSM starts from IDLE.
        // Live mode warm-up scan not implemented — this EA is for tester only.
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

    //-- Fetch H1 ATR (SL buffer base) ---------------------------------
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

    //-- Volume Delta: M1 sub-bar decomposition of the closed M5 bar --
    // closedBarTime = open time of the bar that just closed
    // currentM5Time = open time of the new bar = m5NextBarTime for VD calc
    double deltaRatio = 0.0;
    double totalDelta = CalcVD(closedBarTime, currentM5Time, deltaRatio);

    string ts = TimeToString(closedBarTime, TIME_DATE | TIME_MINUTES);

    //-- Trade management: exit detection (before FSM) -----------------
    // Clears g_tradeActive before LOCKED state checks it,
    // allowing LOCKED→IDLE to fire on the same bar a trade closes.
    CheckPositionStatus(ts);

    //-- FSM -----------------------------------------------------------
    bool entryFired = ProcessFSM(ts,
                                  barHigh,    barLow,
                                  barOpen,    barClose,
                                  h1Upper,    h1Lower,
                                  totalDelta, deltaRatio);

    //-- Place order at bar N+1 open if entry fired --------------------
    if(entryFired && !g_tradeActive)
        PlaceOrder(ts, slBuffer);
}


//+------------------------------------------------------------------+
//  OnTester — custom optimisation criterion
//
//  Returns WR x PF when total trades >= 30, else 0.
//  No PF floor — full distribution visible for manual inspection.
//
//  S2 thresholds (applied manually post-sweep):
//    PF >= 1.2  → proceed to Stage 3 (CMO gate)
//    PF 1.1–1.2 → soft hold — review cluster stability, p-value
//    PF < 1.1   → VD not contributing; review signal or instrument
//
//  Note: with VD filtering, trade count may be substantially lower
//  than S1. If best cluster falls below 50 trades, treat PF and WR
//  as directional signals only — statistical power is limited.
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