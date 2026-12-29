//+------------------------------------------------------------------+
//|  MR_ME_Module5.mq5                                               |
//|  Module 5 — Filters + OnTester()                                 |
//|  AUDUSD MR+ME Strategy                                           |
//|                                                                  |
//|  WHAT THIS ADDS ON TOP OF MODULE 4:                              |
//|    - SMA filter (daily positional bias)                          |
//|    - Band-walk filter (blocks entries during trending H1 price)  |
//|    - Consolidation filter (blocks entries during BB squeeze)     |
//|    - ATR minimum pip floor on SL buffer (M4 omission fixed)     |
//|    - OnTester() ? WR × PF, gated by PF_GATE                     |
//|                                                                  |
//|  BUG FIXES FROM MODULE 4:                                        |
//|    - MQL5_TESTER ? MQL_TESTER  (OnInit + OnTick)                |
//|    - ResultPosition() ? ResultOrder()  (PlaceOrder)             |
//|    - ATR min pip floor added (PlaceOrder)                        |
//|                                                                  |
//|  FILTER DEFAULTS MATCH TV LIVE SETTINGS:                         |
//|    - SMA filter:          ON  (use_d_sma_filter = true)          |
//|    - Band-walk filter:    ON  (use_walk_filter  = true)          |
//|    - Consolidation filter: OFF (use_vol_filter  = false)         |
//|                                                                  |
//|  FILTER LOGIC (mirrors Pine Script exactly):                     |
//|    SMA:      d_close < d_sma ? LONG ok  |  d_close > d_sma ? SHORT ok|
//|    Band-walk: upper_score ? WALK_N ? block SHORT                 |
//|               lower_score ? WALK_N ? block LONG                  |
//|    Consol:   current H1 BW ? Nth?percentile of BW history ? block|
//|                                                                  |
//|  VALIDATION STEPS:                                               |
//|    1. Run with ALL filters OFF  ? must match M4 results exactly  |
//|    2. Enable SMA only           ? trade count drops ~20–35%      |
//|    3. Enable WALK only          ? further drop in trending periods|
//|    4. Enable defaults (SMA+WALK ON, CONSOL OFF)                  |
//|       ? compare IS stats to TV filtered baseline                 |
//|    Journal: watch for [FILTER BLOCK BULL/BEAR] lines to verify  |
//|    filter is firing, and [D1 UPDATE] / [H1 FILTER] for state    |
//+------------------------------------------------------------------+
#property copyright "MR+ME Module 5"
#property version   "1.00"

#include <Trade\Trade.mqh>

//??? State Constants ?????????????????????????????????????????????????
#define STATE_IDLE   0
#define STATE_ARMED  1
#define STATE_PRIMED 2
#define STATE_LOCKED 3

//??? Inputs: Bollinger Bands ?????????????????????????????????????????????????
input group "=== Bollinger Bands ==="
input int    BB_LEN  = 20;    // BB Length (H1 bars)        [lit: 20]
input double BB_MULT = 2.0;   // BB Multiplier (sigma)      [lit: 2.0]

//??? Inputs: State Machine ???????????????????????????????????????????????????
input group "=== State Machine ==="
input int    ARMED_EXPIRY  = 15;    // ARMED phase expiry  (M5 bars)
input double VD_FLOOR      = 13.0;  // Absorption: min delta % of total volume
input int    PRIMED_EXPIRY = 15;    // PRIMED phase expiry (M5 bars)
input int    CMO_LEN       = 5;     // CMO length          (M5 bars)

//??? Inputs: Risk & Sizing ???????????????????????????????????????????????????
input group "=== Risk & Sizing ==="
input double ACCOUNT_RISK = 100.0;  // Risk per trade ($ USD)
input double MAX_LOT_CAP  = 2.75;   // Maximum lot size cap

//??? Inputs: Exit Engine ?????????????????????????????????????????????????????
input group "=== Exit Engine ==="
input double TP_R_MULT = 1.5;   // Take profit (× R)
input double BE_R_MULT = 10.0;  // Breakeven trigger (× R) — effectively disabled at 10.0

//??? Inputs: SL Buffer ???????????????????????????????????????????????????????
input group "=== SL Buffer ==="
input int    ATR_LEN      = 14;    // ATR length (H1 bars)   [Wilder standard]
input double ATR_MULT     = 0.15;  // ATR multiplier
input double ATR_MIN_PIPS = 1.0;   // Minimum floor (pips)

//??? Inputs: Tight Consolidation Filter ??????????????????????????????????????
input group "=== Tight Consolidation Filter ==="
input bool   USE_VOL_FILTER   = false;  // Enable squeeze filter
input int    VOL_LOOKBACK_HRS = 120;    // Lookback window (H1 bars, default = 5 days)
input double VOL_PERCENTILE   = 15.0;   // Squeeze floor (Nth percentile)

