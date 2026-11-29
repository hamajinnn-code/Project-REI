//+------------------------------------------------------------------+
//| R_EMA_20_75_200_H1_Trading_EA_v105_FractalSLTest.mq4                        |
//| DEMO or TESTER only. Market entry at next H1 bar after signal.  |
//| Close on OPPOSITE R; choose signal candle or confirmed fractal SL. |
//+------------------------------------------------------------------+
#property strict
#property version "1.05"
#property description "GBPJPY H1 R+EMA, opposite R exit; selectable signal-bar or confirmed H1 fractal SL; DEMO/TESTER ONLY."

// --- Identical signal rules to the accompanying indicator ---
input bool     EnableLong             = true;
input bool     EnableShort            = true;
input int      FastEMA                = 20;
input int      MiddleEMA              = 75;
input int      SlowEMA                = 200;
// Research-only: false reproduces V1.03, true rejects entries opposite H1 EMA20 slope.
input bool     UseEMA20SlopeFilter    = false; // H1 EMA20の傾きをエントリー条件に追加
input bool     RequireH4Agreement     = true;
// R-law objective reversal filters (matching the signal indicator)
input bool     UseRPullbackFilter    = true;
input int      RPullbackMinBars      = 2;
input bool     UseRTrendFilter       = true;  // H4 EMA50, as in R Law V1.1
input int      RTrendEMAPeriod      = 50;
input int      RTrendSlopeBars       = 2;
input int      RHistoryBars          = 2500;  // same base history as R V1.4

// --- Initial stop-loss comparison: entry/exit rules are otherwise unchanged ---
// Use SignalCandleSL for a one-to-one reproduction of the V1.04 OFF baseline.
// Fractal H1: BUY = latest confirmed LOWER fractal - buffer;
//             SELL = latest confirmed UPPER fractal + buffer.
// Only shift >=3 is eligible (two newer H1 candles are already CLOSED).
// If no eligible pivot or invalid stop, skip the trade, never fall back silently.
enum InitialStopLossMode
{
   SignalCandleSL = 0,           // シグナル足の安値/高値（従来）
   ConfirmedH1FractalSL = 1      // 確定H1フラクタルの谷/山
};
input InitialStopLossMode StopLossMode = SignalCandleSL; // 損切方法を選択
input double FractalBufferPips = 3.0; // フラクタルの外側に追加するpips
input int FractalSearchBars = 100;   // 直近のフラクタルを探索するH1本数

// --- Exit & execution ---
input bool     UseTakeProfit          = false;  // default: opposite candle exit only, unless SL hits
input double   TakeProfitPips         = 40.0;   // optional fixed TP if enabled
input int      SlippagePoints         = 30;
input int      MaxSpreadPoints        = 0;      // 0 = no spread filter

// --- Money management, inherited 1%, Fibonacci 1,1,2 and 3-loss reset ---
input bool     UseFibonacci           = false;  // false = fixed 1%; true = Fibonacci
input double   BaseRiskPercent        = 1.0;    // initial risk (% of equity)
input int      LossesToReset          = 3;
input double   MaximumRiskPercent     = 3.0;    // block trades above cap; never override sizing upward

// --- Other ---
input int      ExpertMagicNumber      = 26112411;
input bool     PrintTradeLog          = true;

// State is session-local; restart resets Fibonacci progression (same as prior EA).
datetime g_lastH1Open=0;
datetime g_sessionStart=0;
int g_fibIndex=0;
int g_lossStreak=0;
int g_wins=0;
int g_losses=0;
int g_flats=0;
int g_resets=0;
int g_closedTickets[];
int g_pendingExitTicket=-1;
int g_lastRBuyError=0;
int g_lastRSellError=0;

