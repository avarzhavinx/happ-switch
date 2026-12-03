using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using System.Security.Principal;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using System.Web.Script.Serialization;
using System.Windows.Forms;

namespace HappSwitch {
    static class Program {
        [STAThread] static void Main(string[] args) {
            if(args.Length>0 && args[0]=="--self-test") { SelfTest(); return; }
            bool created;
            using(var mutex=new Mutex(true,"Local\\HappSwitch.UI",out created)) {
                if(!created) { MessageBox.Show("Happ Switch уже открыт.","Happ Switch"); return; }
                Application.EnableVisualStyles();
                Application.SetCompatibleTextRenderingDefault(false);
                Application.Run(new SwitchForm());
            }
        }
        static void SelfTest() {
            var s=Engine.Parse("{\"Mode\":\"On\",\"Tunnel\":true,\"Dns\":true,\"Guard\":true}");
            if(Engine.Text(s,"Mode")!="On" || !Engine.Flag(s,"Guard")) throw new Exception("JSON contract failed");
            if(Engine.Flag(Engine.Parse("{}"),"Guard")) throw new Exception("Missing values must be false");
            if(!File.Exists(Engine.Script)) throw new Exception("Backend script is missing");
            var live=Engine.Status(CancellationToken.None);
            File.WriteAllText(Path.Combine(Engine.Root,"data","client-status.json"),new JavaScriptSerializer().Serialize(live));
            File.WriteAllText(Path.Combine(Engine.Root,"data","self-test.txt"),"PASS: backend path; status contract; missing-value handling; actual UI-to-PowerShell status call ("+Engine.Text(live,"Mode")+"). "+DateTime.Now.ToString("s"));
        }
    }
    static class Engine {
        internal static readonly string Root=AppDomain.CurrentDomain.BaseDirectory;
        internal static readonly string Script=Path.Combine(Root,"scripts","Controller.ps1");
        internal static readonly string Data=Path.Combine(Root,"data");
        internal const int StatusTimeout=25000, OperationTimeout=180000, SettingsTimeout=45000;
        internal static readonly string PowerShell=Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows),"System32","WindowsPowerShell","v1.0","powershell.exe");
        internal static Dictionary<string,object> Parse(string json) { return new JavaScriptSerializer().Deserialize<Dictionary<string,object>>(json.Trim('\uFEFF',' ','\r','\n')); }
        internal static string Text(Dictionary<string,object> d,string k) { return d!=null && d.ContainsKey(k) && d[k]!=null ? Convert.ToString(d[k]) : ""; }
        internal static bool Flag(Dictionary<string,object> d,string k) { return d!=null && d.ContainsKey(k) && d[k] is bool && (bool)d[k]; }
        internal static string Quote(string value) { if(value.IndexOf('"')>=0) throw new ArgumentException("Invalid path"); return "\""+value+"\""; }
        internal static Dictionary<string,object> Status(CancellationToken cancel) {
            using(var p=new Process()) {
                p.StartInfo=new ProcessStartInfo(PowerShell,"-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "+Quote(Script)+" -Action Status") {
                    UseShellExecute=false,CreateNoWindow=true,RedirectStandardOutput=true,RedirectStandardError=true,
                    StandardOutputEncoding=Encoding.UTF8
                };
                var elapsed=Stopwatch.StartNew();
                cancel.ThrowIfCancellationRequested();
                p.Start();
                var output=p.StandardOutput.ReadToEndAsync();
                var error=p.StandardError.ReadToEndAsync();
                while(!p.WaitForExit(100)) {
                    if(!cancel.IsCancellationRequested && elapsed.ElapsedMilliseconds<StatusTimeout)continue;
                    try {p.Kill();} catch(InvalidOperationException){} catch(Win32Exception){}
                    cancel.ThrowIfCancellationRequested();
                    throw new TimeoutException("Проверка состояния превысила время ожидания.");
                }
                int remaining=Math.Max(0,StatusTimeout-(int)elapsed.ElapsedMilliseconds);
                if(!Task.WaitAll(new Task[] {output,error},remaining,cancel))throw new TimeoutException("Не получен ответ проверки.");
                if(string.IsNullOrWhiteSpace(output.Result)) throw new Exception("Не удалось прочитать состояние. "+error.Result);
                var status=Parse(output.Result);
                string mode=Text(status,"Mode");
                if(mode!="On"&&mode!="Off"&&mode!="Attention"&&mode!="Unknown")
                    throw new Exception("Сценарий вернул неполный ответ о состоянии защиты.");
                return status;
            }
        }
        internal static async Task<Dictionary<string,object>> Operate(string action,string id,string cancelId,int timeout) {
            var sid=WindowsIdentity.GetCurrent().User.Value;
            bool emergency=action=="EmergencyOff";
            string script=emergency?Path.Combine(Root,"scripts","Emergency-Off.ps1"):Script;
            string args="-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "+Quote(script);
            if(!emergency)args+=" -Action "+action;
            if(emergency&&!string.IsNullOrEmpty(cancelId))args+=" -CancelOperationId "+cancelId;
            args+=" -OperationId "+id+" -ExpectedSid "+sid+" -DeadlineUtcTicks "+DateTime.UtcNow.AddMilliseconds(timeout).Ticks;
            var start=new ProcessStartInfo(PowerShell,args);
            start.UseShellExecute=true;
            if(!new WindowsPrincipal(WindowsIdentity.GetCurrent()).IsInRole(WindowsBuiltInRole.Administrator))start.Verb="runas";
            start.WindowStyle=ProcessWindowStyle.Hidden;
            using(var p=await Task.Run(()=>Process.Start(start)).ConfigureAwait(false)) {
                if(p==null)throw new InvalidOperationException("Windows не запустила сценарий.");
                var exited=new TaskCompletionSource<bool>();
                p.Exited+=(sender,argsEx)=>exited.TrySetResult(true);
                p.EnableRaisingEvents=true;
                if(p.HasExited)exited.TrySetResult(true);
                await exited.Task.ConfigureAwait(false);
            }
            var path=Path.Combine(Data,id+".result.json");
            if(!File.Exists(path)) throw new Exception("Операция прервалась. Нажмите «Проверить», затем «Выключить» для восстановления.");
            var r=Parse(File.ReadAllText(path));
            if(Text(r,"OperationId")!=id || Text(r,"Action")!=action) throw new Exception("Результат относится к другой операции.");
            return r;
        }
        internal static Dictionary<string,object> ReadJournal(string path) {
            try {return Parse(File.ReadAllText(path));}
            catch(IOException){} catch(UnauthorizedAccessException){} catch(ArgumentException){} catch(InvalidOperationException){}
            return null;
        }
        internal sealed class RecoveryEvidence {
            internal string Phase="", PendingId="";
            internal bool RecordedActive,StaleProgress;
        }
        internal static RecoveryEvidence ReadRecovery() {
            var result=new RecoveryEvidence();
            var session=ReadJournal(Path.Combine(Data,"session.json"));
            var state=ReadJournal(Path.Combine(Data,"guard","state.json"));
            result.Phase=Text(session,"Phase");
            if(result.Phase.Length==0)result.Phase=Text(state,"Phase");
            result.RecordedActive=Flag(state,"Active");
            if(result.Phase=="Starting")result.PendingId=JournalId(Text(session,"Id"));
            if(result.Phase=="Stopping")result.PendingId=JournalId(Text(session,"ShutdownOperationId"));
            try {
                var directory=new DirectoryInfo(Data);
                var latestResult=directory.EnumerateFiles("*.result.json").OrderByDescending(file=>file.LastWriteTimeUtc).FirstOrDefault();
                var latestProgress=directory.EnumerateFiles("*.progress.json").OrderByDescending(file=>file.LastWriteTimeUtc).FirstOrDefault();
                if(latestProgress!=null&&(latestResult==null||latestProgress.LastWriteTimeUtc>latestResult.LastWriteTimeUtc)) {
                    string id=JournalId(latestProgress.Name.Substring(0,latestProgress.Name.Length-".progress.json".Length));
                    var progress=ReadJournal(latestProgress.FullName);
                    if(id.Length!=0 && Text(progress,"Action")!="TorrentConfig" && !File.Exists(Path.Combine(Data,id+".result.json"))) {
                        result.StaleProgress=true;
                        if(result.PendingId.Length==0)result.PendingId=id;
                    }
                }
            } catch(IOException){} catch(UnauthorizedAccessException){}
            return result;
        }
        static string JournalId(string value) {
            Guid id;
            return Guid.TryParseExact(value,"N",out id)?id.ToString("N"):"";
        }
    }
    sealed class SwitchForm : Form {
        readonly Color bg=Color.FromArgb(14,19,29), card=Color.FromArgb(23,31,44), muted=Color.FromArgb(146,161,181), mint=Color.FromArgb(112,237,192);
        readonly Color red=Color.FromArgb(255,110,118);
        Label title,headline,description,badge,detail,footer,phase,torrentStatus,networkStatus;
        Label[] values=new Label[3];
        Button on,off,refresh,folder,torrentConfig,cleanup,emergency,recover,restart;
        CheckBox allowLocalNetwork,allowTailscale;
        ProgressBar progress;
        NotifyIcon tray;
        Icon trayOn,trayOff,trayAttention;
        ToolTip reasonTooltip;
        sealed class NetworkSettings {
            public bool AllowLocalNetwork=true;
            public bool AllowTailscale=true;
        }
        NetworkSettings networkSettings;
        bool revertingNetworkSettings;
        readonly List<HistoryEntry> history=new List<HistoryEntry>();
        System.Windows.Forms.Timer timer;
        readonly OperationState operations=new OperationState();
        bool allowClose,closePrompt,closingOff,startupRecovery,emergencyTimedOut,cleanupPending;
        string emergencyId="",pendingEmergencyId="",recoveryTarget="";
        Task<bool> emergencyTask;
        CancellationTokenSource statusCancel;
        int viewRevision;
        long enableCooldownUntil;
        string mode { get {return operations.Mode;} }
        string lastStatus="";
        string enableFailureError="",enableFailureHint="",enableFailureDetails="",enableFailureRecovery="";
        Font regular=new Font("Segoe UI",10F), small=new Font("Segoe UI",9F);
        public SwitchForm() {
            Text="Happ Switch"; BackColor=bg; ForeColor=Color.White; Font=regular;
            ClientSize=new Size(620,Math.Min(804,Screen.PrimaryScreen.WorkingArea.Height-48)); FormBorderStyle=FormBorderStyle.FixedSingle;
            AutoScroll=true;
            MaximizeBox=false; StartPosition=FormStartPosition.CenterScreen;
            AutoScaleMode=AutoScaleMode.Dpi; Icon=SystemIcons.Shield;
            title=LabelAt("HAPP / SWITCH",28,24,330,26,new Font("Segoe UI Semibold",12F),mint);
            badge=LabelAt("ПРОВЕРКА",446,28,144,23,small,muted); badge.TextAlign=ContentAlignment.MiddleRight;
            headline=LabelAt("Проверяю состояние…",27,78,565,43,new Font("Segoe UI Semibold",24F),Color.White);
            description=LabelAt("VPN, защита DNS и системный kill switch\nпод одним переключателем.",29,130,560,55,regular,muted);
            string[] names={"Happ VPN","Защита DNS","Kill switch"};
            for(int i=0;i<3;i++) {
                var panel=new Panel { Left=28+i*190,Top=204,Width=178,Height=89,BackColor=card };
                var n=new Label { Text=names[i],Left=14,Top=13,Width=154,Height=23,Font=small,ForeColor=muted };
                values[i]=new Label { Text="…",Left=14,Top=43,Width=154,Height=27,Font=new Font("Segoe UI Semibold",12F),ForeColor=Color.White };
                panel.Controls.Add(n);panel.Controls.Add(values[i]);Controls.Add(panel);
            }
            on=ButtonAt("Включить",28,322,274,55,mint,Color.FromArgb(10,36,29));
            off=ButtonAt("Выключить",318,322,274,55,Color.FromArgb(48,61,80),Color.White);
            on.Click+=async (s,e)=>await Toggle("On"); off.Click+=async(s,e)=>await RequestOff();
            phase=LabelAt("",29,394,561,42,small,muted);
            progress=new ProgressBar { Left=29,Top=443,Width=562,Height=5,Style=ProgressBarStyle.Marquee,MarqueeAnimationSpeed=25,Visible=false };Controls.Add(progress);
            detail=LabelAt("",29,460,560,61,small,muted);
            torrentStatus=LabelAt("qBittorrent · проверяю…",29,522,560,58,small,muted);
            reasonTooltip=new ToolTip {AutoPopDelay=15000};
            LoadNetworkSettings();
            allowLocalNetwork=new CheckBox {Text="Разрешить локальную сеть (телевизор, Chromecast)",Left=29,Top=583,Width=555,Height=24,
                Font=small,ForeColor=Color.White,BackColor=bg,Checked=networkSettings.AllowLocalNetwork,AutoSize=false};
            allowTailscale=new CheckBox {Text="Разрешить Tailscale (пульт с телефона)",Left=29,Top=611,Width=555,Height=24,
                Font=small,ForeColor=Color.White,BackColor=bg,Checked=networkSettings.AllowTailscale,AutoSize=false};
            Controls.Add(allowLocalNetwork);Controls.Add(allowTailscale);
            reasonTooltip.SetToolTip(allowLocalNetwork,"Разрешает локальные подключения для телевизора и Chromecast.");
            reasonTooltip.SetToolTip(allowTailscale,"Прямой выход в интернет для Tailscale ограничен служебным транспортом: координацией, DERP и WireGuard. Подключения приложений через адаптер Tailscale ограничены IPv4-адресами tailnet.");
            networkStatus=LabelAt("Правила сети: проверяю…",29,638,560,20,new Font("Segoe UI",8F),muted);
            allowLocalNetwork.CheckedChanged+=(s,e)=>SaveNetworkSettings();
            allowTailscale.CheckedChanged+=(s,e)=>SaveNetworkSettings();
            refresh=ButtonAt("Проверить",28,672,134,33,card,Color.White);
            torrentConfig=ButtonAt("Настроить qBittorrent",171,672,150,33,card,Color.White);
            cleanup=ButtonAt("Очистить следы",330,672,140,33,card,Color.White);
            folder=ButtonAt("Журнал",481,672,111,33,card,Color.White);
            emergency=ButtonAt("Аварийно выключить",28,716,193,33,card,Color.White);
            recover=ButtonAt("Восстановить",232,716,160,33,card,Color.White);
            restart=ButtonAt("Включить заново",403,716,189,33,card,Color.White);
            foreach (var button in new[] {refresh,torrentConfig,cleanup,folder,emergency,recover,restart}) button.Font=small;
            torrentConfig.Click+=async(s,e)=>await Toggle("TorrentConfig");
            cleanup.Click+=async(s,e)=>await CleanPrivacy();
            refresh.Click+=async(s,e)=>await RefreshStatus(true);
            folder.Click+=(s,e)=>ShowHistory();
            emergency.Click+=async(s,e)=>await RequestEmergency();
            recover.Click+=async(s,e)=>await RequestEmergency();
            restart.Click+=async(s,e)=> {
                if(await RequestEmergency() && !IsDisposed) {
                    enableCooldownUntil=0;
                    await Toggle("On");
                }
            };
            footer=LabelAt("Права администратора подтверждаются при запуске программы.",29,765,560,22,new Font("Segoe UI",8F),muted);
            trayOn=CreateTrayIcon(mint);trayOff=CreateTrayIcon(muted);trayAttention=CreateTrayIcon(red);
            tray=new NotifyIcon {Icon=trayAttention,Text="Happ Switch · проверка",Visible=true};
            tray.DoubleClick+=(s,e)=>{Show();WindowState=FormWindowState.Normal;Activate();};
            timer=new System.Windows.Forms.Timer { Interval=1500 };
            int ticks=0;
            timer.Tick+=async(s,e)=> {
                if(operations.Busy || emergencyId.Length!=0) {ReadProgress();return;}
                Buttons();
                ticks++; if(ticks%8==0) await RefreshStatus();
            };
            Shown+=async(s,e)=>{timer.Start();await RefreshStatus();};
            FormClosing+=OnCloseRequested;
            Buttons();
        }
        async void OnCloseRequested(object sender,FormClosingEventArgs e) {
            if(allowClose || e.CloseReason!=CloseReason.UserClosing)return;
            bool operationInProgress=operations.Busy || operations.TimedOut || emergencyId.Length!=0 || emergencyTimedOut;
            if(operations.CloseDecision=="Exit" && !operationInProgress && !startupRecovery)return;
            e.Cancel=true;
            if(closePrompt || closingOff)return;
            closePrompt=true;
            DialogResult answer;
            try {
                string message=mode=="On"?"Защита включена. Выключить её перед выходом?"
                    :"Защита может быть активна. Выключить её перед выходом?";
                answer=MessageBox.Show(this,message,"Happ Switch",MessageBoxButtons.YesNoCancel,
                    MessageBoxIcon.Question,MessageBoxDefaultButton.Button3);
            } finally {closePrompt=false;}
            string decision=OperationState.ResolveClose(answer.ToString(),tray!=null && tray.Visible,operationInProgress);
            if(decision=="Minimize") {
                if(tray!=null && tray.Visible)Hide();
                else WindowState=FormWindowState.Minimized;
            } else if(decision=="Exit") {
                allowClose=true;
                BeginInvoke(new Action(Close));
            } else if(decision=="Disable") {
                closingOff=true;
                try {
                    await Task.Yield();
                    if(await RequestOff() && !IsDisposed) {
                        allowClose=true;
                        Close();
                    }
                } finally {closingOff=false;}
            }
        }
        [DllImport("user32.dll")]
        static extern bool DestroyIcon(IntPtr handle);
        static Icon CreateTrayIcon(Color color) {
            using(var image=new Bitmap(16,16))
            using(var canvas=Graphics.FromImage(image))
            using(var brush=new SolidBrush(color)) {
                canvas.SmoothingMode=System.Drawing.Drawing2D.SmoothingMode.AntiAlias;
                canvas.FillEllipse(brush,1,1,14,14);
                IntPtr handle=image.GetHicon();
                try {using(var borrowed=Icon.FromHandle(handle))return (Icon)borrowed.Clone();}
                finally {DestroyIcon(handle);}
            }
        }
        protected override void Dispose(bool disposing) {
            if(disposing) {
                if(statusCancel!=null)statusCancel.Cancel();
                if(timer!=null)timer.Dispose();
                if(tray!=null)tray.Dispose();
                if(trayOn!=null)trayOn.Dispose();
                if(trayOff!=null)trayOff.Dispose();
                if(trayAttention!=null)trayAttention.Dispose();
                if(reasonTooltip!=null)reasonTooltip.Dispose();
            }
            base.Dispose(disposing);
        }
        Label LabelAt(string text,int x,int y,int w,int h,Font f,Color color) {
            var l=new Label {Text=text,Left=x,Top=y,Width=w,Height=h,Font=f,ForeColor=color,BackColor=Color.Transparent};Controls.Add(l);return l;
        }
        Button ButtonAt(string text,int x,int y,int w,int h,Color color,Color fg) {
            var b=new Button {Text=text,Left=x,Top=y,Width=w,Height=h,Font=new Font("Segoe UI Semibold",12F),BackColor=color,ForeColor=fg,FlatStyle=FlatStyle.Flat,Cursor=Cursors.Hand,UseVisualStyleBackColor=false};
            b.FlatAppearance.BorderSize=0;Controls.Add(b);return b;
        }
        string NetworkSettingsPath { get { return Path.Combine(Engine.Root,"data","guard-settings.json"); } }
        void LoadNetworkSettings() {
            networkSettings=new NetworkSettings();
            try {
                if(!File.Exists(NetworkSettingsPath))return;
                var loaded=Engine.Parse(File.ReadAllText(NetworkSettingsPath));
                if(loaded==null)return;
                object value;
                if(loaded.TryGetValue("AllowLocalNetwork",out value)&&value is bool)networkSettings.AllowLocalNetwork=(bool)value;
                if(loaded.TryGetValue("AllowTailscale",out value)&&value is bool)networkSettings.AllowTailscale=(bool)value;
            } catch(IOException){} catch(ArgumentException){} catch(InvalidOperationException){} catch(UnauthorizedAccessException){}
        }
        void SaveNetworkSettings() {
            if(revertingNetworkSettings||allowLocalNetwork==null||allowTailscale==null)return;
            var next=new NetworkSettings {AllowLocalNetwork=allowLocalNetwork.Checked,AllowTailscale=allowTailscale.Checked};
            string temp=NetworkSettingsPath+"."+Guid.NewGuid().ToString("N")+".tmp";
            try {
                Directory.CreateDirectory(Path.GetDirectoryName(NetworkSettingsPath));
                var serialized=new Dictionary<string,object> {
                    {"AllowLocalNetwork",next.AllowLocalNetwork},{"AllowTailscale",next.AllowTailscale}
                };
                File.WriteAllText(temp,new JavaScriptSerializer().Serialize(serialized),new UTF8Encoding(false));
                if(File.Exists(NetworkSettingsPath))File.Replace(temp,NetworkSettingsPath,null);
                else File.Move(temp,NetworkSettingsPath);
                networkSettings=next;
                networkStatus.Text=mode=="On"
                    ? "Настройки сохранены. Новые правила применятся при следующем включении защиты."
                    : "Настройки сети сохранены.";
            } catch(Exception ex) {
                revertingNetworkSettings=true;
                allowLocalNetwork.Checked=networkSettings.AllowLocalNetwork;
                allowTailscale.Checked=networkSettings.AllowTailscale;
                revertingNetworkSettings=false;
                networkStatus.Text="Не удалось сохранить настройки сети: "+ex.Message;
            } finally {
                try {if(File.Exists(temp))File.Delete(temp);} catch(IOException){} catch(UnauthorizedAccessException){}
            }
        }
        void RenderNetworkStatus(Dictionary<string,object> status) {
            if(!Engine.Flag(status,"Guard")) {
                networkStatus.Text="Настройки сети применяются при включении защиты.";
                return;
            }
            object local,tailscale;
            if(!status.TryGetValue("RequestedLocalNetwork",out local)||!(local is bool)||
                !status.TryGetValue("RequestedTailscale",out tailscale)||!(tailscale is bool)) {
                networkStatus.Text="Сеанс включён до обновления. Повторите «Выключить» → «Включить».";
                return;
            }
            bool matches=(bool)local==networkSettings.AllowLocalNetwork&&(bool)tailscale==networkSettings.AllowTailscale;
            networkStatus.Text=matches
                ? "Локальная сеть: "+(Engine.Flag(status,"AllowLocalNetwork")?"разрешена":"закрыта")+
                  " · Tailscale: "+(Engine.Flag(status,"AllowTailscale")?"разрешён":"закрыт")
                : "Сохранённые настройки применятся при следующем включении защиты.";
        }
        void Buttons() {
            bool emergencyRunning=emergencyId.Length!=0;
            bool available=!operations.Busy&&!operations.Checking&&!emergencyRunning;
            bool timedOut=operations.TimedOut||emergencyTimedOut;
            int remaining=EnableCooldownRemaining();
            on.Enabled=available&&operations.CanEnable&&!startupRecovery&&!timedOut&&remaining==0;
            on.Text=remaining>0?"Повтор через "+remaining+" с":"Включить";
            off.Enabled=operations.CanDisable||startupRecovery||emergencyRunning||timedOut;
            emergency.Visible=operations.CanEmergency||startupRecovery||emergencyRunning||timedOut;
            emergency.Enabled=true;
            refresh.Text=timedOut||startupRecovery?"Обновить статус":"Проверить";
            refresh.Enabled=available;
            recover.Visible=restart.Visible=startupRecovery;
            restart.Enabled=available;
            torrentConfig.Enabled=available&&!timedOut&&!startupRecovery;
            cleanup.Enabled=available&&!cleanupPending;
        }
        int EnableCooldownRemaining() {
            long remaining=enableCooldownUntil-Stopwatch.GetTimestamp();
            return remaining<=0?0:(int)Math.Ceiling((double)remaining/Stopwatch.Frequency);
        }
        void StartEnableCooldown() {
            enableCooldownUntil=Stopwatch.GetTimestamp()+Stopwatch.Frequency*5;
        }
        void ClearEnableFailure() {
            enableFailureError=enableFailureHint=enableFailureDetails=enableFailureRecovery="";
        }
        void SetEnableFailure(string error,string hint,string details,string recovery) {
            StartEnableCooldown();
            enableFailureError=string.IsNullOrWhiteSpace(error)?"Не удалось включить защиту.":error.Trim();
            enableFailureHint=string.IsNullOrWhiteSpace(hint)?"Проверьте состояние защиты и повторите попытку.":hint.Trim();
            enableFailureDetails=details??"";
            enableFailureRecovery=string.IsNullOrWhiteSpace(recovery)?"":recovery.Trim();
            ApplyEnableFailure();
        }
        void ApplyEnableFailure() {
            if(enableFailureError.Length==0)return;
            phase.Text=enableFailureError;
            detail.Text=enableFailureRecovery.Length==0?enableFailureHint:enableFailureHint+"\n"+enableFailureRecovery;
            reasonTooltip.SetToolTip(detail,enableFailureDetails);
        }
        async Task RefreshStatus(bool manual=false,bool afterOperation=false) {
            if(IsDisposed || emergencyId.Length!=0 || !operations.BeginCheck())return;
            int revision=viewRevision;
            var cancel=new CancellationTokenSource();
            statusCancel=cancel;
            try {
                Buttons();
                Dictionary<string,object> status;
                Engine.RecoveryEvidence evidence=null;
                var check=Task.Run(()=>Tuple.Create(Engine.Status(cancel.Token),Engine.ReadRecovery()));
                try {
                    if(!await OperationState.WaitWithin(check,Engine.StatusTimeout)) {
                        cancel.Cancel();
                        ObserveTask(check);
                        throw new TimeoutException("Проверка состояния превысила 25 секунд.");
                    }
                    var reading=await check;
                    status=reading.Item1;
                    evidence=reading.Item2;
                }
                catch(Exception ex) {
                    status=new Dictionary<string,object> {{"Mode","Unknown"},{"Reason","Не удалось подтвердить состояние защиты."},
                        {"ReasonDetails",new[] {ex.Message}}};
                }
                if(IsDisposed||revision!=viewRevision)return;
                string liveMode=Engine.Text(status,"Mode");
                if(evidence!=null) {
                    startupRecovery=OperationState.NeedsStartupRecovery(evidence.Phase,evidence.RecordedActive,liveMode,
                        Engine.Flag(status,"RecoveryNeeded"),evidence.StaleProgress);
                    recoveryTarget=evidence.PendingId;
                }
                if(pendingEmergencyId.Length==0&&(liveMode=="On"||liveMode=="Off"))emergencyTimedOut=false;
                Render(status);
                var time=LocalTime(Engine.Text(status,"Time"),DateTimeOffset.Now);
                string reason=Engine.Text(status,"Reason")+" "+ReasonDetails(status);
                string statusKey=mode+" "+reason;
                if(manual||(!afterOperation&&lastStatus!=statusKey))
                    Record("",time,(manual?"Проверить":"Статус")+" · "+StatusText(mode)+" · "+reason);
                lastStatus=statusKey;
                if(!operations.TimedOut&&!emergencyTimedOut&&enableFailureError.Length==0&&(!afterOperation||mode=="Attention"||mode=="Unknown"))
                    phase.Text=evidence==null?Engine.Text(status,"Reason"):"Проверено "+time.ToString("HH:mm:ss");
                ApplyOperationNotice();
            } finally {
                statusCancel=null;
                cancel.Dispose();
                operations.EndCheck();
                if(!IsDisposed)Buttons();
            }
        }
        void Render(Dictionary<string,object> s) {
            operations.Observe(Engine.Text(s,"Mode"),Engine.Flag(s,"RecoveryNeeded"));
            RenderNetworkStatus(s);
            string[] keys={"Tunnel","Dns","Guard"};
            for(int i=0;i<3;i++){bool yes=Engine.Flag(s,keys[i]);values[i].Text=mode=="Unknown"?"Нет данных":yes?"Включён":"Выключен";values[i].ForeColor=yes?mint:muted;}
            tray.Icon=mode=="On"?trayOn:mode=="Off"?trayOff:trayAttention;
            tray.Text="Happ Switch · "+StatusText(mode);
            if(mode=="On") {
                headline.Text="Защита включена";badge.Text="ON / ЗАЩИТА";badge.ForeColor=mint;
                description.Text=Engine.Text(s,"DnsMode")=="Hijacked"
                    ? "Happ подключён. Брандмауэр блокирует прямой DNS\nи обычный доступ в интернет при обрыве VPN."
                    : "Happ подключён. При обрыве VPN kill switch\nблокирует обычный доступ в интернет.";
                detail.Text="Перед выключением защиты завершите работу qBittorrent.\nПосле перезагрузки защита сохраняется. Happ может быть отключён.";
            } else if(mode=="Off") {
                headline.Text="Всё выключено";badge.Text="OFF / ОБЫЧНАЯ СЕТЬ";badge.ForeColor=muted;
                description.Text="Happ остановлен. Исходные настройки возвращены.\nИспользуется обычное подключение к интернету.";
                detail.Text="Выберите Швейцарию в Happ. Нажмите «Включить»,\nдождитесь подтверждения защиты и откройте qBittorrent.";
            } else {
                headline.Text=mode=="Unknown"?"Статус не подтверждён":"Нужна проверка";
                badge.Text=mode=="Unknown"?"НЕТ ДАННЫХ":"ВНИМАНИЕ";badge.ForeColor=red;
                description.Text=Engine.Flag(s,"Guard")
                    ? "Исходящая блокировка подтверждена брандмауэром.\nПроверьте состояние Happ или DNS."
                    : "Защита от утечек не подтверждена.\nПроверьте причину перед запуском qBittorrent.";
                var time=LocalTime(Engine.Text(s,"Time"),DateTimeOffset.Now);
                detail.Text=time.ToString("dd.MM HH:mm:ss")+" · "+Engine.Text(s,"Reason");
            }
            reasonTooltip.SetToolTip(detail,ReasonDetails(s));
            reasonTooltip.SetToolTip(networkStatus,ReasonDetails(s));
            object qbit;
            RenderTorrent(s.TryGetValue("Torrent",out qbit)?qbit as Dictionary<string,object>:null);
            ApplyEnableFailure();
        }
        void ApplyOperationNotice() {
            if(operations.TimedOut||emergencyTimedOut) {
                headline.Text="Операция зависла";
                badge.Text="ТАЙМАУТ";badge.ForeColor=red;
                phase.Text="Не получен результат в отведённое время.";
                detail.Text="Нажмите «Обновить статус» или «Аварийно выключить».";
            } else if(startupRecovery) {
                headline.Text="Требуется восстановление";
                badge.Text="ВОССТАНОВЛЕНИЕ";badge.ForeColor=red;
                phase.Text="Незавершённая операция или расхождение с журналом защиты.";
                detail.Text="«Восстановить» вернёт исходные настройки. «Включить заново» сначала выполнит восстановление.\n"+detail.Text;
            }
        }
        void RenderTorrent(Dictionary<string,object> status) {
            bool installed=Engine.Flag(status,"Installed"), bound=Engine.Flag(status,"Bound");
            bool tunnelOnly=Engine.Flag(status,"TunnelOnly");
            torrentStatus.ForeColor=bound&&tunnelOnly&&installed?mint:muted;
            if(status==null) {torrentStatus.Text="qBittorrent · проверка недоступна";return;}
            string client=!installed ? "клиент не установлен" : Engine.Flag(status,"CustomProfile")
                ? "обнаружен другой профиль" : bound ? "профиль привязан к happ-tun" : "привязка к активному happ-tun не подтверждена";
            string firewall=tunnelOnly ? "Брандмауэр разрешает исходящий трафик клиента только через happ-tun." :
                "Брандмауэр · ограничение выхода через happ-tun не подтверждено.";
            torrentStatus.Text="qBittorrent · "+client+"\n"+firewall;
        }
        static string StatusText(string value) {
            switch(value) {
                case "On":return "защита включена";
                case "Off":return "защита выключена";
                case "Attention":return "нужна проверка";
                default:return "статус не подтверждён";
            }
        }
        static string ActionText(string value) {
            switch(value) {
                case "On":return "Включить";
                case "Off":return "Выключить";
                case "EmergencyOff":return "Аварийно выключить";
                case "TorrentConfig":return "Настроить qBittorrent";
                default:return value;
            }
        }
        static DateTimeOffset LocalTime(string value,DateTimeOffset fallback) {
            DateTimeOffset time;
            return (DateTimeOffset.TryParse(value,out time)?time:fallback).ToLocalTime();
        }
        static string ReasonDetails(Dictionary<string,object> status) {
            object details;
            var values=status!=null&&status.TryGetValue("ReasonDetails",out details)?details as IEnumerable<object>:null;
            return values==null?"":string.Join("; ",values);
        }
        static string ResultReasonDetails(Dictionary<string,object> result,Dictionary<string,object> status) {
            string resultDetails=ReasonDetails(result),statusDetails=ReasonDetails(status);
            if(resultDetails.Length==0)return statusDetails;
            if(statusDetails.Length==0||string.Equals(resultDetails,statusDetails,StringComparison.Ordinal))return resultDetails;
            return resultDetails+" | "+statusDetails;
        }
        sealed class HistoryEntry {
            internal readonly string Id,Message;
            internal readonly DateTimeOffset Time;
            internal HistoryEntry(string id,DateTimeOffset time,string message) {Id=id;Time=time;Message=message;}
        }
        static HistoryEntry ResultEntry(Dictionary<string,object> result,DateTimeOffset fallback) {
            string action=Engine.Text(result,"Action");
            object value;
            var status=result.TryGetValue("Status",out value)?value as Dictionary<string,object>:null;
            bool success=Engine.Flag(result,"Success");
            string reason=success?Engine.Text(status,"Reason"):Engine.Text(result,"Error");
            if(reason.Length==0)reason=success?StatusText(Engine.Text(status,"Mode")):"Операция не завершилась.";
            string hint=Engine.Text(result,"Hint"),recovery=Engine.Text(result,"RecoveryMessage");
            if(hint.Length>0)reason+=" · "+hint;
            if(recovery.Length>0)reason+=" · "+recovery;
            string details=ResultReasonDetails(result,status);
            if(details.Length>0)reason+=" · "+details;
            var warning=Engine.Text(result,"TorrentWarning");
            if(warning.Length>0)reason+=" "+warning;
            return new HistoryEntry(Engine.Text(result,"OperationId"),LocalTime(Engine.Text(result,"FinishedAt"),fallback),
                ActionText(action)+" · "+(success?"готово":"ошибка")+" · "+reason);
        }
        void Record(string id,DateTimeOffset time,string message) {
            history.Add(new HistoryEntry(id,time,message.Trim()));
            if(history.Count>10)history.RemoveAt(0);
        }
        List<HistoryEntry> ReadHistory(string directory) {
            var entries=new List<HistoryEntry>(history);
            try {
                foreach(var file in new DirectoryInfo(directory).EnumerateFiles("*.result.json").OrderByDescending(f=>f.LastWriteTimeUtc).Take(10)) {
                    try {
                        var entry=ResultEntry(Engine.Parse(File.ReadAllText(file.FullName)),file.LastWriteTimeUtc);
                        if(!entries.Any(existing=>existing.Id==entry.Id))entries.Add(entry);
                    } catch(IOException){}catch(ArgumentException){}catch(InvalidOperationException){}catch(UnauthorizedAccessException){}
                }
            } catch(IOException){}catch(UnauthorizedAccessException){}
            return entries.OrderByDescending(entry=>entry.Time).Take(10).ToList();
        }
        void ShowHistory() {
            string directory=Path.Combine(Engine.Root,"data");
            using(var dialog=new Form {Text="Happ Switch · последние операции",StartPosition=FormStartPosition.CenterParent,
                ClientSize=new Size(570,380),MinimumSize=new Size(400,260),AutoScaleMode=AutoScaleMode.Dpi,Font=small,
                BackColor=bg,ForeColor=Color.White,ShowInTaskbar=false,MinimizeBox=false}) {
                var text=new TextBox {Left=16,Top=16,Width=538,Height=305,Multiline=true,ReadOnly=true,
                    ScrollBars=ScrollBars.Vertical,BackColor=card,ForeColor=Color.White,BorderStyle=BorderStyle.FixedSingle,
                    Anchor=AnchorStyles.Top|AnchorStyles.Bottom|AnchorStyles.Left|AnchorStyles.Right};
                var entries=ReadHistory(directory);
                text.Text=entries.Count==0?"Журнал пока пуст.":string.Join("\r\n\r\n",entries.Select(entry=>entry.Time.ToString("dd.MM HH:mm:ss")+" · "+entry.Message));
                text.SelectionStart=0;text.SelectionLength=0;
                var open=new Button {Text="Открыть папку журнала",Left=16,Top=335,Width=190,Height=30,
                    Anchor=AnchorStyles.Bottom|AnchorStyles.Left,Enabled=Directory.Exists(directory)};
                open.Click+=(s,e)=>Process.Start(new ProcessStartInfo("explorer.exe",Engine.Quote(directory)) {UseShellExecute=true});
                var close=new Button {Text="Закрыть",Left=450,Top=335,Width=104,Height=30,
                    Anchor=AnchorStyles.Bottom|AnchorStyles.Right,DialogResult=DialogResult.Cancel};
                dialog.Controls.AddRange(new Control[] {text,open,close});dialog.CancelButton=close;
                dialog.ShowDialog(this);
            }
        }
        void ReadProgress() {
            string id=emergencyId.Length!=0?emergencyId:operations.OperationId;
            if(id.Length==0)return;
            string message=Engine.Text(Engine.ReadJournal(Path.Combine(Engine.Data,id+".progress.json")),"Message");
            if(message.Length!=0)phase.Text=message;
        }
        Task<bool> Toggle(string action) {
            if(action=="On"&&(!operations.CanEnable||startupRecovery||emergencyTimedOut||EnableCooldownRemaining()>0))
                return Task.FromResult(false);
            return RunOperation(action,"");
        }
        Task<bool> RequestOff() {
            if(operations.Busy||operations.Checking||operations.TimedOut||startupRecovery||emergencyTimedOut||emergencyId.Length!=0)
                return RequestEmergency();
            return Toggle("Off");
        }
        Task<bool> RequestEmergency() {
            if(emergencyTask!=null&&!emergencyTask.IsCompleted)return emergencyTask;
            string target=operations.Action=="Cleanup"?"":operations.OperationId;
            if(target.Length==0)target=operations.PendingOperationId;
            if(target.Length==0)target=pendingEmergencyId;
            if(target.Length==0)target=recoveryTarget;
            emergencyTask=RunOperation("EmergencyOff",target);
            return emergencyTask;
        }
        string cancelledOperationId="";
        async Task<bool> RunOperation(string action,string target) {
            if(IsDisposed)return false;
            bool isEmergency=action=="EmergencyOff";
            bool isOff=action=="Off"||isEmergency;
            string id=Guid.NewGuid().ToString("N");
            if(isEmergency)emergencyId=id;
            else if(emergencyId.Length!=0 || !operations.BeginOperation(id,action))return false;
            int revision=++viewRevision;
            ClearEnableFailure();
            bool timedOut=false,success=false,confirmedOff=false;
            Task<Dictionary<string,object>> worker=null;
            try {
                if(statusCancel!=null)statusCancel.Cancel();
                Buttons();
                progress.Visible=true;
                phase.Text="Ожидаю разрешение Windows…";
                headline.Text=action=="On"?"Включаю защиту…":isOff?"Выключаю защиту…":"Настраиваю qBittorrent…";
                badge.Text="ПЕРЕКЛЮЧЕНИЕ";badge.ForeColor=muted;
                foreach(var value in values){value.Text="…";value.ForeColor=muted;}
                int timeout=action=="TorrentConfig"?Engine.SettingsTimeout:Engine.OperationTimeout;
                worker=Engine.Operate(action,id,target,timeout);
                if(!await OperationState.WaitWithin(worker,timeout)){
                    timedOut=true;
                    Record(id,DateTimeOffset.Now,ActionText(action)+" · Операция зависла. Время ожидания истекло.");
                    return false;
                }
                var result=await worker;
                if(IsDisposed)return false;
                var entry=ResultEntry(result,DateTimeOffset.Now);
                Record(entry.Id,entry.Time,entry.Message);
                if(revision!=viewRevision)return false;
                object statusValue;
                var status=result.TryGetValue("Status",out statusValue)?statusValue as Dictionary<string,object>:null;
                success=Engine.Flag(result,"Success");
                confirmedOff=isOff&&success&&Engine.Text(status,"Mode")=="Off";
                if(confirmedOff) {
                    if(isEmergency)cancelledOperationId=target;
                    operations.CompletePending(target);
                    if(target==pendingEmergencyId)pendingEmergencyId="";
                    emergencyTimedOut=false;
                    startupRecovery=false;
                    recoveryTarget="";
                }
                if(status!=null)Render(status);
                else if(!success)operations.Invalidate();
                if(!success) {
                    if(action=="On") {
                        SetEnableFailure(Engine.Text(result,"Error"),Engine.Text(result,"Hint"),ResultReasonDetails(result,status),Engine.Text(result,"RecoveryMessage"));
                    } else {
                        phase.Text=Engine.Text(result,"Error");
                        reasonTooltip.SetToolTip(phase,ResultReasonDetails(result,status));
                    }
                } else if(action=="TorrentConfig") {
                    object setup;
                    result.TryGetValue("TorrentSetup",out setup);
                    phase.Text=Engine.Flag(setup as Dictionary<string,object>,"AdapterReady")
                        ? "Настройки сохранены. Можно открыть qBittorrent при включённой защите."
                        : "Профиль сохранён. Happ Switch завершит привязку после подключения TUN.";
                } else {
                    phase.Text=action=="On"?"Готово. Подключение и тест обрыва пройдены.":"Готово. Happ и защита выключены.";
                    string warning=Engine.Text(result,"TorrentWarning");
                    if (warning.Length>0) {phase.Text="Защита включена. Требуется настройка qBittorrent.";reasonTooltip.SetToolTip(phase,warning);}
                }
                if(confirmedOff&&!Engine.Flag(result,"InternetWorking"))phase.Text="Happ выключен. Проверка доступа в интернет не прошла.";
            } catch(Exception ex) {
                if(IsDisposed)return false;
                var windowsError=ex as Win32Exception;
                bool uacDenied=windowsError!=null&&windowsError.NativeErrorCode==1223;
                string message=uacDenied?"Запрос Windows отменён.":"Операция завершилась без подтверждённого результата.";
                Record(id,DateTimeOffset.Now,ActionText(action)+" · "+message+" · "+ex.Message);
                if(revision==viewRevision) {
                    if(!uacDenied)operations.Invalidate();
                    if(action=="On")SetEnableFailure(message,"Обновите статус перед повторной попыткой.",ex.Message,"");
                    else {phase.Text=message;reasonTooltip.SetToolTip(phase,ex.Message);}
                }
            } finally {
                timedOut=timedOut && id!=cancelledOperationId;
                if(isEmergency) {
                    emergencyId="";
                    if(timedOut) {
                        pendingEmergencyId=id;
                        emergencyTimedOut=true;
                        operations.Invalidate();
                    }
                } else operations.EndOperation(timedOut);
                if(!IsDisposed) {
                    progress.Visible=operations.Busy||emergencyId.Length!=0;
                    if(timedOut)ApplyOperationNotice();
                    Buttons();
                }
                if(timedOut)WatchOperation(worker,id,isEmergency);
                else if(worker!=null&&!worker.IsCompleted)ObserveTask(worker);
            }
            if(!success && !IsDisposed && revision==viewRevision && !closingOff)await RefreshStatus(afterOperation:true);
            return isOff?confirmedOff:success;
        }
        async void WatchOperation(Task worker,string id,bool isEmergency) {
            try {await worker;} catch(Exception){}
            if(IsDisposed)return;
            if(isEmergency) {
                if(pendingEmergencyId==id)pendingEmergencyId="";
            } else operations.CompletePending(id);
            await RefreshStatus(afterOperation:true);
        }
        static async void ObserveTask(Task worker) {
            try {await worker.ConfigureAwait(false);} catch(Exception){}
        }
        static Task<T> InSta<T>(Func<T> operation) {
            var result=new TaskCompletionSource<T>();
            var worker=new Thread(() => {
                try {result.SetResult(operation());}
                catch(Exception ex) {result.SetException(ex);}
            }) {IsBackground=true};
            worker.SetApartmentState(ApartmentState.STA);
            worker.Start();
            return result.Task;
        }
        async Task CleanPrivacy() {
            if(cleanupPending||emergencyId.Length!=0||!operations.BeginOperation(Guid.NewGuid().ToString("N"),"Cleanup"))return;
            Task worker=null;
            bool timedOut=false;
            try {
                Buttons();
                phase.Text="Проверяю файлы для очистки…";
                var previewTask=InSta(TorrentCleanup.Preview);
                worker=previewTask;
                if(!await OperationState.WaitWithin(worker,Engine.SettingsTimeout)){timedOut=true;return;}
                var preview=await previewTask;
                if(IsDisposed)return;
                if(!preview.HasChanges) {MessageBox.Show(this,preview.Summary,"Очистка следов");return;}
                string prompt=preview.Summary+"\n\nУдалить эти записи? Завершённые раздачи исчезнут из списка. Загруженные медиа сохранятся.";
                if(MessageBox.Show(this,prompt,"Очистка следов",MessageBoxButtons.YesNo,MessageBoxIcon.Warning,MessageBoxDefaultButton.Button2)!=DialogResult.Yes)return;
                phase.Text="Удаляю выбранные метаданные…";
                var applyTask=InSta(preview.Apply);
                worker=applyTask;
                if(!await OperationState.WaitWithin(worker,Engine.SettingsTimeout)){timedOut=true;return;}
                var report=await applyTask;
                if(!IsDisposed)MessageBox.Show(this,report,"Очистка следов",MessageBoxButtons.OK,MessageBoxIcon.Information);
            } catch(Exception ex) {
                if(!IsDisposed)MessageBox.Show(this,ex.Message,"Очистка следов",MessageBoxButtons.OK,MessageBoxIcon.Warning);
            } finally {
                operations.EndOperation(false);
                if(timedOut) {
                    cleanupPending=true;
                    WatchCleanup(worker);
                }
                if(!IsDisposed) {
                    phase.Text=timedOut?"Очистка не ответила вовремя. Повтор станет доступен после завершения.":"";
                    Buttons();
                }
            }
        }
        async void WatchCleanup(Task worker) {
            try {await worker;} catch(Exception){}
            cleanupPending=false;
            if(!IsDisposed)Buttons();
        }
    }
}
