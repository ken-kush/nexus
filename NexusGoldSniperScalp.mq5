//+------------------------------------------------------------------+
//|                                        NexusGoldSniperScalp.mq5 |
//|                          Production-Ready XAUUSD Scalping EA     |
//|                  Multi-Strategy | SMC | Options | Tick Engine    |
//+------------------------------------------------------------------+
#property copyright "GoldSniperEA"
#property link      ""
#property version   "2.10"
#property strict

#include <Trade\Trade.mqh>
#include <Trade\PositionInfo.mqh>
#include <Trade\OrderInfo.mqh>

//+------------------------------------------------------------------+
//| INPUT PARAMETERS                                                  |
//+------------------------------------------------------------------+

// ── Risk ──────────────────────────────────────────────────────────
input double   RiskPercent          = 0.2;
input double   MaxLot               = 2.0;
input double   DailyLossLimitPct    = 3.0;

// ── Execution ────────────────────────────────────────────────────
input int      MaxSpread            = 30;
input int      MinTickSpeed         = 8;
input int      MaxTradeMinutes      = 2;    // max 2 minutes before force-exit (was 5)
input int      ForceExitNoProfit    = 90;   // force exit after 90 seconds if not profitable
input double   CommissionPerLot     = 3.50;

// ── ATR ──────────────────────────────────────────────────────────
input double   ATR_Min_Multiplier   = 0.5;
input double   ATR_Max_Multiplier   = 1.0;

// ── Trailing ─────────────────────────────────────────────────────
input double   TrailActivationPips  = 5.0;
input double   InitialTrailPips     = 15.0;

// ── Removed gates (for reference):
//   - All-positions-in-profit gate   → REMOVED
//   - 2-tick entry confirmation      → REMOVED
//   - Volume spike filter            → REMOVED
//   - News filter                    → REMOVED
//   - Max open positions gate        → REMOVED
// ── Active gates: Spread, Tick Speed, Session, Inst. Zone, SL Cooldown,
//                  Same-Dir Stack, General Cooldown, Drawdown Kill, Daily Loss Limit
// ── Gate timing inputs (trader-adjustable) ────────────────────────
input int      GeneralCooldownSecs  = 2;    // min seconds between any two entries (was 5)
input int      SameDirBlockSecs     = 10;   // block same-direction re-entry (was 30)
input int      SLCooldownSecs       = 30;   // post-SL re-entry block per strategy (was 60)

// ── Trend Indicators ─────────────────────────────────────────────
input int      LaguerreGamma_Value  = 70;
input int      HullMA_Period        = 21;
input int      SupertrendPeriod     = 10;
input double   SupertrendMultiplier = 3.0;
input int      HeikenAshi_Smooth    = 1;

// ── Sessions (GMT) ────────────────────────────────────────────────
input int      LondonStartHour      = 8;
input int      LondonEndHour        = 12;
input int      NYStartHour          = 13;
input int      NYEndHour            = 17;

// ── FlashAlpha Gamma Data (auto-imported via WebRequest) ─────────────
// Source:  https://lab.flashalpha.com  (REST JSON API)
// Symbol:  GLD — liquid gold ETF used as XAUUSD proxy on FlashAlpha
// Endpoints used each refresh cycle:
//   GET /v1/exposure/summary/{symbol} → gamma_flip, regime, net_gex, net_dex, hedging_estimate
//   GET /v1/maxpain/{symbol}          → max_pain_strike
//   GET /v1/exposure/levels/{symbol}  → key support/resistance levels (GammaLevel1, GammaLevel2)
//   GET /v1/volatility/{symbol}       → implied_volatility, put_call_ratio
// Authentication: X-Api-Key header (set below)
// IMPORTANT: Add "lab.flashalpha.com" to Tools > Options > Expert Advisors > Allow WebRequests
input string   FlashAlpha_APIKey    = "Evz4fbcnTJWwrOGCiv0nRUyDZ8TcPL0fEMVmY7Qv";
input string   FlashAlpha_Symbol    = "GLD";   // Gold ETF proxy (or "IAU")
input int      GammaRefreshMinutes  = 108;      // Refresh interval in minutes (~1h48m, fits ~4 fetches across London+NY)

// Fallback values used only if WebRequest fails (manual override)
input double   MaxPainLevel_FB      = 0;
input double   GEXFlipLevel_FB      = 0;
input double   PutCallRatio_FB      = 1.0;
input double   ImpliedVolatility_FB = 15.0;
input double   DeltaNetBias_FB      = 0;
input double   DEX_Reading_FB       = 0;
input double   GammaLevel1_FB       = 0;
input double   GammaLevel2_FB       = 0;
input bool     DealerHedgingBullish_FB = true;

// Runtime gamma values (populated by ImportGammaData())
double   MaxPainLevel         = 0;
double   GEXFlipLevel         = 0;
double   PutCallRatio         = 1.0;
double   ImpliedVolatility    = 15.0;
double   DeltaNetBias         = 0;
double   DEX_Reading          = 0;
double   GammaLevel1          = 0;
double   GammaLevel2          = 0;
bool     DealerHedgingBullish = true;
datetime g_LastGammaFetch     = 0;

// ── News Filter ──────────────────────────────────────────────────

// ── Strategy Enable Switches ─────────────────────────────────────
input bool     UseStrategy1         = true;
input bool     UseStrategy2         = true;
input bool     UseStrategy3         = true;
input bool     UseStrategy4         = true;
input bool     UseStrategy5         = true;
input bool     UseStrategy6         = true;

// ── Lot / Confluence Settings ────────────────────────────────────
input double   BaseLot              = 0.03;
input double   MaxConfluenceLot     = 0.15;

//+------------------------------------------------------------------+
//| CONSTANTS                                                         |
//+------------------------------------------------------------------+
#define MAGIC_OB_RETEST      10001
#define MAGIC_FVG_FILL       10002
#define MAGIC_INDUCEMENT     10003
#define MAGIC_POC_SCALP      10004
#define MAGIC_ASIAN_BRK      10005
#define MAGIC_GAMMA_SCALP    10006
#define MAX_OB_HISTORY       5
#define MAX_FVG_HISTORY      10
#define TICK_BUFFER_SIZE     200
#define LOG_FILE             "GoldSniperscalpEA_Log.csv"

// Breakeven offset above entry in points (not at entry)
#define BREAKEVEN_OFFSET_PTS 28

// Tick density threshold: volume in last 20 ticks to classify as institutional zone
#define TICK_DENSITY_THRESHOLD 50.0

// Volume absorption ratio: current bar volume vs avg must exceed this to confirm absorption
#define VOLUME_ABSORPTION_RATIO 1.5

// POC price tolerance in points (Gold uses 2-decimal pricing, so 5 pts = 0.05)
#define POC_TOLERANCE_PTS 5

// Dashboard refresh interval in milliseconds
#define DASHBOARD_TIMER_MS 1000

//+------------------------------------------------------------------+
//| ENUMERATIONS                                                      |
//+------------------------------------------------------------------+
enum ENUM_BIAS          { BIAS_LONG=1, BIAS_SHORT=-1, BIAS_NEUTRAL=0 };
enum ENUM_OPTIONS_BIAS  { OB_BULLISH=1, OB_BEARISH=-1, OB_NEUTRAL=0 };

//+------------------------------------------------------------------+
//| STRUCTURES                                                        |
//+------------------------------------------------------------------+
struct TickRecord
{
   double   price;
   double   volume;
   datetime time;
   bool     hitAsk;
};

struct OrderBlock
{
   double   high;
   double   low;
   double   mid;
   datetime barTime;
   bool     isBullish;
   bool     mitigated;
   ENUM_TIMEFRAMES tf;
};

struct FairValueGap
{
   double   upper;
   double   lower;
   datetime barTime;
   bool     isBullish;
   bool     filled;
   ENUM_TIMEFRAMES tf;
};

struct InducementLevel
{
   double   price;
   bool     isEqualHigh;
   bool     swept;
   datetime time;
};

struct TradeLogEntry
{
   datetime  openTime;
   int       magic;
   string    stratName;
   string    direction;
   double    entryPrice;
   double    sl;
   double    exitPrice;
   double    pips;
   double    pnl;
   string    exitReason;
   int       tickSpeedAtEntry;
   double    spreadAtEntry;
   int       optionsBias;
   int       masterBias;
   double    lotSize;
   double    equity;
};

//+------------------------------------------------------------------+
//| GLOBAL STATE                                                      |
//+------------------------------------------------------------------+

// ── Indicator Handles ────────────────────────────────────────────
int h_ATR_M1, h_ATR_M5, h_ATR_M15;
int h_ATR_H1, h_ATR_H4, h_ATR_D1;
int h_MA_H4;
int h_SuperTrend_H1_MA;
int h_MA_M1, h_MA_M5, h_MA_M15;

// ── Per-tick cached market prices ────────────────────────────────
double   g_CachedBid    = 0;
double   g_CachedAsk    = 0;
double   g_CachedSpread = 0;  // in points

// ── Tick Engine ───────────────────────────────────────────────────
TickRecord  g_TickBuffer[TICK_BUFFER_SIZE];
int         g_TickHead         = 0;
int         g_TickCount        = 0;

// Running tallies for O(1) tick speed and pressure (no linear scan each tick)
int         g_TickSpeed        = 0;   // ticks in last 10 sec (running tally)
double      g_TickDensity      = 0;   // volume sum of last 20 ticks (running tally)
int         g_AskCount50       = 0;   // ask-hit count in last 50 ticks (running tally)
int         g_BidCount50       = 0;   // bid-hit count in last 50 ticks (running tally)
double      g_AskPressure      = 0;
double      g_BidPressure      = 0;
bool        g_InstitutionalZone = false;
bool        g_BullishMicro     = false;
bool        g_BearishMicro     = false;

// ── HTF Bias ─────────────────────────────────────────────────────
ENUM_BIAS   g_H1_Bias      = BIAS_NEUTRAL;
ENUM_BIAS   g_H4_Bias      = BIAS_NEUTRAL;
ENUM_BIAS   g_VWAP_Bias    = BIAS_NEUTRAL;
ENUM_BIAS   g_MasterBias   = BIAS_NEUTRAL;
double      g_PDH          = 0;
double      g_PDL          = 0;
double      g_PDC          = 0;
double      g_AsianHigh    = 0;
double      g_AsianLow     = 0;
double      g_VWAP         = 0;
double      g_VWAP_1Sigma  = 0;
double      g_VWAP_2Sigma  = 0;
datetime    g_LastH1Bar    = 0;
datetime    g_LastH4Bar    = 0;
datetime    g_LastD1Bar    = 0;

// ── Heiken Ashi ───────────────────────────────────────────────────
double      g_HA_Open_H1   = 0;
double      g_HA_Close_H1  = 0;
double      g_HA_Open_H4   = 0;
double      g_HA_Close_H4  = 0;

// ── Market Structure ─────────────────────────────────────────────
OrderBlock  g_OB_M1[MAX_OB_HISTORY];
OrderBlock  g_OB_M5[MAX_OB_HISTORY];
OrderBlock  g_OB_M15[MAX_OB_HISTORY];
int         g_OB_M1_Count  = 0;
int         g_OB_M5_Count  = 0;
int         g_OB_M15_Count = 0;

FairValueGap g_FVG_M1[MAX_FVG_HISTORY];
FairValueGap g_FVG_M5[MAX_FVG_HISTORY];
FairValueGap g_FVG_M15[MAX_FVG_HISTORY];
int          g_FVG_M1_Count  = 0;
int          g_FVG_M5_Count  = 0;
int          g_FVG_M15_Count = 0;

InducementLevel g_Inducements[20];
int             g_InducementCount = 0;

double    g_POC         = 0;
double    g_POC_Volume  = 0;
int       g_POC_BarsAgo = 0;

// ── Fallback/initialization state flags ───────────────────────────
bool      g_POC_IsFallback   = true;   // true until real POC calculated from 50 M5 bars
bool      g_Asian_IsFallback = true;   // true until current-day Asian session completes
bool      g_Gamma_IsFallback = true;   // true until FlashAlpha returns real data
bool      g_VWAP_Seeded      = false;  // true after SeedHistoricalVWAP succeeds
bool      g_POC_FirstCall    = true;   // forces immediate POC calc on first UpdatePOC() call
ENUM_BIAS g_Trend_M1    = BIAS_NEUTRAL;
ENUM_BIAS g_Trend_M5    = BIAS_NEUTRAL;
ENUM_BIAS g_Trend_M15   = BIAS_NEUTRAL;

datetime  g_LastM1Bar  = 0;
datetime  g_LastM5Bar  = 0;
datetime  g_LastM15Bar = 0;

// ── Laguerre RSI state (daily-reset) ─────────────────────────────
double g_Lag_L0_M1=0, g_Lag_L1_M1=0, g_Lag_L2_M1=0, g_Lag_L3_M1=0;
double g_Lag_L0_M5=0, g_Lag_L1_M5=0, g_Lag_L2_M5=0, g_Lag_L3_M5=0;
double g_Lag_L0_M15=0,g_Lag_L1_M15=0,g_Lag_L2_M15=0,g_Lag_L3_M15=0;
double g_LagRSI_M1=0.5,  g_LagRSI_M5=0.5,  g_LagRSI_M15=0.5;
double g_LagRSI_Prev_M1=0.5, g_LagRSI_Prev_M5=0.5, g_LagRSI_Prev_M15=0.5;

// ── Options ───────────────────────────────────────────────────────
ENUM_OPTIONS_BIAS g_OptionsBias    = OB_NEUTRAL;
double            g_ATR_Multiplier_IV = 1.0;

// ── Risk & Daily Tracking ─────────────────────────────────────────
double   g_PeakEquity          = 0;     // highest equity seen (for drawdown kill and daily limit)
double   g_DailyStartEquity    = 0;
double   g_DailyPeakEquity     = 0;     // highest equity since day start (for loss limit)
double   g_DailyPnL            = 0;
bool     g_DailyLimitHit       = false;
bool     g_DrawdownKillSwitch  = false;
int      g_ConsecutiveLosses   = 0;
datetime g_PauseTradingUntil   = 0;
bool     g_Recalibrating       = false;

// Entry equity snapshot per strategy (for 1% stop)
double   g_EntryEquity[7];   // indexed by (magic - MAGIC_OB_RETEST)

// Loss history ring buffer
bool     g_TradeHistory[10];
int      g_TradeHistHead  = 0;
int      g_TradeHistCount = 0;

// Lot compounding
double   g_StartingEquity    = 0;
double   g_PrevTierEquity    = 0;
int      g_ConsecLossForLot  = 0;
bool     g_ReducedLotMode    = false;
int      g_ReducedLotTrades  = 0;
int      g_ConsecWins        = 0;
bool     g_MinLotMode        = false;

// Equity curve for downtrend detection
double   g_EquityCurve[10];
int      g_EquityCurveHead  = 0;
int      g_EquityCurveCount = 0;

// ── Signal cooldown ────────────────────────────────────────────────
datetime g_LastOrderTime    = 0;
// Timing cooldown gate (now driven by GeneralCooldownSecs input — see inputs section)

// ── Same-direction stacking prevention (30s, any magic) ───────────
datetime g_LastLongEntryTime  = 0;   // last BUY entry across all strategies
datetime g_LastShortEntryTime = 0;   // last SELL entry across all strategies
// SAME_DIR_BLOCK_SECS replaced by input SameDirBlockSecs (see inputs section)

// ── Post-SL re-entry cooldown per strategy (60s) ──────────────────
datetime g_SLCooldownUntil[7];       // indexed by (magic - MAGIC_OB_RETEST)