int OnInit()
{
   if(!IsTesting() && !IsDemo())
   {
      Print("R+EMA H1 EA: live accounts BLOCKED. Use demo or Strategy Tester only.");
      return(INIT_FAILED);
   }
   if(Period()!=PERIOD_H1)
   {
      Print("R+EMA H1 EA: attach to H1 chart only.");
      return(INIT_PARAMETERS_INCORRECT);
   }
   if(StringFind(Symbol(),"GBPJPY",0)!=0 || MarketInfo(Symbol(),MODE_PROFITCALCMODE)!=0)
   {
      Print("R+EMA H1 EA: this version supports GBPJPY Forex symbols only.");
      return(INIT_PARAMETERS_INCORRECT);
   }
   if(FastEMA<2 || MiddleEMA<=FastEMA || SlowEMA<=MiddleEMA ||
      RPullbackMinBars<1 || RTrendEMAPeriod<2 || RTrendSlopeBars<1 || RHistoryBars<10 ||
      (UseTakeProfit && TakeProfitPips<=0.0) ||
      (StopLossMode!=SignalCandleSL && StopLossMode!=ConfirmedH1FractalSL) ||
      FractalBufferPips<0.0 || FractalBufferPips>1000.0 ||
      FractalSearchBars<5 || FractalSearchBars>5000 ||
      BaseRiskPercent<=0.0 || LossesToReset<1 || MaximumRiskPercent<BaseRiskPercent ||
      MaximumRiskPercent>100.0 || SlippagePoints<0 || MaxSpreadPoints<0)
      return(INIT_PARAMETERS_INCORRECT);

   ArrayResize(g_closedTickets,0);
   g_lastH1Open=iTime(Symbol(),PERIOD_H1,0);
   g_pendingExitTicket=-1;
   Print("R+EMA H1 EA v1.05 FractalSLTest initialized: R Law first-after-pullback + EMA20/75/200; open strictly inside EMA20..200",
         "; H4 closed-bar agreement=",RequireH4Agreement, "; extra R H4 EMA50=",UseRTrendFilter,
         "; risk=",UseFibonacci?"Fibonacci":"fixed",
         "; EMA20 slope filter=",UseEMA20SlopeFilter,
         "; initialSL=",StopLossMode==SignalCandleSL ? "SignalCandle" : "ConfirmedH1Fractal",
         "; fractalBufferPips=",DoubleToString(FractalBufferPips,1),
         "; fractalSearchBars=",FractalSearchBars,
         "; EXIT=opposite confirmed basic R law arrow; TP enabled=",UseTakeProfit,
         "; restart resets Fibonacci state.");
   return(INIT_SUCCEEDED);
}

void OnDeinit(const int reason)
{
   UpdateClosedResults();
   Print("R+EMA H1 EA FINISHED wins=",g_wins," losses=",g_losses,
         " flat=",g_flats," resetCount=",g_resets,
         " fibIndex=",g_fibIndex," lossStreak=",g_lossStreak,
         " (restart resets these counters)");
}

double PipSize()
{
   if(Digits==3 || Digits==5) return(10.0*Point);
   return(Point);
}

int FibonacciNumber(int idx)
{
   if(idx<=1) return(1);
   int a=1,b=1;
   for(int i=2;i<=idx && i<=30;i++)
   {
      int next=a+b;
      a=b;
      b=next;
   }
   return(b);
}


// The price-only R law: completed bar CLOSE breaks the immediately prior HIGH/LOW.
// Exit arrows use this base condition, regardless of H4/EMA filters.
int RCoreDirectionAtH1Shift(const int shift)
{
   if(shift<1 || shift+1>=iBars(Symbol(),PERIOD_H1)) return(0);
   double c=iClose(Symbol(),PERIOD_H1,shift);
   if(c>iHigh(Symbol(),PERIOD_H1,shift+1)) return(1);
   if(c<iLow(Symbol(),PERIOD_H1,shift+1)) return(-1);
   return(0);
}

// R Law shared source: R_Law_Arrow_Alert_V1_5.ex4 must be compiled
// under MQL4/Indicators. The *same* canonical R detector drives both
// this signal indicator and the EA. R zone OFF and new H1 display EMA filter OFF here: EMA20..200 is
// checked separately using the H1 OPEN and the previously closed EMAs.
// Keep input values/sequence synchronized with R_Law_Arrow_Alert_V1_5.
#define R_LAW_INDICATOR "R_Law_Arrow_Alert_V1_5"