//??? Inputs: Daily SMA Filter ????????????????????????????????????????????????
input group "=== Daily SMA Filter ==="
input bool   USE_D_SMA_FILTER = false;  // Enable daily SMA bias filter
input int    SMA_LEN          = 6;      // D1 SMA length (calendar days)

//??? Inputs: Band-Walking Filter ?????????????????????????????????????????????
input group "=== Band-Walking Filter ==="
input bool   USE_WALK_FILTER    = false;  // Enable band-walk filter
input double WALK_INC_THRESHOLD = 0.95;   // Increment threshold (%B)
input double WALK_DEC_THRESHOLD = 0.85;   // Decay threshold (%B)
input int    WALK_N             = 2;      // Activation count (H1 bars)

//??? Inputs: System ??????????????????????????????????????????????????????????
input group "=== System ==="
input int    SCAN_DAYS   = 2;         // VD sub-bar lookback (days)
input int    MAGIC       = 20250101;  // Order identifier
input bool   VERBOSE_BAR = false;     // Bar-level debug logging

//??? Inputs: Optimisation ????????????????????????????????????????????????????
input group "=== Optimisation ==="
input double PF_GATE = 1.0;  // Minimum PF for OnTester to return non-zero
                              // ? set to 1.5 when running stages 5–7

//??? Indicator Handles ???????????????????????????????????????????????
int g_bbHandle  = INVALID_HANDLE;
int g_atrHandle = INVALID_HANDLE;
int g_smaHandle = INVALID_HANDLE;

//??? Bar Tracking ????????????????????????????????????????????????????
datetime g_lastM5Time = 0;
datetime g_lastH1Time = 0;   // NEW: H1 bar tracking for filter updates
datetime g_lastD1Time = 0;   // NEW: D1 bar tracking for SMA filter updates
bool     g_scanDone   = false;

//??? CMO Tracking ????????????????????????????????????????????????????
double g_prevCMO      = 0.0;
bool   g_prevCMOValid = false;

//??? FSM State ???????????????????????????????????????????????????????
int    g_state       = STATE_IDLE;
int    g_direction   = 0;
double g_slAnchor    = 0.0;
int    g_barCount    = 0;
bool   g_primedGate  = false;
bool   g_entrySignal = false;

//??? Trade Management ????????????????????????????????????????????????
CTrade g_trade;
bool   g_tradeActive    = false;
ulong  g_ticket         = 0;
int    g_tradeDirection = 0;
double g_entryPrice     = 0.0;
double g_slPrice        = 0.0;
double g_tpPrice        = 0.0;
double g_rDist          = 0.0;
bool   g_beActive       = false;

//??? Filter State (NEW) ??????????????????????????????????????????????

// D1 SMA filter globals
double g_dClose       = 0.0;
double g_dSMA         = 0.0;
bool   g_dFilterValid = false;

// Band-walk filter globals
double g_h1PercentB     = 0.5;
int    g_upperWalkScore = 0;
int    g_lowerWalkScore = 0;

// Consolidation filter globals
double g_h1BwHistory[];        // rolling array of H1 normalised bandwidth values
int    g_h1BwCount    = 0;     // how many entries are filled (0 ? VOL_LOOKBACK_HRS)
double g_currentH1BW  = 0.0;
bool   g_isConsolidating = false;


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
//  CalcPercentile — linear interpolation, matches TV's
//  array.percentile_linear_interpolation()
//  arr[]:  the data (only first 'count' elements are used)
//  pct:    percentile 0–100
//+------------------------------------------------------------------+
double CalcPercentile(double &arr[], int count, double pct)
{
    if(count <= 0) return 0.0;
    if(count == 1) return arr[0];

    double sorted[];
    ArrayResize(sorted, count);
    ArrayCopy(sorted, arr, 0, 0, count);
    ArraySort(sorted); // ascending: index 0 = minimum

    double rank = (pct / 100.0) * (count - 1);
    int lo = (int)MathFloor(rank);
    int hi = (int)MathCeil(rank);
    if(lo >= count - 1) return sorted[count - 1];
    if(lo == hi)        return sorted[lo];
    double frac = rank - (double)lo;
    return sorted[lo] + frac * (sorted[hi] - sorted[lo]);
}