// ── Dashboard timer ───────────────────────────────────────────────
datetime g_LastDashUpdate   = 0;
bool     g_DashboardDirty   = true;

// ── Active signals ────────────────────────────────────────────────
string   g_ActiveSignals    = "";
string   g_StatusText       = "TRADING ACTIVE";

// ── Trade objects ────────────────────────────────────────────────
CTrade          g_Trade;
CPositionInfo   g_PosInfo;
COrderInfo      g_OrdInfo;

// ── Symbol info ──────────────────────────────────────────────────
double   g_Point;
int      g_Digits;
double   g_MinStopLevel;    // broker minimum stop distance in points
double   g_LotStep;
double   g_MinLot;
double   g_FreezeLevel;     // broker freeze level in points

// ── News times cache ─────────────────────────────────────────────

// ── Dashboard prefix (constant to avoid string concat in loops) ───
const string PANEL_PREFIX = "GSE_";

// ── VWAP accumulators ────────────────────────────────────────────
double   g_VWAP_TP_Sum       = 0;
double   g_VWAP_V_Sum        = 0;
double   g_VWAP_TP2_Sum      = 0;
datetime g_VWAP_LastDay      = 0;
datetime g_VWAP_M15_LastBar  = 0;

// ── Supertrend state (daily-reset) ───────────────────────────────
double   g_ST_Upper   = 0;
double   g_ST_Lower   = 0;
double   g_ST_Trend   = 1;   // 1=up, -1=down

//+------------------------------------------------------------------+
//| FORWARD DECLARATIONS (move helpers before usage)                  |
//+------------------------------------------------------------------+
string MagicToStratName(int magic);
void   LogSignal(string stratName, string dir, double price, double sl);
void   ResetDailyLaguerreRSI();
void   ResetDailySupertrendState();
void   SeedHistoricalVWAP();
void   SeedHistoricalOBFVG();
int    CalcConfluenceScore(bool masterBiasOK, bool tickDensityOK,
                           bool microOK, bool optionsOK, bool vwapOK);
bool   ValidateSLDistance(double slDist);
double AdjustedLot(double baseLot, int confluenceScore);
void   ImportGammaData();
void   ApplyFallbackGamma();
void   SeedGammaFallback();
void   SeedAsianRange();
bool   ScanAsianBars(int startBar, int endBar, double &outHigh, double &outLow);
bool   FA_Get(const string path, string &body);
double FA_ExtractDouble(const string &json, const string fieldName);
string FA_ExtractString(const string &json, const string fieldName);
void   CheckStrategy1_OBRetest(bool noStackLong, bool noStackShort);
void   CheckStrategy2_FVGFill(bool noStackLong, bool noStackShort);
void   CheckStrategy3_Inducement(bool noStackLong, bool noStackShort);
void   CheckStrategy4_POCScalp(bool noStackLong, bool noStackShort);
void   CheckStrategy5_AsianBreakout(bool noStackLong, bool noStackShort);
void   CheckStrategy6_GammaScalp(bool noStackLong, bool noStackShort);

//+------------------------------------------------------------------+
//| OnInit                                                            |
//+------------------------------------------------------------------+
int OnInit()
{
   if(Symbol() != "XAUUSD" && Symbol() != "XAUUSDm" &&
      Symbol() != "GOLD"   && Symbol() != "GOLDm")
      Print("GoldSniperEA: Designed for XAUUSD — proceeding anyway.");

   g_Point  = SymbolInfoDouble(Symbol(), SYMBOL_POINT);
   g_Digits = (int)SymbolInfoInteger(Symbol(), SYMBOL_DIGITS);

   // Cache broker constraints
   g_MinStopLevel = (double)SymbolInfoInteger(Symbol(), SYMBOL_TRADE_STOPS_LEVEL) * g_Point;
   g_FreezeLevel  = (double)SymbolInfoInteger(Symbol(), SYMBOL_TRADE_FREEZE_LEVEL) * g_Point;
   g_LotStep      = SymbolInfoDouble(Symbol(), SYMBOL_VOLUME_STEP);
   g_MinLot       = SymbolInfoDouble(Symbol(), SYMBOL_VOLUME_MIN);

   // Indicator handles
   h_ATR_M1  = iATR(Symbol(), PERIOD_M1,  14);
   h_ATR_M5  = iATR(Symbol(), PERIOD_M5,  14);
   h_ATR_M15 = iATR(Symbol(), PERIOD_M15, 14);
   h_ATR_H1  = iATR(Symbol(), PERIOD_H1,  14);
   h_ATR_H4  = iATR(Symbol(), PERIOD_H4,  14);
   h_ATR_D1  = iATR(Symbol(), PERIOD_D1,  14);
   h_MA_H4   = iMA(Symbol(), PERIOD_H4, HullMA_Period, 0, MODE_LWMA, PRICE_CLOSE);
   h_SuperTrend_H1_MA = iMA(Symbol(), PERIOD_H1, SupertrendPeriod, 0, MODE_EMA, PRICE_CLOSE);
   h_MA_M1   = iMA(Symbol(), PERIOD_M1,  3, 0, MODE_EMA, PRICE_CLOSE);
   h_MA_M5   = iMA(Symbol(), PERIOD_M5,  3, 0, MODE_EMA, PRICE_CLOSE);
   h_MA_M15  = iMA(Symbol(), PERIOD_M15, 3, 0, MODE_EMA, PRICE_CLOSE);

   if(h_ATR_M1==INVALID_HANDLE || h_ATR_M5==INVALID_HANDLE  ||
      h_ATR_M15==INVALID_HANDLE|| h_ATR_H1==INVALID_HANDLE  ||
      h_ATR_H4==INVALID_HANDLE || h_MA_H4==INVALID_HANDLE   ||
      h_SuperTrend_H1_MA==INVALID_HANDLE)
   {
      Print("GoldSniperEA: Failed to create indicator handles. Error: ", GetLastError());
      return INIT_FAILED;
   }

   // Trade object setup — filling mode resolved per order
   g_Trade.SetExpertMagicNumber(MAGIC_OB_RETEST);
   g_Trade.SetDeviationInPoints(20);
   g_Trade.SetAsyncMode(false);

   // Equity tracking
   g_StartingEquity    = AccountInfoDouble(ACCOUNT_EQUITY);
   g_DailyStartEquity  = g_StartingEquity;
   g_DailyPeakEquity   = g_StartingEquity;
   g_PeakEquity        = g_StartingEquity;
   g_PrevTierEquity    = g_StartingEquity;
   ArrayInitialize(g_EntryEquity, g_StartingEquity);
   ArrayInitialize(g_SLCooldownUntil, (datetime)0);

   // News

   // VWAP day marker
   g_VWAP_LastDay = StringToTime(TimeToString(TimeCurrent(), TIME_DATE));

   // ── Immediate seed: all 6 strategies ready from tick 1 ──────────
   SeedHistoricalVWAP();    // VWAP from today's M15 bars (or PDC fallback)
   SeedHistoricalOBFVG();   // OBs and FVGs for S1/S2/S3
   SeedAsianRange();        // Asian H/L from yesterday's H1 bars for S5
   SeedGammaFallback();     // Pivot R1/S1 as gamma proxy for S6 until FlashAlpha

   // Pre-seed PDH/PDL/PDC if not yet populated
   if(g_PDH <= 0) g_PDH = iHigh(Symbol(), PERIOD_D1, 1);
   if(g_PDL <= 0) g_PDL = iLow(Symbol(),  PERIOD_D1, 1);
   if(g_PDC <= 0) g_PDC = iClose(Symbol(), PERIOD_D1, 1);

   // Pre-seed POC: use VWAP (or D1 midpoint) so S4 trades immediately;
   // g_POC_FirstCall=true ensures UpdatePOC() runs on the very first tick
   // and replaces this with the real 50-bar POC calculation
   if(g_POC <= 0)
   {
      g_POC = (g_VWAP > 0) ? g_VWAP : (g_PDH+g_PDL)*0.5;
      g_POC_IsFallback = true;
      Print("GoldSniperEA: POC pre-seeded=",DoubleToString(g_POC,2)," (real calc pending first tick)");
   }

   // Dashboard timer
   EventSetMillisecondTimer(DASHBOARD_TIMER_MS);

   CreateDashboard();
   Print("GoldSniperEA v2.10 initialized. FlashAlpha symbol: ", FlashAlpha_Symbol, " | Refresh: ", GammaRefreshMinutes, " min");
   return INIT_SUCCEEDED;
}

//+------------------------------------------------------------------+
//| OnDeinit                                                          |
//+------------------------------------------------------------------+
void OnDeinit(const int reason)
{
   EventKillTimer();
   if(h_ATR_M1  != INVALID_HANDLE) IndicatorRelease(h_ATR_M1);
   if(h_ATR_M5  != INVALID_HANDLE) IndicatorRelease(h_ATR_M5);
   if(h_ATR_M15 != INVALID_HANDLE) IndicatorRelease(h_ATR_M15);
   if(h_ATR_H1  != INVALID_HANDLE) IndicatorRelease(h_ATR_H1);
   if(h_ATR_H4  != INVALID_HANDLE) IndicatorRelease(h_ATR_H4);
   if(h_ATR_D1  != INVALID_HANDLE) IndicatorRelease(h_ATR_D1);
   if(h_MA_H4   != INVALID_HANDLE) IndicatorRelease(h_MA_H4);
   if(h_SuperTrend_H1_MA != INVALID_HANDLE) IndicatorRelease(h_SuperTrend_H1_MA);
   if(h_MA_M1   != INVALID_HANDLE) IndicatorRelease(h_MA_M1);
   if(h_MA_M5   != INVALID_HANDLE) IndicatorRelease(h_MA_M5);
   if(h_MA_M15  != INVALID_HANDLE) IndicatorRelease(h_MA_M15);
   ObjectsDeleteAll(0, PANEL_PREFIX);
   Print("GoldSniperEA deinitialized. Reason: ", reason);
}

//+------------------------------------------------------------------+
//| OnTimer — dashboard refresh only                                  |
//+------------------------------------------------------------------+
void OnTimer()
{
   if(g_DashboardDirty)
   {
      UpdateDashboard();
      g_DashboardDirty = false;
   }
}

//+------------------------------------------------------------------+
//| Tester hooks                                                      |
//+------------------------------------------------------------------+
void OnTesterInit()  { Print("GoldSniperEA: Tester init."); }
void OnTesterDeinit(){ Print("GoldSniperEA: Tester deinit."); }
double OnTester()
{
   double pf = TesterStatistics(STAT_PROFIT_FACTOR);
   return (pf > 0) ? pf : 0;
}

//+------------------------------------------------------------------+
//| OnTick                                                            |
//+------------------------------------------------------------------+
void OnTick()
{
   // ── 1. Cache market prices once per tick ─────────────────────
   MqlTick tick;
   if(!SymbolInfoTick(Symbol(), tick)) return;
   g_CachedBid    = tick.bid;
   g_CachedAsk    = tick.ask;
   g_CachedSpread = (g_CachedAsk - g_CachedBid) / g_Point;

   // ── 2. Tick engine (uses cached prices) ───────────────────────
   UpdateTickEngine(tick);

   // ── 3. Daily reset ────────────────────────────────────────────
   CheckDailyReset();

   // ── 4. Peak equity maintenance ────────────────────────────────
   double equity = AccountInfoDouble(ACCOUNT_EQUITY);
   if(equity > g_PeakEquity)        g_PeakEquity      = equity;
   if(equity > g_DailyPeakEquity)   g_DailyPeakEquity = equity;

   // ── 5. Drawdown kill switch — compare to peak equity ─────────
   if(g_DrawdownKillSwitch)
   {
      CloseAllPositions("DRAWDOWN KILL");
      g_StatusText   = "DRAWDOWN KILL SWITCH ACTIVE";
      g_DashboardDirty = true;
      return;
   }
   if(equity < g_PeakEquity * 0.50)
   {
      g_DrawdownKillSwitch = true;
      CloseAllPositions("DRAWDOWN KILL");
      return;
   }

   // ── 6. Daily loss limit — based on peak equity of the day ─────
   if(g_DailyLimitHit)
   {
      g_StatusText     = "DAILY LOSS LIMIT HIT";
      g_DashboardDirty = true;
      return;
   }

   // ── 7. Consecutive-loss pause ─────────────────────────────────
   if(TimeCurrent() < g_PauseTradingUntil)
   {
      g_StatusText     = "PAUSED - 3 CONSEC LOSSES (5 MIN)";
      g_DashboardDirty = true;
      return;
   }

   // ── 8. HTF bias (bar-gated) ───────────────────────────────────
   UpdateHTFBias();

   // ── 9. Market structure (bar-gated) ──────────────────────────
   UpdateMarketStructure();

   // ── 10. Options bias ──────────────────────────────────────────
   UpdateOptionsBias();

   // ── 11. Manage open positions ─────────────────────────────────
   ManageOpenPositions();

   // ── 12. Entry conditions ──────────────────────────────────────
   g_ActiveSignals = "";

   // ── Fixed spread filter: hard cap at MaxSpread (default 30 points) ──
   // No ATR-dynamic scaling — EA simply halts if spread exceeds MaxSpread.
   bool spreadOK   = (g_CachedSpread <= MaxSpread);
   bool speedOK    = (g_TickSpeed >= MinTickSpeed);
   bool sessionOK  = IsInTradingSession();
   bool dailyOK    = !g_DailyLimitHit;
   bool pauseOK    = (TimeCurrent() >= g_PauseTradingUntil);
   bool cooldownOK = (TimeCurrent() - g_LastOrderTime >= GeneralCooldownSecs);

   // ── Same-direction stacking check ─────────────────────────────
   bool noStackLong  = (TimeCurrent() - g_LastLongEntryTime  >= SameDirBlockSecs);
   bool noStackShort = (TimeCurrent() - g_LastShortEntryTime >= SameDirBlockSecs);


   if(!spreadOK)        g_StatusText = "SPREAD FILTER";
   else if(!speedOK)    g_StatusText = "LOW TICK SPEED";
   else if(!sessionOK)  g_StatusText = "SESSION FILTER";
   else if(!cooldownOK) g_StatusText = "COOLDOWN";
   else                 g_StatusText = "TRADING ACTIVE";

   bool canTrade = spreadOK && speedOK && sessionOK &&
                   dailyOK && pauseOK && cooldownOK;

   // ── Gamma data refresh ────────────────────────────────────────
   ImportGammaData();

   if(canTrade)
   {
      if(UseStrategy1) CheckStrategy1_OBRetest(noStackLong, noStackShort);
      if(UseStrategy2) CheckStrategy2_FVGFill(noStackLong, noStackShort);
      if(UseStrategy3) CheckStrategy3_Inducement(noStackLong, noStackShort);
      if(UseStrategy4) CheckStrategy4_POCScalp(noStackLong, noStackShort);
      if(UseStrategy5) CheckStrategy5_AsianBreakout(noStackLong, noStackShort);
      if(UseStrategy6) CheckStrategy6_GammaScalp(noStackLong, noStackShort);
   }

   g_DashboardDirty = true;
}

//+------------------------------------------------------------------+
//| MODULE 1 — TICK ENGINE (O(1) running tallies)                    |
//+------------------------------------------------------------------+

