using System.Diagnostics;
using System.Text;

namespace Jitnote;

/// <summary>What asking the system Git produced.</summary>
public enum CredentialAnswerKind
{
    /// <summary>A username and password came back.</summary>
    Credentials,
    /// <summary>This computer has no Git to ask.</summary>
    NoGit,
    /// <summary>Git has nothing stored for this remote, or did not answer in time.</summary>
    None,
}

public sealed record CredentialAnswer(CredentialAnswerKind Kind, Credentials? Credentials = null);

/// <summary>
/// The Git this computer already has, asked for the credential it stored for a remote.
///
/// A folder the user already works in keeps its own HTTPS address, and the app has no token for it.
/// The library cannot read the credentials Windows or the user's other tools stored, so the credential
/// is obtained the way those tools obtain it: by running `git credential fill` and handing the answer
/// to the library (spike, 2026-11-29). Nothing is stored or written.
/// </summary>
public static class SystemGit
{
    /// <summary>
    /// How long asking may take. Answering may need a person to allow a prompt, so the sync waits a
    /// little; with nobody there, the ask ends rather than hanging the notebook.
    /// </summary>
    public static double TimeoutSeconds = 20;

    public static CredentialAnswer Ask(string url, IReadOnlyDictionary<string, string>? environment = null)
    {
        var query = Query(url);
        if (query == null) return new(CredentialAnswerKind.None);
        var git = Executable();
        if (git == null) return new(CredentialAnswerKind.NoGit);

        var start = new ProcessStartInfo(git)
        {
            UseShellExecute = false,
            CreateNoWindow = true,
            RedirectStandardInput = true,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            StandardOutputEncoding = Encoding.UTF8,
        };
        start.ArgumentList.Add("credential");
        start.ArgumentList.Add("fill");
        // Nobody can answer a prompt in a sync, and a window appearing over the notes is worse than a failure.
        start.Environment["GIT_TERMINAL_PROMPT"] = "0";
        start.Environment["GCM_INTERACTIVE"] = "never";
        if (environment != null)
        {
            foreach (var pair in environment) start.Environment[pair.Key] = pair.Value;
        }

        Process? process;
        try
        {
            process = Process.Start(start);
        }
        catch
        {
            return new(CredentialAnswerKind.None);
        }
        if (process == null) return new(CredentialAnswerKind.None);

        using (process)
        {
            try
            {
                process.StandardInput.Write(query);
                process.StandardInput.Close();
            }
            catch
            {
                // Git exited before reading. The answer below says what happened.
            }
            var output = process.StandardOutput.ReadToEndAsync();
            // Git's own complaints are not the user's business; the sync says what happened. The read
            // is still started so a full pipe cannot block it.
            _ = process.StandardError.ReadToEndAsync();
            if (!process.WaitForExit((int)(TimeoutSeconds * 1000)))
            {
                try { process.Kill(true); } catch { /* already gone */ }
                return new(CredentialAnswerKind.None);
            }
            string text;
            try
            {
                text = output.GetAwaiter().GetResult();
            }
            catch
            {
                return new(CredentialAnswerKind.None);
            }
            var credentials = Parse(text);
            return credentials == null ? new(CredentialAnswerKind.None) : new(CredentialAnswerKind.Credentials, credentials);
        }
    }

    /// <summary>What `git credential fill` is asked: where the remote is, so Git can match what it stored.</summary>
    public static string? Query(string url)
    {
        if (!Uri.TryCreate(url, UriKind.Absolute, out var uri)) return null;
        if (!string.Equals(uri.Scheme, "https", StringComparison.OrdinalIgnoreCase)) return null;
        if (uri.Host.Length == 0) return null;
        var lines = new List<string>
        {
            "protocol=https",
            "host=" + (uri.IsDefaultPort ? uri.Host : uri.Host + ":" + uri.Port),
        };
        var user = uri.UserInfo;
        if (user.Length > 0) lines.Add("username=" + user.Split(':')[0]);
        var path = uri.AbsolutePath.TrimStart('/');
        if (path.Length > 0) lines.Add("path=" + path);
        return string.Join("\n", lines) + "\n\n";
    }

    /// <summary>Git answers with `key=value` lines, among them `username` and `password`. Both are needed.</summary>
    public static Credentials? Parse(string output)
    {
        string? username = null, password = null;
        foreach (var line in output.Split('\n'))
        {
            var text = line.TrimEnd('\r');
            if (text.StartsWith("username=", StringComparison.Ordinal)) username = text.Substring("username=".Length);
            else if (text.StartsWith("password=", StringComparison.Ordinal)) password = text.Substring("password=".Length);
        }
        if (string.IsNullOrEmpty(username) || string.IsNullOrEmpty(password)) return null;
        return new Credentials(username, password);
    }

    /// <summary>
    /// Git as installed by Git for Windows (the usual three places), then whatever is on PATH. Null
    /// means there is nothing to ask, which the sync reports instead of guessing.
    /// </summary>
    public static string? Executable()
    {
        var places = new List<string>();
        var programFiles = Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles);
        var programFilesX86 = Environment.GetFolderPath(Environment.SpecialFolder.ProgramFilesX86);
        var local = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
        if (programFiles.Length > 0) places.Add(Path.Combine(programFiles, "Git", "cmd", "git.exe"));
        if (programFilesX86.Length > 0) places.Add(Path.Combine(programFilesX86, "Git", "cmd", "git.exe"));
        if (local.Length > 0) places.Add(Path.Combine(local, "Programs", "Git", "cmd", "git.exe"));
        foreach (var place in places)
        {
            if (File.Exists(place)) return place;
        }
        var name = OperatingSystem.IsWindows() ? "git.exe" : "git";
        foreach (var folder in (Environment.GetEnvironmentVariable("PATH") ?? "").Split(Path.PathSeparator))
        {
            if (folder.Length == 0) continue;
            var place = Path.Combine(folder.Trim('"'), name);
            if (File.Exists(place)) return place;
        }
        return null;
    }
}