int RArrowDirectionAtH1Shift(const int shift)
{
   if(shift < 1) return(0);
   ResetLastError();
   double arrowBuy=iCustom(Symbol(),PERIOD_H1,R_LAW_INDICATOR,
                           true,true,true,false,false,
                           UseRTrendFilter,RTrendEMAPeriod,RTrendSlopeBars,
                           UseRPullbackFilter,RPullbackMinBars,
                           false,20,200,0.20,14,RHistoryBars,
                           clrDodgerBlue,clrTomato,2,
                           false, // keep canonical R raw; EMA filters evaluated below
                           0,shift);
   int buyError=GetLastError();
   ResetLastError();
   double arrowSell=iCustom(Symbol(),PERIOD_H1,R_LAW_INDICATOR,
                            true,true,true,false,false,
                            UseRTrendFilter,RTrendEMAPeriod,RTrendSlopeBars,
                            UseRPullbackFilter,RPullbackMinBars,
                            false,20,200,0.20,14,RHistoryBars,
                            clrDodgerBlue,clrTomato,2,
                            false, // keep canonical R raw; EMA filters evaluated below
                            1,shift);
   int sellError=GetLastError();
   // Fail CLOSED on missing/miscompiled external indicators or history errors.
   if(buyError!=0 || sellError!=0)
   {
      if(shift==1 && (buyError!=g_lastRBuyError || sellError!=g_lastRSellError))
      {
         Print("R+EMA: canonical R indicator read failed; compile ",R_LAW_INDICATOR,
               " in MQL4/Indicators. buyError=",buyError," sellError=",sellError);
         g_lastRBuyError=buyError;
         g_lastRSellError=sellError;
      }
      return(0);
   }
   if(shift==1) {g_lastRBuyError=0; g_lastRSellError=0;}
   bool buy=(arrowBuy>0.0 && arrowBuy!=EMPTY_VALUE && MathIsValidNumber(arrowBuy));
   bool sell=(arrowSell>0.0 && arrowSell!=EMPTY_VALUE && MathIsValidNumber(arrowSell));
   if(buy==sell) return(0);
   return(buy?1:-1);
}