void UpdateTickEngine(const MqlTick &tick)
{
   double mid = (tick.bid + tick.ask) * 0.5;
   bool   hitAsk = (tick.last >= tick.ask - g_Point * 0.5);

   // Index of the new slot
   int newIdx = g_TickHead % TICK_BUFFER_SIZE;

   // ── Evict outgoing slot from tallies before overwriting ───────
   if(g_TickCount >= TICK_BUFFER_SIZE)
   {
      // MQL5: cannot take struct reference to static array element — access fields directly
      // Evict from speed tally (only if it was in last 10 s window)
      if(g_TickBuffer[newIdx].time >= tick.time - 10) g_TickSpeed = MathMax(0, g_TickSpeed - 1);

      // Evict from pressure tally (last 50 ticks)
      if(g_TickBuffer[newIdx].hitAsk) g_AskCount50 = MathMax(0, g_AskCount50 - 1);
      else                            g_BidCount50 = MathMax(0, g_BidCount50 - 1);
   }

   // Store new tick
   g_TickBuffer[newIdx].price  = mid;
   g_TickBuffer[newIdx].volume = (double)tick.volume;
   g_TickBuffer[newIdx].time   = tick.time;
   g_TickBuffer[newIdx].hitAsk = hitAsk;
   g_TickHead++;
   if(g_TickCount < TICK_BUFFER_SIZE) g_TickCount++;

   int total = MathMin(g_TickCount, TICK_BUFFER_SIZE);

   // ── Tick Speed: full recount (accurate, cheap for 200 slots) ──
   datetime cutoff10 = tick.time - 10;
   int speed = 0;
   for(int i = 0; i < total; i++)
   {
      int ridx = (g_TickHead - 1 - i + TICK_BUFFER_SIZE) % TICK_BUFFER_SIZE;
      if(g_TickBuffer[ridx].time >= cutoff10) speed++;
      else break;
   }
   g_TickSpeed = speed;

   // ── Tick Density: volume of last 20 ticks ────────────────────
   double density = 0;
   int look20 = MathMin(20, total);
   for(int i = 0; i < look20; i++)
   {
      int ridx = (g_TickHead - 1 - i + TICK_BUFFER_SIZE) % TICK_BUFFER_SIZE;
      density += g_TickBuffer[ridx].volume;
   }
   g_TickDensity       = density;
   g_InstitutionalZone = (density > TICK_DENSITY_THRESHOLD);

   // ── Bid/Ask Pressure: last 50 ticks ──────────────────────────
   int askC = 0, bidC = 0;
   int look50 = MathMin(50, total);
   for(int i = 0; i < look50; i++)
   {
      int ridx = (g_TickHead - 1 - i + TICK_BUFFER_SIZE) % TICK_BUFFER_SIZE;
      if(g_TickBuffer[ridx].hitAsk) askC++; else bidC++;
   }
   g_AskCount50   = askC;
   g_BidCount50   = bidC;
   if(look50 > 0)
   {
      g_AskPressure = (double)askC / look50;
      g_BidPressure = (double)bidC / look50;
   }
   g_BullishMicro = (g_AskPressure > 0.6);
   g_BearishMicro = (g_BidPressure > 0.6);
}

//+------------------------------------------------------------------+
//| MODULE 2 — HTF BIAS ENGINE                                       |
//+------------------------------------------------------------------+

void UpdateHTFBias()
{
   datetime curH1  = iTime(Symbol(), PERIOD_H1,  0);
   datetime curH4  = iTime(Symbol(), PERIOD_H4,  0);
   datetime curD1  = iTime(Symbol(), PERIOD_D1,  0);
   datetime curM15 = iTime(Symbol(), PERIOD_M15, 0);

   bool newD1  = (curD1  != g_LastD1Bar);
   bool newH4  = (curH4  != g_LastH4Bar);
   bool newH1  = (curH1  != g_LastH1Bar);
   bool newM15 = (curM15 != g_VWAP_M15_LastBar);

   // Daily levels + VWAP reset
   if(newD1)
   {
      g_LastD1Bar    = curD1;
      g_PDH          = iHigh(Symbol(),  PERIOD_D1, 1);
      g_PDL          = iLow(Symbol(),   PERIOD_D1, 1);
      g_PDC          = iClose(Symbol(), PERIOD_D1, 1);
      g_VWAP_TP_Sum  = 0;
      g_VWAP_V_Sum   = 0;
      g_VWAP_TP2_Sum = 0;
      g_VWAP_LastDay = curD1;
      ResetDailyLaguerreRSI();
      ResetDailySupertrendState();
      CalcAsianRange();
   }

   // VWAP update on each M15 bar
   if(newM15 || g_VWAP_TP_Sum == 0)
   {
      g_VWAP_M15_LastBar = curM15;
      double tp  = (iHigh(Symbol(),PERIOD_M15,1) +
                    iLow(Symbol(),PERIOD_M15,1)  +
                    iClose(Symbol(),PERIOD_M15,1)) / 3.0;
      double vol = (double)iVolume(Symbol(), PERIOD_M15, 1);
      if(vol <= 0) vol = 1;
      g_VWAP_TP_Sum  += tp * vol;
      g_VWAP_V_Sum   += vol;
      g_VWAP_TP2_Sum += tp * tp * vol;
      if(g_VWAP_V_Sum > 0)
      {
         g_VWAP           = g_VWAP_TP_Sum / g_VWAP_V_Sum;
         double variance  = (g_VWAP_TP2_Sum / g_VWAP_V_Sum) - (g_VWAP * g_VWAP);
         double stddev    = (variance > 0) ? MathSqrt(variance) : 0;
         g_VWAP_1Sigma    = stddev;
         g_VWAP_2Sigma    = stddev * 2.0;
      }
      g_VWAP_Bias = (g_CachedBid > g_VWAP) ? BIAS_LONG : BIAS_SHORT;
   }

   // H4 Hull MA bias — only on new H4 bar
   if(newH4)
   {
      g_LastH4Bar = curH4;
      if(h_MA_H4 != INVALID_HANDLE)
      {
         double wma_buf[];
         ArraySetAsSeries(wma_buf, true);
         if(CopyBuffer(h_MA_H4, 0, 0, 3, wma_buf) == 3)
            g_H4_Bias = (wma_buf[0] > wma_buf[1]) ? BIAS_LONG : BIAS_SHORT;
      }
      UpdateHeikenAshi(PERIOD_H4, g_HA_Open_H4, g_HA_Close_H4);
   }

   // H1 Supertrend bias — only on new H1 bar
   if(newH1)
   {
      g_LastH1Bar = curH1;
      CalcSupertrend();
      UpdateHeikenAshi(PERIOD_H1, g_HA_Open_H1, g_HA_Close_H1);
   }

   // Master bias: 2-of-3 vote
   int biasSum = (int)g_H1_Bias + (int)g_H4_Bias + (int)g_VWAP_Bias;
   if     (biasSum >= 2)  g_MasterBias = BIAS_LONG;
   else if(biasSum <= -2) g_MasterBias = BIAS_SHORT;
   else                   g_MasterBias = BIAS_NEUTRAL;
}

void ResetDailyLaguerreRSI()
{
   g_Lag_L0_M1=0; g_Lag_L1_M1=0; g_Lag_L2_M1=0; g_Lag_L3_M1=0;
   g_Lag_L0_M5=0; g_Lag_L1_M5=0; g_Lag_L2_M5=0; g_Lag_L3_M5=0;
   g_Lag_L0_M15=0;g_Lag_L1_M15=0;g_Lag_L2_M15=0;g_Lag_L3_M15=0;
   g_LagRSI_M1=0.5; g_LagRSI_M5=0.5; g_LagRSI_M15=0.5;
   g_LagRSI_Prev_M1=0.5; g_LagRSI_Prev_M5=0.5; g_LagRSI_Prev_M15=0.5;
}

void ResetDailySupertrendState()
{
   g_ST_Upper = 0;
   g_ST_Lower = 0;
   g_ST_Trend = 1;
}

// Seed VWAP accumulators from bars already elapsed today (mid-session start)
void SeedHistoricalVWAP()
{
   datetime dayStart = StringToTime(TimeToString(TimeCurrent(), TIME_DATE));
   g_VWAP_TP_Sum  = 0;
   g_VWAP_V_Sum   = 0;
   g_VWAP_TP2_Sum = 0;

   // Walk M15 bars from current bar backwards to today's open
   for(int i = 1; i <= 100; i++)
   {
      datetime bt = iTime(Symbol(), PERIOD_M15, i);
      if(bt < dayStart) break;
      double tp  = (iHigh(Symbol(),PERIOD_M15,i) +
                    iLow(Symbol(),PERIOD_M15,i)  +
                    iClose(Symbol(),PERIOD_M15,i)) / 3.0;
      double vol = (double)iVolume(Symbol(), PERIOD_M15, i);
      if(vol <= 0) vol = 1;
      g_VWAP_TP_Sum  += tp * vol;
      g_VWAP_V_Sum   += vol;
      g_VWAP_TP2_Sum += tp * tp * vol;
   }
   if(g_VWAP_V_Sum > 0)
   {
      g_VWAP          = g_VWAP_TP_Sum / g_VWAP_V_Sum;
      double variance = (g_VWAP_TP2_Sum / g_VWAP_V_Sum) - (g_VWAP * g_VWAP);
      g_VWAP_1Sigma   = (variance > 0) ? MathSqrt(variance) : 0;
      g_VWAP_2Sigma   = g_VWAP_1Sigma * 2.0;
      g_VWAP_Seeded   = true;
      Print("GoldSniperEA: VWAP seeded from M15 bars. VWAP=",DoubleToString(g_VWAP,2));
   }
   else
   {
      // No intraday M15 data — fall back to previous day's close
      double pdc = iClose(Symbol(), PERIOD_D1, 1);
      if(pdc > 0)
      {
         g_VWAP        = pdc;
         g_VWAP_1Sigma = iHigh(Symbol(),PERIOD_D1,1) - iLow(Symbol(),PERIOD_D1,1);
         g_VWAP_2Sigma = g_VWAP_1Sigma * 2.0;
         g_VWAP_Seeded = true;
         Print("GoldSniperEA: VWAP fallback to PDC=",DoubleToString(g_VWAP,2));
      }
   }
}

// Seed OBs and FVGs from recent historical bars (mid-session start)
void SeedHistoricalOBFVG()
{
   // MQL5 does not allow pointers to global static arrays.
   // Each timeframe is seeded explicitly to avoid pointer arithmetic.
   g_OB_M1_Count  = 0; g_FVG_M1_Count  = 0;
   g_OB_M5_Count  = 0; g_FVG_M5_Count  = 0;
   g_OB_M15_Count = 0; g_FVG_M15_Count = 0;

   ScanOrderBlocks(PERIOD_M1,  g_OB_M1,  g_OB_M1_Count);
   ScanFairValueGaps(PERIOD_M1, g_FVG_M1, g_FVG_M1_Count);

   ScanOrderBlocks(PERIOD_M5,  g_OB_M5,  g_OB_M5_Count);
   ScanFairValueGaps(PERIOD_M5, g_FVG_M5, g_FVG_M5_Count);

   ScanOrderBlocks(PERIOD_M15, g_OB_M15, g_OB_M15_Count);
   ScanFairValueGaps(PERIOD_M15,g_FVG_M15,g_FVG_M15_Count);
}

void CalcSupertrend()
{
   if(h_ATR_H1==INVALID_HANDLE || h_SuperTrend_H1_MA==INVALID_HANDLE) return;
   double atr_buf[], ma_buf[];
   ArraySetAsSeries(atr_buf, true);
   ArraySetAsSeries(ma_buf,  true);
   if(CopyBuffer(h_ATR_H1,          0, 1, 3, atr_buf) < 2) return;
   if(CopyBuffer(h_SuperTrend_H1_MA,0, 1, 3, ma_buf)  < 2) return;

   double atr  = atr_buf[0];
   double hl2  = (iHigh(Symbol(),PERIOD_H1,1) + iLow(Symbol(),PERIOD_H1,1)) * 0.5;
   double rawUp= hl2 + SupertrendMultiplier * atr;
   double rawLo= hl2 - SupertrendMultiplier * atr;

   // First-time init guard
   if(g_ST_Upper == 0) { g_ST_Upper = rawUp; g_ST_Lower = rawLo; }

   double upper = MathMin(rawUp, g_ST_Upper);
   double lower = MathMax(rawLo, g_ST_Lower);

   double close = iClose(Symbol(), PERIOD_H1, 1);
   if(g_ST_Trend == 1)
   {
      lower = MathMax(lower, g_ST_Lower);
      if(close < lower) g_ST_Trend = -1;
   }
   else
   {
      upper = MathMin(upper, g_ST_Upper);
      if(close > upper) g_ST_Trend = 1;
   }
   g_ST_Upper = upper;
   g_ST_Lower = lower;
   g_H1_Bias  = (g_ST_Trend == 1) ? BIAS_LONG : BIAS_SHORT;
}

void UpdateHeikenAshi(ENUM_TIMEFRAMES tf, double &haOpen, double &haClose)
{
   double o = iOpen(Symbol(), tf, 1);
   double h = iHigh(Symbol(), tf, 1);
   double l = iLow(Symbol(),  tf, 1);
   double c = iClose(Symbol(), tf, 1);
   double newClose = (o + h + l + c) * 0.25;
   double newOpen  = (haOpen == 0) ? (o + c) * 0.5 : (haOpen + haClose) * 0.5;
   haOpen  = newOpen;
   haClose = newClose;
}

// Scan H1 bars between startBar..endBar for Asian session hours (0-8 GMT)
bool ScanAsianBars(int startBar, int endBar, double &outHigh, double &outLow)
{
   outHigh = 0; outLow = DBL_MAX;
   for(int i = startBar; i <= endBar; i++)
   {
      datetime bt = iTime(Symbol(), PERIOD_H1, i);
      if(bt <= 0) continue;
      MqlDateTime mdt; TimeToStruct(bt, mdt);
      if(mdt.hour >= 0 && mdt.hour < 8)
      {
         double h = iHigh(Symbol(), PERIOD_H1, i);
         double l = iLow(Symbol(),  PERIOD_H1, i);
         if(h > outHigh) outHigh = h;
         if(l < outLow)  outLow  = l;
      }
   }
   if(outLow == DBL_MAX) { outLow = 0; return false; }
   return (outHigh > 0 && outLow > 0);
}

// Seed Asian range from previous day's H1 bars — called once in OnInit
void SeedAsianRange()
{
   double ph = 0, pl = 0;
   // Bars 25-48 cover yesterday's 24 H1 bars
   bool ok = ScanAsianBars(25, 48, ph, pl);
   if(ok && ph > 0 && pl > 0)
   {
      g_AsianHigh = ph; g_AsianLow = pl; g_Asian_IsFallback = true;
      Print("GoldSniperEA: Asian range seeded from prev-day. H=",DoubleToString(ph,2)," L=",DoubleToString(pl,2));
   }
   else
   {
      // D1 fallback: ±20% of daily range around midpoint as Asian proxy
      double pdH = iHigh(Symbol(),PERIOD_D1,1);
      double pdL = iLow(Symbol(), PERIOD_D1,1);
      if(pdH > 0 && pdL > 0)
      {
         double mid = (pdH+pdL)*0.5, half = (pdH-pdL)*0.2;
         g_AsianHigh = mid+half; g_AsianLow = mid-half; g_Asian_IsFallback = true;
         Print("GoldSniperEA: Asian range D1 fallback. H=",DoubleToString(g_AsianHigh,2)," L=",DoubleToString(g_AsianLow,2));
      }
   }
}