//+------------------------------------------------------------------+
//  UpdateD1Filter — called once per D1 bar close
//  Fetches yesterday's D1 close and D1 SMA, sets filter globals.
//  Mirrors TV: d_close / d_sma with gaps_on + lookahead_off
//+------------------------------------------------------------------+
void UpdateD1Filter()
{
    double smaBuf[1];
    if(CopyBuffer(g_smaHandle, 0, 1, 1, smaBuf) < 1)
    {
        Print("WARN D1: SMA copy failed — filter not updated");
        return;
    }
    g_dSMA         = smaBuf[0];
    g_dClose       = iClose(_Symbol, PERIOD_D1, 1);
    g_dFilterValid = (g_dSMA > 0.0 && g_dClose > 0.0);

    if(VERBOSE_BAR)
        Print("[D1 UPDATE]  dClose=", DoubleToString(g_dClose, 5),
              "  dSMA=",   DoubleToString(g_dSMA, 5),
              "  LONG_OK=",  (g_dFilterValid && g_dClose < g_dSMA ? "YES" : "NO"),
              "  SHORT_OK=", (g_dFilterValid && g_dClose > g_dSMA ? "YES" : "NO"));
}


//+------------------------------------------------------------------+
//  UpdateH1Filters — called once per H1 bar close
//  Updates band-walk scores and consolidation BW history.
//  Mirrors TV: h1_new_bar block for walk scores + BW history
//+------------------------------------------------------------------+
void UpdateH1Filters()
{
    // ?? H1 BB values (last closed H1 bar = position 1) ?????????????
    double h1UBuf[1], h1MBuf[1], h1LBuf[1];
    if(CopyBuffer(g_bbHandle, 1, 1, 1, h1UBuf) < 1 ||
       CopyBuffer(g_bbHandle, 0, 1, 1, h1MBuf) < 1 ||
       CopyBuffer(g_bbHandle, 2, 1, 1, h1LBuf) < 1)
    {
        Print("WARN H1: BB copy failed — filters not updated");
        return;
    }

    double h1Upper = h1UBuf[0];
    double h1Lower = h1LBuf[0];
    double h1Basis = h1MBuf[0];
    double bwRange = h1Upper - h1Lower;

    // H1 close of the bar that just closed (position 1)
    double h1Close = iClose(_Symbol, PERIOD_H1, 1);

    // ?? %B ?????????????????????????????????????????????????????????
    // %B = (close ? lower) / (upper ? lower)
    // 0.0 = at lower band, 1.0 = at upper band; outside bands ? <0 or >1
    g_h1PercentB = (bwRange > 0.0) ? (h1Close - h1Lower) / bwRange : 0.5;

    // ?? Band-walk scores (mirrors TV exactly) ???????????????????????
    if(USE_WALK_FILTER)
    {
        double lowerInc = 1.0 - WALK_INC_THRESHOLD; // 0.05 (lower band hugging threshold)
        double lowerDec = 1.0 - WALK_DEC_THRESHOLD; // 0.15 (decay threshold for lower score)

        // Upper score: price hugging upper band ? blocks BEAR entries
        if(g_h1PercentB >= WALK_INC_THRESHOLD)
            g_upperWalkScore = (int)MathMin(g_upperWalkScore + 1, 5);
        else if(g_h1PercentB < WALK_DEC_THRESHOLD)
            g_upperWalkScore = (int)MathMax(g_upperWalkScore - 1, 0);
        // else: no change (between DEC and INC thresholds)

        // Lower score: price hugging lower band ? blocks BULL entries
        if(g_h1PercentB <= lowerInc)
            g_lowerWalkScore = (int)MathMin(g_lowerWalkScore + 1, 5);
        else if(g_h1PercentB > lowerDec)
            g_lowerWalkScore = (int)MathMax(g_lowerWalkScore - 1, 0);
        // else: no change
    }

    // ?? Consolidation BW history ????????????????????????????????????
    // Normalised bandwidth = (upper ? lower) / basis (same as TV)
    g_currentH1BW = (h1Basis > 0.0) ? bwRange / h1Basis : 0.0;

    if(USE_VOL_FILTER && g_currentH1BW > 0.0)
    {
        if(g_h1BwCount < VOL_LOOKBACK_HRS)
        {
            g_h1BwHistory[g_h1BwCount] = g_currentH1BW;
            g_h1BwCount++;
        }
        else
        {
            // Rolling shift: drop oldest, append newest (mirrors TV array.shift + push)
            for(int i = 0; i < VOL_LOOKBACK_HRS - 1; i++)
                g_h1BwHistory[i] = g_h1BwHistory[i + 1];
            g_h1BwHistory[VOL_LOOKBACK_HRS - 1] = g_currentH1BW;
        }

        // Re-compute consolidation flag
        int minRequired = (int)MathMin(20, VOL_LOOKBACK_HRS);
        if(g_h1BwCount >= minRequired)
        {
            double bwFloor = CalcPercentile(g_h1BwHistory, g_h1BwCount, VOL_PERCENTILE);
            g_isConsolidating = (g_currentH1BW <= bwFloor);
        }
        else
        {
            g_isConsolidating = false; // not enough history yet
        }
    }
    else if(!USE_VOL_FILTER)
    {
        g_isConsolidating = false;
    }

    if(VERBOSE_BAR)
        Print("[H1 FILTER]  %B=", DoubleToString(g_h1PercentB, 3),
              "  upperScore=", g_upperWalkScore, "/", WALK_N,
              "  lowerScore=", g_lowerWalkScore, "/", WALK_N,
              "  BW=", DoubleToString(g_currentH1BW * 100.0, 3), "%",
              "  CONSOL=", (g_isConsolidating ? "YES" : "NO"));
}