// EMA alignment is evaluated at signal candle CLOSE. Its OPEN is compared
// to EMA20 / EMA200 values known when that candle STARTED (previous H1 close).
// The H4 alignment uses only a fully closed H4 bar at signal completion.
int EntrySignalAtH1Shift(const int shift)
{
   int n=iBars(Symbol(),PERIOD_H1);
   if(shift<1 || shift+SlowEMA+2>=n) return(0);
   int dir=RArrowDirectionAtH1Shift(shift);
   if(dir==0 || (dir>0 && !EnableLong) || (dir<0 && !EnableShort)) return(0);

   double fast=iMA(Symbol(),PERIOD_H1,FastEMA,0,MODE_EMA,PRICE_CLOSE,shift);
   double mid =iMA(Symbol(),PERIOD_H1,MiddleEMA,0,MODE_EMA,PRICE_CLOSE,shift);
   double slow=iMA(Symbol(),PERIOD_H1,SlowEMA,0,MODE_EMA,PRICE_CLOSE,shift);
   if(fast<=0 || mid<=0 || slow<=0) return(0);
   if(dir>0 && !(fast>mid && mid>slow)) return(0);
   if(dir<0 && !(fast<mid && mid<slow)) return(0);

   // Experimental filter: only the two latest fully closed H1 values.
   // BUY requires rising EMA20; SELL requires falling EMA20.
   // OFF is exactly the V1.03 entry logic.
   if(UseEMA20SlopeFilter)
   {
      double fastPrevious=iMA(Symbol(),PERIOD_H1,FastEMA,0,MODE_EMA,PRICE_CLOSE,shift+1);
      if(fastPrevious<=0.0) return(0);
      if(dir>0 && !(fast>fastPrevious)) return(0);
      if(dir<0 && !(fast<fastPrevious)) return(0);
   }

   double openPrice=iOpen(Symbol(),PERIOD_H1,shift);
   double fastAtOpen=iMA(Symbol(),PERIOD_H1,FastEMA,0,MODE_EMA,PRICE_CLOSE,shift+1);
   double slowAtOpen=iMA(Symbol(),PERIOD_H1,SlowEMA,0,MODE_EMA,PRICE_CLOSE,shift+1);
   if(fastAtOpen<=0 || slowAtOpen<=0 ||
      openPrice<=MathMin(fastAtOpen,slowAtOpen) ||
      openPrice>=MathMax(fastAtOpen,slowAtOpen)) return(0);

   if(RequireH4Agreement)
   {
      datetime decisionTime=iTime(Symbol(),PERIOD_H1,shift-1);
      if(decisionTime<=0) return(0);
      int containing=iBarShift(Symbol(),PERIOD_H4,decisionTime,false);
      int h4=containing+1;
      if(containing<0 || h4<1 || h4+SlowEMA>=iBars(Symbol(),PERIOD_H4)) return(0);
      double f=iMA(Symbol(),PERIOD_H4,FastEMA,0,MODE_EMA,PRICE_CLOSE,h4);
      double m=iMA(Symbol(),PERIOD_H4,MiddleEMA,0,MODE_EMA,PRICE_CLOSE,h4);
      double s=iMA(Symbol(),PERIOD_H4,SlowEMA,0,MODE_EMA,PRICE_CLOSE,h4);
      if(f<=0 || m<=0 || s<=0) return(0);
      if(dir>0 && !(f>m && m>s)) return(0);
      if(dir<0 && !(f<m && m<s)) return(0);
   }
   return(dir);  // Canonical R event; EMA filters yield a strict subset.
}

// Only tickets from this EA and this symbol are managed/closed.
int CountOwnOpenOrders()
{
   int count=0;
   for(int i=OrdersTotal()-1;i>=0;i--)
   {
      if(!OrderSelect(i,SELECT_BY_POS,MODE_TRADES)) continue;
      if(OrderSymbol()!=Symbol() || OrderMagicNumber()!=ExpertMagicNumber) continue;
      if(OrderType()==OP_BUY || OrderType()==OP_SELL) count++;
   }
   return(count);
}

// Protection against unintentionally running this strategy alongside other
// GBPJPY positions on the same account. Only this EA's ticket can be closed.
bool OtherPositionOnSymbol()
{
   for(int i=OrdersTotal()-1;i>=0;i--)
   {
      if(!OrderSelect(i,SELECT_BY_POS,MODE_TRADES)) continue;
      if(OrderSymbol()!=Symbol() || OrderMagicNumber()==ExpertMagicNumber) continue;
      if(OrderType()==OP_BUY || OrderType()==OP_SELL) return(true);
   }
   return(false);
}

// PIP cash value in account currency for GBPJPY Forex.
string FindConversionSymbol(string base,string quote)
{
   string pair=base+quote;
   string preferred=pair+StringSubstr(Symbol(),6);
   if(SymbolSelect(preferred,true) && MarketInfo(preferred,MODE_BID)>0.0)
      return(preferred);
   int n=SymbolsTotal(false);
   for(int i=0;i<n;i++)
   {
      string sym=SymbolName(i,false);
      if(StringFind(sym,pair,0)!=0) continue;
      if(SymbolSelect(sym,true) && MarketInfo(sym,MODE_BID)>0.0) return(sym);
   }
   return("");
}

bool JpyToAccountRate(double &rate)
{
   string ccy=AccountCurrency();
   if(ccy=="JPY") {rate=1.0; return(true);}
   string inverted=FindConversionSymbol(ccy,"JPY");
   if(inverted!="")
   {
      double bid=MarketInfo(inverted,MODE_BID);
      if(bid>0.0) {rate=1.0/bid; return(true);}
   }
   string direct=FindConversionSymbol("JPY",ccy);
   if(direct!="")
   {
      double ask=MarketInfo(direct,MODE_ASK);
      if(ask>0.0) {rate=ask; return(true);}
   }
   Print("R+EMA H1 EA RISK BLOCKED: JPY conversion unavailable. Account=",ccy);
   return(false);
}

