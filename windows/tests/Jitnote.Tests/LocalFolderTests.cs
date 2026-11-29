using System.Text.Json;
using LibGit2Sharp;
using Xunit;

namespace Jitnote.Tests;

/// <summary>
/// A folder the user already works in, opened as a notebook of its own: no account, no download, and a
/// sync that ends at the version when there is nothing to upload.
/// </summary>
public class LocalFolderTests : IDisposable
{
    static readonly Author Author = new("Tester", "tester@example.com");
    readonly string root = Path.Combine(Path.GetTempPath(), "jitnote-local-tests", Guid.NewGuid().ToString("n"));

    public LocalFolderTests()
    {
        Directory.CreateDirectory(root);
        GlobalGitConfig.Override = null;
    }

    public void Dispose()
    {
        GlobalGitConfig.Override = null;
        Directory.Delete(root, true);
    }

    /// <summary>A folder that is already a working copy with one version in it, and no remote.</summary>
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

    static void Write(NotebookGit git, string path, string text) =>
        File.WriteAllText(Path.Combine(git.WorkTree, path.Replace('/', Path.DirectorySeparatorChar)), text);

    static string? Config(NotebookGit git, string key)
    {
        using var repo = new Repository(git.WorkTree);
        var entry = repo.Config.Get<string>(key);
        return string.IsNullOrEmpty(entry?.Value) ? null : entry.Value;
    }

    [Fact]
    public void SyncWithoutARemoteRecordsAVersionAndStops()
    {
        var git = Working();
        Write(git, "note.md", "edited here");

        var result = git.Sync(null, Author, "pc");

        Assert.True(result.Committed);
        Assert.False(result.Pushed);
        Assert.False(result.Pulled);
        Assert.Empty(result.Pending);
        Assert.False(git.HasLocalChanges());
        Assert.False(git.HasUnsyncedWork());
    }

    [Fact]
    public void SyncWithoutARemoteAndNothingToRecordSaysSo()
    {
        var git = Working();

        var result = git.Sync(null, Author, "pc");

        Assert.False(result.Committed);
        Assert.Single(git.History("note.md"));
    }

    [Fact]
    public void SyncWithoutARemoteKeepsEveryChangeInOneVersion()
    {
        var git = Working();
        Write(git, "note.md", "one");
        Write(git, "second.md", "two");

        var result = git.Sync(null, Author, "pc");

        Assert.True(result.Committed);
        var newest = git.History("note.md")[0];
        Assert.Contains("2 个文件", newest.Message);
        Assert.True(git.History("second.md").Count == 1);
    }

    [Fact]
    public void AFolderThatIsAlreadyTheUsersKeepsItsOwnConfiguration()
    {
        var git = Working();
        using (var repo = new Repository(git.WorkTree))
        {
            repo.Config.Set("user.name", "Someone Else", ConfigurationLevel.Local);
            repo.Config.Set("user.email", "else@example.com", ConfigurationLevel.Local);
            // A branch setting the app must not add to or replace.
            repo.Config.Set("branch.main.remote", "upstream", ConfigurationLevel.Local);
        }
        git.WritesIdentity = false;
        Write(git, "note.md", "edited here");

        git.Sync(null, Author, "pc");

        Assert.Equal("Someone Else", Config(git, "user.name"));
        Assert.Equal("else@example.com", Config(git, "user.email"));
        Assert.Equal("upstream", Config(git, "branch.main.remote"));
        Assert.Null(Config(git, "branch.main.merge"));
        Assert.Null(git.OriginUrl());
    }

    [Fact]
    public void TheAuthorIsTheFoldersOwnSettingThenThisComputers()
    {
        var git = Working();
        using (var repo = new Repository(git.WorkTree))
        {
            repo.Config.Set("user.name", "Folder Owner", ConfigurationLevel.Local);
            repo.Config.Set("user.email", "owner@example.com", ConfigurationLevel.Local);
        }
        Assert.Equal(new Author("Folder Owner", "owner@example.com"), git.LocalAuthor());

        var other = Working("other");
        using (var repo = new Repository(other.WorkTree))
        {
            repo.Config.Unset("user.name", ConfigurationLevel.Local);
            repo.Config.Unset("user.email", ConfigurationLevel.Local);
        }
        // Nothing on this computer either, so there is no name to record a version under.
        GlobalGitConfig.Override = Array.Empty<string>();
        Assert.Null(other.LocalAuthor());

        var settings = Path.Combine(root, "gitconfig");
        File.WriteAllText(settings, "[user]\n\tname = Machine User\n\temail = machine@example.com\n");
        GlobalGitConfig.Override = new[] { settings };
        Assert.Equal(new Author("Machine User", "machine@example.com"), other.LocalAuthor());
    }