void CalcAsianRange()
{
   double newH = 0, newL = 0;
   bool found = ScanAsianBars(1, 24, newH, newL);
   if(found && newH > 0 && newL > 0)
   {
      if(g_Asian_IsFallback)
      {
         Print("GoldSniperEA: Asian range updated to current-day. H=",DoubleToString(newH,2)," L=",DoubleToString(newL,2));
         g_Asian_IsFallback = false;
      }
      g_AsianHigh = newH; g_AsianLow = newL;
   }
   // If current-day session not complete, retain existing (fallback or last known) values
}

//+------------------------------------------------------------------+
//| MODULE 3 — MARKET STRUCTURE SCANNER                              |
//+------------------------------------------------------------------+

void UpdateMarketStructure()
{
   datetime curM1  = iTime(Symbol(), PERIOD_M1,  0);
   datetime curM5  = iTime(Symbol(), PERIOD_M5,  0);
   datetime curM15 = iTime(Symbol(), PERIOD_M15, 0);

   if(curM1 != g_LastM1Bar)
   {
      g_LastM1Bar = curM1;
      UpdateLaguerreRSI(PERIOD_M1, g_Lag_L0_M1,g_Lag_L1_M1,g_Lag_L2_M1,g_Lag_L3_M1,
                        g_LagRSI_Prev_M1, g_LagRSI_M1, g_Trend_M1);
      ScanOrderBlocks(PERIOD_M1,  g_OB_M1,  g_OB_M1_Count);
      ScanFairValueGaps(PERIOD_M1, g_FVG_M1, g_FVG_M1_Count);
      UpdateOBMitigation(PERIOD_M1, g_OB_M1, g_OB_M1_Count);
      UpdateFVGFilled(g_FVG_M1, g_FVG_M1_Count);
      ScanInducements(PERIOD_M1);
   }
   if(curM5 != g_LastM5Bar)
   {
      g_LastM5Bar = curM5;
      UpdateLaguerreRSI(PERIOD_M5, g_Lag_L0_M5,g_Lag_L1_M5,g_Lag_L2_M5,g_Lag_L3_M5,
                        g_LagRSI_Prev_M5, g_LagRSI_M5, g_Trend_M5);
      ScanOrderBlocks(PERIOD_M5,  g_OB_M5,  g_OB_M5_Count);
      ScanFairValueGaps(PERIOD_M5, g_FVG_M5, g_FVG_M5_Count);
      UpdateOBMitigation(PERIOD_M5, g_OB_M5, g_OB_M5_Count);
      UpdateFVGFilled(g_FVG_M5, g_FVG_M5_Count);
      UpdatePOC();
   }
   if(curM15 != g_LastM15Bar)
   {
      g_LastM15Bar = curM15;
      UpdateLaguerreRSI(PERIOD_M15, g_Lag_L0_M15,g_Lag_L1_M15,g_Lag_L2_M15,g_Lag_L3_M15,
                        g_LagRSI_Prev_M15, g_LagRSI_M15, g_Trend_M15);
      ScanOrderBlocks(PERIOD_M15, g_OB_M15, g_OB_M15_Count);
      ScanFairValueGaps(PERIOD_M15,g_FVG_M15,g_FVG_M15_Count);
      UpdateOBMitigation(PERIOD_M15, g_OB_M15, g_OB_M15_Count);
      UpdateFVGFilled(g_FVG_M15, g_FVG_M15_Count);
   }
}

void UpdateLaguerreRSI(ENUM_TIMEFRAMES tf,
                       double &L0, double &L1, double &L2, double &L3,
                       double &prevRSI, double &rsi, ENUM_BIAS &trend)
{
   double gamma = (double)LaguerreGamma_Value / 100.0;
   double price = iClose(Symbol(), tf, 1);

   double L0n = (1.0-gamma)*price + gamma*L0;
   double L1n = -gamma*L0n + L0 + gamma*L1;
   double L2n = -gamma*L1n + L1 + gamma*L2;
   double L3n = -gamma*L2n + L2 + gamma*L3;

   double cu=0, cd=0;
   if(L0n>=L1n) cu+=L0n-L1n; else cd+=L1n-L0n;
   if(L1n>=L2n) cu+=L1n-L2n; else cd+=L2n-L1n;
   if(L2n>=L3n) cu+=L2n-L3n; else cd+=L3n-L2n;

   prevRSI = rsi;
   rsi = (cu+cd > 0) ? cu/(cu+cd) : 0.5;
   L0=L0n; L1=L1n; L2=L2n; L3=L3n;

   if(rsi>0.5 && rsi>prevRSI)      trend = BIAS_LONG;
   else if(rsi<0.5 && rsi<prevRSI) trend = BIAS_SHORT;
   else                             trend = BIAS_NEUTRAL;
}

void ScanOrderBlocks(ENUM_TIMEFRAMES tf, OrderBlock &obs[], int &count)
{
   int atrHandle = (tf==PERIOD_M1)?h_ATR_M1:(tf==PERIOD_M5)?h_ATR_M5:h_ATR_M15;
   if(atrHandle == INVALID_HANDLE) return;
   double atrArr[];
   ArraySetAsSeries(atrArr, true);
   if(CopyBuffer(atrHandle, 0, 1, 1, atrArr) < 1) return;
   double atrVal = atrArr[0];
   if(atrVal <= 0) return;

   for(int i = 2; i < 10; i++)
   {
      double o1=iOpen(Symbol(),tf,i),  c1=iClose(Symbol(),tf,i);
      double h1=iHigh(Symbol(),tf,i),  l1=iLow(Symbol(),tf,i);
      double moveLow  = iLow(Symbol(),tf,i-1);
      double moveHigh = iHigh(Symbol(),tf,i-1);
      double move     = moveHigh - moveLow;

      // Bullish OB: bearish candle before strong bullish move
      if(c1<o1 && move>3.0*atrVal && iClose(Symbol(),tf,i-1)>iHigh(Symbol(),tf,i))
      {
         bool found=false;
         for(int k=0;k<count;k++)
            if(MathAbs(obs[k].low-l1)<g_Point*2 && obs[k].isBullish){found=true;break;}
         if(!found && count<MAX_OB_HISTORY)
         {
            obs[count].high     =h1; obs[count].low=l1;
            obs[count].mid      =(h1+l1)*0.5;
            obs[count].barTime  =iTime(Symbol(),tf,i);
            obs[count].isBullish=true; obs[count].mitigated=false;
            obs[count].tf       =tf;
            count++;
         }
      }
      // Bearish OB: bullish candle before strong bearish move
      if(c1>o1 && move>3.0*atrVal && iClose(Symbol(),tf,i-1)<iLow(Symbol(),tf,i))
      {
         bool found=false;
         for(int k=0;k<count;k++)
            if(MathAbs(obs[k].high-h1)<g_Point*2 && !obs[k].isBullish){found=true;break;}
         if(!found && count<MAX_OB_HISTORY)
         {
            obs[count].high     =h1; obs[count].low=l1;
            obs[count].mid      =(h1+l1)*0.5;
            obs[count].barTime  =iTime(Symbol(),tf,i);
            obs[count].isBullish=false; obs[count].mitigated=false;
            obs[count].tf       =tf;
            count++;
         }
      }
   }
}

void UpdateOBMitigation(ENUM_TIMEFRAMES tf, OrderBlock &obs[], int &count)
{
   double closePrice = iClose(Symbol(), tf, 1);
   for(int i=0;i<count;i++)
   {
      if(obs[i].mitigated) continue;
      if(obs[i].isBullish  && closePrice<obs[i].low)  { obs[i].mitigated=true; continue; }
      if(!obs[i].isBullish && closePrice>obs[i].high) { obs[i].mitigated=true; continue; }
   }
}

void ScanFairValueGaps(ENUM_TIMEFRAMES tf, FairValueGap &fvgs[], int &count)
{
   for(int i=2;i<15;i++)
   {
      double h0=iHigh(Symbol(),tf,i-2), l0=iLow(Symbol(),tf,i-2);
      double h2=iHigh(Symbol(),tf,i),   l2=iLow(Symbol(),tf,i);

      if(h2<l0)  // Bullish FVG
      {
         bool found=false;
         for(int k=0;k<count;k++) if(MathAbs(fvgs[k].lower-h2)<g_Point){found=true;break;}
         if(!found && count<MAX_FVG_HISTORY)
         {
            fvgs[count].upper=l0; fvgs[count].lower=h2;
            fvgs[count].barTime=iTime(Symbol(),tf,i);
            fvgs[count].isBullish=true; fvgs[count].filled=false; fvgs[count].tf=tf;
            count++;
         }
      }
      if(l2>h0)  // Bearish FVG
      {
         bool found=false;
         for(int k=0;k<count;k++) if(MathAbs(fvgs[k].upper-l2)<g_Point){found=true;break;}
         if(!found && count<MAX_FVG_HISTORY)
         {
            fvgs[count].upper=l2; fvgs[count].lower=h0;
            fvgs[count].barTime=iTime(Symbol(),tf,i);
            fvgs[count].isBullish=false; fvgs[count].filled=false; fvgs[count].tf=tf;
            count++;
         }
      }
   }
}

void UpdateFVGFilled(FairValueGap &fvgs[], int &count)
{
   double bid = g_CachedBid;
   for(int i=0;i<count;i++)
   {
      if(!fvgs[i].filled && bid>=fvgs[i].lower && bid<=fvgs[i].upper)
         fvgs[i].filled=true;
   }
}

void ScanInducements(ENUM_TIMEFRAMES tf)
{
   g_InducementCount = 0;
   double eqTol = 2.0 * g_Point;
   for(int i=2;i<20;i++)
   {
      double h1=iHigh(Symbol(),tf,i), l1=iLow(Symbol(),tf,i);
      for(int j=i+1;j<20;j++)
      {
         double h2=iHigh(Symbol(),tf,j), l2=iLow(Symbol(),tf,j);
         if(MathAbs(h1-h2)<=eqTol && g_InducementCount<20)
         {
            g_Inducements[g_InducementCount].price      =(h1+h2)*0.5;
            g_Inducements[g_InducementCount].isEqualHigh=true;
            g_Inducements[g_InducementCount].swept      =false;
            g_Inducements[g_InducementCount].time       =iTime(Symbol(),tf,i);
            g_InducementCount++;
         }
         if(MathAbs(l1-l2)<=eqTol && g_InducementCount<20)
         {
            g_Inducements[g_InducementCount].price      =(l1+l2)*0.5;
            g_Inducements[g_InducementCount].isEqualHigh=false;
            g_Inducements[g_InducementCount].swept      =false;
            g_Inducements[g_InducementCount].time       =iTime(Symbol(),tf,i);
            g_InducementCount++;
         }
      }
   }
   double currentHigh=iHigh(Symbol(),tf,0), currentLow=iLow(Symbol(),tf,0);
   for(int i=0;i<g_InducementCount;i++)
   {
      if( g_Inducements[i].isEqualHigh && currentHigh>g_Inducements[i].price) g_Inducements[i].swept=true;
      if(!g_Inducements[i].isEqualHigh && currentLow <g_Inducements[i].price) g_Inducements[i].swept=true;
   }
}

void UpdatePOC()
{
   // On first call, run immediately (skip 5-bar wait) so S4 gets real POC ASAP
   if(!g_POC_FirstCall)
   {
      g_POC_BarsAgo++;
      if(g_POC_BarsAgo < 5) return;
      g_POC_BarsAgo = 0;
   }
   g_POC_FirstCall = false;

   int    lookback  = 50;   // 50-bar POC lookback (was 100)
   double priceStep = g_Point * 10;
   if(priceStep <= 0) priceStep = 0.1;

   double highest = iHigh(Symbol(),PERIOD_M5,1);
   double lowest  = iLow(Symbol(), PERIOD_M5,lookback-1);
   for(int i=1;i<lookback;i++)
   {
      double h=iHigh(Symbol(),PERIOD_M5,i), l=iLow(Symbol(),PERIOD_M5,i);
      if(h>highest) highest=h;
      if(l<lowest)  lowest=l;
   }
   int buckets=(int)MathCeil((highest-lowest)/priceStep)+1;
   if(buckets>2000 || buckets<=0) return;

   double volArr[];
   ArrayResize(volArr,buckets);
   ArrayInitialize(volArr,0);
   for(int i=1;i<lookback;i++)
   {
      double tp =(iHigh(Symbol(),PERIOD_M5,i)+iLow(Symbol(),PERIOD_M5,i)+iClose(Symbol(),PERIOD_M5,i))/3.0;
      double vol=(double)iVolume(Symbol(),PERIOD_M5,i);
      int bucket=(int)MathFloor((tp-lowest)/priceStep);
      if(bucket>=0 && bucket<buckets) volArr[bucket]+=vol;
   }
   int maxB=0; double maxV=0;
   for(int i=0;i<buckets;i++) if(volArr[i]>maxV){maxV=volArr[i];maxB=i;}
   double newPOC = lowest + maxB*priceStep + priceStep*0.5;
   if(g_POC_IsFallback)
   {
      Print("GoldSniperEA: Real POC=",DoubleToString(newPOC,2)," replaces fallback=",DoubleToString(g_POC,2));
      g_POC_IsFallback = false;
   }
   g_POC        = newPOC;
   g_POC_Volume = maxV;
}

//+------------------------------------------------------------------+
//| MODULE 4 — OPTIONS CONFLUENCE                                    |
//+------------------------------------------------------------------+

void UpdateOptionsBias()
{
   double price = g_CachedBid;
   bool bullCond=(PutCallRatio<0.7 && DeltaNetBias>0 &&
                  (GEXFlipLevel==0||price>GEXFlipLevel) && DEX_Reading>0);
   bool bearCond=(PutCallRatio>1.3 && DeltaNetBias<0 &&
                  (GEXFlipLevel==0||price<GEXFlipLevel) && DEX_Reading<0);
   if     (bullCond) g_OptionsBias = OB_BULLISH;
   else if(bearCond) g_OptionsBias = OB_BEARISH;
   else              g_OptionsBias = OB_NEUTRAL;

   if     (ImpliedVolatility>20.0) g_ATR_Multiplier_IV=1.5;
   else if(ImpliedVolatility<10.0) g_ATR_Multiplier_IV=0.75;
   else                            g_ATR_Multiplier_IV=1.0;
}

bool IsNearMaxPain()
{
   if(MaxPainLevel<=0) return false;
   return (MathAbs(g_CachedBid - MaxPainLevel) <= 50*g_Point*10);
}

//+------------------------------------------------------------------+
//| MODULE 5 — ENTRY SIGNAL ENGINE                                   |
//+------------------------------------------------------------------+

double GetATR(ENUM_TIMEFRAMES tf)
{
   // Floor: 100 points = $1.00 on XAUUSD — guarantees valid SL distance math
   double minATR = g_Point * 100;
   int handle = (tf==PERIOD_M1) ? h_ATR_M1  : (tf==PERIOD_M5) ? h_ATR_M5  :
                (tf==PERIOD_H1) ? h_ATR_H1  : (tf==PERIOD_H4) ? h_ATR_H4  : h_ATR_M15;
   if(handle != INVALID_HANDLE)
   {
      double buf[];
      ArraySetAsSeries(buf, true);
      if(CopyBuffer(handle, 0, 1, 1, buf) == 1 && buf[0] > 0)
         return MathMax(buf[0], minATR);
   }
   // Buffer not ready — estimate from recent high-low range
   double rangeEst = iHigh(Symbol(), tf, 1) - iLow(Symbol(), tf, 1);
   return (rangeEst > minATR) ? rangeEst : minATR;
}

// Validate SL distance against broker minimum stop level
bool ValidateSLDistance(double slDist)
{
   return (slDist >= g_MinStopLevel + g_Point);
}