double RiskSizedLots(const double entry,const double sl,const double riskPercent,const int type)
{
   double equity=AccountEquity();
   double moneyRisk=equity*riskPercent/100.0;
   double distance=MathAbs(entry-sl);
   double contract=MarketInfo(Symbol(),MODE_LOTSIZE);
   double step=MarketInfo(Symbol(),MODE_LOTSTEP);
   double minLot=MarketInfo(Symbol(),MODE_MINLOT);
   double maxLot=MarketInfo(Symbol(),MODE_MAXLOT);
   double exchange=0.0;
   if(equity<=0 || distance<=0 || moneyRisk<=0 || contract<=0 ||
      step<=0 || minLot<=0 || maxLot<minLot || !JpyToAccountRate(exchange)) return(0.0);
   double cashPerLot=distance*contract*exchange;
   if(cashPerLot<=0.0) return(0.0);
   double raw=moneyRisk/cashPerLot;
   double lots=MathMin(maxLot,MathFloor(raw/step+1e-9)*step);
   lots=NormalizeDouble(lots,8);
   if(PrintTradeLog)
      Print("LOT_DIAG account=",AccountCurrency()," equity=",DoubleToString(equity,2),
            " riskPct=",DoubleToString(riskPercent,2),
            " budget=",DoubleToString(moneyRisk,2),
            " SLpips=",DoubleToString(distance/PipSize(),1),
            " raw=",DoubleToString(raw,5)," rounded=",DoubleToString(lots,5),
            " minLot=",DoubleToString(minLot,3));
   if(lots<minLot-1e-9)
   {
      Print("R+EMA H1 EA RISK BLOCKED: minimum lot exceeds risk budget.");
      return(0.0);
   }
   ResetLastError();
   double freeAfter=AccountFreeMarginCheck(Symbol(),type,lots);
   int err=GetLastError();
   if(freeAfter<=0.0 || err==134)
   {
      Print("R+EMA H1 EA RISK BLOCKED: insufficient margin, error=",err);
      return(0.0);
   }
   return(lots);
}

bool IsHandled(int ticket)
{
   for(int i=0;i<ArraySize(g_closedTickets);i++)
      if(g_closedTickets[i]==ticket) return(true);
   return(false);
}

void UpdateClosedResults()
{
   if(g_sessionStart<=0) return;
   while(true)
   {
      int selected=-1;
      datetime earliest=0;
      double net=0.0;
      for(int i=OrdersHistoryTotal()-1;i>=0;i--)
      {
         if(!OrderSelect(i,SELECT_BY_POS,MODE_HISTORY)) continue;
         if(OrderSymbol()!=Symbol() || OrderMagicNumber()!=ExpertMagicNumber) continue;
         if(OrderType()!=OP_BUY && OrderType()!=OP_SELL) continue;
         if(OrderCloseTime()<=0 || OrderOpenTime()<g_sessionStart) continue;
         int ticket=OrderTicket();
         if(IsHandled(ticket)) continue;
         if(selected<0 || OrderCloseTime()<earliest ||
           (OrderCloseTime()==earliest && ticket<selected))
         {
            selected=ticket;
            earliest=OrderCloseTime();
            net=OrderProfit()+OrderSwap()+OrderCommission();
         }
      }
      if(selected<0) break;
      int n=ArraySize(g_closedTickets);
      if(ArrayResize(g_closedTickets,n+1)!=n+1) return;
      g_closedTickets[n]=selected;
      if(net < -0.000001)
      {
         g_losses++;
         g_lossStreak++;
         if(g_lossStreak>=LossesToReset)
         {
            g_fibIndex=0;
            g_lossStreak=0;
            g_resets++;
         }
         else g_fibIndex++;
      }
      else if(net > 0.000001)
      {
         g_wins++;
         g_lossStreak=0;
         g_fibIndex=MathMax(0,g_fibIndex-2);
      }
      else
      {
         g_flats++;
         g_lossStreak=0;
      }
      if(PrintTradeLog)
         Print("CLOSED ticket=",selected," net=",DoubleToString(net,2),
               " lossStreak=",g_lossStreak," fibIndex=",g_fibIndex,
               " nextMultiplier=",FibonacciNumber(g_fibIndex));
   }
}

