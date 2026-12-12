using System.IO.Compression;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text.Json.Nodes;

namespace NewExplorerCompanion;

/// One item on the This PC page: a drive, a place such as Downloads, a folder or a file.
/// An empty Path is "This PC" itself.
public sealed record PcEntry(string Name, string Path, bool IsDir, long Size, double Mtime, string Note,
    bool IsPlace = false, string Glyph = "")
{
    public string Kind => IsPlace ? "" : IsDir ? "Folder" : System.IO.Path.GetExtension(Name).TrimStart('.').ToLowerInvariant();
}

public enum PcSortKey { Name, Date, Size, Kind }

public enum PcConflict { Replace, KeepBoth, Skip }

/// The file system side of the This PC page, kept apart from the window so it can be read on its own.
public static class PcFs
{
    [DllImport("shlwapi.dll", CharSet = CharSet.Unicode)]
    static extern int StrCmpLogicalW(string a, string b);

    [DllImport("shell32.dll", CharSet = CharSet.Unicode)]
    static extern int SHGetKnownFolderPath([MarshalAs(UnmanagedType.LPStruct)] Guid rfid, uint flags, IntPtr token, out string path);

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct SHFILEOPSTRUCT
    {
        public IntPtr hwnd;
        public uint wFunc;
        public string pFrom;
        public string? pTo;
        public ushort fFlags;
        public int fAnyOperationsAborted;
        public IntPtr hNameMappings;
        public string? lpszProgressTitle;
    }

    [DllImport("shell32.dll", CharSet = CharSet.Unicode)]
    static extern int SHFileOperation(ref SHFILEOPSTRUCT op);

    static readonly Guid DownloadsId = new("374DE290-123F-4565-9164-39C4925E467B");

    public static double Unix(DateTime utc) => new DateTimeOffset(DateTime.SpecifyKind(utc, DateTimeKind.Utc)).ToUnixTimeMilliseconds() / 1000.0;