//+------------------------------------------------------------------+
//  FilterCheckIdle — evaluates all filters for a candidate IDLE?ARMED
//  transition. Returns true if entry is ALLOWED; false = blocked.
//  dir: +1 = BULL candidate, -1 = BEAR candidate
//  Prints a reason string when blocked.
//+------------------------------------------------------------------+
bool FilterCheckIdle(string ts, int dir)
{
    // ?? Consolidation ????????????????????????????????????????????????
    bool consOK = !USE_VOL_FILTER || !g_isConsolidating;

    // ?? Band-walk ????????????????????????????????????????????????????
    // BULL blocked by lower_score ? WALK_N (price trending down)
    // BEAR blocked by upper_score ? WALK_N (price trending up)
    bool walkOK;
    if(dir == 1)
        walkOK = !USE_WALK_FILTER || (g_lowerWalkScore < WALK_N);
    else
        walkOK = !USE_WALK_FILTER || (g_upperWalkScore < WALK_N);

    // ?? Daily SMA ????????????????????????????????????????????????????
    // BULL: d_close < d_sma (price at discount ? long ok)
    // BEAR: d_close > d_sma (price at premium ? short ok)
    bool smaOK;
    if(!USE_D_SMA_FILTER)
        smaOK = true;
    else if(!g_dFilterValid)
        smaOK = true; // not enough D1 history yet — allow
    else
        smaOK = (dir == 1) ? (g_dClose < g_dSMA) : (g_dClose > g_dSMA);

    if(consOK && walkOK && smaOK)
        return true;

    // Blocked — print details
    string dirStr  = (dir == 1) ? "BULL" : "BEAR";
    string consStr = consOK ? "OK" : "BLOCK(consol)";
    string walkStr;
    if(walkOK) walkStr = "OK";
    else       walkStr = (dir == 1) ?
                         StringFormat("BLOCK(lowerWalk=%d/%d)", g_lowerWalkScore, WALK_N) :
                         StringFormat("BLOCK(upperWalk=%d/%d)", g_upperWalkScore, WALK_N);
    string smaStr;
    if(smaOK) smaStr = "OK";
    else       smaStr = StringFormat("BLOCK(dClose=%.5f %s dSMA=%.5f)",
                                     g_dClose, (dir == 1 ? ">=" : "<="), g_dSMA);

    Print(ts, "  [FILTER BLOCK ", dirStr, "]",
          "  CONSOL=", consStr,
          "  WALK=",   walkStr,
          "  SMA=",    smaStr);
    return false;
}