// Lot sizing with confluence doubling logic
// Base lot is always BaseLot (0.03). If all confluences agree, double up to MaxConfluenceLot (0.15).
double AdjustedLot(double baseLot, int confluenceScore)
{
   double lot = baseLot;
   // Double lot when full confluence (score >= 9 = all five components)
   if(confluenceScore >= 9) lot = MathMin(baseLot * 2.0, MaxConfluenceLot);
   // Halve in reduced or min-lot mode
   if(g_MinLotMode)     lot = MathMax(g_MinLot, lot * 0.5);
   if(g_ReducedLotMode) lot = MathMax(g_MinLot, lot * 0.5);
   // Normalize to lot step
   if(g_LotStep > 0) lot = MathFloor(lot / g_LotStep) * g_LotStep;
   lot = MathMax(lot, g_MinLot);
   lot = MathMin(lot, MaxLot);
   return NormalizeDouble(lot, 2);
}

int CalcConfluenceScore(bool masterBiasOK, bool tickDensityOK,
                        bool microOK, bool optionsOK, bool vwapOK)
{
   int score = 0;
   if(masterBiasOK)  score += 3;
   if(tickDensityOK) score += 2;
   if(microOK)       score += 2;
   if(optionsOK)     score += 2;
   if(vwapOK)        score += 1;
   return score;
}

ENUM_ORDER_TYPE_FILLING GetFillMode()
{
   // SYMBOL_FILLING_FLAGS does not exist in MQL5.
   // Use SYMBOL_FILLING_MODE which returns a bitmask of supported filling modes:
   //   bit 0 (value 1) = ORDER_FILLING_FOK supported
   //   bit 1 (value 2) = ORDER_FILLING_IOC supported
   // If neither bit is set, broker uses RETURN (partial fills allowed).
   long mode = SymbolInfoInteger(Symbol(), SYMBOL_FILLING_MODE);
   if((mode & 2) != 0) return ORDER_FILLING_IOC;   // IOC = bit 1
   if((mode & 1) != 0) return ORDER_FILLING_FOK;   // FOK = bit 0
   return ORDER_FILLING_RETURN;
}

bool HasOpenPosition(int magic)
{
   for(int i=PositionsTotal()-1;i>=0;i--)
      if(g_PosInfo.SelectByIndex(i) &&
         g_PosInfo.Magic()==magic && g_PosInfo.Symbol()==Symbol())
         return true;
   return false;
}

int CountAllPositions()
{
   int n=0;
   for(int i=PositionsTotal()-1;i>=0;i--)
      if(g_PosInfo.SelectByIndex(i) && g_PosInfo.Symbol()==Symbol()) n++;
   return n;
}

// Add a position only if all open positions of the same strategy are in profit (or none exist)
bool AreStrategyPositionsInProfit(int magic)
{
   for(int i=PositionsTotal()-1;i>=0;i--)
   {
      if(!g_PosInfo.SelectByIndex(i)) continue;
      if(g_PosInfo.Symbol()!=Symbol() || (int)g_PosInfo.Magic()!=magic) continue;
      if(g_PosInfo.Profit() < 0) return false;  // at least one is in loss
   }
   return true;  // no positions or all profitable
}

// Check all open positions (any strategy) for profit gate
// AreAllPositionsInProfit() removed — gate disabled

bool OpenPosition(ENUM_ORDER_TYPE type, double lot, double sl, double tp,
                  int magic, string comment)
{
   // MQL5 trade-allowed gate (replaces MQL4 IsTradeAllowed())
   if(!TerminalInfoInteger(TERMINAL_TRADE_ALLOWED)) return false;
   if(!MQLInfoInteger(MQL_TRADE_ALLOWED))           return false;
   if(!AccountInfoInteger(ACCOUNT_TRADE_ALLOWED))   return false;
   if(!AccountInfoInteger(ACCOUNT_TRADE_EXPERT))    return false;

   g_Trade.SetExpertMagicNumber(magic);
   g_Trade.SetTypeFilling(GetFillMode());

   double price = (type==ORDER_TYPE_BUY) ? g_CachedAsk : g_CachedBid;
   double slDist = MathAbs(price - sl);
   if(!ValidateSLDistance(slDist)) sl = (type==ORDER_TYPE_BUY) ?
      price - g_MinStopLevel - g_Point : price + g_MinStopLevel + g_Point;

   sl = NormalizeDouble(sl, g_Digits);
   if(tp>0) tp = NormalizeDouble(tp, g_Digits);

   bool res = (type==ORDER_TYPE_BUY) ?
      g_Trade.Buy( lot, Symbol(), price, sl, tp, comment) :
      g_Trade.Sell(lot, Symbol(), price, sl, tp, comment);

   if(res)
   {
      g_LastOrderTime = TimeCurrent();
      // Snapshot entry equity for 1% stop
      int idx = magic - MAGIC_OB_RETEST;
      if(idx>=0 && idx<7) g_EntryEquity[idx] = AccountInfoDouble(ACCOUNT_EQUITY);
   }
   else
      Print("GoldSniperEA: Order failed magic=",magic," err=",g_Trade.ResultRetcode());
   return res;
}

bool OpenPendingLimit(ENUM_ORDER_TYPE type, double lot, double limitPrice,
                      double sl, double tp, int magic, string comment)
{
   if(!TerminalInfoInteger(TERMINAL_TRADE_ALLOWED)) return false;
   if(!MQLInfoInteger(MQL_TRADE_ALLOWED))           return false;
   if(!AccountInfoInteger(ACCOUNT_TRADE_ALLOWED))   return false;
   if(!AccountInfoInteger(ACCOUNT_TRADE_EXPERT))    return false;
   g_Trade.SetExpertMagicNumber(magic);
   g_Trade.SetTypeFilling(GetFillMode());

   limitPrice = NormalizeDouble(limitPrice, g_Digits);
   sl         = NormalizeDouble(sl,         g_Digits);
   if(tp>0) tp= NormalizeDouble(tp,         g_Digits);

   // Validate SL distance from limit price
   double slDist = MathAbs(limitPrice - sl);
   if(!ValidateSLDistance(slDist))
   {
      sl = (type==ORDER_TYPE_BUY_LIMIT) ?
         limitPrice - g_MinStopLevel - g_Point :
         limitPrice + g_MinStopLevel + g_Point;
      sl = NormalizeDouble(sl, g_Digits);
   }

   datetime expiry = TimeCurrent() + MaxTradeMinutes*60;
   bool res = (type==ORDER_TYPE_BUY_LIMIT) ?
      g_Trade.BuyLimit( lot, limitPrice, Symbol(), sl, tp, ORDER_TIME_SPECIFIED, expiry, comment) :
      g_Trade.SellLimit(lot, limitPrice, Symbol(), sl, tp, ORDER_TIME_SPECIFIED, expiry, comment);

   if(res) g_LastOrderTime = TimeCurrent();
   else    Print("GoldSniperEA: Pending order failed magic=",magic," err=",g_Trade.ResultRetcode());
   return res;
}

// ConfirmSignal() removed — 2-tick gate disabled

// ── Gamma seed: pivot R1/S1 proxy before first FlashAlpha response ─────────
void SeedGammaFallback()
{
   double pdh = iHigh(Symbol(),PERIOD_D1,1);
   double pdl = iLow(Symbol(), PERIOD_D1,1);
   double pdc = iClose(Symbol(),PERIOD_D1,1);
   if(pdh<=0 || pdl<=0 || pdc<=0) return;
   double pivot = (pdh+pdl+pdc)/3.0;
   GammaLevel1          = NormalizeDouble(2.0*pivot - pdl, g_Digits); // R1
   GammaLevel2          = NormalizeDouble(2.0*pivot - pdh, g_Digits); // S1
   GEXFlipLevel         = NormalizeDouble(pivot, g_Digits);
   MaxPainLevel         = NormalizeDouble(pivot - (pdh-pdl)*0.1, g_Digits);
   DealerHedgingBullish = (pdc > pivot);
   g_Gamma_IsFallback   = true;
   Print("GoldSniperEA: Gamma fallback pivot. R1=",DoubleToString(GammaLevel1,2)," S1=",DoubleToString(GammaLevel2,2));
}

// ── FlashAlpha Gamma Import ───────────────────────────────────────────
// Calls three FlashAlpha REST endpoints and maps their JSON fields to the
// runtime gamma variables used throughout the EA.
//
// Endpoint 1: GET /v1/exposure/summary/{symbol}
//   gamma_flip                      → GEXFlipLevel
//   regime ("positive_gamma")       → DealerHedgingBullish (true if positive)
//   exposures.net_gex               → used to derive DeltaNetBias sign
//   exposures.net_dex               → DEX_Reading
//   hedging_estimate.spot_down_1pct.direction == "BUY" → DealerHedgingBullish
//
// Endpoint 2: GET /v1/maxpain/{symbol}
//   max_pain_strike                 → MaxPainLevel
//
// Endpoint 3: GET /v1/exposure/levels/{symbol}
//   levels[0].strike                → GammaLevel1 (highest GEX level)
//   levels[1].strike                → GammaLevel2 (second level)
//
// Endpoint 4: GET /v1/volatility/{symbol}
//   implied_volatility              → ImpliedVolatility
//   put_call_ratio                  → PutCallRatio
//
// JSON parsed with lightweight string scanning (no external library needed).
// MQL5 has no native JSON parser; we extract values by searching for field names.

// Helper: extract a numeric value from JSON by field name
double FA_ExtractDouble(const string &json, const string fieldName)
{
   string search = "\"" + fieldName + "\":";   // builds: "fieldname":
   int    pos    = StringFind(json, search);
   if(pos < 0) return 0.0;
   pos += StringLen(search);
   // skip whitespace and quotes (handles both "123.4" and 123.4)
   while(pos < StringLen(json) && (StringGetCharacter(json,pos)==' ' ||
         StringGetCharacter(json,pos)=='"')) pos++;
   string val = "";
   for(int i=pos; i<StringLen(json); i++)
   {
      ushort c = StringGetCharacter(json, i);
      if(c=='-' || c=='.' || (c>='0' && c<='9')) val += ShortToString(c);
      else if(StringLen(val)>0) break;
   }
   return (StringLen(val)>0) ? StringToDouble(val) : 0.0;
}

// Helper: extract a string value from JSON by field name
string FA_ExtractString(const string &json, const string fieldName)
{
   string search = "\"" + fieldName + "\":\"";   // builds: "fieldname":"
   int    pos    = StringFind(json, search);
   if(pos < 0) return "";
   pos += StringLen(search);
   string val = "";
   for(int i=pos; i<StringLen(json); i++)
   {
      ushort c = StringGetCharacter(json, i);
      if(c=='"') break;
      val += ShortToString(c);
   }
   return val;
}

// Helper: fire a single GET request to lab.flashalpha.com and return body
bool FA_Get(const string path, string &body)
{
   string url     = "https://lab.flashalpha.com" + path;
   string reqHdr  = "X-Api-Key: " + FlashAlpha_APIKey + "\r\n";
   char   post[];
   ArrayResize(post, 0);   // empty body for GET request
   char   resp[];
   string respHdr;
   int    res = WebRequest("GET", url, reqHdr, 5000, post, resp, respHdr);
   if(res < 0)
   {
      int err = GetLastError();
      Print("GoldSniperEA [FlashAlpha] GET ", path, " failed. err=", err,
            ". Ensure lab.flashalpha.com is in Tools>Options>Expert Advisors>WebRequests.");
      return false;
   }
   body = CharArrayToString(resp);
   return true;
}

// Main import function — called from OnTick, respects refresh interval
// Gamma fetches are restricted to London open → NY close only.
// Outside that window options markets are closed or illiquid; fetching would
// either return stale data or waste daily API quota unnecessarily.
void ImportGammaData()
{
   if(StringLen(FlashAlpha_APIKey) < 10) return;  // no key configured
   if(TimeCurrent() - g_LastGammaFetch < GammaRefreshMinutes * 60) return;

   // ── Session gate: London open (LondonStartHour GMT) to NY close (NYEndHour GMT) ──
   // We use the same LondonStartHour / NYEndHour inputs that govern trade sessions,
   // so the gamma window is always consistent with the trading window.
   MqlDateTime gdt; TimeToStruct(TimeCurrent(), gdt);
   int  gHour      = gdt.hour;
   int  gMins      = gdt.min;
   // Convert current time to fractional hours for a clean range check
   double gTimeFrac = gHour + gMins / 60.0;
   double londonOpen = (double)LondonStartHour;           // e.g. 8.0
   double nyClose    = (double)NYEndHour;                 // e.g. 17.0
   bool   inGammaWindow = (gTimeFrac >= londonOpen && gTimeFrac < nyClose);
   if(!inGammaWindow)
   {
      // Outside trading hours — skip silently to preserve API quota.
      // Do NOT reset g_LastGammaFetch so the timer carries over correctly.
      return;
   }

   string sym  = FlashAlpha_Symbol;  // e.g. "GLD"
   string body = "";
   bool   ok   = false;

   // ── Endpoint 1: Exposure Summary ────────────────────────────────
   ok = FA_Get("/v1/exposure/summary/" + sym, body);
   if(ok && StringLen(body) > 20)
   {
      GEXFlipLevel = FA_ExtractDouble(body, "gamma_flip");
      DEX_Reading  = FA_ExtractDouble(body, "net_dex");

      // net_gex sign → DeltaNetBias
      double netGex  = FA_ExtractDouble(body, "net_gex");
      DeltaNetBias   = netGex;

      // regime field: "positive_gamma" → dealer long gamma → bullish hedging
      string regime  = FA_ExtractString(body, "regime");
      DealerHedgingBullish = (regime == "positive_gamma");

      // Cross-check with hedging_estimate: if dealer buys on dip → bullish
      // The hedging_estimate.spot_down_1pct.direction field confirms dealer stance
      int    downPos = StringFind(body, "spot_down_1pct");
      if(downPos >= 0)
      {
         string subBody = StringSubstr(body, downPos, 120);
         string dir     = FA_ExtractString(subBody, "direction");
         if(StringLen(dir) > 0)
            DealerHedgingBullish = (dir == "BUY");   // BUY on dip = long gamma = bullish
      }
   }
   else if(!ok) { ApplyFallbackGamma(); return; }

   // ── Endpoint 2: Max Pain ─────────────────────────────────────────
   ok = FA_Get("/v1/maxpain/" + sym, body);
   if(ok && StringLen(body) > 10)
      MaxPainLevel = FA_ExtractDouble(body, "max_pain_strike");
   else if(!ok) { ApplyFallbackGamma(); return; }

   // ── Endpoint 3: Key Levels (GammaLevel1, GammaLevel2) ────────────
   ok = FA_Get("/v1/exposure/levels/" + sym, body);
   if(ok && StringLen(body) > 10)
   {
      // Response: {"levels":[{"strike":595,"gex":...},{"strike":590,"gex":...},...]}
      // Extract first two strike values from the levels array
      string  lvlBody = body;
      GammaLevel1 = 0; GammaLevel2 = 0;
      int firstStrike  = StringFind(lvlBody, "\"strike\":");
      if(firstStrike >= 0)
      {
         GammaLevel1 = FA_ExtractDouble(StringSubstr(lvlBody, firstStrike, 40), "strike");
         int secondStrike = StringFind(lvlBody, "\"strike\":", firstStrike + 5);
         if(secondStrike >= 0)
            GammaLevel2 = FA_ExtractDouble(StringSubstr(lvlBody, secondStrike, 40), "strike");
      }
   }
   else if(!ok) { ApplyFallbackGamma(); return; }

   // ── Endpoint 4: Volatility (IV + PCR) ────────────────────────────
   ok = FA_Get("/v1/volatility/" + sym, body);
   if(ok && StringLen(body) > 10)
   {
      double iv = FA_ExtractDouble(body, "implied_volatility");
      if(iv > 0) ImpliedVolatility = iv * 100.0;  // API returns 0.18 → we use 18.0
      double pcr = FA_ExtractDouble(body, "put_call_ratio");
      if(pcr > 0) PutCallRatio = pcr;
   }
   // volatility failure is non-fatal; keep previous values

   g_LastGammaFetch = TimeCurrent();
   if(g_Gamma_IsFallback)
   { Print("GoldSniperEA [FlashAlpha] Real gamma received — pivot fallback overwritten."); g_Gamma_IsFallback = false; }
   Print("GoldSniperEA [FlashAlpha] Gamma refreshed — ",
         "MaxPain=", DoubleToString(MaxPainLevel,2),
         " GEXFlip=", DoubleToString(GEXFlipLevel,2),
         " IV=", DoubleToString(ImpliedVolatility,1), "%",
         " PCR=", DoubleToString(PutCallRatio,2),
         " G1=", DoubleToString(GammaLevel1,2),
         " G2=", DoubleToString(GammaLevel2,2),
         " DealerBull=", DealerHedgingBullish ? "YES" : "NO");
}

