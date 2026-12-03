using System;
using System.Collections.Generic;
using System.IO;
using System.Diagnostics;
using System.Linq;
using System.Runtime.InteropServices;
using System.Runtime.InteropServices.ComTypes;
using System.Text;

namespace HappSwitch {
    // Preview snapshots a narrow set of Windows Recent shortcuts and the
    // automatically generated Recent/Frequent destinations for Explorer.
    // Apply re-enumerates and compares the snapshot before making any change.
    internal sealed class TorrentRecent {
        const string ExplorerAppId = "Microsoft.Windows.Explorer";
        static readonly Guid ClsidApplicationDocumentLists = new Guid("86BEC222-30F2-47E0-9F25-60D11CD75C28");
        static readonly Guid ClsidApplicationDestinations = new Guid("86C14003-4D6B-4EF3-A7B4-0506663B2E68");
        static readonly Guid IidObjectArray = new Guid("92CA9DCD-5622-4BBA-A805-5E9F541BD8C9");
        static readonly Guid IidShellItem = new Guid("43826D1E-E718-42EE-BC55-A1E261C37BFE");
        static readonly Guid IidShellLinkW = new Guid("000214F9-0000-0000-C000-000000000046");
        const uint SlgpRawPath = 4;
        const uint SigdnFileSystemPath = 0x80058000;

        sealed class RecentEntry {
            internal string Link;
            internal string Target;
        }
        sealed class JumpEntry {
            internal string AppId;
            internal string Target;
            internal object Item;
        }

        readonly List<RecentEntry> recent;
        readonly List<JumpEntry> jump;
        internal int RecentCount { get { return recent.Count; } }
        internal int JumpCount { get { return jump.Count; } }
        internal int RecentApplied { get; private set; }
        internal int JumpApplied { get; private set; }
        internal string JumpStatus { get; private set; }

        TorrentRecent(List<RecentEntry> recentEntries, List<JumpEntry> jumpEntries, string status) {
            recent = recentEntries;
            jump = jumpEntries;
            JumpStatus = status;
        }

        internal static string DownloadsPath() {
            // FOLDERID_Downloads: {374DE290-123F-4565-9164-39C4925E467B}
            IntPtr value = IntPtr.Zero;
            Guid id = new Guid("374DE290-123F-4565-9164-39C4925E467B");
            try {
                int hr = SHGetKnownFolderPath(ref id, 0x4000, IntPtr.Zero, out value);
                Marshal.ThrowExceptionForHR(hr);
                return Marshal.PtrToStringUni(value);
            } finally {
                if (value != IntPtr.Zero) Marshal.FreeCoTaskMem(value);
            }
        }

        internal static TorrentRecent Preview() {
            List<RecentEntry> links = EnumerateRecent();
            string status;
            List<JumpEntry> destinations=EnumerateJumpTorrents(out status);
            ReleaseJumpItems(destinations);
            return new TorrentRecent(links, destinations, status);
        }

        internal void Apply() {
            // Do not partially apply a stale preview. A caller must preview
            // again and obtain confirmation if any candidate changed.
            List<RecentEntry> nowRecent = EnumerateRecent();
            if (!SameRecent(recent, nowRecent)) throw new InvalidOperationException("Recent links changed after preview; preview again before confirming.");

            string status;
            List<JumpEntry> nowJump=EnumerateJumpTorrents(out status);
            try {
                if (!SameJump(jump, nowJump))
                    throw new InvalidOperationException("Список переходов изменился. Откройте предпросмотр снова.");
                foreach (RecentEntry entry in recent) {
                    ValidateRecentRoot();
                    if (!IsSafeRecentLink(entry.Link) || !String.Equals(ResolveShortcut(entry.Link), entry.Target, StringComparison.OrdinalIgnoreCase))
                        throw new InvalidOperationException("Ярлык Recent изменился. Откройте предпросмотр снова.");
                    File.Delete(entry.Link);
                    RecentApplied++;
                }
                RemoveJumpDestinations(nowJump);
            } finally { ReleaseJumpItems(nowJump); }
        }

        static List<RecentEntry> EnumerateRecent() {
            string root = Environment.GetFolderPath(Environment.SpecialFolder.Recent);
            var result=new List<RecentEntry>();
            if(String.IsNullOrEmpty(root)||!Directory.Exists(root))return result;
            ValidateRecentRoot(root);
            ReadRecentShortcuts(root, result);
            result.Sort(delegate(RecentEntry a, RecentEntry b) { return StringComparer.OrdinalIgnoreCase.Compare(a.Link, b.Link); });
            return result;
        }