    public static string Downloads()
    {
        try { if (SHGetKnownFolderPath(DownloadsId, 0, IntPtr.Zero, out var p) == 0 && Directory.Exists(p)) return p; } catch { }
        return Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "Downloads");
    }

    /// "This PC": the drives that are ready, then the usual places.
    public static List<PcEntry> Roots()
    {
        var list = new List<PcEntry>();
        foreach (var d in DriveInfo.GetDrives())
        {
            try
            {
                if (!d.IsReady) continue;
                var label = d.DriveType switch
                {
                    DriveType.Removable => "USB Drive",
                    DriveType.Network => "Network Drive",
                    DriveType.CDRom => "DVD Drive",
                    _ => "Local Disk",
                };
                if (d.VolumeLabel.Length > 0) label = d.VolumeLabel;
                list.Add(new PcEntry($"{label} ({d.Name.TrimEnd('\\')})", d.RootDirectory.FullName, true, 0, 0,
                    $"{Fmt.Bytes(d.AvailableFreeSpace)} free of {Fmt.Bytes(d.TotalSize)}", true,
                    d.DriveType == DriveType.Removable ? "" : ""));
            }
            catch { }
        }
        string F(Environment.SpecialFolder f) => Environment.GetFolderPath(f);
        var places = new (string name, string path)[]
        {
            ("Desktop", F(Environment.SpecialFolder.DesktopDirectory)),
            ("Documents", F(Environment.SpecialFolder.MyDocuments)),
            ("Downloads", Downloads()),
            ("Pictures", F(Environment.SpecialFolder.MyPictures)),
            ("Music", F(Environment.SpecialFolder.MyMusic)),
            ("Videos", F(Environment.SpecialFolder.MyVideos)),
            (Environment.UserName, F(Environment.SpecialFolder.UserProfile)),
        };
        foreach (var (name, path) in places)
            if (path.Length > 0 && Directory.Exists(path)) list.Add(new PcEntry(name, path, true, 0, 0, path, true, Ui.Glyph.Folder));
        return list;
    }

    static EnumerationOptions Options(bool hidden, bool recurse = false) => new()
    {
        IgnoreInaccessible = true,
        RecurseSubdirectories = recurse,
        AttributesToSkip = hidden ? 0 : FileAttributes.Hidden | FileAttributes.System,
        ReturnSpecialDirectories = false,
    };

    static PcEntry From(FileSystemInfo i, string note = "")
    {
        bool dir = (i.Attributes & FileAttributes.Directory) != 0;
        long size = 0;
        if (!dir) try { size = ((FileInfo)i).Length; } catch { }
        double mtime = 0;
        try { mtime = Unix(i.LastWriteTimeUtc); } catch { }
        return new PcEntry(i.Name, i.FullName, dir, size, mtime, note);
    }

    public static List<PcEntry> List(string dir, bool hidden) =>
        new DirectoryInfo(dir).EnumerateFileSystemInfos("*", Options(hidden)).Select(i => From(i)).ToList();

    /// Every folder below, first `limit` names that contain the text.
    public static List<PcEntry> Search(string dir, string text, bool hidden, int limit, CancellationToken token)
    {
        var found = new List<PcEntry>();
        foreach (var i in new DirectoryInfo(dir).EnumerateFileSystemInfos("*", Options(hidden, recurse: true)))
        {
            token.ThrowIfCancellationRequested();
            if (!i.Name.Contains(text, StringComparison.CurrentCultureIgnoreCase)) continue;
            var parent = Path.GetDirectoryName(i.FullName) ?? "";
            found.Add(From(i, "in " + parent));
            if (found.Count >= limit) break;
        }
        return found;
    }

    /// Folders first, then the chosen order. Names sort like Explorer: "file 2" before "file 10".
    public static List<PcEntry> Sorted(IEnumerable<PcEntry> items, PcSortKey key, bool reversed)
    {
        Comparison<PcEntry> byName = (a, b) => StrCmpLogicalW(a.Name, b.Name);
        Comparison<PcEntry> cmp = key switch
        {
            PcSortKey.Date => (a, b) => a.Mtime.CompareTo(b.Mtime) is var c && c != 0 ? c : byName(a, b),
            PcSortKey.Size => (a, b) => a.Size.CompareTo(b.Size) is var c && c != 0 ? c : byName(a, b),
            PcSortKey.Kind => (a, b) => string.CompareOrdinal(a.Kind, b.Kind) is var c && c != 0 ? c : byName(a, b),
            _ => byName,
        };
        // Drives and places keep their own order at the top.
        var all = items.ToList();
        var list = all.Where(e => !e.IsPlace).ToList();
        list.Sort((a, b) =>
        {
            if (a.IsDir != b.IsDir) return a.IsDir ? -1 : 1;
            var r = cmp(a, b);
            return reversed ? -r : r;
        });
        return all.Where(e => e.IsPlace).Concat(list).ToList();
    }

    public static bool Exists(string p) => File.Exists(p) || Directory.Exists(p);

    public static bool IsDir(string p) => Directory.Exists(p);

    public static string Trim(string p) => p.Length > 3 ? p.TrimEnd('\\') : p;

    public static bool Same(string a, string b) =>
        string.Equals(Path.GetFullPath(Trim(a)), Path.GetFullPath(Trim(b)), StringComparison.OrdinalIgnoreCase);

    /// True when `child` is `parent` or somewhere inside it.
    public static bool IsInside(string child, string parent)
    {
        var c = Path.GetFullPath(Trim(child)) + "\\";
        var p = Path.GetFullPath(Trim(parent)) + "\\";
        return c.StartsWith(p, StringComparison.OrdinalIgnoreCase);
    }

    public static bool SameVolume(string a, string b) =>
        string.Equals(Path.GetPathRoot(Path.GetFullPath(a)), Path.GetPathRoot(Path.GetFullPath(b)), StringComparison.OrdinalIgnoreCase);

    /// "Report (2).pdf" when "Report.pdf" is taken.
    public static string UniqueName(string dir, string name)
    {
        if (!Exists(Path.Combine(dir, name))) return name;
        var isDir = Directory.Exists(Path.Combine(dir, name));
        var stem = isDir ? name : Path.GetFileNameWithoutExtension(name);
        var ext = isDir ? "" : Path.GetExtension(name);
        for (int n = 2; ; n++)
        {
            var candidate = $"{stem} ({n}){ext}";
            if (!Exists(Path.Combine(dir, candidate))) return candidate;
        }
    }

    public static string? BadName(string name)
    {
        if (name.IndexOfAny(Path.GetInvalidFileNameChars()) >= 0) return "A name can't contain \\ / : * ? \" < > |";
        if (name is "." or "..") return "That name isn't allowed.";
        if (name.EndsWith('.') || name.EndsWith(' ')) return "A name can't end with a dot or a space.";
        return null;
    }

    public static long SizeOf(string path, CancellationToken token)
    {
        if (File.Exists(path)) return new FileInfo(path).Length;
        long total = 0;
        foreach (var f in new DirectoryInfo(path).EnumerateFiles("*", Options(true, recurse: true)))
        {
            token.ThrowIfCancellationRequested();
            total += f.Length;
        }
        return total;
    }

    /// Size and how many files and folders a folder holds.
    public static (long bytes, int files, int folders) FolderTotals(string path, CancellationToken token)
    {
        long bytes = 0; int files = 0, folders = 0;
        foreach (var i in new DirectoryInfo(path).EnumerateFileSystemInfos("*", Options(true, recurse: true)))
        {
            token.ThrowIfCancellationRequested();
            if ((i.Attributes & FileAttributes.Directory) != 0) folders++;
            else { files++; bytes += ((FileInfo)i).Length; }
        }
        return (bytes, files, folders);
    }

    public static void MoveItem(string from, string to)
    {
        if (Directory.Exists(from)) Directory.Move(from, to);
        else File.Move(from, to);
    }

    /// Rename, including a change of upper and lower case only.
    public static void Rename(string from, string to)
    {
        if (string.Equals(from, to, StringComparison.OrdinalIgnoreCase) && from != to)
        {
            var temp = Path.Combine(Path.GetDirectoryName(from)!, ".NX-rename-" + Guid.NewGuid().ToString("N")[..8]);
            MoveItem(from, temp);
            MoveItem(temp, to);
            return;
        }
        MoveItem(from, to);
    }

    /// Deletes for good, also read-only files. Used only for NewExplorer's own leftovers and for a moved item's
    /// original after its copy is complete.
    public static void DeleteForever(string path)
    {
        if (File.Exists(path))
        {
            File.SetAttributes(path, FileAttributes.Normal);
            File.Delete(path);
            return;
        }
        if (!Directory.Exists(path)) return;
        foreach (var f in new DirectoryInfo(path).EnumerateFileSystemInfos("*", Options(true, recurse: true)))
            try { f.Attributes &= ~FileAttributes.ReadOnly; } catch { }
        Directory.Delete(path, true);
    }

    public static void TryDeleteForever(string path)
    {
        try { DeleteForever(path); } catch { }
    }

    /// Moves the items to the Recycle Bin in one step. A drive without a Recycle Bin (most USB drives) deletes them.
    /// Returns false when Windows reports that it stopped.
    public static bool Recycle(IReadOnlyList<string> paths)
    {
        const uint FO_DELETE = 3;
        const ushort FOF_SILENT = 0x4, FOF_NOCONFIRMATION = 0x10, FOF_ALLOWUNDO = 0x40, FOF_NOERRORUI = 0x400;
        var op = new SHFILEOPSTRUCT
        {
            wFunc = FO_DELETE,
            pFrom = string.Join("\0", paths.Select(Trim)) + "\0",
            fFlags = FOF_ALLOWUNDO | FOF_NOCONFIRMATION | FOF_SILENT | FOF_NOERRORUI,
        };
        int r = SHFileOperation(ref op);
        if (r != 0) throw new IOException($"Windows couldn't delete them (code {r}). An item may be open in another app.");
        return op.fAnyOperationsAborted == 0;
    }

    public static bool HasRecycleBin(string path)
    {
        try { return new DriveInfo(Path.GetPathRoot(Path.GetFullPath(path))!).DriveType == DriveType.Fixed; }
        catch { return true; }
    }

    /// Puts files and folders into one ZIP, keeping folder structure. Writes beside, then names it when complete.
    public static void Zip(IReadOnlyList<string> items, string zipPath, CancellationToken token)
    {
        var dir = Path.GetDirectoryName(zipPath)!;
        var temp = Path.Combine(dir, ".NX-" + Guid.NewGuid().ToString("N")[..8] + "-" + Path.GetFileName(zipPath));
        try
        {
            using (var zip = ZipFile.Open(temp, ZipArchiveMode.Create))
            {
                foreach (var item in items)
                {
                    token.ThrowIfCancellationRequested();
                    var name = Path.GetFileName(Trim(item));
                    if (File.Exists(item)) { zip.CreateEntryFromFile(item, name, CompressionLevel.Optimal); continue; }
                    zip.CreateEntry(name + "/");
                    foreach (var i in new DirectoryInfo(item).EnumerateFileSystemInfos("*", Options(true, recurse: true)))
                    {
                        token.ThrowIfCancellationRequested();
                        var rel = name + "/" + Path.GetRelativePath(item, i.FullName).Replace('\\', '/');
                        if ((i.Attributes & FileAttributes.Directory) != 0) zip.CreateEntry(rel + "/");
                        else zip.CreateEntryFromFile(i.FullName, rel, CompressionLevel.Optimal);
                    }
                }
            }
            File.Move(temp, zipPath);
        }
        catch
        {
            TryDeleteForever(temp);
            throw;
        }
    }

    /// Unpacks a ZIP into a new folder named after it. .NET refuses entries that would land outside that folder.
    public static string Unzip(string zipPath, CancellationToken token)
    {
        var dir = Path.GetDirectoryName(zipPath)!;
        var name = UniqueName(dir, Path.GetFileNameWithoutExtension(zipPath));
        var temp = Path.Combine(dir, ".NX-" + Guid.NewGuid().ToString("N")[..8] + "-" + name);
        try
        {
            Directory.CreateDirectory(temp);
            using (var zip = ZipFile.OpenRead(zipPath))
            {
                var root = Path.GetFullPath(temp) + "\\";
                foreach (var e in zip.Entries)
                {
                    token.ThrowIfCancellationRequested();
                    var target = Path.GetFullPath(Path.Combine(temp, e.FullName));
                    if (!target.StartsWith(root, StringComparison.OrdinalIgnoreCase)) throw new IOException("The ZIP has an item that points outside its folder.");
                    if (e.FullName.EndsWith('/') || e.FullName.EndsWith('\\')) { Directory.CreateDirectory(target); continue; }
                    Directory.CreateDirectory(Path.GetDirectoryName(target)!);
                    e.ExtractToFile(target, overwrite: false);
                }
            }
            var final = Path.Combine(dir, name);
            Directory.Move(temp, final);
            return final;
        }
        catch
        {
            TryDeleteForever(temp);
            throw;
        }
    }

    /// SHA-256 and MD5 in one read.
    public static (string sha256, string md5) Checksums(string path, CancellationToken token)
    {
        using var sha = IncrementalHash.CreateHash(HashAlgorithmName.SHA256);
        using var md5 = IncrementalHash.CreateHash(HashAlgorithmName.MD5);
        using var s = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete, 1 << 20, FileOptions.SequentialScan);
        var buf = new byte[1 << 20];
        int n;
        while ((n = s.Read(buf, 0, buf.Length)) > 0)
        {
            token.ThrowIfCancellationRequested();
            sha.AppendData(buf, 0, n);
            md5.AppendData(buf, 0, n);
        }
        return (Convert.ToHexString(sha.GetHashAndReset()).ToLowerInvariant(), Convert.ToHexString(md5.GetHashAndReset()).ToLowerInvariant());
    }
}