//+------------------------------------------------------------------+
//  ProcessFSM — 4-state machine (modified from Module 4)
//  Filters applied at IDLE?ARMED via FilterCheckIdle().
//  Returns true when PRIMED?LOCKED fires via CMO cross (entry bar N).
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
            if(VERBOSE_BAR) Print(ts, "  [LOCKED→IDLE]  M5 closed inside bands");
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
        // ?? Filter check at IDLE?ARMED ??????????????????????????????
        if(pierce_bull && FilterCheckIdle(ts, 1))
        {
            g_direction  = 1;
            g_slAnchor   = barLow;
            g_barCount   = 0;
            g_state      = STATE_ARMED;
            if(VERBOSE_BAR) Print(ts, "  [IDLE→ARMED BULL]  SL_anchor=", DoubleToString(g_slAnchor, 5));
        }
        else if(pierce_bear && FilterCheckIdle(ts, -1))
        {
            g_direction  = -1;
            g_slAnchor   = barHigh;
            g_barCount   = 0;
            g_state      = STATE_ARMED;
            if(VERBOSE_BAR) Print(ts, "  [IDLE→ARMED BEAR]  SL_anchor=", DoubleToString(g_slAnchor, 5));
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
            if(VERBOSE_BAR) Print(ts, "  [ARMED: SL RESET]  old=", DoubleToString(g_slAnchor, 5),
                  " ? new=", DoubleToString(newAnchor, 5),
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
            if(VERBOSE_BAR) Print(ts, "  [ARMED→LOCKED]  EXPIRED (", ARMED_EXPIRY, "/", ARMED_EXPIRY, " bars)");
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
        // Gate check runs unconditionally (mirrors TV — fires every bar when PRIMED)
        if(!g_primedGate)
        {
            if(g_direction ==  1 && cmo < -5.0)
            {
                g_primedGate = true;
                if(VERBOSE_BAR) Print(ts, "  [PRIMED: GATE ON]  CMO=", DoubleToString(cmo, 1),
                      "  (waiting for CMO cross above +5)");
            }
            else if(g_direction == -1 && cmo > 5.0)
            {
                g_primedGate = true;
                if(VERBOSE_BAR) Print(ts, "  [PRIMED: GATE ON]  CMO=", DoubleToString(cmo, 1),
                      "  (waiting for CMO cross below -5)");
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
            if(VERBOSE_BAR) Print(ts, "  [PRIMED?ARMED]  REGRESSION  new_extreme=",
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
            Print(ts, "  [PRIMED?LOCKED]  *** ENTRY SIGNAL ", dirStr, " ***");
            Print(ts, "    SL_anchor=", DoubleToString(g_slAnchor, 5),
                  "  CMO=", DoubleToString(cmo, 1),
                  "  bar=", g_barCount, "/", PRIMED_EXPIRY);
            if(VERBOSE_BAR) Print(ts, "    >>> Placing order at current bar N+1 open <<<");
            g_state     = STATE_LOCKED;
            entryFired  = true;
        }
        else if(g_barCount >= PRIMED_EXPIRY)
        {
            if(VERBOSE_BAR) Print(ts, "  [PRIMED?LOCKED]  EXPIRED (", PRIMED_EXPIRY, "/", PRIMED_EXPIRY, " bars)");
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
//  ScanHistory — identical logic to Module 4, with filters applied
//  at sc_state == STATE_IDLE transitions (using CURRENT filter state
//  as an approximation over SCAN_DAYS window).
//  Skipped automatically in Strategy Tester mode.
//+------------------------------------------------------------------+
void ScanHistory()
{
    Print("????????????????????????????????????????????");
    Print("MR+ME Module 5 | FSM Scan | ", _Symbol, " M5");
    Print("ARMED:", ARMED_EXPIRY, "  PRIMED:", PRIMED_EXPIRY,
          "  CMO:", CMO_LEN, "  VD:", DoubleToString(VD_FLOOR, 1), "%",
          "  Scan:", SCAN_DAYS, " days");
    Print("Filters at scan time:",
          "  SMA=",   (USE_D_SMA_FILTER ? (g_dFilterValid ? (g_dClose < g_dSMA ? "LONG_BIAS" : "SHORT_BIAS") : "NO_DATA") : "OFF"),
          "  WALK_UP=", g_upperWalkScore, "/", WALK_N,
          "  WALK_LO=", g_lowerWalkScore, "/", WALK_N,
          "  CONSOL=", (g_isConsolidating ? "YES" : "NO"));
    Print("????????????????????????????????????????????");

    int scan_bars   = SCAN_DAYS * 288;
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

    int    sc_state        = STATE_IDLE;
    int    sc_direction    = 0;
    double sc_slAnchor     = 0.0;
    int    sc_barCount     = 0;
    bool   sc_primedGate   = false;
    double sc_prevCMO      = 0.0;
    bool   sc_prevCMOValid = false;
    int    entryCount      = 0;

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

        int h1Pos    = iBarShift(_Symbol, PERIOD_H1, m5BarTime, false);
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
                if(VERBOSE_BAR) Print(ts, "  [LOCKED→IDLE]  M5 closed inside bands");
                sc_state = STATE_IDLE; sc_direction = 0; sc_slAnchor = 0.0;
                sc_barCount = 0; sc_primedGate = false;
            }
        }
        else if(sc_state == STATE_IDLE)
        {
            bool consOK    = !USE_VOL_FILTER || !g_isConsolidating;
            bool smaOKBull = !USE_D_SMA_FILTER || !g_dFilterValid || (g_dClose < g_dSMA);
            bool smaOKBear = !USE_D_SMA_FILTER || !g_dFilterValid || (g_dClose > g_dSMA);
            bool walkOKBull = !USE_WALK_FILTER || (g_lowerWalkScore < WALK_N);
            bool walkOKBear = !USE_WALK_FILTER || (g_upperWalkScore < WALK_N);

            if(pierce_bull && consOK && walkOKBull && smaOKBull)
            {
                sc_direction = 1; sc_slAnchor = m5Rates[i].low;
                sc_barCount = 0;  sc_state = STATE_ARMED;
                if(VERBOSE_BAR) Print(ts, "  [IDLE→ARMED BULL]  SL_anchor=", DoubleToString(sc_slAnchor, 5));
            }
            else if(pierce_bear && consOK && walkOKBear && smaOKBear)
            {
                sc_direction = -1; sc_slAnchor = m5Rates[i].high;
                sc_barCount = 0;   sc_state = STATE_ARMED;
                if(VERBOSE_BAR) Print(ts, "  [IDLE→ARMED BEAR]  SL_anchor=", DoubleToString(sc_slAnchor, 5));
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
                if(VERBOSE_BAR) Print(ts, "  [ARMED: SL RESET]  old=", DoubleToString(sc_slAnchor, 5),
                      " → new=", DoubleToString(newA, 5), "  bar=", sc_barCount, "/", ARMED_EXPIRY);
                sc_slAnchor = newA; sc_barCount = 0;
            }
            else if(absSignal)
            {
                if(VERBOSE_BAR) Print(ts, "  [ARMED→PRIMED]  bar=", sc_barCount, "/", ARMED_EXPIRY);
                sc_state = STATE_PRIMED; sc_barCount = 0; sc_primedGate = false;
            }
            else if(sc_barCount >= ARMED_EXPIRY)
            {
                if(VERBOSE_BAR) Print(ts, "  [ARMED→LOCKED]  EXPIRED");
                sc_state = STATE_LOCKED;
            }
            else sc_barCount++;
        }
        else if(sc_state == STATE_PRIMED)
        {
            if(!sc_primedGate)
            {
                if(sc_direction == 1 && cmo < -5.0)
                { sc_primedGate = true; if(VERBOSE_BAR) Print(ts, "  [PRIMED: GATE ON]  CMO=", DoubleToString(cmo, 1)); }
                else if(sc_direction == -1 && cmo > 5.0)
                { sc_primedGate = true; if(VERBOSE_BAR) Print(ts, "  [PRIMED: GATE ON]  CMO=", DoubleToString(cmo, 1)); }
            }

            bool newExtreme = (sc_direction == 1 && m5Rates[i].low  < sc_slAnchor) ||
                              (sc_direction ==-1 && m5Rates[i].high > sc_slAnchor);
            bool cmoEntry   = sc_primedGate &&
                              ((sc_direction == 1 && sig_cmo_bull) ||
                               (sc_direction ==-1 && sig_cmo_bear));

            if(newExtreme)
            {
                double newA = (sc_direction == 1) ? m5Rates[i].low : m5Rates[i].high;
                if(VERBOSE_BAR) Print(ts, "  [PRIMED→ARMED]  REGRESSION  new_extreme=",
                      DoubleToString(newA, 5), "  bar=", sc_barCount, "/", PRIMED_EXPIRY);
                sc_slAnchor = newA; sc_barCount = 0;
                sc_state = STATE_ARMED; sc_primedGate = false;
            }
            else if(cmoEntry)
            {
                if(VERBOSE_BAR) Print(ts, "  [PRIMED→LOCKED]  ENTRY SIGNAL scan bar");
                sc_state = STATE_LOCKED; entryCount++;
            }
            else if(sc_barCount >= PRIMED_EXPIRY)
            {
                if(VERBOSE_BAR) Print(ts, "  [PRIMED→LOCKED]  EXPIRED");
                sc_state = STATE_LOCKED;
            }
            else sc_barCount++;
        }

        sc_prevCMO = cmo; sc_prevCMOValid = true;
    }

    // Seed live globals from scan result
    g_state        = sc_state;
    g_direction    = sc_direction;
    g_slAnchor     = sc_slAnchor;
    g_barCount     = sc_barCount;
    g_primedGate   = sc_primedGate;
    g_prevCMO      = sc_prevCMO;
    g_prevCMOValid = sc_prevCMOValid;

    Print("????????????????????????????????????????????");
    Print("SCAN COMPLETE | ", entryCount, " entry signal(s)");
    Print("Live FSM: state=", StateName(g_state),
          "  dir=", g_direction, "  bar=", g_barCount,
          "  gate=", g_primedGate ? "OPEN" : "CLOSED");
    Print("????????????????????????????????????????????");
}


//+------------------------------------------------------------------+
//  CalcLots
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
        Print("ERROR CalcLots: slPoints=", slPoints, " pointValue=", pointValue);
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
//  FIX vs M4: ResultPosition() ? ResultOrder()  [M4 bug fix]
//  FIX vs M4: ATR_MIN_PIPS floor applied to slBuffer  [M4 omission]
//+------------------------------------------------------------------+
void PlaceOrder(string ts, double slBuffer)
{
    if(g_tradeActive)
    {
        Print(ts, "  [ORDER BLOCKED] trade already active — skipping");
        return;
    }

    // Apply ATR minimum pip floor (was missing in M4, mirrors TV's math.max(h1_atr*mult, pip_floor))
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
        Print(ts, "  [ORDER ERROR] rDist too small (", DoubleToString(rDist, 5), ") — skipping");
        return;
    }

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
        g_ticket         = g_trade.ResultOrder();     
        g_entryPrice     = g_trade.ResultPrice();
        if(g_entryPrice < _Point && PositionSelectByTicket(g_ticket))
            g_entryPrice = PositionGetDouble(POSITION_PRICE_OPEN);
        g_slPrice        = sl;

        g_rDist   = MathAbs(g_entryPrice - g_slPrice);
        g_tpPrice = (g_direction == 1) ? g_entryPrice + TP_R_MULT * g_rDist
                                        : g_entryPrice - TP_R_MULT * g_rDist;
        g_beActive = false;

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
              
         SendNotification("MR+ME " + _Symbol +
                         (g_direction == 1 ? " LONG" : " SHORT") +
                         " | fill=" + DoubleToString(g_entryPrice, 5) +
                         " SL="    + DoubleToString(g_slPrice, 5) +
                         " TP="    + DoubleToString(g_tpPrice, 5) +
                         " lots="  + DoubleToString(lots, 2));
    }
    else
    {
        Print(ts, "  [ORDER FAILED]  retcode=", g_trade.ResultRetcode(),
              "  ", g_trade.ResultComment());
    }
}