        static void ReadRecentShortcuts(string root, List<RecentEntry> output) {
            foreach (string child in Directory.EnumerateFiles(root,"*.lnk",SearchOption.TopDirectoryOnly)) {
                FileAttributes attributes = File.GetAttributes(child);
                if ((attributes & FileAttributes.ReparsePoint) != 0) continue;
                if (!String.Equals(Path.GetExtension(child), ".lnk", StringComparison.OrdinalIgnoreCase)) continue;
                if (!IsSafeRecentLink(child)) continue;
                string target;
                try { target = ResolveShortcut(child); }
                catch { continue; }
                if (IsTorrent(target)) output.Add(new RecentEntry { Link = Path.GetFullPath(child), Target = Path.GetFullPath(target) });
            }
        }

        static void ValidateRecentRoot() {
            ValidateRecentRoot(Environment.GetFolderPath(Environment.SpecialFolder.Recent));
        }

        static void ValidateRecentRoot(string root) {
            if (String.IsNullOrEmpty(root) || !Directory.Exists(root)) throw new InvalidOperationException("Windows Recent folder is unavailable.");
            for (string next=Path.GetFullPath(root); !String.IsNullOrEmpty(next); next=Path.GetDirectoryName(next))
                if ((File.GetAttributes(next) & FileAttributes.ReparsePoint) != 0)
                    throw new InvalidOperationException("Папка Recent находится в точке перенаправления.");
        }

        static bool IsSafeRecentLink(string link) {
            string rootPath = Path.GetFullPath(Environment.GetFolderPath(Environment.SpecialFolder.Recent)).TrimEnd(Path.DirectorySeparatorChar);
            string root = rootPath + Path.DirectorySeparatorChar;
            string full = Path.GetFullPath(link);
            if (!full.StartsWith(root, StringComparison.OrdinalIgnoreCase)) return false;
            if (!String.Equals(Path.GetExtension(full), ".lnk", StringComparison.OrdinalIgnoreCase)) return false;
            if ((File.GetAttributes(full) & (FileAttributes.Directory | FileAttributes.ReparsePoint)) != 0) return false;
            string current = Path.GetDirectoryName(full);
            while (!String.Equals(current, rootPath, StringComparison.OrdinalIgnoreCase)) {
                if (String.IsNullOrEmpty(current) || !IsWithin(rootPath, current)) return false;
                if ((File.GetAttributes(current) & FileAttributes.ReparsePoint) != 0) return false;
                current = Path.GetDirectoryName(current);
            }
            if ((File.GetAttributes(rootPath) & FileAttributes.ReparsePoint) != 0) return false;
            return true;
        }

        static bool IsWithin(string root, string path) {
            string prefix = Path.GetFullPath(root).TrimEnd(Path.DirectorySeparatorChar) + Path.DirectorySeparatorChar;
            return Path.GetFullPath(path).StartsWith(prefix, StringComparison.OrdinalIgnoreCase);
        }

        static bool IsTorrent(string path) {
            return !String.IsNullOrEmpty(path) && String.Equals(Path.GetExtension(path), ".torrent", StringComparison.OrdinalIgnoreCase);
        }

        static string ResolveShortcut(string path) {
            object instance = Activator.CreateInstance(Type.GetTypeFromCLSID(new Guid("00021401-0000-0000-C000-000000000046"), true));
            try {
                IPersistFile persist = (IPersistFile)instance;
                persist.Load(path, 0);
                IShellLinkW link = (IShellLinkW)instance;
                StringBuilder target = new StringBuilder(32768);
                Marshal.ThrowExceptionForHR(link.GetPath(target, target.Capacity, IntPtr.Zero, SlgpRawPath));
                string value = target.ToString();
                return String.IsNullOrWhiteSpace(value) ? null : Path.GetFullPath(Environment.ExpandEnvironmentVariables(value));
            } finally {
                if (Marshal.IsComObject(instance)) Marshal.ReleaseComObject(instance);
            }
        }

        static List<string> FindAppIds() {
            var ids=new List<string> { ExplorerAppId };
            var start=new ProcessStartInfo(Engine.PowerShell,
                "-NoProfile -NonInteractive -Command \"Get-StartApps | Where-Object Name -eq 'qBittorrent' | Select-Object -ExpandProperty AppID -Unique\"") {
                UseShellExecute=false,CreateNoWindow=true,RedirectStandardOutput=true
            };
            using (var process=Process.Start(start)) {
                var output=process.StandardOutput.ReadToEndAsync();
                if (!process.WaitForExit(3500)) {process.Kill();return ids;}
                if (process.ExitCode==0) ids.AddRange(output.GetAwaiter().GetResult().Split('\n')
                    .Select(id=>id.Trim()).Where(id=>id.Length>0 && id.Length<=256));
            }
            return ids.Distinct(StringComparer.OrdinalIgnoreCase).ToList();
        }