/// What the This PC page remembers between starts: two panes or tabs, the open tab, hidden files,
/// and each pane's folder and order. Kept in %APPDATA%\NewExplorer\pc-explorer.json.
public sealed class PcSettings
{
    public bool Tabs;
    public int Tab;
    public bool Hidden;
    public string[] Paths = { "", "" };
    public PcSortKey[] Keys = { PcSortKey.Name, PcSortKey.Name };
    public bool[] Reversed = { false, false };

    static string FilePath => Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "NewExplorer", "pc-explorer.json");

    public static PcSettings Load()
    {
        var s = new PcSettings();
        try
        {
            if (!File.Exists(FilePath)) return s;
            var n = JsonNode.Parse(File.ReadAllText(FilePath));
            s.Tabs = n?["tabs"]?.GetValue<bool>() ?? false;
            s.Tab = Math.Clamp(n?["tab"]?.GetValue<int>() ?? 0, 0, 1);
            s.Hidden = n?["hidden"]?.GetValue<bool>() ?? false;
            if (n?["panes"] is JsonArray panes)
            {
                for (int i = 0; i < 2 && i < panes.Count; i++)
                {
                    var p = panes[i];
                    var path = p?["path"]?.GetValue<string>() ?? "";
                    s.Paths[i] = path.Length > 0 && Directory.Exists(path) ? path : "";
                    if (Enum.TryParse<PcSortKey>(p?["sort"]?.GetValue<string>() ?? "", true, out var k)) s.Keys[i] = k;
                    s.Reversed[i] = p?["reversed"]?.GetValue<bool>() ?? false;
                }
            }
        }
        catch { }
        return s;
    }

    public void Save()
    {
        try
        {
            var panes = new JsonArray();
            for (int i = 0; i < 2; i++)
                panes.Add(new JsonObject { ["path"] = Paths[i], ["sort"] = Keys[i].ToString().ToLowerInvariant(), ["reversed"] = Reversed[i] });
            var n = new JsonObject { ["tabs"] = Tabs, ["tab"] = Tab, ["hidden"] = Hidden, ["panes"] = panes };
            Directory.CreateDirectory(Path.GetDirectoryName(FilePath)!);
            File.WriteAllText(FilePath, n.ToJsonString());
        }
        catch { }
    }
}