bool CloseTicket(const int ticket)
{
   if(!OrderSelect(ticket,SELECT_BY_TICKET,MODE_TRADES)) return(true);
   if(OrderCloseTime()>0) return(true);
   if(OrderSymbol()!=Symbol() || OrderMagicNumber()!=ExpertMagicNumber) return(true);
   int type=OrderType();
   if(type!=OP_BUY && type!=OP_SELL) return(true);
   double lots=OrderLots();
   RefreshRates();
   double exitPrice=(type==OP_BUY) ? Bid : Ask;
   ResetLastError();
   bool ok=OrderClose(ticket,lots,NormalizeDouble(exitPrice,Digits),SlippagePoints,clrGold);
   if(!ok) Print("EXIT_FAILED ticket=",ticket," error=",GetLastError());
   else if(PrintTradeLog) Print("EXIT_OPPOSITE_R_LAW ticket=",ticket,
       " close=",DoubleToString(exitPrice,Digits)," time=",TimeToString(TimeCurrent(),TIME_DATE|TIME_MINUTES));
   return(ok);
}

// The opposite R law arrow is a price-only close break of the
// prior candle's LOW (for exiting BUY) or HIGH (for exiting SELL).
// It does NOT need the entry EMA/H4 filters. Never use an unclosed bar.
int OppositeExitTicket()
{
   int opp=RCoreDirectionAtH1Shift(1);
   if(opp==0) return(-1);
   datetime closedBarStart=iTime(Symbol(),PERIOD_H1,1);
   for(int i=OrdersTotal()-1;i>=0;i--)
   {
      if(!OrderSelect(i,SELECT_BY_POS,MODE_TRADES)) continue;
      if(OrderSymbol()!=Symbol() || OrderMagicNumber()!=ExpertMagicNumber) continue;
      if(OrderType()!=OP_BUY && OrderType()!=OP_SELL) continue;
      datetime entryBarStart=iTime(Symbol(),PERIOD_H1,
         iBarShift(Symbol(),PERIOD_H1,OrderOpenTime(),false));
      if(entryBarStart<=0 || closedBarStart<entryBarStart) continue;
      if(OrderType()==OP_BUY && opp==-1) return(OrderTicket());
      if(OrderType()==OP_SELL && opp==1) return(OrderTicket());
   }
   return(-1);
}

// Read ONLY confirmed fractals. At the first tick of a new H1 bar,
// shift=3 is the most recent fractal with two fully CLOSED bars to its right
// (shift 2 and shift 1); using shifts 1/2 would introduce look-ahead/repainting.
// MODE_LOWER is the last swing LOW used for BUY SL, MODE_UPPER the swing HIGH
// used for SELL SL. Scan newest to oldest, take the first confirmed pivot,
// and do not select a more distant pivot merely because the closest is invalid.
bool LatestConfirmedFractal(const int type, double &pivotPrice,
                            datetime &pivotBar, int &pivotShift)
{
   pivotPrice=0.0;
   pivotBar=0;
   pivotShift=-1;
   int bars=iBars(Symbol(),PERIOD_H1);
   // Candidate shift+2 must exist (two older bars); shift>=3 ensures two
   // newer closed bars exist at shift-1 and shift-2.
   int latest=(int)MathMin(FractalSearchBars,bars-3);
   int mode=(type==OP_BUY ? MODE_LOWER : MODE_UPPER);
   for(int shift=3; shift<=latest; shift++)
   {
      ResetLastError();
      double value=iFractals(Symbol(),PERIOD_H1,mode,shift);
      int err=GetLastError();
      if(err!=0)
      {
         Print("ENTRY_SKIPPED: iFractals unavailable; error=",err,
               " shift=",shift," H1bars=",bars);
         return(false);
      }
      if(value<=0.0 || value==EMPTY_VALUE || !MathIsValidNumber(value))
         continue;
      datetime pivotTime=iTime(Symbol(),PERIOD_H1,shift);
      if(pivotTime<=0)
      {
         Print("ENTRY_SKIPPED: invalid H1 fractal timestamp shift=",shift);
         return(false);
      }
      pivotPrice=value;
      pivotBar=pivotTime;
      pivotShift=shift;
      return(true);
   }
   Print("ENTRY_SKIPPED: no confirmed H1 ",type==OP_BUY?"LOWER":"UPPER",
         " fractal in last ",FractalSearchBars," bars. (shift>=3)");
   return(false);
}