    [Fact]
    public void TheFoldersNameWinsOverThisComputersOneFieldByField()
    {
        var git = Working();
        using (var repo = new Repository(git.WorkTree))
        {
            repo.Config.Set("user.name", "Folder Owner", ConfigurationLevel.Local);
            repo.Config.Unset("user.email", ConfigurationLevel.Local);
        }
        var settings = Path.Combine(root, "gitconfig");
        File.WriteAllText(settings, "[user]\n name = Machine User\n email = machine@example.com\n");
        GlobalGitConfig.Override = new[] { settings };

        Assert.Equal(new Author("Folder Owner", "machine@example.com"), git.LocalAuthor());
    }

    [Fact]
    public void ASyncUsesTheBranchesUpstreamBeforeOrigin()
    {
        var cloud = Path.Combine(root, "cloud.git");
        NotebookGit.InitBareMain(cloud);
        var git = NotebookGit.Clone(cloud, Path.Combine(root, "clone"), null);
        using var repo = new Repository(git.WorkTree);
        repo.Network.Remotes.Remove("origin");

        // No remote at all: there is nothing to upload to.
        Assert.Null(NotebookGit.RemoteTargetFor(repo, "main"));

        repo.Network.Remotes.Add("origin", cloud);
        Assert.Equal(new RemoteTarget("origin", "main"), NotebookGit.RemoteTargetFor(repo, "main"));

        repo.Network.Remotes.Add("upstream", cloud);
        repo.Config.Set("branch.main.remote", "upstream", ConfigurationLevel.Local);
        repo.Config.Set("branch.main.merge", "refs/heads/released", ConfigurationLevel.Local);
        Assert.Equal(new RemoteTarget("upstream", "released"), NotebookGit.RemoteTargetFor(repo, "main"));

        // A branch that tracks itself is not a remote.
        repo.Config.Set("branch.main.remote", ".", ConfigurationLevel.Local);
        Assert.Equal(new RemoteTarget("origin", "main"), NotebookGit.RemoteTargetFor(repo, "main"));
    }

    [Fact]
    public void AWorkingCopyAndNothingElseCanBeOpened()
    {
        var git = Working();
        Assert.Null(NotebookFolders.ExistingRepositoryProblem(git.WorkTree, Array.Empty<string>()));

        var plain = Path.Combine(root, "plain");
        Directory.CreateDirectory(plain);
        File.WriteAllText(Path.Combine(plain, "note.md"), "not a working copy");
        Assert.Contains("版本记录", NotebookFolders.ExistingRepositoryProblem(plain, Array.Empty<string>()));
        Assert.Single(Directory.GetFiles(plain));

        var gone = Path.Combine(root, "never-there");
        Assert.Equal("找不到这个文件夹。", NotebookFolders.ExistingRepositoryProblem(gone, Array.Empty<string>()));
    }

    [Fact]
    public void AWorktreeOrSubmoduleIsRefused()
    {
        var folder = Path.Combine(root, "broken");
        Directory.CreateDirectory(folder);
        File.WriteAllText(Path.Combine(folder, ".git"), "gitdir: ../elsewhere\n");

        Assert.Contains("副本", NotebookFolders.ExistingRepositoryProblem(folder, Array.Empty<string>()));
    }

    [Fact]
    public void NotebooksMayNotBeInsideOneAnother()
    {
        var outer = Path.Combine(root, "outer");
        Directory.CreateDirectory(outer);
        Repository.Init(outer);
        var outerGit = new NotebookGit(outer);
        File.WriteAllText(Path.Combine(outer, "top.md"), "top");
        outerGit.CommitAll(Author, "pc", "开始");

        var inside = Path.Combine(outer, "inner");
        Directory.CreateDirectory(inside);
        Repository.Init(inside);
        var innerGit = new NotebookGit(inside);
        File.WriteAllText(Path.Combine(inside, "note.md"), "inner");
        innerGit.CommitAll(Author, "pc", "开始");

        Assert.Contains("重叠", NotebookFolders.ExistingRepositoryProblem(inside, new[] { outer })!);
        Assert.Contains("重叠", NotebookFolders.ExistingRepositoryProblem(outer, new[] { inside })!);
    }

