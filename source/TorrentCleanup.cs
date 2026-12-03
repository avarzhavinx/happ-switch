using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;

namespace HappSwitch {
    sealed class TorrentCleanup {
        static readonly Regex BackupName = new Regex("^[a-fA-F0-9]{40}$");
        static readonly Regex HistoryKey = new Regex(@"^\s*(SavePathHistory|DownloadPathHistory)\s*=", RegexOptions.IgnoreCase);
        readonly string iniPath, dataPath, downloadsPath;
        readonly TorrentRecent recent;
        readonly List<Pair> completed = new List<Pair>();
        readonly List<Snapshot> downloads = new List<Snapshot>();
        Snapshot ini;
        string updatedIni;
        int historyCount;
        int uncertain;
        bool alternateStorage;

        sealed class Snapshot {
            internal string Path;
            internal string Digest;
        }
        sealed class Pair {
            internal Snapshot Resume;
            internal Snapshot Torrent;
        }

        TorrentCleanup(string settings, string data, string downloadFolder, TorrentRecent recentItems) {
            iniPath = settings;
            dataPath = data;
            downloadsPath = downloadFolder;
            recent = recentItems;
            FindCandidates();
        }

        static void AssertClosed() {
            foreach (string name in new[] { "qbittorrent", "qbittorrent-nox" }) {
                Process[] clients = Process.GetProcessesByName(name);
                bool running = clients.Length != 0;
                foreach (Process client in clients) client.Dispose();
                if (running) throw new InvalidOperationException("Закройте qBittorrent через «Файл → Выход».");
            }
        }

