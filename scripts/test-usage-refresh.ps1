[CmdletBinding()]
param([string]$MonitorPath = '')

$ErrorActionPreference = 'Stop'
$repoRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
$monitorExe = if ([string]::IsNullOrWhiteSpace($MonitorPath)) {
    Join-Path $repoRoot 'artifacts\CodexRateMonitor\CodexRateMonitor.exe'
} else { [IO.Path]::GetFullPath($MonitorPath) }
if (-not (Test-Path -LiteralPath $monitorExe)) { throw 'Build the monitor first.' }
$testDirectory = Join-Path $repoRoot '.build\usage-refresh-test'
New-Item -ItemType Directory -Path $testDirectory -Force | Out-Null
$testSource = Join-Path $testDirectory 'UsageRefreshTest.cs'
$testExe = Join-Path $testDirectory 'UsageRefreshTest.exe'
@'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.Linq;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Runtime.Serialization;
using System.Text;
using System.Threading;
using System.Web.Script.Serialization;
using System.Windows.Forms;
using CodexRateMonitorNative;
[assembly: System.Runtime.Versioning.TargetFramework(".NETFramework,Version=v4.8")]

internal static class UsageRefreshTest
{
    private const BindingFlags Fields = BindingFlags.Instance | BindingFlags.NonPublic;
    private const BindingFlags Methods = BindingFlags.Instance | BindingFlags.NonPublic | BindingFlags.Public;
    private static int assertions, snapshots, completed, notifications, accounts, changes, initialized;
    private static object lastSnapshot, lastAccount;
    private static readonly JavaScriptSerializer Json = new JavaScriptSerializer();
    private static readonly object Sync = new object();
    private static Type loggerType;
    private static string logDirectory;
    private const string UnicodePlan="plan-\u4e2d\u6587-\ud83d\ude80";
    [DllImport("kernel32.dll")]
    private static extern bool FreeConsole();
    [DllImport("kernel32.dll")]
    private static extern uint GetConsoleCP();
    private static void Check(bool ok, string name) {
        if (!ok) throw new Exception(name);
        assertions++;
        Console.WriteLine("PASS " + name);
    }
    private static object Call(object target, string name, params object[] args) {
        return target.GetType().GetMethod(name, Methods).Invoke(target, args);
    }
    private static object Get(object target, string name) { return target.GetType().GetProperty(name).GetValue(target, null); }
    private static void Set(object target, string name, object value) { target.GetType().GetProperty(name).SetValue(target, value, null); }
    private static void Field(object target, string name, object value) { target.GetType().GetField(name, Fields).SetValue(target, value); }
    private static object Field(object target, string name) { return target.GetType().GetField(name, Fields).GetValue(target); }
    private static void Wait(Func<bool> ready, string label, int timeoutMs=5000) {
        Stopwatch clock = Stopwatch.StartNew();
        while (clock.ElapsedMilliseconds < timeoutMs) {
            lock (Sync) { if (ready()) return; }
            Thread.Sleep(10);
        }
        throw new Exception("Timed out: " + label);
    }
    private static void CaptureSnapshot<T>(T value, int generation) { lock (Sync) { lastSnapshot = value; snapshots++; } }
    private static void CaptureAccount<T>(T value, int generation) { lock (Sync) { lastAccount = value; accounts++; } }
    private static void Subscribe(object client, string eventName, string callback, Type genericType) {
        EventInfo ev = client.GetType().GetEvent(eventName);
        MethodInfo handler = typeof(UsageRefreshTest).GetMethod(callback, BindingFlags.Static | BindingFlags.NonPublic).MakeGenericMethod(genericType);
        ev.AddEventHandler(client, Delegate.CreateDelegate(ev.EventHandlerType, handler));
    }
    [STAThread]
    private static void Main(string[] args) {
        if (args.Length > 0 && args[0] == "--fake-server") {
            // The fixture uses UTF-8 streams independently of the CI console.
            // StreamReader recognizes the preamble emitted by Framework's
            // redirected stdin writer. No console code-page API is required.
            Console.SetIn(new StreamReader(Console.OpenStandardInput(),new UTF8Encoding(false),true));
            Console.SetOut(new StreamWriter(Console.OpenStandardOutput(),new UTF8Encoding(false)){AutoFlush=true});
            FakeServer(args.Length>1 && args[1]=="--notify-account"); return;
        }
        try {
            if(args.Length>1 && args[1]=="--headless") {
                FreeConsole();
                Check(GetConsoleCP()==0,"desktop fixture has no attached console");
                ProtocolTests(Assembly.LoadFrom(args[0]));
                Console.WriteLine("Passed " + assertions + " headless protocol assertions.");
                return;
            }
            Assembly assembly = Assembly.LoadFrom(args[0]);
            logDirectory=Path.Combine(Path.GetDirectoryName(Application.ExecutablePath),"logs-"+Guid.NewGuid().ToString("N"));
            loggerType=assembly.GetType("CodexRateMonitorNative.DiagnosticLog",true);
            Type storeType=assembly.GetType("CodexRateMonitorNative.DiagnosticLogStore",true);
            loggerType.GetField("store",BindingFlags.Static|BindingFlags.NonPublic).SetValue(null,
                Activator.CreateInstance(storeType,new object[]{logDirectory,20L*1024*1024,2L*1024*1024}));
            loggerType.GetMethod("Configure").Invoke(null,new object[]{true,7});
            SchedulerTests();
            RetryDeadlineTests(assembly);
            ProtocolTests(assembly);
            ContextTests(assembly);
            StandaloneTests(assembly);
            CreditRefreshTests(assembly);
            NativeTrayTests(assembly);
            DiagnosticTests(assembly);
            Console.WriteLine("Passed " + assertions + " usage refresh assertions.");
        } catch (Exception ex) {
            Console.Error.WriteLine("FAIL " + ex);
            if(logDirectory!=null && Directory.Exists(logDirectory))
                foreach(string file in Directory.GetFiles(logDirectory,"usage-*.log"))
                    Console.Error.WriteLine(File.ReadAllText(file));
            Environment.ExitCode = 1;
        }
    }
    private static void SchedulerTests() {
        var s = new UsageRefreshScheduler();
        Check(UsageRefreshScheduler.Interval(DesktopUsageState.Foreground,30,60,300)==30 &&
            UsageRefreshScheduler.Interval(DesktopUsageState.Background,30,60,300)==60 &&
            UsageRefreshScheduler.Interval(DesktopUsageState.Minimized,30,60,300)==300, "three window cadences");
        s.ObserveWindow(DesktopUsageState.Background, 0);
        Check(s.ShouldRead(0,60) && s.BeginRead(1,1,0,false), "startup reads immediately");
        Check(!s.BeginRead(2,1,0,true) && !s.ShouldRead(60,30), "manual and timer reads merge while pending");
        Check(!s.CompleteRead(1,2,1,true) && !s.CompleteRead(2,1,1,true), "wrong generation and id cannot release pending read");
        s.CompleteRead(1,1,1,true);
        Check(!s.ShouldRead(60,60) && s.ShouldRead(61,60), "background deadline follows successful response");
        s.ObserveWindow(DesktopUsageState.Foreground,61);
        Check(!s.ShouldRead(61.5,30) && s.ShouldRead(62,30), "foreground supplement waits one second even when periodic read is due");
        s.BeginRead(3,1,62,false);
        s.ObserveWindow(DesktopUsageState.Minimized,62.1);
        s.ObserveWindow(DesktopUsageState.Background,62.2);
        s.ObserveWindow(DesktopUsageState.Foreground,62.5);
        s.CompleteRead(3,1,64,true);
        Check(!s.ShouldRead(64,30), "response after coalesced restore events covers their supplement");
        s.Trigger(65,1); s.Trigger(65.5,1);
        Check(!s.ShouldRead(66,30) && s.ShouldRead(66.5,30), "wake and focus triggers debounce together");
        s.BeginRead(4,1,66.5,false); s.CompleteRead(4,1,67,true);
        s.ObserveWindow(DesktopUsageState.Minimized,68);
        Check(!s.ShouldRead(366,300) && s.ShouldRead(367,300), "tray mode reduces frequency");
        s.Reset(400,1);
        Check(!s.ShouldRead(400.9,30) && s.ShouldRead(401,30), "account change schedules a debounced fresh read");
        s.BeginRead(5,2,401,false);
        int id, gen;
        Check(!s.ExpireRead(430.9,out id,out gen) && s.ExpireRead(431,out id,out gen) && id==5 && gen==2, "read times out at thirty seconds");
        Check(!s.CompleteRead(5,2,432,true) && !s.ShouldRead(460.9,30) && s.ShouldRead(461,30), "late completion is ignored and timeout enters backoff");
        s.Reset(0,0);
        double now=0;
        int[] waits={30,60,120,240,300,300};
        for(int i=0;i<waits.Length;i++) {
            s.BeginRead(10+i,3,now,false); s.CompleteRead(10+i,3,now,false);
            Check(!s.ShouldRead(now+waits[i]-0.01,30) && s.ShouldRead(now+waits[i],30), "failure backoff " + waits[i] + " seconds #"+i);
            now+=waits[i];
        }
        Check(s.BeginRead(30,3,now-1,true), "explicit manual retry bypasses failure delay");
        s.CompleteRead(30,3,now,true);
        Check(s.FailureCount==0 && !s.ShouldRead(now+29,30) && s.ShouldRead(now+30,30), "success restores foreground cadence");
        foreach(var state in new[]{DesktopUsageState.Foreground,DesktopUsageState.Background,DesktopUsageState.Minimized}) {
            s=new UsageRefreshScheduler();
            int count=0,interval=UsageRefreshScheduler.Interval(state,30,60,300);
            for(double t=0;t<600;t+=0.25) if(s.ShouldRead(t,interval)) {
                s.BeginRead(++count,1,t,false);s.CompleteRead(count,1,t,true);
            }
            Check(count==600/interval,"ten minutes yields " + count + " reads in " + state);
        }
        s=new UsageRefreshScheduler();
        DateTimeOffset epoch=DateTimeOffset.FromUnixTimeSeconds(1000);
        s.BeginRead(1,1,0,false);s.CompleteRead(1,1,0,true);
        s.ObserveResets(1010,null,epoch,0,100,null);
        Check(!s.ShouldRead(11.99,300) && s.ShouldRead(12,300),"reset supplement runs at reset plus two seconds in minimized mode");
        s.BeginRead(2,1,12,false);
        Check(s.PendingReason=="reset_due" && !s.ShouldRead(13,300),"reset shares the single pending read and records its reason");
        s.CompleteRead(2,1,14,true);s.ObserveResets(1010,null,epoch.AddSeconds(14),14,100,null);
        Check(!s.ShouldRead(23.99,300) && s.ShouldRead(24,300),"unchanged reset gets one confirmation ten seconds after completion");
        s.BeginRead(3,1,24,false);s.CompleteRead(3,1,25,true);
        s.ObserveResets(1010,null,epoch.AddSeconds(25),25,100,null);
        Check(!s.ShouldRead(35,300),"unchanged expired reset cannot create an endless fast polling loop");
        s=new UsageRefreshScheduler();s.BeginRead(1,1,0,false);s.CompleteRead(1,1,0,true);
        s.ObserveResets(1010,1010,epoch,0,100,80);
        s.BeginRead(2,1,12,false);s.CompleteRead(2,1,13,true);
        s.ObserveResets(2000,2000,epoch.AddSeconds(13),13,0,0);
        Check(!s.ShouldRead(23,300),"advanced resets cancel both old confirmations with one shared read");
        s=new UsageRefreshScheduler();s.BeginRead(1,1,0,false);s.CompleteRead(1,1,0,true);
        s.ObserveResets(1010,null,epoch,0,100,null);
        s.BeginRead(2,1,12,false);s.CompleteRead(2,1,13,true);
        s.ObserveResets(1010,null,epoch.AddSeconds(13),13,0,null);
        Check(!s.ShouldRead(23,300),"server-confirmed usage reset cancels confirmation even with an unchanged timestamp");
        s=new UsageRefreshScheduler();s.BeginRead(1,1,0,false);s.CompleteRead(1,1,0,true);
        s.ObserveResets(1010,null,epoch,0);s.BeginRead(2,1,12,false);s.CompleteRead(2,1,13,false);
        s.Trigger(14,1,"focus");
        Check(!s.ShouldRead(42.99,30) && s.ShouldRead(43,300),"reset and focus supplements respect network backoff");
        s.BeginRead(3,1,43,false);
        Check(s.PendingReason=="retry" && s.PendingAge(44)==1,"retry reason and monotonic request age survive supplemental triggers");
        s.CompleteRead(3,1,44,true);s.ClearResetTargets();
        Check(!s.ShouldRead(45,300),"clearing account reset targets removes scheduled reset work");
        s=new UsageRefreshScheduler();s.ObserveWindow(DesktopUsageState.Minimized,0);s.ObserveWindow(DesktopUsageState.Background,1);
        s.BeginRead(1,1,2,false);Check(s.PendingReason=="restore","restoring a window has a distinct refresh reason");
        s.CompleteRead(1,1,2,true);s.ObserveWindow(DesktopUsageState.Foreground,3);
        s.BeginRead(2,1,4,false);Check(s.PendingReason=="focus","foreground supplement has a distinct refresh reason");
        s.CompleteRead(2,1,4,true);s.Trigger(5,1,"resume");s.BeginRead(3,1,6,false);
        Check(s.PendingReason=="resume","wake supplement has a distinct refresh reason");
        s.CompleteRead(3,1,6,true);s.BeginRead(4,1,7,true);Check(s.PendingReason=="manual","manual refresh reason is preserved");
    }
    private static void RetryDeadlineTests(Assembly assembly) {
        Type schedulerType=assembly.GetType("CodexRateMonitorNative.UsageRefreshScheduler",true);
        Type stateType=assembly.GetType("CodexRateMonitorNative.DesktopUsageState",true);
        string[] states={"Foreground","Background","Minimized"};
        int[] intervals={30,60,300};
        int[] waits={30,60,120,240,300,300};
        for(int state=0;state<states.Length;state++) {
            object s=Activator.CreateInstance(schedulerType,true);
            Call(s,"ObserveWindow",Enum.Parse(stateType,states[state]),0d);
            int interval=intervals[state],id=100;
            double started=0;
            Check((bool)Call(s,"BeginRead",id,1,started,false),"production retry setup in "+states[state]);
            for(int attempt=0;attempt<waits.Length;attempt++) {
                double failed=started+5.024,deadline=failed+waits[attempt];
                string label=states[state]+" failure #"+(attempt+1);
                Check((bool)Call(s,"CompleteRead",id,1,failed,false) &&
                    (int)Get(s,"FailureCount")==attempt+1 &&
                    Math.Abs((double)Call(s,"RetryDelay",failed)-waits[attempt])<0.001,
                    label+" records "+waits[attempt]+" seconds of backoff");
                Check(!(bool)Call(s,"ShouldRead",deadline-0.01,interval) &&
                    !(bool)Call(s,"BeginRead",id+1,1,deadline-0.01,false),
                    label+" cannot retry before its deadline");
                Check((bool)Call(s,"ShouldRead",deadline,interval) &&
                    (bool)Call(s,"BeginRead",++id,1,deadline,false),
                    label+" retries at the deadline regardless of window cadence");
                Check((string)Get(s,"PendingReason")=="retry" &&
                    !(bool)Call(s,"ShouldRead",deadline+interval+waits[attempt],interval) &&
                    !(bool)Call(s,"BeginRead",id+1,1,deadline,true),
                    label+" retains retry origin and merges pending requests");
                started=deadline;
            }
            double success=started+1;
            Check((bool)Call(s,"CompleteRead",id,1,success,true) &&
                (int)Get(s,"FailureCount")==0 && (double)Call(s,"RetryDelay",success)==0 &&
                !(bool)Call(s,"ShouldRead",success+interval-0.01,interval) &&
                (bool)Call(s,"ShouldRead",success+interval,interval),
                states[state]+" restores its normal cadence after retry succeeds");
            s=Activator.CreateInstance(schedulerType,true);
            Call(s,"ObserveWindow",Enum.Parse(stateType,states[state]),0d);
            Call(s,"BeginRead",1000,1,0d,false);
            object[] expired={30d,0,0};
            Check((bool)schedulerType.GetMethod("ExpireRead").Invoke(s,expired) &&
                (int)expired[1]==1000 && (int)expired[2]==1,
                states[state]+" timeout tracks the expired production request");
            Check(!(bool)Call(s,"ShouldRead",59.99,interval) &&
                (bool)Call(s,"ShouldRead",60d,interval) &&
                (bool)Call(s,"BeginRead",1001,1,60d,false) && (string)Get(s,"PendingReason")=="retry",
                states[state]+" timeout retries thirty seconds later regardless of window cadence");
            s=Activator.CreateInstance(schedulerType,true);
            Call(s,"BeginRead",2000,1,0d,false);Call(s,"CompleteRead",2000,1,5d,false);
            Call(s,"Trigger",34.5,10d,"focus");
            Check((bool)Call(s,"ShouldRead",35d,interval) &&
                (bool)Call(s,"BeginRead",2001,1,35d,false) && (string)Get(s,"PendingReason")=="retry",
                states[state]+" queued focus debounce cannot postpone a due retry");
        }
    }
    private static void Control(object client, string command) {
        Call(client,"Send",new Dictionary<string,object>{{"method","test/control"},{"params",command}});
    }
    private static int Read(object client) { return (int)Call(client,"RequestRateLimits",new object[]{null}); }
    private static void ProtocolTests(Assembly assembly) {
        Type clientType=assembly.GetType("CodexRateMonitorNative.AppServerClient",true);
        object client=Activator.CreateInstance(clientType,true);
        Subscribe(client,"SnapshotReceived","CaptureSnapshot",assembly.GetType("CodexRateMonitorNative.RateSnapshot",true));
        Subscribe(client,"AccountObserved","CaptureAccount",assembly.GetType("CodexRateMonitorNative.AccountState",true));
        clientType.GetEvent("Initialized").AddEventHandler(client,new Action<int>(delegate(int g){lock(Sync){initialized++;}}));
        clientType.GetEvent("ReadCompleted").AddEventHandler(client,new Action<int,int,bool>(delegate(int i,int g,bool ok){lock(Sync){completed++;}}));
        clientType.GetEvent("UpdateNotificationReceived").AddEventHandler(client,new Action<int>(delegate(int g){lock(Sync){notifications++;}}));
        clientType.GetEvent("AccountUpdated").AddEventHandler(client,new Action<int>(delegate(int g){lock(Sync){changes++;}}));
        try {
            Type candidateType=assembly.GetType("CodexRateMonitorNative.CodexExecutable",true);
            object candidate=Activator.CreateInstance(candidateType,new object[]{Application.ExecutablePath,"--fake-server"});
            Call(client,"StartCandidate",candidate);Wait(()=>initialized==1,"initialize",15000);
            int originalPid=((Process)Field(client,"process")).Id;
            int first=Read(client);Wait(()=>snapshots==1,"initial response");
            Check((string)Get(lastSnapshot,"PlanType")==UnicodePlan,"UTF-8 quota responses preserve Chinese and supplementary Unicode characters");
            Check(accounts==1 && completed==1 && (int)Get(lastSnapshot,"ReadRequestId")==first,"identity check precedes successful quota read");
            Check((double)Get(Get(lastSnapshot,"Primary"),"UsedPercent")==40,"Codex bucket takes precedence over legacy bucket");
            Check((bool)Get(lastSnapshot,"ReplaceMissingWindows"),"read replaces missing windows");
            string firstFingerprint=(string)Get(lastAccount,"Fingerprint");
            int beforeHold=notifications;
            Control(client,"hold");int pending=Read(client);Wait(()=>notifications==beforeHold+1,"held quota acknowledged");
            Check(Read(client)==0,"client independently merges duplicate read attempts");
            Call(client,"CancelRateLimitsRequest",pending);
            Control(client,"release");Wait(()=>snapshots==2,"late read barrier");
            Check(completed==1 && (int)Get(lastSnapshot,"ReadRequestId")==0,"timed out reply ignored while valid native push still arrives");
            int beforeAccount=accounts, beforeAccountHold=notifications;
            Control(client,"hold-account");int oldAccountRead=Read(client);Wait(()=>notifications==beforeAccountHold+1,"held account acknowledged");
            Call(client,"CancelRateLimitsRequest",oldAccountRead);
            Control(client,"release-account");Wait(()=>snapshots==3,"late account barrier");
            Check(accounts==beforeAccount && completed==1,"late account reply cannot send quota read");
            Control(client,"normal");Read(client);Wait(()=>snapshots==4,"normal read after timeout");
            Check(((Process)Field(client,"process")).Id==originalPid,"timeouts and reads reuse one helper process");
            Control(client,"switch");Wait(()=>changes==1,"account notification");
            int beforeSwitch=snapshots, beforeSwitchAccounts=accounts, beforeSwitchNotifications=notifications;
            // The switch sends an obsolete rate notification before this read.
            Read(client);Wait(()=>accounts==beforeSwitchAccounts+1 && snapshots==beforeSwitch+1,"new account response");
            Check((string)Get(lastAccount,"Fingerprint")!=firstFingerprint,"account switch yields a different in-memory fingerprint");
            Check(notifications==beforeSwitchNotifications && (double)Get(Get(lastSnapshot,"Primary"),"UsedPercent")==5,"unverified push blocked until new account read completes");
            Control(client,"error");int beforeError=completed;Read(client);Wait(()=>completed==beforeError+1,"network error");
            Check(snapshots==beforeSwitch+1,"failed read cannot publish quota data");
            Control(client,"signed-out");int beforeLogout=completed;Read(client);Wait(()=>completed==beforeLogout+1,"signed out");
            Check(!(bool)Get(lastAccount,"CanReadQuota") && snapshots==beforeSwitch+1,"signed-out account cannot reuse quota data");
        } catch {
            Process helper=Field(client,"process") as Process;
            Console.Error.WriteLine("Fixture state: running="+Get(client,"IsRunning")+
                " exited="+(helper!=null && helper.HasExited)+
                " exit_code="+(helper!=null && helper.HasExited?helper.ExitCode.ToString():"pending"));
            throw;
        } finally { ((IDisposable)client).Dispose(); }
    }
    private static void ContextTests(Assembly assembly) {
        Type contextType=assembly.GetType("CodexRateMonitorNative.MonitorContext",true);
        Type settingsType=assembly.GetType("CodexRateMonitorNative.MonitorSettings",true);
        Type overlayType=assembly.GetType("CodexRateMonitorNative.OverlayForm",true);
        Type snapshotType=assembly.GetType("CodexRateMonitorNative.RateSnapshot",true);
        Type windowType=assembly.GetType("CodexRateMonitorNative.WindowUsage",true);
        Type accountType=assembly.GetType("CodexRateMonitorNative.AccountState",true);
        object context=FormatterServices.GetUninitializedObject(contextType);
        object settings=Activator.CreateInstance(settingsType,true);
        Check((bool)Get(settings,"ShowResetCredits") && !(bool)Get(settings,"AlwaysShowResetCredits"),"smart mode is the default");
        object disabled=Json.Deserialize("{\"ShowResetCredits\":false}",settingsType);
        Check(!(bool)Get(disabled,"ShowResetCredits"),"legacy disabled setting stays disabled");
        object olderSettings=Json.Deserialize("{\"RefreshSeconds\":60}",settingsType);
        Check((int)Get(olderSettings,"ForegroundRefreshSeconds")==30,"older settings inherit new foreground default");
        Check((int)Get(settings,"ResetCreditsSeconds")==900 && (int)Get(olderSettings,"ResetCreditsSeconds")==900,"new settings and older files without a credit interval default to fifteen minutes");
        object customCreditsSettings=Json.Deserialize("{\"ResetCreditsSeconds\":1800}",settingsType);
        Check((int)Get(customCreditsSettings,"ResetCreditsSeconds")==1800,"an explicit existing credit interval is preserved");
        Check(!(bool)Get(settings,"DiagnosticsEnabled") && !(bool)Get(olderSettings,"DiagnosticsEnabled"),"new and older unspecified settings default diagnostics off");
        Set(olderSettings,"ForegroundRefreshSeconds",50);Set(olderSettings,"RefreshSeconds",45);Call(olderSettings,"Normalize");
        object settingsCopy=Call(olderSettings,"Clone");
        Check((int)Get(olderSettings,"ForegroundRefreshSeconds")==45 && (int)Get(settingsCopy,"ForegroundRefreshSeconds")==45,"foreground interval normalizes and survives cloning");
        object overlay=Activator.CreateInstance(overlayType,new[]{settings});
        object client=Activator.CreateInstance(assembly.GetType("CodexRateMonitorNative.AppServerClient",true),true);
        var tray=new NotifyIcon();
        try {
            Field(context,"overlay",overlay);Field(context,"settings",settings);Field(context,"trayIcon",tray);Field(context,"appServer",client);
            Field(context,"refreshScheduler",Activator.CreateInstance(assembly.GetType("CodexRateMonitorNative.UsageRefreshScheduler",true),true));
            object stabilizer=Activator.CreateInstance(assembly.GetType("CodexRateMonitorNative.RateSnapshotStabilizer",true),true);
            Field(context,"snapshotStabilizer",stabilizer);
            object account=Activator.CreateInstance(accountType,true);Set(account,"Fingerprint","first");Set(account,"CanReadQuota",true);
            Call(context,"OnAccountObserved",account,0);
            // A credit can arrive before the first successful quota read. Run the
            // real timer without discovering windows, starting a server or polling.
            Set(settings,"OverlayMode","attach");Call(overlay,"ApplySettings",settings);
            Field(context,"nextWindowCheck",double.MaxValue);Field(context,"nextStartAttempt",double.MaxValue);
            Field(context,"lastCreditsCheck",DateTime.Now);
            object credits=Activator.CreateInstance(assembly.GetType("CodexRateMonitorNative.ResetCreditsInfo",true),true);
            Set(credits,"AvailableCount",2);Set(credits,"FetchedAt",DateTime.Now);
            Field(context,"resetCredits",credits);
            string connecting=tray.Text;
            Call(context,"OnTimerTick",null,EventArgs.Empty);
            Check(Field(context,"creditsSurfaceStatus").ToString()=="Fresh" && object.ReferenceEquals(Field(overlay,"resetCredits"),credits),
                "credit display refreshes before the first quota snapshot");
            Field(context,"accountFingerprint",null); // No live fetcher in this display-only fixture.
            Set(credits,"EarliestExpiry",DateTime.Now.AddSeconds(-1));Field(context,"nextUsageHintAt",0d);
            Call(context,"OnTimerTick",null,EventArgs.Empty);
            Check(Field(context,"creditsSurfaceStatus").ToString()=="Expired" && tray.Text==connecting,
                "credit expiry repaints without a quota snapshot or changing the connection notice");
            Field(context,"accountFingerprint","first");
            object snapshot=Activator.CreateInstance(snapshotType,true);object window=Activator.CreateInstance(windowType,true);
            Set(snapshot,"NotificationId",1);
            Set(window,"UsedPercent",80d);Set(window,"ResetsAt",DateTimeOffset.UtcNow.AddHours(2).ToUnixTimeSeconds());Set(snapshot,"Primary",window);
            Call(context,"OnSnapshotReceived",snapshot,0);
            DateTime firstUpdated=(DateTime)Field(context,"lastSnapshotAt");
            Check(firstUpdated!=DateTime.MinValue && tray.Text.Contains(firstUpdated.ToString("HH:mm:ss")),"tooltip includes successful display time");
            object suspicious=Activator.CreateInstance(snapshotType,true), regressed=Activator.CreateInstance(windowType,true);
            Set(suspicious,"NotificationId",2);
            Set(regressed,"UsedPercent",40d);Set(regressed,"ResetsAt",Get(window,"ResetsAt"));Set(suspicious,"Primary",regressed);
            Call(context,"OnSnapshotReceived",suspicious,0);
            Check(object.ReferenceEquals(Field(context,"lastSnapshot"),snapshot) && firstUpdated.Equals(Field(context,"lastSnapshotAt")),"deferred regression keeps displayed quota and successful time");
            object scheduler=Field(context,"refreshScheduler");
            double monotonic=Stopwatch.GetTimestamp()/(double)Stopwatch.Frequency;
            Check(!(bool)Call(scheduler,"ShouldRead",monotonic,30) && (bool)Call(scheduler,"ShouldRead",monotonic+1.1,30),"suspicious data queues one confirmation through scheduler");
            Set(account,"Fingerprint","second");Call(context,"OnAccountObserved",account,0);
            Check(Field(context,"lastSnapshot")==null && Field(context,"lastSnapshotAt").Equals(DateTime.MinValue) &&
                Field(overlay,"snapshot")==null && Field(stabilizer,"accepted")==null,"account switch clears quota, timestamp and stabilizer");
            Set(window,"UsedPercent",5d);Call(context,"OnSnapshotReceived",snapshot,0);
            Check(Field(context,"lastSnapshot")!=null,"new account lower usage is accepted immediately");
            int oldEpoch=(int)Field(context,"accountEpoch");
            Call(context,"OnAccountUpdated",0);
            Check((int)Field(context,"accountEpoch")>oldEpoch && Field(context,"lastSnapshot")==null,"account notification invalidates data and asynchronous credit epoch");
            Call(context,"OnAccountObserved",account,0);
            Call(context,"OnSnapshotReceived",snapshot,0);
            DateTime beforeFailure=(DateTime)Field(context,"lastSnapshotAt");
            Field(context,"refreshFailed",true);Call(context,"UpdateTrayText");
            Check(beforeFailure.Equals(Field(context,"lastSnapshotAt")),"failure retains last successful timestamp");
            Type i18n=assembly.GetType("CodexRateMonitorNative.I18n",true);
            Set(credits,"AvailableCount",int.MaxValue);Set(credits,"EarliestExpiry",new DateTime(DateTime.Now.Year+1,12,31));
            Set(credits,"FetchedAt",DateTime.Now);
            Field(context,"resetCredits",credits);
            Field(context,"lastCreditsCheck",DateTime.Now);
            Set(settings,"ResetCreditsSeconds",1800);
            foreach(string lang in new[]{"zh-CN","zh-TW","en"}) {
                i18n.GetMethod("SetLanguage").Invoke(null,new object[]{lang});
                Set(settings,"Language",lang);
                Set(window,"UsedPercent",0d);Set(snapshot,"Secondary",window);Call(context,"UpdateTrayText");
                string failed=(string)i18n.GetMethod("T").Invoke(null,new object[]{"RefreshFailedShort"});
                Check(tray.Text.Length<=127 && tray.Text.Contains(failed) && tray.Text.Contains(((DateTime)Field(context,"lastSnapshotAt")).ToString("HH:mm:ss")),"timestamp and failure fit native tray limit in "+lang);
                Check(tray.Text.Contains(int.MaxValue.ToString()) && tray.Text.Contains("12-31") &&
                    tray.Text.Split('\n').Length==6 && !tray.Text.Contains(" · "),"quota rows, credits and expiry are complete on separate tray lines in "+lang);
                Field(context,"lastSnapshotMonotonic",monotonic-180);Call(context,"UpdateTrayText");
                string age=(string)i18n.GetMethod("F").Invoke(null,new object[]{"AgeMinutes",new object[]{"3"}});
                string hint=((ToolTip)Field(overlay,"usageHint")).GetToolTip((Control)overlay);
                Check(tray.Text.Length<=127 && tray.Text.Contains(failed) && tray.Text.Contains(age) && hint.Contains(age),"cached failure exposes age without losing tray state in "+lang);
                Field(context,"lastSnapshotMonotonic",monotonic-10000d*86400);Call(context,"UpdateTrayText");
                Check(tray.Text.Length<=127 && tray.Text.Contains("9999") && tray.Text.Contains("12-31"),"maximum cache age and credit count retain every tray field in "+lang);
                string cached=(string)i18n.GetMethod("T").Invoke(null,new object[]{"CachedShort"});
                string creditAge=(string)i18n.GetMethod("F").Invoke(null,new object[]{"AgeMinutes",new object[]{"46"}});
                string confirmedAgo=(string)i18n.GetMethod("F").Invoke(null,new object[]{"LastConfirmedAgo",new object[]{creditAge}});
                Set(credits,"FetchedAt",DateTime.Now.AddMinutes(-46));Field(context,"nextUsageHintAt",0d);
                Call(context,"OnTimerTick",null,EventArgs.Empty);
                hint=((ToolTip)Field(overlay,"usageHint")).GetToolTip((Control)overlay);
                Check(tray.Text.Length<=127 && tray.Text.Contains(int.MaxValue.ToString()) && tray.Text.Contains("12-31") &&
                    tray.Text.Contains(cached) && tray.Text.Contains(creditAge) && tray.Text.Contains(failed) && tray.Text.Contains("9999") &&
                    hint.Contains(confirmedAgo) && Field(context,"creditsSurfaceStatus").ToString()=="Stale",
                    "stale credits and a failed quota keep both ages and all balances in "+lang);
                Set(credits,"AvailableCount",0);Call(context,"UpdateTrayText");
                Check(tray.Text.Length<=127 && tray.Text.Contains(creditAge) && tray.Text.Contains(failed) &&
                    tray.Text.Contains((string)i18n.GetMethod("T").Invoke(null,new object[]{"TrayCreditsEmpty"})),
                    "stale zero credits fit the native tray with a failed quota in "+lang);
                Set(credits,"FetchedAt",DateTime.Now.AddMinutes(-61));Field(context,"nextUsageHintAt",0d);
                Call(context,"OnTimerTick",null,EventArgs.Empty);
                Check(Field(context,"creditsSurfaceStatus").ToString()=="Expired" && !tray.Text.Contains(creditAge) &&
                    tray.Text.Contains((string)i18n.GetMethod("T").Invoke(null,new object[]{"TrayCreditsUnavailable"})),
                    "an expired cached zero becomes unavailable in "+lang);
                Set(credits,"AvailableCount",int.MaxValue);Set(credits,"FetchedAt",DateTime.Now);
                Field(context,"lastSnapshotMonotonic",monotonic-180);
                Field(context,"refreshFailed",false);
                Field(context,"lastUsageState",Enum.Parse(assembly.GetType("CodexRateMonitorNative.DesktopUsageState",true),"Minimized"));
                Call(context,"UpdateTrayText");
                Check(!tray.Text.Contains(cached),"three-minute-old minimized data is within its expected cadence in "+lang);
                Field(context,"lastUsageState",Enum.Parse(assembly.GetType("CodexRateMonitorNative.DesktopUsageState",true),"Foreground"));
                Call(context,"UpdateTrayText");
                Check(tray.Text.Length<=127 && tray.Text.Contains(cached) && tray.Text.Contains(age),"foreground data exceeding cadence gets a stale-age hint in "+lang);
                Set(window,"UsedPercent",5d);Call(context,"OnSnapshotReceived",snapshot,0);
                Check(!tray.Text.Contains(cached) && !(bool)Field(context,"refreshFailed"),"successful unchanged data clears stale state in "+lang);
                Set(credits,"AvailableCount",0);Call(context,"UpdateTrayText");
                Check(tray.Text.Contains((string)i18n.GetMethod("T").Invoke(null,new object[]{"TrayCreditsEmpty"})) && !tray.Text.Contains("12-31"),"zero credits show an explicit balance without an expiry in "+lang);
                Field(context,"resetCredits",null);Call(context,"UpdateTrayText");
                Check(tray.Text.Contains((string)i18n.GetMethod("T").Invoke(null,new object[]{"TrayCreditsUnavailable"})),"unknown credits are distinguished from zero in "+lang);
                Set(settings,"ShowResetCredits",false);Call(context,"UpdateTrayText");
                Check(!tray.Text.Contains((string)i18n.GetMethod("T").Invoke(null,new object[]{"TrayCreditsTitle"})),"disabled credits stay out of tray hint in "+lang);
                Set(settings,"ShowResetCredits",true);Set(credits,"AvailableCount",int.MaxValue);Field(context,"resetCredits",credits);
                Set(settings,"UsagePanels","weekly");Call(context,"UpdateTrayText");
                Check(tray.Text.Split('\n').Length==4 && !tray.Text.Contains((string)i18n.GetMethod("T").Invoke(null,new object[]{"FiveHour"})),"weekly-only tray keeps one quota row in "+lang);
                Set(settings,"UsagePanels","all");Set(settings,"UsageDisplay","used");Call(context,"UpdateTrayText");
                Check(tray.Text.Contains((string)i18n.GetMethod("T").Invoke(null,new object[]{"Used"})) && tray.Text.Contains("5%"),"used mode retains its label and percentages in "+lang);
                Set(settings,"UsageDisplay","remaining");
                Field(context,"refreshFailed",true);
            }
            object obsoletePush=Activator.CreateInstance(snapshotType,true);Set(obsoletePush,"NotificationId",3);
            object current=Field(context,"lastSnapshot");Call(context,"OnSnapshotReceived",obsoletePush,1);
            Check(object.ReferenceEquals(current,Field(context,"lastSnapshot")),"obsolete-generation notification cannot replace displayed quota");
            double readStarted=Stopwatch.GetTimestamp()/(double)Stopwatch.Frequency-0.025;
            Call(scheduler,"BeginRead",50,0,readStarted,true);Call(context,"OnReadCompleted",50,0,false);
            Check((bool)Field(context,"refreshFailed") && !(bool)Get(scheduler,"InFlight"),"failed completion updates diagnostic timing and cache state");
            object late=Activator.CreateInstance(snapshotType,true);Set(late,"ReadRequestId",999);
            object previouslyDisplayed=Field(context,"lastSnapshot");Call(context,"OnSnapshotReceived",late,0);
            Check(object.ReferenceEquals(previouslyDisplayed,Field(context,"lastSnapshot")),"late UI read cannot replace displayed quota");
            Set(account,"ReadRequestId",999);Set(account,"Fingerprint","obsolete");Call(context,"OnAccountObserved",account,0);
            Check(object.ReferenceEquals(previouslyDisplayed,Field(context,"lastSnapshot")) && (string)Field(context,"accountFingerprint")=="second","late UI account reply cannot clear current data");
            Set(account,"ReadRequestId",0);
            Set(account,"CanReadQuota",false);Set(account,"StatusKey","NotSignedIn");Call(context,"OnAccountObserved",account,0);
            Check((bool)Field(context,"authDead") && (double)Field(context,"authProbeNotBefore")>monotonic+299 && Field(context,"lastSnapshot")==null,"signed-out context clears display and enforces slow recovery probes");
        } finally { tray.Dispose();((IDisposable)overlay).Dispose();((IDisposable)client).Dispose(); }
    }
    private static Func<T> CreditFetcher<T>(Func<object> fetch) { return ()=>(T)fetch(); }
    private static void PumpUntil(Func<bool> ready, string label) {
        Stopwatch clock=Stopwatch.StartNew();
        while(clock.ElapsedMilliseconds<5000) {
            Application.DoEvents();
            if(ready()) return;
            Thread.Sleep(10);
        }
        throw new Exception("Timed out: "+label);
    }
    private static void StandaloneTests(Assembly assembly) {
        Type contextType=assembly.GetType("CodexRateMonitorNative.MonitorContext",true);
        object context=FormatterServices.GetUninitializedObject(contextType);
        object settings=Activator.CreateInstance(assembly.GetType("CodexRateMonitorNative.MonitorSettings",true),true);
        Set(settings,"ShowResetCredits",false);
        Set(settings,"OverlayMode","attach");
        object client=Activator.CreateInstance(assembly.GetType("CodexRateMonitorNative.AppServerClient",true),true);
        Type candidate=assembly.GetType("CodexRateMonitorNative.CodexExecutable",true);
        Array servers=Array.CreateInstance(candidate,1);
        servers.SetValue(Activator.CreateInstance(candidate,new object[]{Application.ExecutablePath,"--fake-server --notify-account"}),0);
        Field(client,"candidates",servers);
        using((IDisposable)client)
        using(var tray=new NotifyIcon())
        using(var overlay=(Control)Activator.CreateInstance(assembly.GetType("CodexRateMonitorNative.OverlayForm",true),new[]{settings})) {
            IntPtr handle=overlay.Handle;
            Field(context,"overlay",overlay);Field(context,"settings",settings);Field(context,"trayIcon",tray);
            Field(context,"appServer",client);Field(context,"nextWindowCheck",double.MaxValue);
            Field(context,"refreshScheduler",Activator.CreateInstance(assembly.GetType("CodexRateMonitorNative.UsageRefreshScheduler",true),true));
            Field(context,"snapshotStabilizer",Activator.CreateInstance(assembly.GetType("CodexRateMonitorNative.RateSnapshotStabilizer",true),true));
            foreach(string name in new[]{"Initialized","AccountObserved","AccountUpdated","ReadCompleted","SnapshotReceived"}) {
                EventInfo ev=client.GetType().GetEvent(name);
                ev.AddEventHandler(client,Delegate.CreateDelegate(ev.EventHandlerType,context,contextType.GetMethod("On"+name,Methods)));
            }
            // A startup account notification can invalidate the first account/read.
            // Keep ticking until the scheduled follow-up obtains a confirmed snapshot.
            Action tick=()=>Call(context,"OnTimerTick",null,EventArgs.Empty);
            PumpUntil(()=>{tick();return Field(context,"lastSnapshot")!=null;},"standalone startup quota");
            int first=(int)Field(context,"completedReadId");
            Check(first>0 && Field(context,"lastUsageState").ToString()=="Minimized" && !overlay.Visible,
                "no window: startup reads quota while the attached overlay stays hidden");
            int request=(int)Get(client,"LatestRequestId");
            tick();
            Check((int)Get(client,"LatestRequestId")==request,"standalone timer waits for the idle interval");
            Call(client,"DisposeProcess");
            tick();
            Check(!(bool)Get(client,"IsRunning"),"child exit respects the startup retry deadline");
            Call(context,"RefreshNow");
            PumpUntil(()=>{tick();return (int)Field(context,"completedReadId")>first;},"standalone manual reconnect");
            Check((int)Get(client,"Generation")==2,"manual refresh restarts the child without a desktop window");
        }
    }
    private static void CreditRefreshTests(Assembly assembly) {
        MethodInfo parse=assembly.GetType("CodexRateMonitorNative.ResetCreditsClient",true).GetMethod("Parse",BindingFlags.Static|BindingFlags.NonPublic);
        Func<string,object> parseCredits=json=>parse.Invoke(null,new object[]{json});
        foreach(string invalid in new[]{"{}","{\"error\":\"bad\"}","{\"available_count\":null}","{\"available_count\":\"invalid\"}",
            "{\"available_count\":-1}","{\"available_count\":1.5}","{\"available_count\":2147483648}","{\"available_count\":\"1,2\"}"})
            Check(parseCredits(invalid)==null,"reject invalid credit balance "+invalid);
        Check((int)Get(parseCredits("{\"available_count\":0}"),"AvailableCount")==0 &&
            (int)Get(parseCredits("{\"available_count\":\"2\"}"),"AvailableCount")==2,"explicit zero and numeric credit strings remain valid");
        Type contextType=assembly.GetType("CodexRateMonitorNative.MonitorContext",true);
        Type creditsType=assembly.GetType("CodexRateMonitorNative.ResetCreditsInfo",true);
        object context=FormatterServices.GetUninitializedObject(contextType);
        object settings=Activator.CreateInstance(assembly.GetType("CodexRateMonitorNative.MonitorSettings",true),true);
        object overlay=Activator.CreateInstance(assembly.GetType("CodexRateMonitorNative.OverlayForm",true),new[]{settings});
        object client=Activator.CreateInstance(assembly.GetType("CodexRateMonitorNative.AppServerClient",true),true);
        var tray=new NotifyIcon();var release=new ManualResetEvent(false);int fetches=0;
        object response=Activator.CreateInstance(creditsType,true);Set(response,"AvailableCount",2);
        try {
            IntPtr handle=((Control)overlay).Handle;
            Field(context,"overlay",overlay);Field(context,"settings",settings);Field(context,"trayIcon",tray);Field(context,"appServer",client);
            Field(context,"refreshScheduler",Activator.CreateInstance(assembly.GetType("CodexRateMonitorNative.UsageRefreshScheduler",true),true));
            Field(context,"snapshotStabilizer",Activator.CreateInstance(assembly.GetType("CodexRateMonitorNative.RateSnapshotStabilizer",true),true));
            Field(context,"accountFingerprint","first");Field(context,"lastCreditsCheck",DateTime.Now);
            Type resultType=assembly.GetType("CodexRateMonitorNative.CreditsFetchResult",true);
            Func<object,object> okResult=delegate(object value) {
                object created=Activator.CreateInstance(resultType,true);
                resultType.GetProperty("Value").SetValue(created,value,null);
                return created;
            };
            Func<object> failedResult=delegate {
                object created=Activator.CreateInstance(resultType,true);
                resultType.GetProperty("Failure").SetValue(created,"fixture",null);
                return created;
            };
            Func<object> fetch=delegate { object captured=response;Interlocked.Increment(ref fetches);release.WaitOne();return captured==null?failedResult():okResult(captured); };
            Field(context,"fetchResetCredits",typeof(UsageRefreshTest).GetMethod("CreditFetcher",BindingFlags.Static|BindingFlags.NonPublic).MakeGenericMethod(resultType).Invoke(null,new object[]{fetch}));
            object candidate=Activator.CreateInstance(assembly.GetType("CodexRateMonitorNative.CodexExecutable",true),new object[]{Application.ExecutablePath,"--fake-server"});
            Call(client,"StartCandidate",candidate);Wait(()=>(bool)Get(client,"IsInitialized"),"credit fixture initialize",15000);
            Call(context,"RefreshNow");Wait(()=>Volatile.Read(ref fetches)==1,"manual credit request");
            int hiddenWidth=((Control)overlay).Width;
            Check((bool)Get(Field(context,"refreshScheduler"),"InFlight"),"manual refresh requests quota and fresh credits before the credit interval expires");
            Call(context,"RefreshNow");Call(context,"RefreshNow");
            Check(fetches==1 && (bool)Field(context,"creditsFetchInFlight"),"repeated manual refresh merges the pending credit lookup");
            release.Set();PumpUntil(()=>!(bool)Field(context,"creditsFetchInFlight"),"first credits");
            Check((int)Get(Field(context,"resetCredits"),"AvailableCount")==2 && object.ReferenceEquals(Field(overlay,"resetCredits"),response),"fresh credit balance reaches the overlay");
            int shownWidth=((Control)overlay).Width;
            Check(shownWidth>hiddenWidth,"smart mode expands on a confirmed positive balance");
            response=Activator.CreateInstance(creditsType,true);Set(response,"AvailableCount",0);
            Call(context,"RefreshNow");PumpUntil(()=>!(bool)Field(context,"creditsFetchInFlight"),"spent credits");
            Check(fetches==2 && (int)Get(Field(context,"resetCredits"),"AvailableCount")==0,"next manual refresh accepts a zero balance despite a recent successful lookup");
            Check(((Control)overlay).Width==hiddenWidth,"smart mode hides zero without disabling queries");
            Set(settings,"AlwaysShowResetCredits",true);Call(overlay,"ApplySettings",settings);
            Check(((Control)overlay).Width==shownWidth && (bool)Get(Call(settings,"Clone"),"AlwaysShowResetCredits"),"always mode retains a zero card and survives cloning");
            Set(settings,"AlwaysShowResetCredits",false);Call(overlay,"ApplySettings",settings);
            Set(settings,"ShowResetCredits",false);Call(context,"RefreshNow");
            Check(fetches==2 && !(bool)Field(context,"creditsFetchInFlight"),"manual refresh respects disabled credit queries");
            Set(settings,"ShowResetCredits",true);release.Reset();
            Call(context,"RefreshNow");Wait(()=>Volatile.Read(ref fetches)==3,"old account credits");
            Call(context,"OnAccountUpdated",Get(client,"Generation"));
            release.Set();PumpUntil(()=>!(bool)Field(context,"creditsFetchInFlight"),"obsolete credits");
            Check(Field(context,"resetCredits")==null && Field(overlay,"resetCredits")==null,"account switch discards an in-flight credit result");
            Call(context,"RefreshNow");
            Check(fetches==3 && (DateTime)Field(context,"lastCreditsCheck")==DateTime.MinValue,"manual credit refresh waits for an unconfirmed account");
            Field(context,"accountFingerprint","second");Field(context,"authResyncAttempted",true);
            Call(context,"FetchResetCredits");
            Check(fetches==3 && !(bool)Field(context,"creditsFetchInFlight"),"credits wait for authentication recovery");
            object snapshot=Activator.CreateInstance(assembly.GetType("CodexRateMonitorNative.RateSnapshot",true),true);
            Set(snapshot,"ReplaceMissingWindows",true);Set(snapshot,"ReadRequestId",50);Field(context,"completedReadId",50);
            Set(snapshot,"Primary",Activator.CreateInstance(assembly.GetType("CodexRateMonitorNative.WindowUsage",true),true));
            Call(context,"OnSnapshotReceived",snapshot,Get(client,"Generation"));
            Check(!(bool)Field(context,"authResyncAttempted") && (DateTime)Field(context,"lastCreditsCheck")==DateTime.MinValue,"successful auth recovery leaves the requested credit refresh due");
            Call(context,"FetchResetCredits");PumpUntil(()=>!(bool)Field(context,"creditsFetchInFlight"),"recovered credits");
            Check(fetches==4 && Field(context,"resetCredits")!=null,"deferred credit refresh runs after account recovery");

            int generation=(int)Get(client,"Generation");
            long reset=DateTimeOffset.UtcNow.AddHours(2).ToUnixTimeSeconds();
            object baseline=CreditQuotaSnapshot(assembly,95d,93d,reset);
            Call(context,"OnSnapshotReceived",baseline,generation);
            Check(fetches==4,"normal quota consumption does not query credits");
            Call(context,"OnSnapshotReceived",CreditQuotaSnapshot(assembly,94.6d,93d,reset+1),generation);
            Check(fetches==4,"percentage noise and reset timestamp jitter do not query credits");
            response=Activator.CreateInstance(creditsType,true);Set(response,"AvailableCount",3);
            object fiveHourReset=CreditQuotaSnapshot(assembly,1d,93d,reset+600);
            Call(context,"OnSnapshotReceived",fiveHourReset,generation);
            Call(context,"OnSnapshotReceived",fiveHourReset,generation);
            Check(fetches==4 && !(bool)Field(context,"creditsFetchInFlight"),"unconfirmed quota regression cannot start a credit query");
            Call(context,"OnSnapshotReceived",fiveHourReset,generation);
            PumpUntil(()=>Volatile.Read(ref fetches)==5 && !(bool)Field(context,"creditsFetchInFlight"),"five-hour reset credits");
            Check((int)Get(Field(context,"resetCredits"),"AvailableCount")==3,"a confirmed five-hour-only reset refreshes credits immediately");
            Call(context,"OnSnapshotReceived",fiveHourReset,generation);
            Call(context,"OnSnapshotReceived",CreditQuotaSnapshot(assembly,2d,93d,reset+601),generation);
            Check(fetches==5 && !(bool)Field(context,"creditsFetchInFlight"),"repeated reset readings, normal consumption and timestamp jitter do not repeat the credit query");
            object weeklyReset=CreditQuotaSnapshot(assembly,2d,0d,reset+1200);
            for(int i=0;i<3;i++)Call(context,"OnSnapshotReceived",weeklyReset,generation);
            PumpUntil(()=>Volatile.Read(ref fetches)==6 && !(bool)Field(context,"creditsFetchInFlight"),"weekly reset credits");
            Check(fetches==6,"a confirmed weekly-only reset also refreshes credits immediately");
            Call(context,"OnSnapshotReceived",CreditQuotaSnapshot(assembly,40d,50d,reset+1200),generation);
            object bothReset=CreditQuotaSnapshot(assembly,1d,1d,reset+1800);
            for(int i=0;i<3;i++)Call(context,"OnSnapshotReceived",bothReset,generation);
            PumpUntil(()=>Volatile.Read(ref fetches)==7 && !(bool)Field(context,"creditsFetchInFlight"),"combined reset credits");
            Check(fetches==7,"simultaneous five-hour and weekly resets produce one credit query");

            Call(context,"OnSnapshotReceived",CreditQuotaSnapshot(assembly,20d,30d,reset+1800),generation);
            object oldCredits=Activator.CreateInstance(creditsType,true);Set(oldCredits,"AvailableCount",2);response=oldCredits;
            release.Reset();Call(context,"FetchResetCredits");Wait(()=>Volatile.Read(ref fetches)==8,"pre-reset credits");
            object nextReset=CreditQuotaSnapshot(assembly,0d,0d,reset+2400);
            for(int i=0;i<3;i++)Call(context,"OnSnapshotReceived",nextReset,generation);
            Call(context,"OnSnapshotReceived",nextReset,generation);
            Check(fetches==8 && (bool)Field(context,"creditsRefreshPending"),"a quota reset merges a fresh follow-up behind an older pending credit query");
            response=Activator.CreateInstance(creditsType,true);Set(response,"AvailableCount",1);
            release.Set();PumpUntil(()=>Volatile.Read(ref fetches)==9 && !(bool)Field(context,"creditsFetchInFlight"),"post-reset follow-up credits");
            Check((int)Get(Field(context,"resetCredits"),"AvailableCount")==1 && !(bool)Field(context,"creditsRefreshPending"),"the follow-up replaces the pre-reset balance without leaving another query queued");

            Call(context,"OnSnapshotReceived",CreditQuotaSnapshot(assembly,30d,40d,reset-7*86400),generation);
            Call(context,"OnSnapshotReceived",CreditQuotaSnapshot(assembly,0d,0d,reset+3000),generation);
            PumpUntil(()=>Volatile.Read(ref fetches)==10 && !(bool)Field(context,"creditsFetchInFlight"),"natural reset credits");
            Check(fetches==10,"an accepted natural quota reset can also trigger one credit refresh");
            Set(settings,"ShowResetCredits",false);
            Call(context,"OnSnapshotReceived",CreditQuotaSnapshot(assembly,30d,40d,reset+3000),generation);
            object disabledReset=CreditQuotaSnapshot(assembly,1d,1d,reset+3600);
            for(int i=0;i<3;i++)Call(context,"OnSnapshotReceived",disabledReset,generation);
            Check(fetches==10 && !(bool)Field(context,"creditsRefreshPending"),"quota resets respect disabled credit queries");
            Set(settings,"ShowResetCredits",true);release.Reset();Call(context,"FetchResetCredits");
            Wait(()=>Volatile.Read(ref fetches)==11,"account change fixture credits");
            Call(context,"OnSnapshotReceived",CreditQuotaSnapshot(assembly,20d,30d,reset+3600),generation);
            object lastReset=CreditQuotaSnapshot(assembly,0d,0d,reset+4200);
            for(int i=0;i<3;i++)Call(context,"OnSnapshotReceived",lastReset,generation);
            Call(context,"OnAccountUpdated",generation);
            release.Set();PumpUntil(()=>!(bool)Field(context,"creditsFetchInFlight"),"cleared account credit queue");
            Check(fetches==11 && !(bool)Field(context,"creditsRefreshPending") && Field(context,"resetCredits")==null,"an account switch clears the queued reset-credit refresh and discards its old result");
            Field(context,"accountFingerprint","third");
            response=Activator.CreateInstance(creditsType,true);Set(response,"AvailableCount",4);
            release.Reset();Call(context,"FetchResetCredits");Wait(()=>Volatile.Read(ref fetches)==12,"confirmed credit lookup");
            release.Set();PumpUntil(()=>!(bool)Field(context,"creditsFetchInFlight"),"confirmed credits");
            object confirmed=Field(context,"resetCredits");
            Check(confirmed!=null && (int)Get(confirmed,"AvailableCount")==4 && (int)Field(context,"creditsFailures")==0,"a successful lookup stores the confirmed balance");
            response=parseCredits("{}");release.Reset();Call(context,"FetchResetCredits");Wait(()=>Volatile.Read(ref fetches)==13,"failed credit lookup");
            release.Set();PumpUntil(()=>!(bool)Field(context,"creditsFetchInFlight"),"failed credits");
            Check(fetches==13 && object.ReferenceEquals(Field(context,"resetCredits"),confirmed) && (int)Field(context,"creditsFailures")==1,"a failed lookup keeps the last confirmed balance");
            Check(object.ReferenceEquals(Field(overlay,"resetCredits"),confirmed),"the overlay keeps the last confirmed balance after a failed lookup");
            Check(Field(context,"creditsSurfaceStatus").ToString()=="Stale","failed lookup immediately marks cached credits stale");
            Field(context,"creditsFailures",5);release.Reset();Call(context,"FetchResetCredits");Wait(()=>Volatile.Read(ref fetches)==14,"repeated credit failure");
            release.Set();PumpUntil(()=>!(bool)Field(context,"creditsFetchInFlight"),"repeated credit failure");
            double waited=(DateTime.Now-(DateTime)Field(context,"lastCreditsCheck")).TotalSeconds;
            Check((int)Field(context,"creditsFailures")==6 && waited>540 && waited<660,"repeated failures back off on the shared retry table");
            assembly.GetType("CodexRateMonitorNative.I18n",true).GetMethod("SetLanguage").Invoke(null,new object[]{"en"});
            Set(settings,"Language","en");
            Call(context,"OnSnapshotReceived",CreditQuotaSnapshot(assembly,20d,30d,reset),generation);
            response=parseCredits("{\"available_count\":2}");release.Reset();Call(context,"FetchResetCredits");
            Wait(()=>Volatile.Read(ref fetches)==15,"credit lookup before disabling");
            Set(settings,"ShowResetCredits",false);Call(overlay,"ApplySettings",settings);
            release.Set();PumpUntil(()=>!(bool)Field(context,"creditsFetchInFlight"),"credit response while disabled");
            Check(!tray.Text.Contains("Reset credits") && (int)Field(context,"creditsFailures")==0,
                "a successful in-flight response clears failures while credits stay hidden");
            Set(settings,"ShowResetCredits",true);Call(overlay,"ApplySettings",settings);Call(context,"UpdateTrayText");
            Check(tray.Text.Contains("2 left") && object.ReferenceEquals(Field(overlay,"resetCredits"),response) && fetches==15,
                "re-enabling credits immediately shows the same cached result in the tray and overlay");
            Set(response,"EarliestExpiry",DateTime.Now.AddSeconds(-1));
            response=parseCredits("{\"available_count\":0}");release.Reset();
            Call(context,"RefreshCreditsSurface");Call(context,"RefreshCreditsSurface");
            Wait(()=>Volatile.Read(ref fetches)==16,"one expiry lookup");
            Check(((Control)overlay).Width==hiddenWidth && tray.Text.Contains("Checking"),"expired card hides and tray shows pending lookup");
            release.Set();PumpUntil(()=>!(bool)Field(context,"creditsFetchInFlight"),"expiry lookup");
            Check(fetches==16 && tray.Text.Contains("0 left"),"one expiry lookup confirms zero in tray");
        } finally {
            release.Set();PumpUntil(()=>!(bool)Field(context,"creditsFetchInFlight"),"credit fixture cleanup");
            release.Dispose();tray.Dispose();((IDisposable)overlay).Dispose();((IDisposable)client).Dispose();
        }
    }
    private static object CreditQuotaSnapshot(Assembly assembly,double primary,double secondary,long reset) {
        object snapshot=Activator.CreateInstance(assembly.GetType("CodexRateMonitorNative.RateSnapshot",true),true);
        object first=Activator.CreateInstance(assembly.GetType("CodexRateMonitorNative.WindowUsage",true),true);
        object second=Activator.CreateInstance(first.GetType(),true);
        Set(first,"UsedPercent",primary);Set(first,"ResetsAt",reset);Set(first,"WindowDurationMins",(long)300);
        Set(second,"UsedPercent",secondary);Set(second,"ResetsAt",reset+6*86400);Set(second,"WindowDurationMins",(long)10080);
        Set(snapshot,"Primary",first);Set(snapshot,"Secondary",second);Set(snapshot,"NotificationId",100);
        return snapshot;
    }
    private static void NativeTrayTests(Assembly assembly) {
        MethodInfo setText=assembly.GetType("CodexRateMonitorNative.TrayToolTip",true).GetMethod("SetText");
        using(var tray=new NotifyIcon()) {
            tray.Icon=SystemIcons.Application;tray.Visible=true;
            string text="Codex remaining:\n5h 89%\n7d 98%\nUpdated 13:39:29\nReset credits: 2 left, exp 11-01";
            setText.Invoke(null,new object[]{tray,text});
            Check(tray.Text==text,"visible native tray accepts the full multiline credit hint beyond 63 characters");
            tray.Icon=SystemIcons.Information;tray.Visible=false;tray.Visible=true;
            Check(tray.Text==text,"icon replacement and re-registration retain the complete native hint");
            tray.Text="Connecting";setText.Invoke(null,new object[]{tray,text});
            Check(tray.Text==text,"full usage hint returns after a short transient status");
            setText.Invoke(null,new object[]{tray,text+"\n"+new string('x',128)});
            Check(tray.Text==text,"an oversized extra line cannot interrupt native tray updates");
            setText.Invoke(null,new object[]{tray,new string('x',126)+"\ud83d\ude80"});
            Check(tray.Text==new string('x',126),"the native limit never splits a surrogate pair");
        }
    }
    private static void DiagnosticTests(Assembly assembly) {
        string history=string.Join("\n",Directory.GetFiles(logDirectory,"usage-*.log").Select(File.ReadAllText));
        Check(history.Contains("rate-notification-received") && history.Contains("reason=account-unverified") &&
            history.Contains("reason=invalid-payload"),"received notifications and pre-account or malformed rejections are observable");
        Check(history.Contains("rate-notification-displayed") && history.Contains("rate-notification-deferred") &&
            history.Contains("reason=obsolete-generation"),"validated, deferred and obsolete UI notifications have distinct dispositions");
        Check(history.Contains("app-server-response-ignored") && history.Contains("category=network") &&
            !history.Contains("network unavailable") && !history.Contains("@example.test"),"late replies and safe failure categories are recorded without private error or account text");
        Check(history.Contains("rate-refresh-completed id=50") && history.Contains("reason=manual state=failure elapsed_ms="),"completed cycles include origin, result and elapsed time");
        Check(history.Contains("reset-credits-fetched count=4") && history.Contains("reset-credits-fetch-failed fixture"),
            "credit diagnostics record successful counts and classified failures");
        Type clientType=assembly.GetType("CodexRateMonitorNative.AppServerClient",true);
        MethodInfo describe=clientType.GetMethod("DescribeError",BindingFlags.Static|BindingFlags.NonPublic);
        foreach(var pair in new[]{new object[]{401,"auth"},new object[]{429,"rate-limited"},new object[]{504,"timeout"},new object[]{503,"server"},new object[]{-32602,"protocol"}}) {
            string safe=(string)describe.Invoke(null,new object[]{new Dictionary<string,object>{{"code",int.Parse(pair[0].ToString())},{"message","private-sentinel"}}});
            Check(safe.Contains("category="+pair[1]) && !safe.Contains("private-sentinel"),"numeric error classification "+pair[1]);
        }
        string unknown=(string)describe.Invoke(null,new object[]{new Dictionary<string,object>{{"code","private-sentinel"},{"message","private-sentinel"},{"data",new Dictionary<string,object>{{"token","private-sentinel"}}}}});
        Check(unknown.Contains("category=unknown") && unknown.Contains("code=unavailable") && !unknown.Contains("private-sentinel"),"unknown errors cannot leak arbitrary codes, data or messages");
        Type storeType=assembly.GetType("CodexRateMonitorNative.DiagnosticLogStore",true);
        DateTime now=DateTime.UtcNow;
        string retention=Path.Combine(logDirectory,"retention");Directory.CreateDirectory(retention);
        string expired=Path.Combine(retention,"usage-old.log"),recent=Path.Combine(retention,"usage-recent.log"),unrelated=Path.Combine(retention,"keep.txt");
        File.WriteAllText(expired,"old");File.SetLastWriteTimeUtc(expired,now.AddDays(-8));
        File.WriteAllText(recent,"recent");File.SetLastWriteTimeUtc(recent,now.AddDays(-2));File.WriteAllText(unrelated,"keep");
        object store=Activator.CreateInstance(storeType,new object[]{retention,4096L,512L});Call(store,"Cleanup",now,7,0L);
        Check(!File.Exists(expired) && File.Exists(recent) && File.Exists(unrelated),"retention removes only expired usage log files");
        string pressure=Path.Combine(logDirectory,"pressure");
        store=Activator.CreateInstance(storeType,new object[]{pressure,4096L,512L});
        for(int i=0;i<120;i++) if(!(bool)Call(store,"TryAppend",now.AddMilliseconds(i),7,"event","item="+i+" "+new string('x',150))) throw new Exception("rotation write failed");
        FileInfo[] files=new DirectoryInfo(pressure).GetFiles("usage-*.log");
        Check(files.Length>1 && files.Sum(f=>f.Length)<=4096 && files.All(f=>f.Length<=512),"repeated writes rotate files and obey the total disk budget");
        Check(files.Any(f=>File.ReadAllText(f.FullName).Contains("item=119 ")),"capacity cleanup preserves the latest diagnostic entry");
        string lockedDirectory=Path.Combine(logDirectory,"locked");Directory.CreateDirectory(lockedDirectory);
        string lockedPath=Path.Combine(lockedDirectory,"usage-locked.log");File.WriteAllBytes(lockedPath,new byte[4096]);
        store=Activator.CreateInstance(storeType,new object[]{lockedDirectory,4096L,512L});
        using(var held=new FileStream(lockedPath,FileMode.Open,FileAccess.ReadWrite,FileShare.None)) {
            Check(!(bool)Call(store,"TryAppend",now,7,"event","blocked") && Directory.GetFiles(lockedDirectory).Length==1,"an undeletable full log directory stops additional writes");
        }
        string malformed=Path.Combine(logDirectory,"entries");store=Activator.CreateInstance(storeType,new object[]{malformed,4096L,4096L});
        Call(store,"TryAppend",now,7,"event\r\nextra","a\n\tb"+new string('x',4000));
        string entry=File.ReadAllText(Directory.GetFiles(malformed,"usage-*.log")[0]);
        Check(entry.Split(new[]{'\n'},StringSplitOptions.RemoveEmptyEntries).Length==1 && entry.Length<1200,"diagnostic entries sanitize line breaks and cap field length");
        string disabledOld=Path.Combine(logDirectory,"usage-expired.log");File.WriteAllText(disabledOld,"old");File.SetLastWriteTimeUtc(disabledOld,now.AddDays(-8));
        loggerType.GetMethod("Configure").Invoke(null,new object[]{false,7});
        Check(!File.Exists(disabledOld),"disabling diagnostics still performs retention cleanup");
        long before=new DirectoryInfo(logDirectory).GetFiles("usage-*.log").Sum(f=>f.Length);
        loggerType.GetMethod("Write").Invoke(null,new object[]{"disabled-event","should-not-write"});
        Check(new DirectoryInfo(logDirectory).GetFiles("usage-*.log").Sum(f=>f.Length)==before,"disabled diagnostics generate no new entries");
        Check((long)loggerType.GetField("MaximumBytes",BindingFlags.Static|BindingFlags.NonPublic).GetRawConstantValue()==20L*1024*1024,"production diagnostics have a twenty-MiB budget");
    }
    private static void Output(object message) { Console.WriteLine(Json.Serialize(message)); }
    private static readonly long FixtureReset = DateTimeOffset.UtcNow.AddHours(2).ToUnixTimeSeconds();
    private static object Usage(int used) { return new Dictionary<string,object>{{"primary",new Dictionary<string,object>{{"usedPercent",used},{"windowDurationMins",300},{"resetsAt",FixtureReset}}}}; }
    private static void Quota(int id, int used) {
        var codex=(Dictionary<string,object>)Usage(used);
        codex["planType"]=UnicodePlan;
        Output(new Dictionary<string,object>{{"id",id},{"result",new Dictionary<string,object>{{"rateLimits",Usage(60)},{"rateLimitsByLimitId",new Dictionary<string,object>{{"codex",codex},{"other",Usage(99)}}}}}});
    }
    private static void Account(int id,string who) { Output(new Dictionary<string,object>{{"id",id},{"result",new Dictionary<string,object>{{"requiresOpenaiAuth",true},{"account",who=="signed-out"?null:new Dictionary<string,object>{{"type","chatgpt"},{"email",who+"@example.test"},{"planType","plus"}}}}}}); }
    private static void Push() { Output(new Dictionary<string,object>{{"method","account/rateLimits/updated"},{"params",new Dictionary<string,object>{{"rateLimits",Usage(41)}}}}); }
    private static void FakeServer(bool notifyAccount) {
        string mode="normal",who="first",line;int held=0,heldAccount=0;
        while((line=Console.ReadLine())!=null) {
            var message=Json.DeserializeObject(line) as Dictionary<string,object>;
            string method=(string)message["method"];int id=message.ContainsKey("id")?Convert.ToInt32(message["id"]):0;
            if(method=="initialize") Output(new Dictionary<string,object>{{"id",id},{"result",new Dictionary<string,object>()}});
            else if(method=="account/read") {
                if(notifyAccount) {
                    notifyAccount=false;
                    Output(new Dictionary<string,object>{{"method","account/updated"},{"params",new Dictionary<string,object>()}});
                }
                var parameters=(Dictionary<string,object>)message["params"];
                if((bool)parameters["refreshToken"]) throw new Exception("Unexpected proactive refresh");
                if(mode=="hold-account") {heldAccount=id;Output(new Dictionary<string,object>{{"method","account/rateLimits/updated"},{"params",new Dictionary<string,object>()}});}else Account(id,who);
            } else if(method=="account/rateLimits/read") {
                if(mode=="hold") {held=id;Output(new Dictionary<string,object>{{"method","account/rateLimits/updated"},{"params",new Dictionary<string,object>()}});}
                else if(mode=="error") Output(new Dictionary<string,object>{{"id",id},{"error",new Dictionary<string,object>{{"message","network unavailable"}}}});
                else Quota(id,who=="first"?40:5);
            } else if(method=="test/control") {
                string command=(string)message["params"];
                if(command=="release") { Quota(held,40);held=0;mode="normal";Push(); }
                else if(command=="release-account") { Account(heldAccount,who);heldAccount=0;mode="normal";Push(); }
                else if(command=="switch") {who="second";mode="normal";Output(new Dictionary<string,object>{{"method","account/updated"},{"params",new Dictionary<string,object>{{"authMode","chatgpt"},{"planType","plus"}}}});Push();}
                else if(command=="signed-out") {who="signed-out";mode="normal";}
                else mode=command;
            }
        }
    }
}
'@ | Set-Content -LiteralPath $testSource -Encoding UTF8
$csc = @(
    (Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'),
    (Join-Path $env:WINDIR 'Microsoft.NET\Framework\v4.0.30319\csc.exe')
) | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
if (-not $csc) { throw '.NET Framework C# compiler was not found.' }
& $csc /nologo /target:exe /out:"$testExe" /reference:System.Drawing.dll /reference:System.Windows.Forms.dll /reference:System.Web.Extensions.dll $testSource (Join-Path $repoRoot 'src\UsageRefreshScheduler.cs')
if ($LASTEXITCODE -ne 0) { throw 'Usage refresh test compilation failed.' }
& $testExe $monitorExe
if ($LASTEXITCODE -ne 0) { throw 'Usage refresh test failed.' }
$headlessStart = New-Object Diagnostics.ProcessStartInfo
$headlessStart.FileName = $testExe
$headlessStart.Arguments = '"' + $monitorExe + '" --headless'
$headlessStart.UseShellExecute = $false
$headlessStart.CreateNoWindow = $true
$headlessStart.RedirectStandardOutput = $true
$headlessStart.RedirectStandardError = $true
$headlessProcess = [Diagnostics.Process]::Start($headlessStart)
try {
    $headlessOutput = $headlessProcess.StandardOutput.ReadToEnd()
    $headlessError = $headlessProcess.StandardError.ReadToEnd()
    $headlessProcess.WaitForExit()
    Write-Output $headlessOutput
    if ($headlessProcess.ExitCode -ne 0) { throw ('Headless protocol test failed: ' + $headlessError) }
} finally { $headlessProcess.Dispose() }
