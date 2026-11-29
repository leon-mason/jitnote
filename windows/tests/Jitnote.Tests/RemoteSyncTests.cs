using LibGit2Sharp;
using Xunit;

namespace Jitnote.Tests;

/// <summary>
/// A folder that already has its own remote: the sync reaches it with this computer's own setup, and
/// says in its own words what went wrong when it cannot. Nothing is stored, and a refusal keeps the
/// version that was just recorded.
/// </summary>
public class RemoteSyncTests : IDisposable
{
    static readonly Author Author = new("Tester", "tester@example.com");
    readonly string root = Path.Combine(Path.GetTempPath(), "jitnote-remote-tests", Guid.NewGuid().ToString("n"));

    public RemoteSyncTests() => Directory.CreateDirectory(root);

    public void Dispose() => Directory.Delete(root, true);

    NotebookGit Working(string name = "mine")
    {
        var path = Path.Combine(root, name);
        Directory.CreateDirectory(path);
        Repository.Init(path);
        var git = new NotebookGit(path);
        File.WriteAllText(Path.Combine(path, "note.md"), "hello");
        git.CommitAll(Author, "pc", "开始");
        return git;
    }

    static void SetOrigin(NotebookGit git, string url)
    {
        using var repo = new Repository(git.WorkTree);
        repo.Network.Remotes.Add("origin", url);
    }

    [Fact]
    public void SshAddressesAreToldApartFromTheOthers()
    {
        Assert.True(NotebookGit.IsSsh("git@gitee.com:shitoupapa/skills.git"));
        Assert.True(NotebookGit.IsSsh("ssh://git@gitee.com/shitoupapa/skills.git"));
        Assert.False(NotebookGit.IsSsh("https://gitee.com/shitoupapa/skills.git"));
        Assert.False(NotebookGit.IsSsh("file:///tmp/x.git"));
        Assert.False(NotebookGit.IsSsh("/tmp/x.git"));
        Assert.Equal("gitee.com", NotebookGit.HostOf("git@gitee.com:shitoupapa/skills.git"));
        Assert.Equal("github.com", NotebookGit.HostOf("ssh://git@github.com:22/leon-mason/jitnote.git"));
    }

    [Fact]
    public void AnSshRefusalSaysWhatToDo()
    {
        var url = "git@gitee.com:shitoupapa/skills.git";
        var unknownHost = NotebookGit.ClassifySsh(new Exception("invalid or unknown remote ssh hostkey"), url);
        Assert.NotNull(unknownHost);
        Assert.Equal(SyncErrorKind.Network, unknownHost!.Kind);
        Assert.Contains("还没连过「gitee.com」", unknownHost.Message);

        var noKey = NotebookGit.ClassifySsh(new Exception("failed to authenticate: no credentials"), url);
        Assert.NotNull(noKey);
        Assert.Equal(SyncErrorKind.Auth, noKey!.Kind);
        Assert.Contains("密钥", noKey.Message);

        // Errors from anywhere else keep the ordinary wording.
        Assert.Null(NotebookGit.ClassifySsh(new Exception("failed to connect to 127.0.0.1"), url));
        Assert.Null(NotebookGit.ClassifySsh(new Exception("x"), null));
    }

    [Fact]
    public void TheSystemGitIsAskedAboutTheAddressOnly()
    {
        Assert.Equal("protocol=https\nhost=gitee.com\npath=u/r.git\n\n",
            SystemGit.Query("https://gitee.com/u/r.git"));
        Assert.Equal("protocol=https\nhost=gitee.com:8443\nusername=someone\npath=u/r.git\n\n",
            SystemGit.Query("https://someone@gitee.com:8443/u/r.git"));
        Assert.Null(SystemGit.Query("git@gitee.com:u/r.git"));

        var parsed = SystemGit.Parse("username=a\npassword=b\n");
        Assert.Equal("a", parsed?.Username);
        Assert.Equal("b", parsed?.Password);
        Assert.Null(SystemGit.Parse("username=a\npassword=\n"));
    }

    [Fact]
    public void TheSystemGitAnswerIsUsedAndAnEmptyOneIsNotInvented()
    {
        if (SystemGit.Executable() == null) return;

        var home = Path.Combine(root, "home");
        Directory.CreateDirectory(home);
        var store = Path.Combine(root, "creds");
        File.WriteAllText(store, "https://someone:secret@example.com\n");
        File.WriteAllText(Path.Combine(home, ".gitconfig"), "[credential]\n\thelper = store --file=" + store + "\n");
        var environment = new Dictionary<string, string>
        {
            ["HOME"] = home,
            ["USERPROFILE"] = home,
            ["GIT_CONFIG_NOSYSTEM"] = "1",
        };

        var answer = SystemGit.Ask("https://example.com/notes.git", environment);
        Assert.Equal(CredentialAnswerKind.Credentials, answer.Kind);
        Assert.Equal("someone", answer.Credentials?.Username);
        Assert.Equal("secret", answer.Credentials?.Password);

        // Another host has nothing stored: the app must hear "no", not hang.
        Assert.Equal(CredentialAnswerKind.None, SystemGit.Ask("https://example.org/notes.git", environment).Kind);
    }

    [Fact]
    public void AFolderWhoseAddressCannotBeReachedKeepsItsVersion()
    {
        var git = Working();
        SetOrigin(git, "https://127.0.0.1:9/notes.git");
        File.WriteAllText(Path.Combine(git.WorkTree, "note.md"), "edited here");

        var failure = Assert.Throws<SyncException>(() => git.Sync(null, Author, "pc", null, RemoteAuthentication.ThisComputer));

        Assert.Equal(SyncErrorKind.Network, failure.Kind);
        // The version was recorded before the address was tried, so nothing the user wrote is gone.
        Assert.Equal(2, git.History("note.md").Count);
        Assert.False(git.HasLocalChanges());
    }

    [Fact]
    public void ThisComputerAuthenticationChangesNothingWhenThereIsNoRemote()
    {
        var git = Working();
        File.WriteAllText(Path.Combine(git.WorkTree, "note.md"), "edited here");

        var result = git.Sync(null, Author, "pc", null, RemoteAuthentication.ThisComputer);

        Assert.True(result.Committed);
        Assert.False(result.Pushed);
        Assert.Equal(2, git.History("note.md").Count);
    }
}