        static List<JumpEntry> EnumerateJumpTorrents(out string status) {
            var ids=new List<string> { ExplorerAppId };
            bool unavailable=false;
            try {ids=FindAppIds();} catch (Exception) {unavailable=true;}
            var unique=new Dictionary<string,JumpEntry>(StringComparer.OrdinalIgnoreCase);
            foreach (string appId in ids) {
                var entries=new List<JumpEntry>();
                IApplicationDocumentLists lists=null;
                try {
                    lists=(IApplicationDocumentLists)Activator.CreateInstance(Type.GetTypeFromCLSID(ClsidApplicationDocumentLists,true));
                    Marshal.ThrowExceptionForHR(lists.SetAppID(appId));
                    AddJumpItems(lists,appId,0,entries);
                    AddJumpItems(lists,appId,1,entries);
                } catch (COMException) {
                    unavailable=true;
                } finally {
                    if (lists!=null) Marshal.ReleaseComObject(lists);
                }
                foreach (JumpEntry entry in entries) {
                    string key=entry.AppId+"\0"+entry.Target;
                    if (!unique.ContainsKey(key)) unique.Add(key,entry);
                    else Marshal.ReleaseComObject(entry.Item);
                }
            }
            status=unavailable ? "Jump List preview unavailable" : "Available";
            return unique.OrderBy(entry=>entry.Key,StringComparer.OrdinalIgnoreCase).Select(entry=>entry.Value).ToList();
        }

        static void AddJumpItems(IApplicationDocumentLists lists, string appId, uint listType, List<JumpEntry> output) {
            IObjectArray array = null;
            try {
                Guid arrayIid = IidObjectArray;
                Marshal.ThrowExceptionForHR(lists.GetList(listType, 0, ref arrayIid, out array));
                uint count;
                Marshal.ThrowExceptionForHR(array.GetCount(out count));
                for (uint i = 0; i < count; i++) {
                    object item = GetJumpItem(array, i);
                    if (item == null) continue;
                    try {
                        string target = ResolveJumpItem(item);
                        if (IsTorrent(target)) output.Add(new JumpEntry { AppId = appId, Target = Path.GetFullPath(target), Item = item });
                        else if (Marshal.IsComObject(item)) Marshal.ReleaseComObject(item);
                    } catch {
                        if (Marshal.IsComObject(item)) Marshal.ReleaseComObject(item);
                    }
                }
            } finally {
                if (array != null && Marshal.IsComObject(array)) Marshal.ReleaseComObject(array);
            }
        }

        static object GetJumpItem(IObjectArray array, uint index) {
            object item;
            Guid iid = IidShellLinkW;
            int hr = array.GetAt(index, ref iid, out item);
            if (hr >= 0) return item;
            iid = IidShellItem;
            hr = array.GetAt(index, ref iid, out item);
            if (hr >= 0) return item;
            return null;
        }

        static string ResolveJumpItem(object item) {
            IShellLinkW link = item as IShellLinkW;
            if (link != null) {
                StringBuilder target = new StringBuilder(32768);
                Marshal.ThrowExceptionForHR(link.GetPath(target, target.Capacity, IntPtr.Zero, SlgpRawPath));
                string value = target.ToString();
                return String.IsNullOrWhiteSpace(value) ? null : Path.GetFullPath(Environment.ExpandEnvironmentVariables(value));
            }
            IShellItem shellItem = item as IShellItem;
            if (shellItem == null) return null;
            IntPtr valuePtr = IntPtr.Zero;
            try {
                Marshal.ThrowExceptionForHR(shellItem.GetDisplayName(SigdnFileSystemPath, out valuePtr));
                return valuePtr == IntPtr.Zero ? null : Path.GetFullPath(Marshal.PtrToStringUni(valuePtr));
            } finally {
                if (valuePtr != IntPtr.Zero) Marshal.FreeCoTaskMem(valuePtr);
            }
        }

        void RemoveJumpDestinations(List<JumpEntry> items) {
            foreach (var group in items.GroupBy(item=>item.AppId)) {
                var destinations=(IApplicationDestinations)Activator.CreateInstance(Type.GetTypeFromCLSID(ClsidApplicationDestinations,true));
                try {
                    Marshal.ThrowExceptionForHR(destinations.SetAppID(group.Key));
                    foreach (JumpEntry entry in group) {
                        if (!IsTorrent(entry.Target)) throw new InvalidOperationException("Недопустимый элемент списка переходов.");
                        Marshal.ThrowExceptionForHR(destinations.RemoveDestination(entry.Item));
                        JumpApplied++;
                    }
                } finally {Marshal.ReleaseComObject(destinations);}
            }
        }

        static bool SameRecent(List<RecentEntry> a, List<RecentEntry> b) {
            if (a.Count != b.Count) return false;
            for (int i = 0; i < a.Count; i++)
                if (!String.Equals(a[i].Link, b[i].Link, StringComparison.OrdinalIgnoreCase) || !String.Equals(a[i].Target, b[i].Target, StringComparison.OrdinalIgnoreCase)) return false;
            return true;
        }