// Apply manual fallback values when WebRequest fails
void ApplyFallbackGamma()
{
   MaxPainLevel      = MaxPainLevel_FB;
   GEXFlipLevel      = GEXFlipLevel_FB;
   PutCallRatio      = PutCallRatio_FB;
   ImpliedVolatility = ImpliedVolatility_FB;
   DeltaNetBias      = DeltaNetBias_FB;
   DEX_Reading       = DEX_Reading_FB;
   GammaLevel1       = GammaLevel1_FB;
   GammaLevel2       = GammaLevel2_FB;
   DealerHedgingBullish = DealerHedgingBullish_FB;
   g_LastGammaFetch  = TimeCurrent();
   Print("GoldSniperEA [FlashAlpha] WebRequest failed — using fallback gamma values.");
}

//── Strategy 1 — Order Block Retest ──────────────────────────────────
void CheckStrategy1_OBRetest(bool noStackLong, bool noStackShort)
{
   if(HasOpenPosition(MAGIC_OB_RETEST)) return;
   int slIdx = MAGIC_OB_RETEST - MAGIC_OB_RETEST;  // = 0
   if(TimeCurrent() < g_SLCooldownUntil[slIdx]) return;  // SL cooldown active
   if(!g_InstitutionalZone) return;  // Require institutional zone for all strategies

   double price = g_CachedBid;
   double atr   = GetATR(PERIOD_M5);
   if(atr<=0) return;

   // Scan M5 OBs then M15 OBs — explicit loops avoid MQL5 pointer-to-static-array error
   #define S1_CHECK_OB(obArr, obCnt) \
      for(int i=0;i<obCnt;i++) \
      { \
         if(obArr[i].mitigated) continue; \
         bool inBullOB=(obArr[i].isBullish  && price>=obArr[i].low-g_Point*5 && price<=obArr[i].high+g_Point*5); \
         bool inBearOB=(!obArr[i].isBullish && price>=obArr[i].low-g_Point*5 && price<=obArr[i].high+g_Point*5); \
         if(inBullOB && g_MasterBias==BIAS_LONG && noStackLong) \
         { \
            int  score=CalcConfluenceScore(true,g_InstitutionalZone,g_BullishMicro, \
                       (g_OptionsBias==OB_BULLISH||g_OptionsBias==OB_NEUTRAL),(g_VWAP_Bias==BIAS_LONG)); \
            if(score<3) continue; \
            double sl=NormalizeDouble(obArr[i].low-atr*ATR_Min_Multiplier,g_Digits); \
            if(!ValidateSLDistance(MathAbs(g_CachedAsk-sl))) continue; \
            double lot=AdjustedLot(BaseLot,score); \
            g_Trade.SetDeviationInPoints(2); \
            if(OpenPosition(ORDER_TYPE_BUY,lot,sl,0,MAGIC_OB_RETEST,"S1_OB_LONG")) \
            { g_LastLongEntryTime=TimeCurrent(); g_ActiveSignals+="S1:BULL_OB "; \
              LogSignal("Strategy1_OBRetest","LONG",g_CachedAsk,sl); } \
            g_Trade.SetDeviationInPoints(20); return; \
         } \
         if(inBearOB && g_MasterBias==BIAS_SHORT && noStackShort) \
         { \
            int  score=CalcConfluenceScore(true,g_InstitutionalZone,g_BearishMicro, \
                       (g_OptionsBias==OB_BEARISH||g_OptionsBias==OB_NEUTRAL),(g_VWAP_Bias==BIAS_SHORT)); \
            if(score<3) continue; \
            double sl=NormalizeDouble(obArr[i].high+atr*ATR_Min_Multiplier,g_Digits); \
            if(!ValidateSLDistance(MathAbs(sl-g_CachedBid))) continue; \
            double lot=AdjustedLot(BaseLot,score); \
            g_Trade.SetDeviationInPoints(2); \
            if(OpenPosition(ORDER_TYPE_SELL,lot,sl,0,MAGIC_OB_RETEST,"S1_OB_SHORT")) \
            { g_LastShortEntryTime=TimeCurrent(); g_ActiveSignals+="S1:BEAR_OB "; \
              LogSignal("Strategy1_OBRetest","SHORT",g_CachedBid,sl); } \
            g_Trade.SetDeviationInPoints(20); return; \
         } \
      }

   S1_CHECK_OB(g_OB_M5,  g_OB_M5_Count)
   S1_CHECK_OB(g_OB_M15, g_OB_M15_Count)
   #undef S1_CHECK_OB
}

//── Strategy 2 — FVG Fill ────────────────────────────────────────────
void CheckStrategy2_FVGFill(bool noStackLong, bool noStackShort)
{
   if(HasOpenPosition(MAGIC_FVG_FILL)) return;
   int slIdx = MAGIC_FVG_FILL - MAGIC_OB_RETEST;  // = 1
   if(TimeCurrent() < g_SLCooldownUntil[slIdx]) return;
   if(!g_InstitutionalZone) return;  // Require institutional zone

   double price = g_CachedBid;
   double atr   = GetATR(PERIOD_M5);
   if(atr<=0) return;

   // Scan M1 FVGs then M5 FVGs — explicit loops avoid MQL5 pointer-to-static-array error
   #define S2_CHECK_FVG(fvgArr, fvgCnt) \
      for(int i=0;i<fvgCnt;i++) \
      { \
         if(fvgArr[i].filled) continue; \
         bool priceFilling=(price>=fvgArr[i].lower && price<=fvgArr[i].upper); \
         double dist=MathMin(MathAbs(price-fvgArr[i].lower),MathAbs(price-fvgArr[i].upper)); \
         if(!priceFilling && dist>atr*0.5) continue; \
         if(fvgArr[i].isBullish && g_MasterBias==BIAS_LONG && g_VWAP_Bias==BIAS_LONG && noStackLong) \
         { \
            double sl=NormalizeDouble(fvgArr[i].lower-atr*ATR_Min_Multiplier,g_Digits); \
            if(!ValidateSLDistance(MathAbs(g_CachedAsk-sl))) continue; \
            double lot=AdjustedLot(BaseLot,CalcConfluenceScore(true,g_InstitutionalZone,g_BullishMicro, \
                       (g_OptionsBias!=OB_BEARISH),true)); \
            g_Trade.SetDeviationInPoints(2); \
            if(OpenPosition(ORDER_TYPE_BUY,lot,sl,0,MAGIC_FVG_FILL,"S2_FVG_LONG")) \
            { g_LastLongEntryTime=TimeCurrent(); g_ActiveSignals+="S2:BULL_FVG "; \
              LogSignal("Strategy2_FVGFill","LONG",g_CachedAsk,sl); } \
            g_Trade.SetDeviationInPoints(20); return; \
         } \
         if(!fvgArr[i].isBullish && g_MasterBias==BIAS_SHORT && g_VWAP_Bias==BIAS_SHORT && noStackShort) \
         { \
            double sl=NormalizeDouble(fvgArr[i].upper+atr*ATR_Min_Multiplier,g_Digits); \
            if(!ValidateSLDistance(MathAbs(sl-g_CachedBid))) continue; \
            double lot=AdjustedLot(BaseLot,CalcConfluenceScore(true,g_InstitutionalZone,g_BearishMicro, \
                       (g_OptionsBias!=OB_BULLISH),true)); \
            g_Trade.SetDeviationInPoints(2); \
            if(OpenPosition(ORDER_TYPE_SELL,lot,sl,0,MAGIC_FVG_FILL,"S2_FVG_SHORT")) \
            { g_LastShortEntryTime=TimeCurrent(); g_ActiveSignals+="S2:BEAR_FVG "; \
              LogSignal("Strategy2_FVGFill","SHORT",g_CachedBid,sl); } \
            g_Trade.SetDeviationInPoints(20); return; \
         } \
      }

   S2_CHECK_FVG(g_FVG_M1, g_FVG_M1_Count)
   S2_CHECK_FVG(g_FVG_M5, g_FVG_M5_Count)
   #undef S2_CHECK_FVG
}

//── Strategy 3 — Inducement Sweep ────────────────────────────────────
void CheckStrategy3_Inducement(bool noStackLong, bool noStackShort)
{
   if(HasOpenPosition(MAGIC_INDUCEMENT)) return;
   int slIdx = MAGIC_INDUCEMENT - MAGIC_OB_RETEST;  // = 2
   if(TimeCurrent() < g_SLCooldownUntil[slIdx]) return;
   if(!g_InstitutionalZone) return;  // Require institutional zone

   double price = g_CachedBid;
   double atr   = GetATR(PERIOD_M1);
   if(atr<=0) return;

   for(int i=0;i<g_InducementCount;i++)
   {
      if(!g_Inducements[i].swept) continue;
      if(g_Inducements[i].isEqualHigh && g_MasterBias==BIAS_SHORT && noStackShort)
      {
         if(!IsReversalCandle(PERIOD_M1,false)) continue;
         double sl=NormalizeDouble(g_Inducements[i].price+atr*ATR_Min_Multiplier,g_Digits);
         if(!ValidateSLDistance(MathAbs(sl-price))) continue;
         double lot=AdjustedLot(BaseLot, CalcConfluenceScore(true,g_InstitutionalZone,g_BearishMicro,
                    (g_OptionsBias!=OB_BULLISH),(g_VWAP_Bias==BIAS_SHORT)));
         if(OpenPosition(ORDER_TYPE_SELL,lot,sl,0,MAGIC_INDUCEMENT,"S3_IND_SHORT"))
         {
            g_LastShortEntryTime = TimeCurrent();
            g_ActiveSignals+="S3:SWEEP_SHORT ";
            LogSignal("Strategy3_Inducement","SHORT",price,sl);
         }
         return;
      }
      if(!g_Inducements[i].isEqualHigh && g_MasterBias==BIAS_LONG && noStackLong)
      {
         if(!IsReversalCandle(PERIOD_M1,true)) continue;
         double sl=NormalizeDouble(g_Inducements[i].price-atr*ATR_Min_Multiplier,g_Digits);
         if(!ValidateSLDistance(MathAbs(price-sl))) continue;
         double lot=AdjustedLot(BaseLot, CalcConfluenceScore(true,g_InstitutionalZone,g_BullishMicro,
                    (g_OptionsBias!=OB_BEARISH),(g_VWAP_Bias==BIAS_LONG)));
         if(OpenPosition(ORDER_TYPE_BUY,lot,sl,0,MAGIC_INDUCEMENT,"S3_IND_LONG"))
         {
            g_LastLongEntryTime = TimeCurrent();
            g_ActiveSignals+="S3:SWEEP_LONG ";
            LogSignal("Strategy3_Inducement","LONG",price,sl);
         }
         return;
      }
   }
}

bool IsReversalCandle(ENUM_TIMEFRAMES tf, bool bullish)
{
   double o1=iOpen(Symbol(),tf,1), c1=iClose(Symbol(),tf,1);
   double h1=iHigh(Symbol(),tf,1), l1=iLow(Symbol(),tf,1);
   double o2=iOpen(Symbol(),tf,2), c2=iClose(Symbol(),tf,2);
   double body1=MathAbs(c1-o1);
   if(bullish)
   {
      bool engulf=(c1>o1 && c1>o2 && o1<c2);
      bool pin   =(c1>o1 && (o1-l1)>2.0*body1);
      return (engulf||pin);
   }
   bool engulf=(c1<o1 && c1<o2 && o1>c2);
   bool pin   =(c1<o1 && (h1-o1)>2.0*body1);
   return (engulf||pin);
}

//── Strategy 4 — POC Scalp ───────────────────────────────────────────
void CheckStrategy4_POCScalp(bool noStackLong, bool noStackShort)
{
   if(HasOpenPosition(MAGIC_POC_SCALP)) return;
   int slIdx = MAGIC_POC_SCALP - MAGIC_OB_RETEST;  // = 3
   if(TimeCurrent() < g_SLCooldownUntil[slIdx]) return;
   if(!g_InstitutionalZone) return;  // Require institutional zone
   // Use fallback POC (VWAP/midpoint) if real POC not yet calculated
   if(g_POC <= 0) return;   // absolute safety — should never trigger after OnInit seed
   static bool s4FallbackLogged = false;
   if(g_POC_IsFallback && !s4FallbackLogged)
   { Print("GoldSniperEA S4: Using fallback POC=",DoubleToString(g_POC,2)," (real POC pending)"); s4FallbackLogged=true; }
   if(!g_POC_IsFallback) s4FallbackLogged = false;

   double price = g_CachedBid;
   double atr   = GetATR(PERIOD_M5);

   // POC tolerance: POC_TOLERANCE_PTS points
   double tolerance = POC_TOLERANCE_PTS * g_Point * 10;
   if(MathAbs(price-g_POC)>tolerance) return;

   double vol1=(double)iVolume(Symbol(),PERIOD_M5,1);
   double vol2=(double)iVolume(Symbol(),PERIOD_M5,2);
   double vol3=(double)iVolume(Symbol(),PERIOD_M5,3);
   double avgVol=(vol2+vol3)*0.5;
   bool absorption=(vol1>avgVol*VOLUME_ABSORPTION_RATIO);
   bool smallBody =(MathAbs(iClose(Symbol(),PERIOD_M5,1)-iOpen(Symbol(),PERIOD_M5,1))<atr*0.3);
   if(!absorption||!smallBody) return;
   if(g_OptionsBias==OB_NEUTRAL && g_MasterBias==BIAS_NEUTRAL) return;

   bool goBuy =(price<g_VWAP && g_MasterBias!=BIAS_SHORT && noStackLong);
   bool goSell=(price>g_VWAP && g_MasterBias!=BIAS_LONG  && noStackShort);
   double slDist=atr*ATR_Min_Multiplier*g_ATR_Multiplier_IV;
   if(!ValidateSLDistance(slDist)) return;
   double lot=AdjustedLot(BaseLot, CalcConfluenceScore(true,g_InstitutionalZone,
               goBuy?g_BullishMicro:g_BearishMicro,(g_OptionsBias!=OB_NEUTRAL),(g_VWAP_Bias!=BIAS_NEUTRAL)));

   if(goBuy)
   {
      double sl=NormalizeDouble(price-slDist,g_Digits);
      double tp=NormalizeDouble(g_VWAP,g_Digits);
      g_Trade.SetDeviationInPoints(2);
      if(OpenPosition(ORDER_TYPE_BUY,lot,sl,tp,MAGIC_POC_SCALP,"S4_POC_LONG"))
      {
         g_LastLongEntryTime = TimeCurrent();
         g_ActiveSignals+="S4:POC_LONG ";
         LogSignal("Strategy4_POCScalp","LONG",g_CachedAsk,sl);
      }
      g_Trade.SetDeviationInPoints(20);
   }
   else if(goSell)
   {
      double sl=NormalizeDouble(price+slDist,g_Digits);
      double tp=NormalizeDouble(g_VWAP,g_Digits);
      g_Trade.SetDeviationInPoints(2);
      if(OpenPosition(ORDER_TYPE_SELL,lot,sl,tp,MAGIC_POC_SCALP,"S4_POC_SHORT"))
      {
         g_LastShortEntryTime = TimeCurrent();
         g_ActiveSignals+="S4:POC_SHORT ";
         LogSignal("Strategy4_POCScalp","SHORT",g_CachedBid,sl);
      }
      g_Trade.SetDeviationInPoints(20);
   }
}