void TryNewEntry()
{
   if(CountOwnOpenOrders()>0 || OtherPositionOnSymbol())
   {
      if(PrintTradeLog) Print("ENTRY_SKIPPED: position already open on symbol.");
      return;
   }
   int side=EntrySignalAtH1Shift(1);
   if(side==0) return;
   RefreshRates();
   if(MaxSpreadPoints>0 && (Ask-Bid)/Point>MaxSpreadPoints)
   {
      if(PrintTradeLog) Print("ENTRY_SKIPPED: spread over max.");
      return;
   }
   int type=side>0?OP_BUY:OP_SELL;
   double price=NormalizeDouble(type==OP_BUY?Ask:Bid,Digits);
   double pip=PipSize();
   // The arrow is plotted on shift 1. Use exactly that CLOSED H1 bar's
   // low for BUY / high for SELL, never the just-opened entry bar's extreme.
   double signalLow=iLow(Symbol(),PERIOD_H1,1);
   double signalHigh=iHigh(Symbol(),PERIOD_H1,1);
   datetime signalBar=iTime(Symbol(),PERIOD_H1,1);
   if(signalBar<=0 || signalLow<=0.0 || signalHigh<=signalLow)
   {
      Print("ENTRY_SKIPPED: invalid closed H1 signal candle prices.");
      return;
   }
   double sl=0.0;
   double fractalPivot=0.0;
   int fractalShift=-1;
   datetime fractalBar=0;
   if(StopLossMode==SignalCandleSL)
   {
      sl=NormalizeDouble(type==OP_BUY?signalLow:signalHigh,Digits);
   }
   else
   {
      if(!LatestConfirmedFractal(type,fractalPivot,fractalBar,fractalShift))
         return; // Never substitute the signal-candle stop when fractal mode is ON.
      sl=NormalizeDouble(type==OP_BUY ?
                          fractalPivot-FractalBufferPips*pip :
                          fractalPivot+FractalBufferPips*pip,Digits);
   }
   // Gaps and an unsuitable recent pivot can put a SL on the wrong side.
   // Do not skip to an older pivot or silently widen the selected stop.
   if((type==OP_BUY && sl>=price) || (type==OP_SELL && sl<=price))
   {
      Print("ENTRY_SKIPPED: selected ",
            StopLossMode==SignalCandleSL?"signal candle":"confirmed fractal",
            " SL not on loss side. side=",type==OP_BUY?"BUY":"SELL",
            " entry=",DoubleToString(price,Digits),
            " SL=",DoubleToString(sl,Digits),
            " fractalShift=",fractalShift);
      return;
   }
   double tp=0.0;
   if(UseTakeProfit)
      tp=NormalizeDouble(type==OP_BUY?price+TakeProfitPips*pip:price-TakeProfitPips*pip,Digits);

   // Reject SL/TP which are too close to current Bid/Ask. Never expand risk.
   double stopGap=MarketInfo(Symbol(),MODE_STOPLEVEL)*Point;
   if(type==OP_BUY && (sl>=Bid-stopGap || (UseTakeProfit && tp<=Bid+stopGap)))
   {
      Print("ENTRY_SKIPPED: BUY SL/TP inside broker stop-distance. SL=",sl," Bid=",Bid);
      return;
   }
   if(type==OP_SELL && (sl<=Ask+stopGap || (UseTakeProfit && tp>=Ask-stopGap)))
   {
      Print("ENTRY_SKIPPED: SELL SL/TP inside broker stop-distance. SL=",sl," Ask=",Ask);
      return;
   }
   double multiplier=UseFibonacci?FibonacciNumber(g_fibIndex):1.0;
   double riskPct=BaseRiskPercent*multiplier;
   if(riskPct>MaximumRiskPercent+1e-9)
   {
      Print("ENTRY_SKIPPED: Fibonacci risk exceeds configured max. pct=",riskPct);
      return;
   }
   double lots=RiskSizedLots(price,sl,riskPct,type);
   if(lots<=0.0) return;
   string comment=(StopLossMode==SignalCandleSL ? "REI_v105_BarSL" : "REI_v105_FrSL");
   ResetLastError();
   int ticket=OrderSend(Symbol(),type,lots,price,SlippagePoints,sl,tp,
                        comment,ExpertMagicNumber,0,type==OP_BUY?clrDodgerBlue:clrTomato);
   if(ticket<0)
   {
      Print("ENTRY_FAILED side=",side," error=",GetLastError());
      return;
   }
   if(PrintTradeLog)
      Print("ENTRY ticket=",ticket," side=",type==OP_BUY?"BUY":"SELL",
           " lots=",DoubleToString(lots,3)," price=",DoubleToString(price,Digits),
           " SL=",DoubleToString(sl,Digits)," TP=",DoubleToString(tp,Digits),
           " SLdistancePips=",DoubleToString(MathAbs(price-sl)/pip,1),
           " SLmode=",StopLossMode==SignalCandleSL?"SignalCandle":"ConfirmedH1Fractal",
           " fractalPivot=",DoubleToString(fractalPivot,Digits),
           " fractalShift=",fractalShift,
           " fractalBar=",fractalBar>0?TimeToString(fractalBar,TIME_DATE|TIME_MINUTES):"NA",
           " signalLow=",DoubleToString(signalLow,Digits),
           " signalHigh=",DoubleToString(signalHigh,Digits),
           " plannedRiskPct=",DoubleToString(riskPct,2),
           " H1signalBar=",TimeToString(signalBar,TIME_DATE|TIME_MINUTES));
}