        static bool SameJump(List<JumpEntry> a, List<JumpEntry> b) {
            if (a.Count != b.Count) return false;
            for (int i = 0; i < a.Count; i++)
                if (!String.Equals(a[i].AppId, b[i].AppId, StringComparison.OrdinalIgnoreCase) || !String.Equals(a[i].Target, b[i].Target, StringComparison.OrdinalIgnoreCase)) return false;
            return true;
        }

        static void ReleaseJumpItems(List<JumpEntry> entries) {
            foreach (JumpEntry entry in entries) if (entry.Item != null && Marshal.IsComObject(entry.Item)) Marshal.ReleaseComObject(entry.Item);
        }

        [DllImport("shell32.dll", CharSet = CharSet.Unicode, PreserveSig = true)]
        static extern int SHGetKnownFolderPath(ref Guid rfid, uint flags, IntPtr token, out IntPtr path);

        [ComImport, Guid("3C594F9F-9F30-47A1-979A-C9E83D3D0A06"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        interface IApplicationDocumentLists {
            [PreserveSig] int SetAppID([MarshalAs(UnmanagedType.LPWStr)] string appId);
            [PreserveSig] int GetList(uint listType, uint count, ref Guid iid, out IObjectArray array);
        }

        [ComImport, Guid("12337D35-94C6-48A0-BCE7-6A9C69D4D600"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        interface IApplicationDestinations {
            [PreserveSig] int SetAppID([MarshalAs(UnmanagedType.LPWStr)] string appId);
            [PreserveSig] int RemoveDestination([MarshalAs(UnmanagedType.IUnknown)] object destination);
            [PreserveSig] int RemoveAllDestinations();
        }

        [ComImport, Guid("92CA9DCD-5622-4BBA-A805-5E9F541BD8C9"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        interface IObjectArray {
            [PreserveSig] int GetCount(out uint count);
            [PreserveSig] int GetAt(uint index, ref Guid iid, [MarshalAs(UnmanagedType.Interface)] out object item);
        }

        [ComImport, Guid("43826D1E-E718-42EE-BC55-A1E261C37BFE"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        interface IShellItem {
            [PreserveSig] int BindToHandler(IntPtr bindContext, ref Guid handler, ref Guid iid, out IntPtr result);
            [PreserveSig] int GetParent(out IntPtr parent);
            [PreserveSig] int GetDisplayName(uint sigdnName, out IntPtr name);
            [PreserveSig] int GetAttributes(uint mask, out uint attributes);
            [PreserveSig] int Compare(IShellItem other, uint hint, out int order);
        }

        [ComImport, Guid("000214F9-0000-0000-C000-000000000046"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        interface IShellLinkW {
            [PreserveSig] int GetPath([Out, MarshalAs(UnmanagedType.LPWStr)] StringBuilder file, int maxPath, IntPtr findData, uint flags);
            [PreserveSig] int GetIDList(out IntPtr itemIdList);
            [PreserveSig] int SetIDList(IntPtr itemIdList);
            [PreserveSig] int GetDescription([Out, MarshalAs(UnmanagedType.LPWStr)] StringBuilder name, int maxName);
            [PreserveSig] int SetDescription([MarshalAs(UnmanagedType.LPWStr)] string name);
            [PreserveSig] int GetWorkingDirectory([Out, MarshalAs(UnmanagedType.LPWStr)] StringBuilder directory, int maxPath);
            [PreserveSig] int SetWorkingDirectory([MarshalAs(UnmanagedType.LPWStr)] string directory);
            [PreserveSig] int GetArguments([Out, MarshalAs(UnmanagedType.LPWStr)] StringBuilder arguments, int maxPath);
            [PreserveSig] int SetArguments([MarshalAs(UnmanagedType.LPWStr)] string arguments);
            [PreserveSig] int GetHotkey(out short hotkey);
            [PreserveSig] int SetHotkey(short hotkey);
            [PreserveSig] int GetShowCmd(out int showCommand);
            [PreserveSig] int SetShowCmd(int showCommand);
            [PreserveSig] int GetIconLocation([Out, MarshalAs(UnmanagedType.LPWStr)] StringBuilder iconPath, int maxPath, out int iconIndex);
            [PreserveSig] int SetIconLocation([MarshalAs(UnmanagedType.LPWStr)] string iconPath, int iconIndex);
            [PreserveSig] int SetRelativePath([MarshalAs(UnmanagedType.LPWStr)] string path, uint reserved);
            [PreserveSig] int Resolve(IntPtr window, uint flags);
            [PreserveSig] int SetPath([MarshalAs(UnmanagedType.LPWStr)] string path);
        }
    }
}