//── Strategy 5 — Asian Range Breakout ────────────────────────────────
void CheckStrategy5_AsianBreakout(bool noStackLong, bool noStackShort)
{
   if(HasOpenPosition(MAGIC_ASIAN_BRK)) return;
   int slIdx = MAGIC_ASIAN_BRK - MAGIC_OB_RETEST;  // = 4
   if(TimeCurrent() < g_SLCooldownUntil[slIdx]) return;
   if(!g_InstitutionalZone) return;
   if(g_AsianHigh <= 0 || g_AsianLow <= 0) return;  // absolute safety only
   static bool s5FallbackLogged = false;
   if(g_Asian_IsFallback && !s5FallbackLogged)
   { Print("GoldSniperEA S5: Fallback Asian range H=",DoubleToString(g_AsianHigh,2)," L=",DoubleToString(g_AsianLow,2)); s5FallbackLogged=true; }
   if(!g_Asian_IsFallback) s5FallbackLogged = false;

   MqlDateTime dt; TimeToStruct(TimeCurrent(),dt);

   // Time-of-day micro-session: only trade AFTER first 5 min of London/NY open
   // London opens at LondonStartHour:00 → trade after LondonStartHour:05
   // NY opens at NYStartHour:00 → trade after NYStartHour:05
   bool inLondonOpen = (dt.hour==LondonStartHour && dt.min < 5);
   bool inNYOpen     = (dt.hour==NYStartHour     && dt.min < 5);
   if(inLondonOpen || inNYOpen) return;  // skip wild-spike first 5 minutes

   if(dt.hour<LondonStartHour||dt.hour>=LondonStartHour+2) return;

   double price=g_CachedBid, ask=g_CachedAsk;
   double atr=GetATR(PERIOD_M5);
   if(atr<=0) return;

   double bodyM5 =MathAbs(iClose(Symbol(),PERIOD_M5,1)-iOpen(Symbol(),PERIOD_M5,1));
   double closeM5=iClose(Symbol(),PERIOD_M5,1);
   bool strongCandle=(bodyM5>atr*0.75);
   bool speedSpike  =(g_TickSpeed>=MinTickSpeed*2);

   if(closeM5>g_AsianHigh && g_MasterBias==BIAS_LONG && strongCandle && speedSpike && noStackLong)
   {
      double sl=NormalizeDouble(g_AsianHigh-atr*ATR_Min_Multiplier,g_Digits);
      if(!ValidateSLDistance(MathAbs(ask-sl))) return;
      double lot=AdjustedLot(BaseLot, CalcConfluenceScore(true,g_InstitutionalZone,g_BullishMicro,
                 (g_OptionsBias!=OB_BEARISH),(g_VWAP_Bias==BIAS_LONG)));
      if(OpenPosition(ORDER_TYPE_BUY,lot,sl,0,MAGIC_ASIAN_BRK,"S5_ASIAN_BULL"))
      {
         g_LastLongEntryTime = TimeCurrent();
         g_ActiveSignals+="S5:ASIAN_BULL ";
         LogSignal("Strategy5_AsianBreakout","LONG",ask,sl);
      }
      return;
   }
   if(closeM5<g_AsianLow && g_MasterBias==BIAS_SHORT && strongCandle && speedSpike && noStackShort)
   {
      double sl=NormalizeDouble(g_AsianLow+atr*ATR_Min_Multiplier,g_Digits);
      if(!ValidateSLDistance(MathAbs(sl-price))) return;
      double lot=AdjustedLot(BaseLot, CalcConfluenceScore(true,g_InstitutionalZone,g_BearishMicro,
                 (g_OptionsBias!=OB_BULLISH),(g_VWAP_Bias==BIAS_SHORT)));
      if(OpenPosition(ORDER_TYPE_SELL,lot,sl,0,MAGIC_ASIAN_BRK,"S5_ASIAN_BEAR"))
      {
         g_LastShortEntryTime = TimeCurrent();
         g_ActiveSignals+="S5:ASIAN_BEAR ";
         LogSignal("Strategy5_AsianBreakout","SHORT",price,sl);
      }
   }
}

//── Strategy 6 — Gamma Level Scalp ───────────────────────────────────
void CheckStrategy6_GammaScalp(bool noStackLong, bool noStackShort)
{
   if(HasOpenPosition(MAGIC_GAMMA_SCALP)) return;
   int slIdx = MAGIC_GAMMA_SCALP - MAGIC_OB_RETEST;  // = 5
   if(TimeCurrent() < g_SLCooldownUntil[slIdx]) return;
   if(!g_InstitutionalZone) return;
   if(GammaLevel1 <= 0 && GammaLevel2 <= 0) return;  // absolute safety only
   static bool s6FallbackLogged = false;
   if(g_Gamma_IsFallback && !s6FallbackLogged)
   { Print("GoldSniperEA S6: Pivot gamma proxy G1=",DoubleToString(GammaLevel1,2)," G2=",DoubleToString(GammaLevel2,2)); s6FallbackLogged=true; }
   if(!g_Gamma_IsFallback) s6FallbackLogged = false;

   // Time-of-day: avoid first 5 min of London and NY opens
   MqlDateTime dtg; TimeToStruct(TimeCurrent(),dtg);
   bool inLondonOpen = (dtg.hour==LondonStartHour && dtg.min < 5);
   bool inNYOpen     = (dtg.hour==NYStartHour     && dtg.min < 5);
   if(inLondonOpen || inNYOpen) return;

   double price=g_CachedBid, ask=g_CachedAsk;
   double atr=GetATR(PERIOD_M5);
   if(atr<=0) return;
   double tol=atr*0.3;

   for(int gl=1;gl<=2;gl++)
   {
      double level=(gl==1)?GammaLevel1:GammaLevel2;
      if(level<=0) continue;
      if(MathAbs(price-level)>tol) continue;
      bool revM1=IsReversalCandle(PERIOD_M1,price<level);
      bool revM5=IsReversalCandle(PERIOD_M5,price<level);
      if(!revM1&&!revM5) continue;
      double target=(g_VWAP>0)?g_VWAP:(g_POC>0?g_POC:0);
      double slDist=atr*0.7*g_ATR_Multiplier_IV;
      if(!ValidateSLDistance(slDist)) continue;
      double lot=AdjustedLot(BaseLot, CalcConfluenceScore(true,g_InstitutionalZone,
                 (price<level)?g_BullishMicro:g_BearishMicro,(g_OptionsBias!=OB_NEUTRAL),(g_VWAP_Bias!=BIAS_NEUTRAL)));
      if(price>level && !DealerHedgingBullish && noStackShort)
      {
         double sl=NormalizeDouble(price+slDist,g_Digits);
         double tp=(target>0&&target<price)?NormalizeDouble(target,g_Digits):0;
         if(OpenPosition(ORDER_TYPE_SELL,lot,sl,tp,MAGIC_GAMMA_SCALP,"S6_GAMMA_SHORT"))
         {
            g_LastShortEntryTime = TimeCurrent();
            g_ActiveSignals+="S6:GAMMA_SHORT ";
            LogSignal("Strategy6_GammaScalp","SHORT",price,sl);
         }
      }
      else if(price<level && DealerHedgingBullish && noStackLong)
      {
         double sl=NormalizeDouble(ask-slDist,g_Digits);
         double tp=(target>0&&target>ask)?NormalizeDouble(target,g_Digits):0;
         if(OpenPosition(ORDER_TYPE_BUY,lot,sl,tp,MAGIC_GAMMA_SCALP,"S6_GAMMA_LONG"))
         {
            g_LastLongEntryTime = TimeCurrent();
            g_ActiveSignals+="S6:GAMMA_LONG ";
            LogSignal("Strategy6_GammaScalp","LONG",ask,sl);
         }
      }
      break;
   }
}

//+------------------------------------------------------------------+
//| MODULE 6 — POSITION MANAGEMENT                                   |
//+------------------------------------------------------------------+

void ManageOpenPositions()
{
   double spread = g_CachedSpread;
   // Fixed spread cap: close positions if spread exceeds 1.5× MaxSpread (hard limit)
   double mgmtMaxSpread = MaxSpread;

   for(int i=PositionsTotal()-1;i>=0;i--)
   {
      if(!g_PosInfo.SelectByIndex(i)) continue;
      if(g_PosInfo.Symbol()!=Symbol()) continue;

      ulong  ticket   = g_PosInfo.Ticket();
      double openPrice= g_PosInfo.PriceOpen();
      double sl       = g_PosInfo.StopLoss();
      double lot      = g_PosInfo.Volume();
      double profit   = g_PosInfo.Profit();
      bool   isLong   = (g_PosInfo.PositionType()==POSITION_TYPE_BUY);
      double curPrice = isLong ? g_CachedBid : g_CachedAsk;
      double pipProfit= isLong ? (curPrice-openPrice)/g_Point : (openPrice-curPrice)/g_Point;
      datetime openTime= g_PosInfo.Time();
      int magicNum    = (int)g_PosInfo.Magic();
      double elapsed  = (double)(TimeCurrent()-openTime)/60.0;

      // Use entry equity for 1% stop (not current equity)
      int eqIdx = magicNum - MAGIC_OB_RETEST;
      double entryEq = (eqIdx>=0 && eqIdx<7) ? g_EntryEquity[eqIdx] : g_DailyStartEquity;

      // Max time with minimal profit
      if(elapsed>MaxTradeMinutes && pipProfit<2.0)
      { ClosePosition(ticket,"MAX_TIME"); continue; }

      // Force exit at 90 seconds if not in profit (prevents holding losers)
      double elapsedSecs = (double)(TimeCurrent()-openTime);
      if(elapsedSecs >= ForceExitNoProfit && pipProfit <= 0)
      { ClosePosition(ticket,"90S_NO_PROFIT"); continue; }

      // Spread widened
      if(spread>mgmtMaxSpread*1.5)
      { ClosePosition(ticket,"SPREAD_WIDE"); continue; }

      // Tick speed collapsed
      if(g_TickSpeed<3 && elapsed>1.0)
      { ClosePosition(ticket,"LOW_LIQUIDITY"); continue; }

      // HTF bias flipped against trade and in loss
      bool biasFlipped=(isLong&&g_MasterBias==BIAS_SHORT)||(!isLong&&g_MasterBias==BIAS_LONG);
      if(biasFlipped && pipProfit<0)
      { ClosePosition(ticket,"BIAS_FLIP"); continue; }

      // Returned to entry in profit
      if(pipProfit<=0.5 && profit>0)
      { ClosePosition(ticket,"RETURN_TO_ENTRY"); continue; }

      // 1% equity stop based on entry equity (not current)
      if(-profit > entryEq*0.01)
      { ClosePosition(ticket,"1PCT_EQUITY_STOP"); continue; }

      // Partial close at 3 pips (scalps reverse quickly — lock in early)
      string comment    = g_PosInfo.Comment();
      bool   partialDone= (StringFind(comment,"_PC")>=0);
      if(pipProfit>=3.0 && !partialDone)
      {
         double closeLot=NormalizeDouble(lot*0.5,2);
         if(g_LotStep>0) closeLot=MathFloor(closeLot/g_LotStep)*g_LotStep;
         closeLot=MathMax(closeLot,g_MinLot);
         if(closeLot>=g_MinLot && closeLot<lot)
            g_Trade.PositionClosePartial(ticket,closeLot);
      }

      // Breakeven: move SL to entry + BREAKEVEN_OFFSET_PTS points (not at entry)
      if(pipProfit>=TrailActivationPips && sl!=0)
      {
         double beSL = isLong ?
            NormalizeDouble(openPrice + BREAKEVEN_OFFSET_PTS*g_Point, g_Digits) :
            NormalizeDouble(openPrice - BREAKEVEN_OFFSET_PTS*g_Point, g_Digits);

         bool beMoved = isLong ? (sl < beSL - g_Point) : (sl > beSL + g_Point || sl==0);
         if(beMoved)
         {
            // Only move SL to BE if current SL hasn't passed it yet
            if(isLong && sl < beSL)
               g_Trade.PositionModify(ticket, beSL, g_PosInfo.TakeProfit());
            else if(!isLong && (sl > beSL || sl==0))
               g_Trade.PositionModify(ticket, beSL, g_PosInfo.TakeProfit());
         }
      }

      // Trailing stop (kicks in past BE)
      if(pipProfit>=TrailActivationPips)
      {
         double trailPips;
         if     (pipProfit>=25.0) trailPips=10.0;
         else if(pipProfit>=15.0) trailPips=20.0;
         else                     trailPips=InitialTrailPips;

         double trailDist=trailPips*g_Point;
         double newSL;
         if(isLong)
         {
            newSL=NormalizeDouble(curPrice-trailDist,g_Digits);
            // Never trail below breakeven floor
            double beFloor=openPrice+BREAKEVEN_OFFSET_PTS*g_Point;
            newSL=MathMax(newSL,beFloor);
            if(newSL>sl+g_Point*2)
               g_Trade.PositionModify(ticket,newSL,g_PosInfo.TakeProfit());
         }
         else
         {
            newSL=NormalizeDouble(curPrice+trailDist,g_Digits);
            double beCeil=openPrice-BREAKEVEN_OFFSET_PTS*g_Point;
            newSL=MathMin(newSL,beCeil);
            if(newSL<sl-g_Point*2||sl==0)
               g_Trade.PositionModify(ticket,newSL,g_PosInfo.TakeProfit());
         }
      }
   }

   // Daily PnL check against daily peak equity
   double equity = AccountInfoDouble(ACCOUNT_EQUITY);
   g_DailyPnL    = equity - g_DailyStartEquity;
   if(g_DailyPnL < -(g_DailyPeakEquity * DailyLossLimitPct / 100.0))
   {
      g_DailyLimitHit = true;
      CloseAllPositions("DAILY LIMIT");
   }
}