    [Fact]
    public void AFolderIsFoundAgainOnlyWhenItIsThatNotebook()
    {
        var mine = Working();
        Assert.Null(NotebookFolders.RelocationProblem(mine.WorkTree, mine.OriginUrl(), null, Array.Empty<string>()));

        var cloud = Path.Combine(root, "cloud.git");
        NotebookGit.InitBareMain(cloud);
        var clone = NotebookGit.Clone(cloud, Path.Combine(root, "clone"), null);
        Assert.Contains("另一个笔记本", NotebookFolders.RelocationProblem(
            clone.WorkTree, clone.OriginUrl(), null, Array.Empty<string>())!);
        Assert.Null(NotebookFolders.RelocationProblem(clone.WorkTree, clone.OriginUrl(), cloud, Array.Empty<string>()));
    }

    [Fact]
    public void ARecordWithoutAKindIsACloudNotebookAndALocalOneKeepsBothFieldsEmpty()
    {
        var old = JsonSerializer.Deserialize<Notebook>("""{"id":"1","name":"old","accountId":"a","remoteUrl":"https://x/y.git"}""", AppJson.Options)!;
        Assert.Equal(NotebookKind.CLOUD, old.Kind);
        Assert.Equal("a", old.AccountId);

        var local = new Notebook { Id = "2", Name = "folder", Kind = NotebookKind.LOCAL_FOLDER, AccountId = null, RemoteUrl = null };
        var json = JsonSerializer.Serialize(local, AppJson.Options);
        Assert.Contains("\"LOCAL_FOLDER\"", json);
        var back = JsonSerializer.Deserialize<Notebook>(json, AppJson.Options)!;
        Assert.Equal(NotebookKind.LOCAL_FOLDER, back.Kind);
        Assert.Null(back.AccountId);
        Assert.Null(back.RemoteUrl);
        Assert.Equal("folder（本地文件夹）", back.ToString());
    }

    [Fact]
    public void AFolderAnotherNotebookUsesOrThatIsGoneIsRefused()
    {
        var mine = Working();
        Assert.Contains("已经", NotebookFolders.RelocationProblem(mine.WorkTree, null, null, new[] { mine.WorkTree })!);
        var gone = Path.Combine(root, "gone");
        Assert.Contains("没有笔记本", NotebookFolders.RelocationProblem(gone, null, null, Array.Empty<string>())!);
    }

    [Fact]
    public void DeletingANoteKeepsTheTextItHad()
    {
        var git = Working();
        git.WritesIdentity = false;
        Write(git, "note.md", "text is worth keeping");
        // What the app does before removing the file.
        git.CommitPaths(new[] { "note.md" }, Author, "pc");
        File.Delete(Path.Combine(git.WorkTree, "note.md"));

        var versions = git.History("note.md");
        Assert.Equal(2, versions.Count);
        Assert.Contains("编辑", versions[0].Message);

        // Restoring puts the older text back, so a note deleted here is never gone for good.
        git.Restore("note.md", versions[^1].Commit, Author, "pc");
        Assert.Equal("hello", File.ReadAllText(Path.Combine(git.WorkTree, "note.md")));
    }

    [Fact]
    public void ThisComputersSettingsAreReadTheWayGitReadsThem()
    {
        var first = Path.Combine(root, "config-a");
        File.WriteAllText(first, "# comment\n[core]\n\teditor = vim\n[user]\n\tname = First\n\temail = first@example.com # home\n");
        var second = Path.Combine(root, "config-b");
        File.WriteAllText(second, "[user]\n\tname = \"Second \\\"Quoted\\\"\"\n[user \"work\"]\n\temail = work@example.com\n");

        GlobalGitConfig.Override = new[] { first };
        Assert.Equal(("First", "first@example.com"), GlobalGitConfig.Identity());

        GlobalGitConfig.Override = new[] { first, second };
        var (name, email) = GlobalGitConfig.Identity();
        // The later file wins, but a named section is somebody else's settings.
        Assert.Equal("Second \"Quoted\"", name);
        Assert.Equal("first@example.com", email);
    }
}
