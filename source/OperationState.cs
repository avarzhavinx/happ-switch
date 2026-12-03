using System.Threading;
using System.Threading.Tasks;

namespace HappSwitch {
    public sealed class OperationState {
        public string Mode { get; private set; }
        public string OperationId { get; private set; }
        public string Action { get; private set; }
        public string PendingOperationId { get; private set; }
        public string PendingAction { get; private set; }
        public bool Checking { get; private set; }
        public bool TimedOut { get; private set; }
        public bool RecoveryNeeded { get; private set; }
        public bool Busy { get { return OperationId.Length != 0; } }
        public bool MayBeActive { get { return Mode=="On" || Mode=="Unknown" || RecoveryNeeded || Busy || TimedOut; } }
        public bool CanEnable { get { return !Busy && !Checking && !TimedOut && !RecoveryNeeded && Mode!="On" && Mode!="Unknown"; } }
        public bool CanDisable { get { return MayBeActive || (!Busy && !Checking); } }
        public bool CanEmergency { get { return MayBeActive; } }
        public string CloseDecision { get { return MayBeActive ? "Prompt" : "Exit"; } }

        public OperationState() {
            Mode="Unknown";
            OperationId=Action=PendingOperationId=PendingAction="";
        }

        public bool BeginOperation(string id,string action) {
            if(Busy || Checking || TimedOut || string.IsNullOrEmpty(id)) return false;
            OperationId=id;
            Action=action;
            return true;
        }

        public void EndOperation(bool timedOut) {
            if(timedOut) {
                PendingOperationId=OperationId;
                PendingAction=Action;
                TimedOut=true;
                Invalidate();
            }
            OperationId=Action="";
        }

        public bool BeginCheck() {
            if(Busy || Checking) return false;
            Checking=true;
            return true;
        }

        public void EndCheck() { Checking=false; }

        public void Invalidate() {
            Mode="Unknown";
            RecoveryNeeded=true;
        }

        public void Observe(string mode,bool recoveryNeeded) {
            Mode=mode;
            RecoveryNeeded=recoveryNeeded || mode=="Unknown";
            if(PendingOperationId.Length==0 && (mode=="On" || mode=="Off")) TimedOut=false;
        }

        public void CompletePending(string id) {
            if(PendingOperationId==id) { PendingOperationId=""; PendingAction=""; TimedOut=false; }
        }

        public bool IsPending(string id,string action) {
            return PendingOperationId==id && PendingAction==action;
        }

        public static bool MatchesOperationRecord(string expectedId,string expectedAction,string expectedSessionId,
            string recordId,string recordAction,string recordSessionId,bool hasSessionId,bool allowLegacySession) {
            if(string.IsNullOrEmpty(expectedId)||recordId!=expectedId||recordAction!=expectedAction)return false;
            if(string.IsNullOrEmpty(expectedSessionId))return string.IsNullOrEmpty(recordSessionId);
            if(!hasSessionId)return allowLegacySession;
            if(string.IsNullOrEmpty(recordSessionId))return false;
            return recordSessionId==expectedSessionId;
        }

        public static string ResolveClose(string choice,bool trayAvailable,bool operationInProgress) {
            if(choice=="Yes") return "Disable";
            if(choice=="No") return trayAvailable || operationInProgress ? "Minimize" : "Exit";
            return "Cancel";
        }

        public static bool NeedsStartupRecovery(string phase,bool recordedActive,string liveMode,bool liveRecoveryNeeded,bool staleProgress) {
            if(staleProgress || (!string.IsNullOrEmpty(phase) && phase!="On" && phase!="Off")) return true;
            if(liveMode=="On") return phase=="Off" || (!recordedActive && !string.IsNullOrEmpty(phase));
            if(liveMode=="Off") return recordedActive || phase=="On" || liveRecoveryNeeded;
            return recordedActive || phase=="On" || liveRecoveryNeeded;
        }

        public static async Task<bool> WaitWithin(Task operation,int milliseconds) {
            using(var cancelDelay=new CancellationTokenSource()) {
                Task delay=Task.Delay(milliseconds,cancelDelay.Token);
                bool finished=await Task.WhenAny(operation,delay).ConfigureAwait(false)==operation;
                if(finished) cancelDelay.Cancel();
                return finished;
            }
        }
    }
}