void ClosePosition(ulong ticket, string reason)
{
   if(!g_PosInfo.SelectByTicket(ticket)) return;
   double entryPrice = g_PosInfo.PriceOpen();
   double exitPrice  = g_PosInfo.PriceCurrent();
   double lot        = g_PosInfo.Volume();
   int    magic      = (int)g_PosInfo.Magic();
   bool   isLong     = (g_PosInfo.PositionType()==POSITION_TYPE_BUY);
   double pips       = isLong?(exitPrice-entryPrice)/g_Point:(entryPrice-exitPrice)/g_Point;
   double pnl        = g_PosInfo.Profit();

   g_Trade.PositionClose(ticket);
   RecordTradeResult(pnl>0, pnl);

   // If this was a stop-loss hit, apply 60-second re-entry cooldown for this strategy
   bool isSLHit = (reason == "SL" || StringFind(reason, "SL") >= 0 ||
                   reason == "1PCT_EQUITY_STOP" || reason == "90S_NO_PROFIT");
   if(isSLHit)
   {
      int coolIdx = magic - MAGIC_OB_RETEST;
      if(coolIdx >= 0 && coolIdx < 7)
         g_SLCooldownUntil[coolIdx] = TimeCurrent() + SLCooldownSecs;
   }

   TradeLogEntry e;
   e.openTime       = g_PosInfo.Time();
   e.magic          = magic;
   e.stratName      = MagicToStratName(magic);
   e.direction      = isLong?"LONG":"SHORT";
   e.entryPrice     = entryPrice;
   e.sl             = g_PosInfo.StopLoss();
   e.exitPrice      = exitPrice;
   e.pips           = pips;
   e.pnl            = pnl;
   e.exitReason     = reason;
   e.tickSpeedAtEntry = g_TickSpeed;
   e.spreadAtEntry  = g_CachedSpread;
   e.optionsBias    = (int)g_OptionsBias;
   e.masterBias     = (int)g_MasterBias;
   e.lotSize        = lot;
   e.equity         = AccountInfoDouble(ACCOUNT_EQUITY);
   WriteTradeLog(e);
}

void CloseAllPositions(string reason)
{
   for(int i=PositionsTotal()-1;i>=0;i--)
      if(g_PosInfo.SelectByIndex(i) && g_PosInfo.Symbol()==Symbol())
         ClosePosition(g_PosInfo.Ticket(),reason);
}

//+------------------------------------------------------------------+
//| MODULE 7 — FILTERS                                               |
//+------------------------------------------------------------------+

bool IsInTradingSession()
{
   MqlDateTime dt; TimeToStruct(TimeCurrent(),dt);
   int hour=dt.hour;
   int mins=dt.min;

   // Avoid rollover/swap period (23:00-00:30 GMT)
   if(hour==23) return false;

   bool london=(hour>=LondonStartHour && hour<LondonEndHour);
   bool ny    =(hour>=NYStartHour     && hour<NYEndHour);
   if(!london && !ny) return false;

   // Time-of-day micro-session: avoid first 5 minutes of London/NY open (wild spikes)
   // Trade only after initial volatility settles
   if(hour==LondonStartHour && mins<5) return false;
   if(hour==NYStartHour     && mins<5) return false;

   return true;
}

// News filter removed — IsNewsTime() and ParseNewsTimes() deleted

//+------------------------------------------------------------------+
//| MODULE 8 — LOT COMPOUNDING / TRADE RESULT TRACKING              |
//+------------------------------------------------------------------+

void RecordTradeResult(bool isWin, double pnl)
{
   int idx=g_TradeHistHead%10;
   g_TradeHistory[idx]=isWin;
   g_TradeHistHead++;
   if(g_TradeHistCount<10) g_TradeHistCount++;

   int ecIdx=g_EquityCurveHead%10;
   g_EquityCurve[ecIdx]=AccountInfoDouble(ACCOUNT_EQUITY);
   g_EquityCurveHead++;
   if(g_EquityCurveCount<10) g_EquityCurveCount++;

   if(!isWin)
   {
      g_ConsecutiveLosses++;
      g_ConsecWins=0;
      g_ConsecLossForLot++;

      // After 3 consecutive losses: pause 5 minutes and recalibrate
      if(g_ConsecutiveLosses>=3)
      {
         g_PauseTradingUntil   = TimeCurrent()+5*60;
         g_ConsecutiveLosses   = 0;
         g_Recalibrating       = true;
         Print("GoldSniperEA: 3 consecutive losses — pausing 5 min, recalibrating.");
      }
      if(g_ConsecLossForLot>=3)
      {
         g_ReducedLotMode  =true;
         g_ReducedLotTrades=5;
         g_ConsecLossForLot=0;
      }
   }
   else
   {
      g_ConsecutiveLosses=0;
      g_ConsecWins++;
      g_Recalibrating=false;
      if(g_ReducedLotMode)
      {
         g_ReducedLotTrades--;
         if(g_ReducedLotTrades<=0){ g_ReducedLotMode=false; g_ReducedLotTrades=0; }
      }
   }

   // Equity curve downtrend over 10 trades → min lot mode
   if(g_EquityCurveCount>=10)
   {
      bool downtrend=true;
      double prev=g_EquityCurve[g_EquityCurveHead%10];
      for(int i=1;i<10;i++)
      {
         double cur=g_EquityCurve[(g_EquityCurveHead+i)%10];
         if(cur>=prev){downtrend=false;break;}
         prev=cur;
      }
      if(downtrend && g_ConsecWins<5) g_MinLotMode=true;
      else if(g_ConsecWins>=5)        g_MinLotMode=false;
   }
}

//+------------------------------------------------------------------+
//| MODULE 9 — DASHBOARD                                             |
//+------------------------------------------------------------------+

void CreateDashboard()
{
   CreateRect(PANEL_PREFIX+"BG",10,20,420,240);
}

void CreateRect(string name,int x,int y,int w,int h)
{
   if(ObjectFind(0,name)>=0) return;
   ObjectCreate(0,name,OBJ_RECTANGLE_LABEL,0,0,0);
   ObjectSetInteger(0,name,OBJPROP_XDISTANCE, x);
   ObjectSetInteger(0,name,OBJPROP_YDISTANCE, y);
   ObjectSetInteger(0,name,OBJPROP_XSIZE,     w);
   ObjectSetInteger(0,name,OBJPROP_YSIZE,     h);
   ObjectSetInteger(0,name,OBJPROP_BGCOLOR,   C'20,20,30');
   ObjectSetInteger(0,name,OBJPROP_BORDER_COLOR,C'80,80,100');
   ObjectSetInteger(0,name,OBJPROP_CORNER,    CORNER_LEFT_UPPER);
   ObjectSetInteger(0,name,OBJPROP_BACK,      false);
   ObjectSetInteger(0,name,OBJPROP_SELECTABLE,false);
}

string BiasArrow(ENUM_BIAS b)
{
   if(b==BIAS_LONG)  return "▲";
   if(b==BIAS_SHORT) return "▼";
   return "—";
}
string OptionsBiasStr(ENUM_OPTIONS_BIAS ob)
{
   if(ob==OB_BULLISH) return "BULL";
   if(ob==OB_BEARISH) return "BEAR";
   return "NEUT";
}

void SetDashLabel(string name,int x,int y,string txt,color clr,int fontSize=8)
{
   if(ObjectFind(0,name)<0)
   {
      ObjectCreate(0,name,OBJ_LABEL,0,0,0);
      ObjectSetInteger(0,name,OBJPROP_CORNER,    CORNER_LEFT_UPPER);
      ObjectSetInteger(0,name,OBJPROP_SELECTABLE,false);
      ObjectSetInteger(0,name,OBJPROP_BACK,      false);
      ObjectSetString(0, name,OBJPROP_FONT,      "Courier New");
   }
   ObjectSetInteger(0,name,OBJPROP_XDISTANCE, x);
   ObjectSetInteger(0,name,OBJPROP_YDISTANCE, y);
   ObjectSetString(0, name,OBJPROP_TEXT,      txt);
   ObjectSetInteger(0,name,OBJPROP_COLOR,     clr);
   ObjectSetInteger(0,name,OBJPROP_FONTSIZE,  fontSize);
}

void UpdateDashboard()
{
   double equity = AccountInfoDouble(ACCOUNT_EQUITY);
   int    openPos= CountAllPositions();

   int x=15, y0=25, dy=22;
   color cWhite=clrWhite, cGray=clrSilver, cGreen=clrLimeGreen;
   color cRed=clrTomato, cYellow=clrYellow, cCyan=clrCyan;

   SetDashLabel(PANEL_PREFIX+"R1",x,y0,
      StringFormat("Spd:%3.0f pts | Ticks:%d/10s | Vol:%5.0f",
                   g_CachedSpread,g_TickSpeed,g_TickDensity),cGray,8);

   color bClr=(g_MasterBias==BIAS_LONG)?cGreen:(g_MasterBias==BIAS_SHORT?cRed:cYellow);
   SetDashLabel(PANEL_PREFIX+"R2",x,y0+dy,
      StringFormat("H4:%s H1:%s VWAP:%s  MASTER:%s",
                   BiasArrow(g_H4_Bias),BiasArrow(g_H1_Bias),
                   (g_VWAP_Bias==BIAS_LONG)?"ABOVE":"BELOW",
                   (g_MasterBias==BIAS_LONG)?"LONG":(g_MasterBias==BIAS_SHORT?"SHORT":"NEUT")),
      bClr,8);

   SetDashLabel(PANEL_PREFIX+"R3",x,y0+dy*2,
      StringFormat("M15:%s  M5:%s  M1:%s  |  Inst.Zone:%s",
                   BiasArrow(g_Trend_M15),BiasArrow(g_Trend_M5),
                   BiasArrow(g_Trend_M1),g_InstitutionalZone?"YES":"NO"),cCyan,8);

   color oClr=(g_OptionsBias==OB_BULLISH)?cGreen:(g_OptionsBias==OB_BEARISH?cRed:cYellow);
   SetDashLabel(PANEL_PREFIX+"R4",x,y0+dy*3,
      StringFormat("PCR:%.2f DEX:%.0f GEX:%.0f MP:%.0f IV:%.0f%% [%s]",
                   PutCallRatio,DEX_Reading,GEXFlipLevel,MaxPainLevel,
                   ImpliedVolatility,OptionsBiasStr(g_OptionsBias)),oClr,8);

   color pnlClr=(g_DailyPnL>=0)?cGreen:cRed;
   SetDashLabel(PANEL_PREFIX+"R5",x,y0+dy*4,
      StringFormat("DayPnL:$%.2f | Pos:%d | Eq:$%.2f | Spd:%d",
                   g_DailyPnL,openPos,equity,g_TickSpeed),pnlClr,8);

   string sigs=(StringLen(g_ActiveSignals)>0)?g_ActiveSignals:"None";
   SetDashLabel(PANEL_PREFIX+"R6",x,y0+dy*5,"Signals: "+sigs,cWhite,8);

   color sClr=(g_StatusText=="TRADING ACTIVE")?cGreen:
              (StringFind(g_StatusText,"FILTER")>=0)?cYellow:cRed;
   SetDashLabel(PANEL_PREFIX+"R7",x,y0+dy*6,"Status: "+g_StatusText,sClr,9);

   SetDashLabel(PANEL_PREFIX+"R8",x,y0+dy*7,
      StringFormat("VWAP:%.2f (1s:%.2f) | POC:%.2f | PDH:%.2f PDL:%.2f",
                   g_VWAP,g_VWAP_1Sigma,g_POC,g_PDH,g_PDL),cGray,8);

   string haH1=(g_HA_Close_H1>g_HA_Open_H1)?"BULL":"BEAR";
   string haH4=(g_HA_Close_H4>g_HA_Open_H4)?"BULL":"BEAR";
   SetDashLabel(PANEL_PREFIX+"R9",x,y0+dy*8,
      StringFormat("HA H1:%s | HA H4:%s | Lot:%s%s",
                   haH1,haH4,
                   g_MinLotMode?"MIN":(g_ReducedLotMode?"REDUCED":"NORMAL"),
                   g_Recalibrating?" [RECAL]":""),cGray,8);

   ObjectSetInteger(0,PANEL_PREFIX+"BG",OBJPROP_YSIZE,dy*9+30);
   ChartRedraw(0);
}

//+------------------------------------------------------------------+
//| MODULE 10 — TRADE LOGGING                                        |
//+------------------------------------------------------------------+

void WriteTradeLog(TradeLogEntry &e)
{
   int handle=FileOpen(LOG_FILE,FILE_CSV|FILE_WRITE|FILE_READ|FILE_SHARE_READ);
   if(handle==INVALID_HANDLE)
   {
      handle=FileOpen(LOG_FILE,FILE_CSV|FILE_WRITE);
      if(handle==INVALID_HANDLE){ Print("GoldSniperEA: Cannot open log: ",GetLastError()); return; }
      FileWrite(handle,"DateTime","Magic","StrategyName","Direction",
                "EntryPrice","SLPrice","ExitPrice","Pips","PnL_USD",
                "ExitReason","TickSpeedAtEntry","SpreadAtEntry",
                "OptionsBias","MasterBias","LotSize","Equity");
   }
   FileSeek(handle,0,SEEK_END);
   FileWrite(handle,
      TimeToString(e.openTime,TIME_DATE|TIME_MINUTES),
      e.magic,e.stratName,e.direction,
      DoubleToString(e.entryPrice,g_Digits),DoubleToString(e.sl,g_Digits),
      DoubleToString(e.exitPrice,g_Digits),DoubleToString(e.pips,1),
      DoubleToString(e.pnl,2),e.exitReason,
      e.tickSpeedAtEntry,DoubleToString(e.spreadAtEntry,1),
      e.optionsBias,e.masterBias,
      DoubleToString(e.lotSize,2),DoubleToString(e.equity,2));
   FileClose(handle);
}

void LogSignal(string stratName, string dir, double price, double sl)
{
   Print("GoldSniperEA SIGNAL | ",stratName," | ",dir,
         " | Entry:",DoubleToString(price,g_Digits),
         " | SL:",DoubleToString(sl,g_Digits),
         " | Bias:",(g_MasterBias==BIAS_LONG?"LONG":(g_MasterBias==BIAS_SHORT?"SHORT":"NEUT")));
}

//+------------------------------------------------------------------+
//| UTILITY                                                           |
//+------------------------------------------------------------------+

void CheckDailyReset()
{
   datetime today=StringToTime(TimeToString(TimeCurrent(),TIME_DATE));
   if(today==g_VWAP_LastDay) return;

   g_VWAP_LastDay      = today;
   g_DailyStartEquity  = AccountInfoDouble(ACCOUNT_EQUITY);
   g_DailyPeakEquity   = g_DailyStartEquity;
   g_DailyPnL          = 0;
   g_DailyLimitHit     = false;

   ResetDailyLaguerreRSI();
   ResetDailySupertrendState();

   g_VWAP_TP_Sum=0; g_VWAP_V_Sum=0; g_VWAP_TP2_Sum=0;

   g_OB_M1_Count=0; g_OB_M5_Count=0; g_OB_M15_Count=0;
   g_FVG_M1_Count=0;g_FVG_M5_Count=0;g_FVG_M15_Count=0;
   g_InducementCount=0;
   CalcAsianRange();
   ArrayInitialize(g_EntryEquity, g_DailyStartEquity);
   Print("GoldSniperEA: Daily reset complete.");
}

string MagicToStratName(int magic)
{
   switch(magic)
   {
      case MAGIC_OB_RETEST:  return "OB_Retest";
      case MAGIC_FVG_FILL:   return "FVG_Fill";
      case MAGIC_INDUCEMENT: return "Inducement";
      case MAGIC_POC_SCALP:  return "POC_Scalp";
      case MAGIC_ASIAN_BRK:  return "Asian_Breakout";
      case MAGIC_GAMMA_SCALP:return "Gamma_Scalp";
      default:               return "Unknown";
   }
}

//+------------------------------------------------------------------+
//| END OF NexusGoldSniperScalp.mq5                                  |
//+------------------------------------------------------------------+