//+------------------------------------------------------------------+
//  ModifySL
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
//  FindExitPrice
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
//+------------------------------------------------------------------+
void CheckPositionStatus(string ts, double barHigh, double barLow)
{
    if(!g_tradeActive) return;

    // Breakeven (only active when BE_R_MULT < TP_R_MULT)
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

    // Exit detection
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
                  
            SendNotification("MR+ME " + _Symbol + " EXIT | " +
                             reason +
                             "@ " + DoubleToString(exitPrice, 5) +
                             " R=" + (exitR >= 0.0 ? "+" : "") + DoubleToString(exitR, 2));
        }
        else
        {
            Print(ts, "  [EXIT] Position closed (exit price not found in history)");
        }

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
//  OnInit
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

    // Pre-allocate BW history array
    ArrayResize(g_h1BwHistory, MathMax(VOL_LOOKBACK_HRS, 1));
    ArrayInitialize(g_h1BwHistory, 0.0);

    g_trade.SetExpertMagicNumber(MAGIC);
    g_trade.SetDeviationInPoints(10);
    g_trade.SetTypeFilling(ORDER_FILLING_RETURN);

    Print("??????????????????????????????????????????????????????");
    Print("MR+ME Module 5: Filters + OnTester | ", _Symbol, " M5");
    Print("BB:", BB_LEN, "/", DoubleToString(BB_MULT, 1),
          "  ATR:", ATR_LEN, "×", DoubleToString(ATR_MULT, 2),
          " (min ", DoubleToString(ATR_MIN_PIPS, 1), " pips)",
          "  CMO:", CMO_LEN,
          "  VD:", DoubleToString(VD_FLOOR, 1), "%");
    Print("ARMED:", ARMED_EXPIRY, "  PRIMED:", PRIMED_EXPIRY,
          "  Risk: $", DoubleToString(ACCOUNT_RISK, 0),
          "  TP:", DoubleToString(TP_R_MULT, 2), "R",
          "  BE:", DoubleToString(BE_R_MULT, 1), "R",
          "  MaxLot:", DoubleToString(MAX_LOT_CAP, 2));
    Print("Filters: SMA=", (USE_D_SMA_FILTER ? "ON" : "OFF"),
          "  BandWalk=", (USE_WALK_FILTER ? StringFormat("ON(n=%d,inc=%.2f,dec=%.2f)", WALK_N, WALK_INC_THRESHOLD, WALK_DEC_THRESHOLD) : "OFF"),
          "  Consol=", (USE_VOL_FILTER ? StringFormat("ON(lookback=%d,pct=%.1f)", VOL_LOOKBACK_HRS, VOL_PERCENTILE) : "OFF"));
    Print("OnTester: WR×PF with PF_GATE=", DoubleToString(PF_GATE, 2));
    if(MQLInfoInteger(MQL_TESTER))  // FIX: was MQL5_TESTER in M4
        Print("MODE: Strategy Tester — history scan skipped, FSM starts from IDLE");
    else
        Print("MODE: Live/Demo chart — scan runs on next M5 bar close");
    Print("??????????????????????????????????????????????????????");
    return(INIT_SUCCEEDED);
}