void OnTick()
{
   if(!IsTesting() && !IsDemo()) return;
   if(g_sessionStart==0) g_sessionStart=TimeCurrent();

   // If order closing failed at an H1 boundary, retry on later ticks.
   // Never reverse or add an order while exit is pending.
   if(g_pendingExitTicket>0)
   {
      if(!CloseTicket(g_pendingExitTicket)) return;
      g_pendingExitTicket=-1;
      // A delayed successful exit is still an exit-only action on this bar.
      // Never open a new position at the same boundary after a retry.
      datetime retryBar=iTime(Symbol(),PERIOD_H1,0);
      if(retryBar>0) g_lastH1Open=retryBar;
      return;
   }

   datetime newBarOpen=iTime(Symbol(),PERIOD_H1,0);
   if(newBarOpen<=0) return;
   if(g_lastH1Open==0) {g_lastH1Open=newBarOpen;return;}
   if(newBarOpen==g_lastH1Open) return;
   g_lastH1Open=newBarOpen;

   UpdateClosedResults();
   if(CountOwnOpenOrders()>0)
   {
      int exitTicket=OppositeExitTicket();
      if(exitTicket>0)
      {
         if(!CloseTicket(exitTicket)) g_pendingExitTicket=exitTicket;
      }
      // No exit-and-reverse on the same H1 boundary.
      return;
   }
   TryNewEntry();
}
//+------------------------------------------------------------------+