        internal static TorrentCleanup Preview() {
            AssertClosed();
            string config = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "qBittorrent");
            string data = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "qBittorrent");
            return new TorrentCleanup(Path.Combine(config, "qBittorrent.ini"), data, TorrentRecent.DownloadsPath(), TorrentRecent.Preview());
        }

        internal string Summary {
            get {
                var text = new StringBuilder();
                text.AppendFormat("Завершённые раздачи qBittorrent: {0}\nИстория путей qBittorrent: {1}\nМетаданные .torrent в папке «Загрузки»: {2}\nЯрлыки Windows Recent: {3}\nЭлементы списков переходов: {4}",
                    completed.Count, historyCount, downloads.Count, recent.RecentCount, recent.JumpCount);
                if (alternateStorage) text.Append("\nОбнаружено альтернативное или незавершённое хранилище qBittorrent. Метаданные пропущены.");
                if (uncertain > 0) text.AppendFormat("\nПропущено неполных или неподтверждённых записей: {0}", uncertain);
                if (recent.JumpStatus.StartsWith("Jump List preview unavailable", StringComparison.Ordinal))
                    text.Append("\nНекоторые списки переходов недоступны.");
                return text.ToString();
            }
        }

        internal bool HasChanges {
            get { return completed.Count + historyCount + downloads.Count + recent.RecentCount + recent.JumpCount != 0; }
        }

        internal string Apply() {
            using (var mutex=new Mutex(false,@"Global\HappSwitch.Operation")) {
                bool locked=false;
                try {
                    try {locked=mutex.WaitOne(0);}
                    catch (AbandonedMutexException) {locked=true;}
                    if (!locked) throw new InvalidOperationException("Дождитесь завершения операции Happ Switch.");
                    return ApplyConfirmed();
                } finally {if (locked) mutex.ReleaseMutex();}
            }
        }

        string ApplyConfirmed() {
            AssertClosed();
            var fresh = new TorrentCleanup(iniPath, dataPath, downloadsPath, recent);
            if (alternateStorage!=fresh.alternateStorage || !Fingerprints().SequenceEqual(fresh.Fingerprints(), StringComparer.Ordinal))
                throw new InvalidOperationException("Список файлов изменился. Откройте предпросмотр снова.");
            int pairs = 0, downloadedFiles = 0, history = 0;
            try {
                recent.Apply();
                foreach (Pair entry in completed) {
                    AssertClosed();
                    RequireSame(entry.Torrent);
                    RequireSame(entry.Resume);
                    RemovePair(entry);
                    pairs++;
                }
                foreach (Snapshot entry in downloads) {
                    AssertClosed();
                    RequireSame(entry);
                    File.Delete(entry.Path);
                    downloadedFiles++;
                }
                if (ini != null) {
                    AssertClosed();
                    RequireSame(ini);
                    string temporary = Path.Combine(Path.GetDirectoryName(ini.Path), ".happ-" + Guid.NewGuid().ToString("N") + ".tmp");
                    try {
                        File.WriteAllText(temporary, updatedIni, new UTF8Encoding(false));
                        File.Replace(temporary, ini.Path, null);
                        history = historyCount;
                    } finally { File.Delete(temporary); }
                }
            } catch (Exception ex) {
                throw new InvalidOperationException(string.Format("Очистка прервана. Удалено пар: {0}, файлов из «Загрузок»: {1}, записей истории: {2}, ярлыков Recent: {3}. {4}",
                    pairs, downloadedFiles, history, recent.RecentApplied, ex.Message), ex);
            }
            return string.Format("Удалено пар метаданных: {0}\nФайлов из «Загрузок»: {1}\nЗаписей истории путей: {2}\nЯрлыков Recent: {3}\nОбработано элементов списка переходов: {4}",
                pairs, downloadedFiles, history, recent.RecentApplied, recent.JumpApplied);
        }

        static void RemovePair(Pair pair) {
            string pending = pair.Resume.Path + "." + Guid.NewGuid().ToString("N") + ".tmp";
            File.Move(pair.Resume.Path, pending);
            try { File.Delete(pair.Torrent.Path); }
            catch {
                File.Move(pending, pair.Resume.Path);
                throw;
            }
            File.Delete(pending);
        }

        IEnumerable<string> Fingerprints() {
            var files = completed.SelectMany(pair => new[] { pair.Resume, pair.Torrent }).Concat(downloads);
            if (ini != null) files = files.Concat(new[] { ini });
            return files.Select(file => file.Path + "\0" + file.Digest).OrderBy(value => value, StringComparer.Ordinal);
        }

        void FindCandidates() {
            string resumeDir = Path.Combine(dataPath, "BT_backup");
            string pending = Path.Combine(Path.GetDirectoryName(iniPath), "qBittorrent_new.ini");
            alternateStorage = File.Exists(pending) || File.Exists(Path.Combine(dataPath, "torrents.db"));
            if (File.Exists(iniPath) && !alternateStorage) {
                byte[] bytes = ReadFile(iniPath);
                string contents = new UTF8Encoding(false, true).GetString(bytes);
                var revised = new List<string>();
                string section = "";
                foreach (string line in Regex.Split(contents, "\r?\n")) {
                    string trimmed = line.Trim().TrimStart('\uFEFF');
                    if (trimmed.StartsWith("[") && trimmed.EndsWith("]"))
                        section = trimmed.Substring(1, trimmed.Length - 2);
                    if (section.Equals("BitTorrent", StringComparison.OrdinalIgnoreCase) &&
                        Regex.IsMatch(trimmed, @"^Session\\ResumeDataStorageType\s*=", RegexOptions.IgnoreCase) &&
                        !Regex.IsMatch(trimmed, @"=\s*Legacy\s*$", RegexOptions.IgnoreCase))
                        alternateStorage = true;
                    if (section.Equals("AddNewTorrentDialog", StringComparison.OrdinalIgnoreCase) && HistoryKey.IsMatch(line)) historyCount++;
                    else revised.Add(line);
                }
                if (historyCount != 0) {
                    ini = Capture(iniPath, bytes);
                    updatedIni = string.Join(Environment.NewLine, revised);
                }
            }
            if (alternateStorage) { ini=null; historyCount=0; return; }

            var unfinished = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            bool unknownActive = false;
            foreach (string file in SafeFiles(resumeDir, ".fastresume")) {
                string id = Path.GetFileNameWithoutExtension(file);
                if (!BackupName.IsMatch(id)) { uncertain++; unknownActive = true; continue; }
                string metadata = Path.Combine(resumeDir, id + ".torrent");
                try {
                    byte[] resumeBytes = ReadFile(file), torrentBytes = ReadFile(metadata);
                    var resume = Bencode.Parse(resumeBytes);
                    var torrent = Bencode.Parse(torrentBytes);
                    string[] ids = TorrentIds(torrentBytes, torrent);
                    if (!ids.Contains(id, StringComparer.OrdinalIgnoreCase)) throw new FormatException();
                    if (ResumeMatches(resume, ids) && IsComplete(resume, torrent.Get("info"))) {
                        completed.Add(new Pair { Resume = Capture(file, resumeBytes), Torrent = Capture(metadata, torrentBytes) });
                    } else { uncertain++; unfinished.UnionWith(ids); }
                } catch (Exception ex) {
                    if (!(ex is IOException || ex is FormatException || ex is UnauthorizedAccessException)) throw;
                    uncertain++; unknownActive = true;
                }
            }
            // An unidentifiable active record can share its original .torrent with Downloads.
            if (unknownActive) return;
            foreach (string file in SafeFiles(downloadsPath, ".torrent")) {
                try {
                    byte[] bytes = ReadFile(file);
                    string[] ids = TorrentIds(bytes, Bencode.Parse(bytes));
                    if (ids.Any(id => unfinished.Contains(id))) { uncertain++; continue; }
                    downloads.Add(Capture(file, bytes));
                } catch (Exception ex) {
                    if (!(ex is IOException || ex is FormatException || ex is UnauthorizedAccessException)) throw;
                    uncertain++;
                }
            }
        }

        static string[] TorrentIds(byte[] bytes, Bencode torrent) {
            Bencode info = torrent.Get("info");
            if (info == null || info.Dictionary == null || info.Get("name") == null)
                throw new FormatException();
            var ids = new List<string>();
            Bencode pieces = info.Get("pieces");
            if (pieces != null && pieces.Bytes != null && pieces.Bytes.Length > 0 && pieces.Bytes.Length % 20 == 0) {
                using (SHA1 sha = SHA1.Create()) ids.Add(Hex(sha.ComputeHash(bytes, info.Start, info.Size)));
            }
            if (Bencode.Int(info.Get("meta version")) == 2 && info.Get("file tree") != null) {
                using (SHA256 sha = SHA256.Create()) ids.Add(Hex(sha.ComputeHash(bytes, info.Start, info.Size)).Substring(0, 40));
            }
            if (ids.Count == 0) throw new FormatException();
            return ids.ToArray();
        }

        static bool ResumeMatches(Bencode resume, string[] ids) {
            Bencode v1 = resume.Get("info-hash"), v2 = resume.Get("info-hash2");
            return (v1 != null && v1.Bytes != null && v1.Bytes.Length == 20 && ids.Contains(Hex(v1.Bytes))) ||
                (v2 != null && v2.Bytes != null && v2.Bytes.Length == 32 && ids.Contains(Hex(v2.Bytes).Substring(0, 40)));
        }

        static bool IsComplete(Bencode resume, Bencode info) {
            Bencode format = resume.Get("file-format"), bitmap = resume.Get("pieces"), unfinished = resume.Get("unfinished");
            if (format == null || format.Bytes == null || Encoding.ASCII.GetString(format.Bytes) != "libtorrent resume file" ||
                Bencode.Int(resume.Get("qBt-seedStatus")) != 1 || Bencode.Int(resume.Get("completed_time")) <= 0 ||
                bitmap == null || bitmap.Bytes == null || (unfinished != null && (unfinished.List == null || unfinished.List.Count != 0))) return false;
            Bencode hashes = info.Get("pieces");
            long count = hashes != null && hashes.Bytes != null ? hashes.Bytes.Length / 20
                : CountV2Pieces(info.Get("file tree"), Bencode.Int(info.Get("piece length")));
            if (count < 1 || count > int.MaxValue) return false;
            long version = Bencode.Int(resume.Get("file-version"));
            if (version == 1) return bitmap.Bytes.Length == count && bitmap.Bytes.All(value => (value & 1) != 0);
            if (version != 2 || bitmap.Bytes.Length != (count + 7) / 8) return false;
            for (int i = 0; i < count; i++) if ((bitmap.Bytes[i / 8] & (128 >> (i % 8))) == 0) return false;
            return true;
        }

        static long CountV2Pieces(Bencode tree, long pieceLength) {
            if (tree == null || tree.Dictionary == null || pieceLength < 16384) return -1;
            long result = 0;
            foreach (KeyValuePair<string, Bencode> item in tree.Dictionary) {
                long count;
                if (item.Key.Length == 0) {
                    long length = Bencode.Int(item.Value.Get("length"));
                    if (length < 0) return -1;
                    count = length / pieceLength + (length % pieceLength == 0 ? 0 : 1);
                } else count = CountV2Pieces(item.Value, pieceLength);
                if (count < 0 || count > int.MaxValue - result) return -1;
                result += count;
            }
            return result;
        }

        static IEnumerable<string> SafeFiles(string directory, string extension) {
            if (!Directory.Exists(directory)) yield break;
            if (!SafeAncestors(directory)) throw new IOException("Папка очистки находится в точке перенаправления.");
            foreach (string file in Directory.EnumerateFiles(directory, "*", SearchOption.TopDirectoryOnly))
                if (Path.GetExtension(file).Equals(extension, StringComparison.OrdinalIgnoreCase) &&
                    (File.GetAttributes(file) & FileAttributes.ReparsePoint) == 0) yield return file;
        }

        static bool SafeAncestors(string path) {
            for (string next = Path.GetFullPath(path); !string.IsNullOrEmpty(next); next = Path.GetDirectoryName(next))
                if ((File.GetAttributes(next) & FileAttributes.ReparsePoint) != 0) return false;
            return true;
        }

        static byte[] ReadFile(string path) {
            if (!SafeAncestors(path)) throw new IOException("Файл находится в точке перенаправления.");
            using (var stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read)) {
                if (stream.Length > 16 * 1024 * 1024) throw new FormatException();
                var bytes = new byte[stream.Length];
                int read = 0;
                while (read < bytes.Length) {
                    int size = stream.Read(bytes, read, bytes.Length - read);
                    if (size == 0) throw new EndOfStreamException();
                    read += size;
                }
                return bytes;
            }
        }

        static Snapshot Capture(string path, byte[] bytes) {
            using (SHA256 sha = SHA256.Create()) return new Snapshot { Path = path, Digest = Hex(sha.ComputeHash(bytes)) };
        }

        static string Hex(byte[] bytes) { return BitConverter.ToString(bytes).Replace("-", "").ToLowerInvariant(); }

        static void RequireSame(Snapshot original) {
            if (Capture(original.Path, ReadFile(original.Path)).Digest != original.Digest)
                throw new InvalidOperationException("Файл изменился после предпросмотра.");
        }

        sealed class Bencode {
            internal byte[] Bytes;
            internal long? Number;
            internal List<Bencode> List;
            internal Dictionary<string, Bencode> Dictionary;
            internal int Start, Size;
            static readonly Encoding ByteKeys = Encoding.GetEncoding(28591);

            internal Bencode Get(string key) {
                Bencode value;
                return Dictionary != null && Dictionary.TryGetValue(key, out value) ? value : null;
            }

            internal static long Int(Bencode value) { return value != null && value.Number.HasValue ? value.Number.Value : -1; }

            internal static Bencode Parse(byte[] bytes) {
                int position = 0, nodes = 0;
                Bencode item = Read(bytes, ref position, ref nodes, 0);
                if (item.Dictionary == null || position != bytes.Length) throw new FormatException();
                return item;
            }

            static Bencode Read(byte[] input, ref int position, ref int nodes, int depth) {
                if (depth > 48 || ++nodes > 200000 || position >= input.Length) throw new FormatException();
                var item = new Bencode { Start = position };
                byte code = input[position++];
                if (code == 'd') {
                    item.Dictionary = new Dictionary<string, Bencode>(StringComparer.Ordinal);
                    while (!AtEnd(input, position)) {
                        byte[] key = ReadString(input, ref position);
                        string name = ByteKeys.GetString(key);
                        if (item.Dictionary.ContainsKey(name)) throw new FormatException();
                        item.Dictionary.Add(name, Read(input, ref position, ref nodes, depth + 1));
                    }
                    position++;
                } else if (code == 'l') {
                    item.List = new List<Bencode>();
                    while (!AtEnd(input, position)) item.List.Add(Read(input, ref position, ref nodes, depth + 1));
                    position++;
                } else if (code == 'i') {
                    int end = Array.IndexOf(input, (byte)'e', position);
                    long number;
                    if (end < position || end - position > 20 || !long.TryParse(Encoding.ASCII.GetString(input, position, end - position),
                        NumberStyles.AllowLeadingSign, CultureInfo.InvariantCulture, out number)) throw new FormatException();
                    item.Number = number;
                    position = end + 1;
                } else {
                    position--;
                    item.Bytes = ReadString(input, ref position);
                }
                item.Size = position - item.Start;
                return item;
            }

            static bool AtEnd(byte[] input, int position) {
                if (position == input.Length) throw new FormatException();
                return input[position] == 'e';
            }

            static byte[] ReadString(byte[] input, ref int position) {
                int length = 0, count = 0;
                while (position < input.Length && input[position] >= '0' && input[position] <= '9') {
                    if (++count > 8) throw new FormatException();
                    length = length * 10 + input[position++] - '0';
                }
                if (count == 0 || position >= input.Length || input[position++] != ':' || length > input.Length - position)
                    throw new FormatException();
                byte[] value = new byte[length];
                Buffer.BlockCopy(input, position, value, 0, length);
                position += length;
                return value;
            }
        }
    }
}
