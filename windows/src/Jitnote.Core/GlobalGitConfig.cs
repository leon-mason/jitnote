using System.Text;

namespace Jitnote;

/// <summary>
/// The name and email this computer's Git is set up with: <c>user.name</c> and <c>user.email</c> from the
/// user's own global config. Read here and never written — the app is not allowed to change the user's setup
/// (design.md, product principle), so it cannot ask libgit2, whose config is deliberately isolated.
///
/// Only those two keys are understood, which is all a version's author needs. A value is read the way Git
/// reads it: the last section wins, quotes are stripped, and a comment after a value is not part of it.
/// </summary>
public static class GlobalGitConfig
{
    /// <summary>Null means the usual two places. Tests point it at files of their own.</summary>
    public static string[]? Override { get; set; }

    public static (string? Name, string? Email) Identity()
    {
        string? name = null;
        string? email = null;
        foreach (var file in Files())
        {
            var values = Read(file);
            if (values.TryGetValue("user.name", out var found) && found.Length > 0) name = found;
            if (values.TryGetValue("user.email", out var mail) && mail.Length > 0) email = mail;
        }
        return (name, email);
    }

    /// <summary>In the order Git reads them, so the later file wins.</summary>
    static IEnumerable<string> Files()
    {
        if (Override != null)
        {
            foreach (var file in Override) yield return file;
            yield break;
        }
        var home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
        var xdg = Environment.GetEnvironmentVariable("XDG_CONFIG_HOME");
        if (string.IsNullOrEmpty(xdg)) xdg = System.IO.Path.Combine(home, ".config");
        yield return System.IO.Path.Combine(xdg, "git", "config");
        yield return System.IO.Path.Combine(home, ".gitconfig");
    }

    /// <summary>Every <c>section.key</c> in the file, lowercased, with the value as Git would see it.</summary>
    internal static Dictionary<string, string> Read(string file)
    {
        var values = new Dictionary<string, string>(StringComparer.Ordinal);
        string[] lines;
        try
        {
            if (!File.Exists(file)) return values;
            lines = File.ReadAllLines(file, Encoding.UTF8);
        }
        catch (Exception)
        {
            // An unreadable config is the same as one without a name: the sync says what is missing.
            return values;
        }

        string? section = null;
        foreach (var raw in lines)
        {
            var line = raw.Trim().TrimStart('\uFEFF');
            if (line.Length == 0 || line[0] == '#' || line[0] == ';') continue;
            if (line[0] == '[')
            {
                var end = line.IndexOf(']');
                var header = (end < 0 ? line[1..] : line[1..end]).Trim();
                // "[user]" is the user's own settings; "[user \"work\"]" is a different, named section.
                section = header.Contains(' ') || header.Contains('"') ? null : header.ToLowerInvariant();
                continue;
            }
            if (section == null) continue;
            var equals = line.IndexOf('=');
            if (equals <= 0) continue;
            var key = line[..equals].Trim().ToLowerInvariant();
            if (key.Length == 0) continue;
            values[section + "." + key] = Value(line[(equals + 1)..].Trim());
        }
        return values;
    }

    static string Value(string text)
    {
        if (text.StartsWith('"'))
        {
            var quoted = new StringBuilder();
            for (var index = 1; index < text.Length; index++)
            {
                var character = text[index];
                if (character == '\\' && index + 1 < text.Length)
                {
                    var escaped = text[++index];
                    quoted.Append(escaped switch { 'n' => '\n', 't' => '\t', 'b' => '\b', _ => escaped });
                    continue;
                }
                if (character == '"') break;
                quoted.Append(character);
            }
            return quoted.ToString();
        }
        // An unquoted value ends where a comment starts: a "#" or ";" with a space before it.
        for (var index = 0; index < text.Length; index++)
        {
            if ((text[index] == '#' || text[index] == ';') && index > 0 && char.IsWhiteSpace(text[index - 1]))
                return text[..index].TrimEnd();
        }
        return text;
    }
}