//+------------------------------------------------------------------+
//  OnDeinit
//+------------------------------------------------------------------+
void OnDeinit(const int reason)
{
    if(g_bbHandle  != INVALID_HANDLE) IndicatorRelease(g_bbHandle);
    if(g_atrHandle != INVALID_HANDLE) IndicatorRelease(g_atrHandle);
    if(g_smaHandle != INVALID_HANDLE) IndicatorRelease(g_smaHandle);
}


//+------------------------------------------------------------------+
//  OnTick
//+------------------------------------------------------------------+
void OnTick()
{
    //?? M5 bar close detection ????????????????????????????????????????
    datetime currentM5Time = iTime(_Symbol, PERIOD_M5, 0);
    if(currentM5Time == g_lastM5Time) return;

    datetime closedBarTime = g_lastM5Time;
    g_lastM5Time = currentM5Time;
    if(closedBarTime == 0) return;

    //?? H1 bar change ? update band-walk + consolidation filters ??????
    datetime currentH1Time = iTime(_Symbol, PERIOD_H1, 0);
    if(currentH1Time != g_lastH1Time)
    {
        g_lastH1Time = currentH1Time;
        UpdateH1Filters();
    }

    //?? D1 bar change ? update SMA filter ????????????????????????????
    datetime currentD1Time = iTime(_Symbol, PERIOD_D1, 0);
    if(currentD1Time != g_lastD1Time)
    {
        g_lastD1Time = currentD1Time;
        UpdateD1Filter();
    }

    //?? History scan (live/demo mode only; skipped in Strategy Tester) ?
    if(!g_scanDone)
    {
        if(!MQLInfoInteger(MQL_TESTER))  // FIX: was MQL5_TESTER in M4
        {
            ScanHistory();
            g_scanDone = true;
            return;
        }
        g_scanDone = true; // Tester: skip scan, FSM starts IDLE
    }

    //?? Fetch H1 BB (last closed H1 bar) ?????????????????????????????
    double bbU[1], bbL[1];
    if(CopyBuffer(g_bbHandle, 1, 1, 1, bbU) < 1 ||
       CopyBuffer(g_bbHandle, 2, 1, 1, bbL) < 1)
    { Print("WARN: BB copy failed"); return; }
    double h1Upper = bbU[0];
    double h1Lower = bbL[0];

    //?? Fetch ATR ? SL buffer (with pip floor applied in PlaceOrder) ??
    double atrBuf[1];
    if(CopyBuffer(g_atrHandle, 0, 1, 1, atrBuf) < 1)
    { Print("WARN: ATR copy failed"); return; }
    double slBuffer = atrBuf[0] * ATR_MULT;
    // Note: ATR_MIN_PIPS floor is applied inside PlaceOrder(), not here

    //?? Fetch closed M5 bar OHLC ?????????????????????????????????????
    double barHigh  = iHigh (_Symbol, PERIOD_M5, 1);
    double barLow   = iLow  (_Symbol, PERIOD_M5, 1);
    double barOpen  = iOpen (_Symbol, PERIOD_M5, 1);
    double barClose = iClose(_Symbol, PERIOD_M5, 1);

    //?? CMO ???????????????????????????????????????????????????????????
    double cmo = CalcCMO(1, CMO_LEN);

    //?? VD ????????????????????????????????????????????????????????????
    double deltaRatio = 0.0;
    double totalDelta = CalcVD(closedBarTime, currentM5Time, deltaRatio);

    string ts = TimeToString(closedBarTime, TIME_DATE | TIME_MINUTES);

    //?? Trade management: BE + exit check ????????????????????????????
    CheckPositionStatus(ts, barHigh, barLow);

    //?? FSM ???????????????????????????????????????????????????????????
    bool entryFired = ProcessFSM(ts,
                                  barHigh,    barLow,
                                  barOpen,    barClose,
                                  h1Upper,    h1Lower,
                                  cmo,
                                  g_prevCMO,  g_prevCMOValid,
                                  totalDelta, deltaRatio);

    //?? Place order if entry fired and no active trade ????????????????
    if(entryFired && !g_tradeActive)
        PlaceOrder(ts, slBuffer);

    //?? Advance CMO ???????????????????????????????????????????????????
    g_prevCMO      = cmo;
    g_prevCMOValid = true;
}


//+------------------------------------------------------------------+
//  OnTester — custom optimisation criterion
//  Returns WR × PF when PF ? PF_GATE, else 0.
//  Set Optimise criterion to "Custom max" in Strategy Tester.
//+------------------------------------------------------------------+
double OnTester()
{
    double totalTrades  = TesterStatistics(STAT_TRADES);
    double profitTrades = TesterStatistics(STAT_PROFIT_TRADES);
    double pf           = TesterStatistics(STAT_PROFIT_FACTOR);

    if(totalTrades < 30.0)   return 0.0;  // too few trades — discard
    if(pf < PF_GATE)         return 0.0;  // below PF threshold

    double wr = profitTrades / totalTrades;
    return wr * pf;
}