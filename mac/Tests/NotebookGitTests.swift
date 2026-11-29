import CGit2
import Foundation

/// The same cases as the Android `NotebookGitTest`, so both apps merge the same way.
enum NotebookGitTests {
    static let author = Author(name: "Tester", email: "tester@example.com")

    struct Cloud {
        let root: URL
        var url: String { root.appendingPathComponent("cloud.git").path }

        init(_ root: URL) throws {
            self.root = root
            Git2.initialize()
            var options = git_repository_init_options()
            try Git2.check(git_repository_init_options_init(&options, UInt32(GIT_REPOSITORY_INIT_OPTIONS_VERSION)))
            options.flags = GIT_REPOSITORY_INIT_BARE.rawValue | GIT_REPOSITORY_INIT_MKPATH.rawValue
            var repo: OpaquePointer?
            try "main".withCString { head in
                options.initial_head = head
                try Git2.check(git_repository_init_ext(&repo, root.appendingPathComponent("cloud.git").path, &options))
            }
            git_repository_free(repo)
        }

        func device(_ name: String) throws -> NotebookGit {
            try NotebookGit.clone(url: url, into: root.appendingPathComponent(name), credentials: nil)
        }
    }

    static func write(_ git: NotebookGit, _ path: String, _ text: String) throws {
        let file = git.workTree.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: file, atomically: true, encoding: .utf8)
    }

    static func read(_ git: NotebookGit, _ path: String) throws -> String {
        try String(contentsOf: git.workTree.appendingPathComponent(path), encoding: .utf8)
    }

    @discardableResult
    static func sync(_ git: NotebookGit, _ name: String = "phone", choices: [String: Side] = [:]) throws -> SyncResult {
        try git.sync(credentials: nil, author: author, device: name, choices: choices)
    }

    /// Whether any version of [path] in [git]'s history had exactly [text].
    static func historyHas(_ git: NotebookGit, _ path: String, _ text: String) throws -> Bool {
        try git.history(path).contains { version in
            try git.read(at: version.commit, path: path).map { String(decoding: $0, as: UTF8.self) } == text
        }
    }

    /// Two devices that edited note.md differently; the cloud has a's edit and b has its own committed.
    static func divergedNote(_ cloud: Cloud) throws -> (a: NotebookGit, b: NotebookGit) {
        let a = try cloud.device("a")
        try write(a, "note.md", "base")
        try sync(a)
        let b = try cloud.device("b")
        try write(a, "note.md", "from a")
        try sync(a)
        try write(b, "note.md", "from b")
        try b.commitAll(author: author, device: "b")
        return (a, b)
    }

    static func cloudHead(_ cloud: Cloud) throws -> String {
        try cloud.device("probe-\(UUID().uuidString)").history("note.md").first!.commit
    }

    /// Commit summaries on HEAD, newest first.
    static func log(_ git: NotebookGit) throws -> [String] {
        try withRepo(git) { repo in
            var walk: OpaquePointer?
            try Git2.check(git_revwalk_new(&walk, repo))
            defer { git_revwalk_free(walk) }
            try Git2.check(git_revwalk_sorting(walk, GIT_SORT_TOPOLOGICAL.rawValue | GIT_SORT_TIME.rawValue))
            try Git2.check(git_revwalk_push_head(walk))
            var id = git_oid()
            var messages: [String] = []
            while git_revwalk_next(&id, walk) == 0 {
                var commit: OpaquePointer?
                try Git2.check(git_commit_lookup(&commit, repo, &id))
                messages.append(String(cString: git_commit_summary(commit)))
                git_commit_free(commit)
            }
            return messages
        }
    }

    /// An ordinary working copy the user might already have, with nothing set up for the app.
    static func workingCopy(_ folder: URL) throws -> NotebookGit {
        Git2.initialize()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var repo: OpaquePointer?
        try Git2.check(git_repository_init(&repo, folder.path, 0))
        git_repository_free(repo)
        return NotebookGit(workTree: folder)
    }

    static func withRepo<T>(_ git: NotebookGit, _ body: (OpaquePointer) throws -> T) throws -> T {
        var repo: OpaquePointer?
        try Git2.check(git_repository_open(&repo, git.workTree.path))
        defer { git_repository_free(repo) }
        return try body(repo!)
    }

    static func configString(_ git: NotebookGit, _ name: String) throws -> String? {
        try withRepo(git) { repo in
            var config: OpaquePointer?
            try Git2.check(git_repository_config(&config, repo))
            defer { git_config_free(config) }
            var buffer = git_buf()
            defer { git_buf_dispose(&buffer) }
            guard git_config_get_string_buf(&buffer, config, name) == 0 else { return nil }
            return String(cString: buffer.ptr)
        }
    }

    static func setConfig(_ git: NotebookGit, _ name: String, _ value: String) throws {
        try withRepo(git) { repo in
            var config: OpaquePointer?
            try Git2.check(git_repository_config(&config, repo))
            defer { git_config_free(config) }
            try Git2.check(git_config_set_string(config, name, value))
        }
    }

    static func syncMarker(_ git: NotebookGit) -> URL {
        git.workTree.appendingPathComponent(".git").appendingPathComponent(NotebookGit.syncMarkerPath)
    }

    static func markSyncInProgress(_ git: NotebookGit) throws {
        let marker = syncMarker(git)
        try FileManager.default.createDirectory(at: marker.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: marker)
    }

    /// The error a sync stops with, or nil when it went through.
    static func syncFailure(_ git: NotebookGit) -> SyncError? {
        do {
            try sync(git)
            return nil
        } catch {
            return error as? SyncError
        }
    }

    /// Two devices that both edited note.md; returns the one left in the middle of merging the other's edit,
    /// the way a crash (or another tool such as an AI's Git client) leaves it.
    static func startConflictingMerge(_ cloud: Cloud) throws -> NotebookGit {
        let a = try cloud.device("a")
        try write(a, "note.md", "base")
        try sync(a)
        let b = try cloud.device("b")
        try write(a, "note.md", "a")
        try sync(a)
        try write(b, "note.md", "b")
        try b.commitAll(author: author, device: "b")
        try withRepo(b) { repo in
            var remote: OpaquePointer?
            try Git2.check(git_remote_lookup(&remote, repo, "origin"))
            defer { git_remote_free(remote) }
            try Git2.check(git_remote_fetch(remote, nil, nil, nil))
            var theirs = git_oid()
            try Git2.check(git_reference_name_to_id(&theirs, repo, "refs/remotes/origin/main"))
            var annotated: OpaquePointer?
            try Git2.check(git_annotated_commit_lookup(&annotated, repo, &theirs))
            defer { git_annotated_commit_free(annotated) }
            var heads: [OpaquePointer?] = [annotated]
            try Git2.check(git_merge(repo, &heads, 1, nil, nil))
            try expectEqual(git_repository_state(repo), Int32(GIT_REPOSITORY_STATE_MERGE.rawValue))
        }
        return b
    }

    /// Git stores commit times in whole seconds; make the next commit measurably newer.
    static func tick() { Thread.sleep(forTimeInterval: 1.1) }

    static let all: [TestCase] = [
        TestCase("firstSyncOfEmptyCloudRepositoryPushesToMain") { root in
            let cloud = try Cloud(root)
            let phone = try cloud.device("phone")
            try write(phone, "第一篇.md", "# 你好")
            let result = try sync(phone)

            try expect(result.pushed)
            try expectEqual(try read(cloud.device("laptop"), "第一篇.md"), "# 你好")
            try expectEqual(try log(phone), ["新建：第一篇"])
        },

        TestCase("syncRecordsEveryChangeAsOneVersionAndNothingBeforeThat") { root in
            let cloud = try Cloud(root)
            let a = try cloud.device("a")
            try write(a, "a.md", "1")
            try write(a, "b.md", "2")
            try write(a, "dir/c.md", "3")
            try expect(try a.hasUnsyncedWork())

            try sync(a)

            try expectEqual(try log(a), ["更新 3 个文件：a、b、c"])
            try expect(try !a.hasUnsyncedWork())
        },

        TestCase("pullsCloudChangesByFastForward") { root in
            let cloud = try Cloud(root)
            let a = try cloud.device("a")
            try write(a, "note.md", "v1")
            try sync(a)
            let b = try cloud.device("b")

            try write(a, "note.md", "v2")
            try sync(a)
            let result = try sync(b)

            try expect(result.pulled)
            try expect(!result.pushed)
            try expectEqual(try read(b, "note.md"), "v2")
            try expect(result.pending.isEmpty)
        },

        TestCase("mergesEditsToDifferentFiles") { root in
            let cloud = try Cloud(root)
            let a = try cloud.device("a")
            try write(a, "a.md", "a1")
            try write(a, "b.md", "b1")
            try sync(a)
            let b = try cloud.device("b")

            try write(a, "a.md", "a2")
            try sync(a)
            try write(b, "b.md", "b2")
            let result = try sync(b)

            try expect(result.pulled)
            try expect(result.pushed)
            try expect(result.pending.isEmpty)
            try expectEqual(try read(b, "a.md"), "a2")
            try expectEqual(try read(b, "b.md"), "b2")

            try sync(a)
            try expectEqual(try read(a, "b.md"), "b2")
            try expect(try log(b).first!.hasPrefix("同步：合并云端修改"))
        },

        TestCase("sameLineEditedOnBothSidesAsksAndTouchesNothing") { root in
            let cloud = try Cloud(root)
            let (a, b) = try divergedNote(cloud)
            let cloudBefore = try cloudHead(cloud)

            let result = try sync(b)

            try expectEqual(result.pending, [PendingConflict(path: "note.md", local: Data("from b".utf8), cloud: Data("from a".utf8))])
            try expect(!result.pushed && !result.pulled)
            // The folder stays as it was while the user decides: no conflict markers, no merge under way.
            try expectEqual(try read(b, "note.md"), "from b")
            try withRepo(b) { try expectEqual(git_repository_state($0), Int32(GIT_REPOSITORY_STATE_NONE.rawValue)) }
            try expect(!FileManager.default.fileExists(atPath: syncMarker(b).path))
            try expectEqual(try cloudHead(cloud), cloudBefore)
            try expect(try b.hasUnsyncedWork())
            _ = a
        },

        TestCase("choosingTheLocalVersionKeepsItAndTheCloudVersionStaysInHistory") { root in
            let cloud = try Cloud(root)
            let (a, b) = try divergedNote(cloud)
            try expectEqual(try sync(b).pending.count, 1)

            let result = try sync(b, choices: ["note.md": .local])

            try expect(result.pending.isEmpty)
            try expectEqual(result.resolved, 1)
            try expect(result.pushed)
            try expectEqual(try read(b, "note.md"), "from b")
            try sync(a)
            try expectEqual(try read(a, "note.md"), "from b")
            try expect(try historyHas(a, "note.md", "from a"), "the version that lost must stay in history")
            try expect(try log(b).first!.hasPrefix("同步：合并云端修改（1 个文件两边都改了"))
        },

        TestCase("choosingTheCloudVersionTakesItAndTheLocalVersionStaysInHistory") { root in
            let cloud = try Cloud(root)
            let (a, b) = try divergedNote(cloud)

            let result = try sync(b, choices: ["note.md": .remote])

            try expect(result.pending.isEmpty && result.pushed)
            try expectEqual(try read(b, "note.md"), "from a")
            try expect(try historyHas(b, "note.md", "from b"), "the version that lost must stay in history")
            try sync(a)
            try expectEqual(try read(a, "note.md"), "from a")
        },

        TestCase("cancellingLeavesTheQuestionForTheNextSync") { root in
            let cloud = try Cloud(root)
            let (_, b) = try divergedNote(cloud)
            let cloudBefore = try cloudHead(cloud)

            try expectEqual(try sync(b).pending.count, 1)
            // The user cancelled: nothing was kept from that attempt, so the next sync asks again.
            let again = try sync(b)

            try expectEqual(again.pending.map(\.path), ["note.md"])
            try expectEqual(try cloudHead(cloud), cloudBefore)
            try expectEqual(try read(b, "note.md"), "from b")
        },

        TestCase("onlyTheFilesBothSidesChangedAreAsked") { root in
            let cloud = try Cloud(root)
            let a = try cloud.device("a")
            try write(a, "note.md", "base")
            try write(a, "mine.md", "m0")
            try write(a, "theirs.md", "t0")
            try sync(a)
            let b = try cloud.device("b")
            try write(a, "note.md", "from a")
            try write(a, "theirs.md", "t1")
            try sync(a)
            try write(b, "note.md", "from b")
            try write(b, "mine.md", "m1")

            let result = try sync(b)
            try expectEqual(result.pending.map(\.path), ["note.md"])

            let done = try sync(b, choices: ["note.md": .remote, "unrelated.md": .local])
            try expect(done.pending.isEmpty)
            try expectEqual(try read(b, "note.md"), "from a")
            try expectEqual(try read(b, "mine.md"), "m1")
            try expectEqual(try read(b, "theirs.md"), "t1")
        },

        TestCase("deletedOnOneSideAndEditedOnTheOtherAsksAndHonorsEitherChoice") { root in
            for keepEdit in [true, false] {
                let cloud = try Cloud(root.appendingPathComponent(keepEdit ? "keep" : "delete"))
                let a = try cloud.device("a")
                try write(a, "note.md", "base")
                try sync(a)
                let b = try cloud.device("b")
                try FileManager.default.removeItem(at: a.workTree.appendingPathComponent("note.md"))
                try sync(a)
                try write(b, "note.md", "edited")

                let result = try sync(b)
                try expectEqual(result.pending, [PendingConflict(path: "note.md", local: Data("edited".utf8), cloud: nil)])

                try sync(b, choices: ["note.md": keepEdit ? .local : .remote])
                try sync(a)
                let exists = FileManager.default.fileExists(atPath: b.workTree.appendingPathComponent("note.md").path)
                try expectEqual(exists, keepEdit)
                try expectEqual(FileManager.default.fileExists(atPath: a.workTree.appendingPathComponent("note.md").path), keepEdit)
                try expect(try historyHas(b, "note.md", "edited"), "the edit must stay in history either way")
            }
        },

        TestCase("deletedLocallyAndEditedInTheCloudReportsTheDeletion") { root in
            let cloud = try Cloud(root)
            let a = try cloud.device("a")
            try write(a, "note.md", "base")
            try sync(a)
            let b = try cloud.device("b")
            try write(a, "note.md", "edited in the cloud")
            try sync(a)
            try FileManager.default.removeItem(at: b.workTree.appendingPathComponent("note.md"))

            let result = try sync(b)
            try expectEqual(result.pending, [PendingConflict(path: "note.md", local: nil, cloud: Data("edited in the cloud".utf8))])

            try sync(b, choices: ["note.md": .local])
            try expect(!FileManager.default.fileExists(atPath: b.workTree.appendingPathComponent("note.md").path))
        },

        TestCase("removesConflictRecordsOfEarlierVersions") { root in
            let cloud = try Cloud(root)
            let a = try cloud.device("a")
            let legacy = a.workTree.appendingPathComponent(".git/jitnote/conflicts.json")
            try FileManager.default.createDirectory(at: legacy.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("[]".utf8).write(to: legacy)
            try write(a, "note.md", "x")

            try sync(a)

            try expect(!FileManager.default.fileExists(atPath: legacy.path))
        },

        TestCase("respectsGitignoreAndLeavesItUntouched") { root in
            let cloud = try Cloud(root)
            let a = try cloud.device("a")
            try write(a, ".gitignore", "secret.txt\n")
            try write(a, "note.md", "hi")
            try sync(a)
            try write(a, "secret.txt", "do not upload")
            try sync(a)

            let b = try cloud.device("b")
            try expect(!FileManager.default.fileExists(atPath: b.workTree.appendingPathComponent("secret.txt").path))
            try expectEqual(try read(b, ".gitignore"), "secret.txt\n")
            try expect(try !a.hasUnsyncedWork())
        },

        TestCase("historyAndRestore") { root in
            let cloud = try Cloud(root)
            let a = try cloud.device("a")
            try write(a, "dir/日记.md", "v1")
            try a.commitAll(author: author, device: "a")
            try write(a, "dir/日记.md", "v2")
            try a.commitAll(author: author, device: "a")

            let history = try a.history("dir/日记.md")
            try expectEqual(history.map(\.message), ["编辑：日记", "新建：日记"])
            try expectEqual(String(decoding: try a.read(at: history.last!.commit, path: "dir/日记.md")!, as: UTF8.self), "v1")

            try a.restore("dir/日记.md", commit: history.last!.commit, author: author, device: "a")
            try expectEqual(try read(a, "dir/日记.md"), "v1")
            // Nothing new to keep, so restoring adds no version; the restored text goes in with the next sync.
            try expectEqual(try log(a), ["编辑：日记", "新建：日记"])
            try expect(try a.hasLocalChanges())
            try sync(a)
            try expectEqual(try log(a).first, "编辑：日记")
        },

        TestCase("restoreKeepsTheTextThatWasNotSavedYet") { root in
            let cloud = try Cloud(root)
            let a = try cloud.device("a")
            try write(a, "日记.md", "v1")
            try a.commitAll(author: author, device: "a")
            try write(a, "日记.md", "v2, never committed")
            try write(a, "other.md", "unrelated")
            let first = try a.history("日记.md").last!.commit

            try a.restore("日记.md", commit: first, author: author, device: "a")

            try expectEqual(try read(a, "日记.md"), "v1")
            let kept = try a.history("日记.md").first!
            try expectEqual(String(decoding: try a.read(at: kept.commit, path: "日记.md")!, as: UTF8.self), "v2, never committed")
            // Only the restored file was recorded.
            try expectEqual(try a.read(at: kept.commit, path: "other.md"), nil)
        },

        TestCase("commitPathsRecordsOnlyThosePaths") { root in
            let cloud = try Cloud(root)
            let a = try cloud.device("a")
            try write(a, "dir/x.md", "x1")
            try write(a, "keep.md", "k1")
            try a.commitAll(author: author, device: "a")
            try write(a, "dir/x.md", "x2")
            try write(a, "dir/new.md", "new")
            try write(a, "dir/secret.txt", "ignored")
            try write(a, ".gitignore", "secret.txt\n")
            try write(a, "keep.md", "k2")
            try write(a, "a[1].md", "glob characters in a name")
            try write(a, "a1.md", "must not be matched by that glob")

            try expect(try a.commitPaths(["dir", "a[1].md"], author: author, device: "a"))

            let head = try a.history("dir/x.md").first!.commit
            try expectEqual(String(decoding: try a.read(at: head, path: "dir/x.md")!, as: UTF8.self), "x2")
            try expectEqual(String(decoding: try a.read(at: head, path: "dir/new.md")!, as: UTF8.self), "new")
            try expectEqual(String(decoding: try a.read(at: head, path: "a[1].md")!, as: UTF8.self), "glob characters in a name")
            try expectEqual(try a.read(at: head, path: "dir/secret.txt"), nil)
            try expectEqual(try a.read(at: head, path: "a1.md"), nil)
            try expectEqual(String(decoding: try a.read(at: head, path: "keep.md")!, as: UTF8.self), "k1")
            try expect(try a.hasLocalChanges(), "the other changes stay uncommitted")
            try expect(try !a.commitPaths(["dir"], author: author, device: "a"), "nothing new under dir")
        },

        TestCase("commitPathsRecordsADeletedFolder") { root in
            let cloud = try Cloud(root)
            let a = try cloud.device("a")
            try write(a, "dir/x.md", "x1")
            try a.commitAll(author: author, device: "a")
            try FileManager.default.removeItem(at: a.workTree.appendingPathComponent("dir"))

            try expect(try a.commitPaths(["dir"], author: author, device: "a"))

            try expectEqual(try log(a).first, "删除：x")
            let history = try a.history("dir/x.md")
            try expectEqual(try a.read(at: history.first!.commit, path: "dir/x.md"), nil)
            try expectEqual(String(decoding: try a.read(at: history.last!.commit, path: "dir/x.md")!, as: UTF8.self), "x1")
        },

        TestCase("deletingANoteThatWasNeverCommittedKeepsItsText") { root in
            let cloud = try Cloud(root)
            let a = try cloud.device("a")
            try write(a, "base.md", "b")
            try a.commitAll(author: author, device: "a")
            try write(a, "draft.md", "written a minute ago")
            let draft = a.workTree.appendingPathComponent("draft.md")

            // What the app does before deleting: keep a version of just this note.
            try a.commitPaths(["draft.md"], author: author, device: "a")
            try FileManager.default.removeItem(at: draft)
            try sync(a)

            let history = try a.history("draft.md")
            try expectEqual(history.map(\.message), ["删除：draft", "新建：draft"])
            try expectEqual(String(decoding: try a.read(at: history.last!.commit, path: "draft.md")!, as: UTF8.self), "written a minute ago")
        },

        TestCase("recoversFromInterruptedMerge") { root in
            let cloud = try Cloud(root)
            let b = try startConflictingMerge(cloud)
            // A sync of this app that died leaves its marker behind; that is what makes the merge ours to abort.
            try markSyncInProgress(b)

            // The merge is aborted. The two edits really do clash, so the sync then asks about them.
            let asked = try sync(b)
            try expectEqual(asked.pending.map(\.path), ["note.md"])
            try withRepo(b) { try expectEqual(git_repository_state($0), Int32(GIT_REPOSITORY_STATE_NONE.rawValue)) }
            try expect(!FileManager.default.fileExists(atPath: syncMarker(b).path))

            try sync(b, choices: ["note.md": .local])
            try expect(try !b.hasUnsyncedWork())
        },

        TestCase("leavesAnotherToolsUnfinishedMergeAlone") { root in
            let cloud = try Cloud(root)
            let b = try startConflictingMerge(cloud)
            let conflicted = try read(b, "note.md")

            let failure = syncFailure(b)
            try expect(failure != nil, "sync should refuse to touch a merge it did not start")
            try expect(failure?.message.contains("合并") == true, failure?.message ?? "")
            try withRepo(b) { try expectEqual(git_repository_state($0), Int32(GIT_REPOSITORY_STATE_MERGE.rawValue)) }
            try expectEqual(try read(b, "note.md"), conflicted)
            try expect(!FileManager.default.fileExists(atPath: syncMarker(b).path))
        },

        TestCase("waitsForAnotherProgramsIndexLock") { root in
            let cloud = try Cloud(root)
            let a = try cloud.device("a")
            try write(a, "note.md", "x")
            let lock = a.workTree.appendingPathComponent(".git/index.lock")
            try Data().write(to: lock)

            NotebookGit.indexLockWait = 0.3
            defer { NotebookGit.indexLockWait = 3 }
            let failure = syncFailure(a)
            try expect(failure != nil, "a lock that never goes away should stop the sync")
            try expect(failure?.message.contains("稍后再同步") == true, failure?.message ?? "")
            try expect(FileManager.default.fileExists(atPath: lock.path), "the other program's lock must stay")
            try expect(try a.hasLocalChanges(), "nothing may be committed while the lock is held")

            // The other program finishes while the sync is waiting.
            NotebookGit.indexLockWait = 5
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.4) { try? FileManager.default.removeItem(at: lock) }
            let result = try sync(a)
            try expect(result.pushed)
        },

        TestCase("pushesACommitMadeByAnotherToolAsIs") { root in
            let cloud = try Cloud(root)
            let a = try cloud.device("a")
            try write(a, "note.md", "written by an AI")
            try a.commitAll(author: Author(name: "AI", email: "ai@example.com"), device: "ai")
            let theirs = try a.history("note.md").first!.commit

            let result = try sync(a)

            try expect(result.pushed)
            try expectEqual(try log(a), ["新建：note"])
            try expectEqual(try cloud.device("c").history("note.md").map(\.commit), [theirs])
        },

        TestCase("mergesACommitMadeByAnotherToolWithoutRewritingIt") { root in
            let cloud = try Cloud(root)
            let a = try cloud.device("a")
            let b = try cloud.device("b")
            try write(a, "ai.md", "from the AI")
            try a.commitAll(author: Author(name: "AI", email: "ai@example.com"), device: "ai")
            let theirs = try a.history("ai.md").first!.commit
            try write(b, "other.md", "from the cloud")
            try sync(b)

            let result = try sync(a)

            try expect(result.pulled && result.pushed)
            try expectEqual(try read(a, "other.md"), "from the cloud")
            // Merge, never rebase: the other tool's commit keeps its identity and reaches the cloud untouched.
            try expectEqual(try cloud.device("c").history("ai.md").map(\.commit), [theirs])
        },

        TestCase("keepsAnIdentityThatIsAlreadyConfigured") { root in
            let cloud = try Cloud(root)
            let a = try cloud.device("a")
            try setConfig(a, "user.name", "Me")
            try setConfig(a, "user.email", "me@example.org")
            try write(a, "note.md", "x")
            try sync(a)

            try expectEqual(try configString(a, "user.name"), "Me")
            try expectEqual(try configString(a, "user.email"), "me@example.org")
        },

        TestCase("writesAnIdentityForOtherToolsWhenNoneIsConfigured") { root in
            let cloud = try Cloud(root)
            let a = try cloud.device("a")
            try expect(try configString(a, "user.name") == nil)
            try write(a, "note.md", "x")
            try sync(a)

            try expectEqual(try configString(a, "user.name"), "Tester")
            try expectEqual(try configString(a, "user.email"), "tester@example.com")
        },

        TestCase("unsyncedWorkIsDetected") { root in
            let cloud = try Cloud(root)
            let a = try cloud.device("a")
            try expect(try !a.hasUnsyncedWork())
            try write(a, "note.md", "x")
            try expect(try a.hasUnsyncedWork())
            try a.commitAll(author: author, device: "a")
            try expect(try a.hasUnsyncedWork())
            try sync(a)
            try expect(try !a.hasUnsyncedWork())
            try expectEqual(try configString(a, "branch.main.remote"), "origin")
        },

        TestCase("describesChanges") { _ in
            try expectEqual(NotebookGit.describeChanges(added: ["a.md"], changed: [], removed: []), "新建：a")
            try expectEqual(NotebookGit.describeChanges(added: [], changed: ["x/b.md"], removed: []), "编辑：b")
            try expectEqual(NotebookGit.describeChanges(added: [], changed: [], removed: ["c.txt"]), "删除：c.txt")
            try expectEqual(NotebookGit.describeChanges(added: ["b.md"], changed: [], removed: ["a.md"]), "重命名：a → b")
            try expectEqual(NotebookGit.describeChanges(added: ["x/b.md"], changed: [], removed: ["x/a.md"]), "重命名：a → b")
            try expectEqual(NotebookGit.describeChanges(added: ["工作/项目/读书笔记.md"], changed: [], removed: ["读书笔记.md"]), "移动：读书笔记 → 工作/项目")
            try expectEqual(NotebookGit.describeChanges(added: ["读书笔记.md"], changed: [], removed: ["工作/读书笔记.md"]), "移动：读书笔记 → 根目录")
            try expectEqual(NotebookGit.describeChanges(added: ["工作/b.md"], changed: [], removed: ["a.md"]), "重命名：a → 工作/b")
            try expectEqual(NotebookGit.describeChanges(added: ["b.md"], changed: [], removed: ["x/a.md"]), "重命名：a → b")
            try expectEqual(
                NotebookGit.describeChanges(
                    added: ["工作/会议记录/a.md", "工作/会议记录/img/b.png"], changed: [],
                    removed: ["会议记录/a.md", "会议记录/img/b.png"]),
                "移动：会议记录 → 工作"
            )
            try expectEqual(
                NotebookGit.describeChanges(
                    added: ["会议记录/a.md", "会议记录/b.md"], changed: [],
                    removed: ["工作/会议记录/a.md", "工作/会议记录/b.md"]),
                "移动：会议记录 → 根目录"
            )
            // A folder renamed in place, files moved out of a folder one by one, or a move with edits: not a folder move.
            try expectEqual(NotebookGit.describeChanges(added: ["y/a.md", "y/b.md"], changed: [], removed: ["x/a.md", "x/b.md"]), "更新 4 个文件：a、b")
            try expectEqual(NotebookGit.describeChanges(added: ["工作/a.md", "工作/b.md"], changed: [], removed: ["a.md", "b.md"]), "更新 4 个文件：a、b")
            try expectEqual(NotebookGit.describeChanges(added: ["新/a.md"], changed: ["c.md"], removed: ["旧/a.md"]), "更新 3 个文件：c、a")
            try expectEqual(
                NotebookGit.describeChanges(added: ["c.md", "d.md"], changed: ["a.md", "b.md"], removed: []),
                "更新 4 个文件：a、b、c 等"
            )
            try expect(NotebookGit.describeChanges(added: [], changed: [], removed: []) == nil)
        },

        TestCase("classifiesErrorsForPeople") { _ in
            func kind(_ message: String, code: Int32 = -1) -> SyncError.Kind {
                NotebookGit.classify(GitError(code: code, message: message)).kind
            }
            try expectEqual(kind("too many redirects or authentication replays"), .auth)
            try expectEqual(kind("unexpected http status code: 403"), .auth)
            try expectEqual(kind("x", code: GIT_EAUTH.rawValue), .auth)
            try expectEqual(kind("failed to resolve address for gitee.com: nodename nor servname provided"), .network)
            try expectEqual(kind("failed to connect to 10.0.0.1: Connection refused"), .network)
            try expectEqual(kind("unexpected http status code: 404"), .notFound)
            try expectEqual(kind("https://x/y.git: Repository not found"), .notFound)
            let certificate = NotebookGit.classify(GitError(code: GIT_ECERTIFICATE.rawValue, message: "the SSL certificate is invalid"))
            try expect(certificate.message.contains("安全证书"), certificate.message)
        },

        TestCase("trustsTheCertificatesOfMacOS") { _ in
            try expect(FileManager.default.fileExists(atPath: "/etc/ssl/cert.pem"))
            // Fails if the TLS library behind libgit2 stops accepting a certificate file.
            try expectEqual(gn_use_system_certificates(), 0)
        },

        // MARK: - A folder that was already the user's (design.md「用已有的仓库做笔记本」)

        TestCase("aFolderWithNoRemoteSavesAVersionAndUploadsNothing") { root in
            let git = try workingCopy(root.appendingPathComponent("mine"))
            git.writesIdentity = false
            try setConfig(git, "user.name", "Someone")
            try setConfig(git, "user.email", "someone@example.com")
            try write(git, "note.md", "hello")

            let result = try sync(git)
            try expect(result.committed, "the change is saved as a version")
            try expect(!result.pushed && !result.pulled, "there is nothing to upload")
            try expect(!FileManager.default.fileExists(atPath: git.workTree.appendingPathComponent(".git/refs/remotes").path),
                       "no remote-tracking refs are invented")
            try expect(!(try git.hasUnsyncedWork()), "a saved version is not \"unsynced\"")

            let again = try sync(git)
            try expect(!again.committed, "nothing changed, nothing saved")
        },

        TestCase("anUncommittedChangeIsUnsyncedEvenWithoutARemote") { root in
            let git = try workingCopy(root.appendingPathComponent("mine"))
            git.writesIdentity = false
            try setConfig(git, "user.name", "Someone")
            try setConfig(git, "user.email", "someone@example.com")
            try write(git, "note.md", "hello")
            try expect(try git.hasUnsyncedWork())
            try sync(git)
            try expect(!(try git.hasUnsyncedWork()))
            try write(git, "note.md", "hello again")
            try expect(try git.hasUnsyncedWork())
        },

        TestCase("aBranchWithAnUpstreamSyncsWithThatRemoteRatherThanOrigin") { root in
            let origin = try Cloud(root.appendingPathComponent("a"))
            let upstream = try Cloud(root.appendingPathComponent("b"))
            let device = try origin.device("device")
            try withRepo(device) { repo in
                var remote: OpaquePointer?
                try Git2.check(git_remote_create(&remote, repo, "upstream", upstream.url))
                git_remote_free(remote)
            }
            try setConfig(device, "branch.main.remote", "upstream")
            try setConfig(device, "branch.main.merge", "refs/heads/main")

            try write(device, "note.md", "from the device")
            let result = try sync(device)
            try expect(result.pushed)
            try expect(try upstream.device("check-upstream").history("note.md").isEmpty == false, "the version reached the upstream")
            try expect(try origin.device("check-origin").history("note.md").isEmpty, "origin was left alone")
        },

        TestCase("theCommitNameComesFromTheFolderThenFromThisMac") { root in
            let saved = NotebookGit.globalConfigPath
            defer { NotebookGit.globalConfigPath = saved }

            let git = try workingCopy(root.appendingPathComponent("mine"))
            NotebookGit.globalConfigPath = root.appendingPathComponent("no-such-file")
            try expect(git.localAuthor() == nil, "nowhere to take a name from")

            try setConfig(git, "user.name", "Folder Name")
            try expect(git.localAuthor() == nil, "a name without an email is not enough")
            try setConfig(git, "user.email", "folder@example.com")
            try expectEqual(git.localAuthor(), Author(name: "Folder Name", email: "folder@example.com"))

            // A folder that was set up elsewhere still gets the machine's name and email.
            let bare = try workingCopy(root.appendingPathComponent("bare"))
            let global = root.appendingPathComponent("gitconfig")
            try "[user]\n\tname = This Mac\n\temail = mac@example.com\n".write(to: global, atomically: true, encoding: .utf8)
            NotebookGit.globalConfigPath = global
            try expectEqual(bare.localAuthor(), Author(name: "This Mac", email: "mac@example.com"))
        },

        TestCase("aWorkingCopyPushesToItsOwnRemoteWithoutBeingConfigured") { root in
            let cloud = try Cloud(root)
            let git = try workingCopy(root.appendingPathComponent("mine"))
            git.writesIdentity = false
            try setConfig(git, "user.name", "Someone")
            try setConfig(git, "user.email", "someone@example.com")
            try withRepo(git) { repo in
                var remote: OpaquePointer?
                try Git2.check(git_remote_create(&remote, repo, "origin", cloud.url))
                git_remote_free(remote)
            }
            // libgit2's default branch name may not be the one the cloud starts on.
            try withRepo(git) { repo in
                var head: OpaquePointer?
                try Git2.check(git_reference_lookup(&head, repo, "HEAD"))
                let target = git_reference_symbolic_target(head).map { String(cString: $0) }
                git_reference_free(head)
                if target != "refs/heads/main" { try Git2.check(git_repository_set_head(repo, "refs/heads/main")) }
            }
            let before = try String(contentsOf: git.workTree.appendingPathComponent(".git/config"), encoding: .utf8)

            try write(git, "note.md", "from the folder")
            let result = try git.sync(credentials: nil, authentication: .thisMac, author: author, device: "mac")
            try expect(result.committed && result.pushed)
            try expect(!(try git.hasUnsyncedWork()))
            // The version is in the cloud.
            let check = try cloud.device("check")
            try expectEqual(try check.history("note.md").count, 1)
            // Nothing was added to the folder's own settings: no name, no upstream.
            try expectEqual(try String(contentsOf: git.workTree.appendingPathComponent(".git/config"), encoding: .utf8), before)
        },

        TestCase("asksTheSystemGitForItsStoredCredential") { root in
            try expectEqual(SystemGit.query(for: "https://gitee.com/u/r.git"),
                           "protocol=https\nhost=gitee.com\npath=u/r.git\n\n")
            try expectEqual(SystemGit.query(for: "https://someone@gitee.com:8443/u/r.git"),
                           "protocol=https\nhost=gitee.com:8443\nusername=someone\npath=u/r.git\n\n")
            try expect(SystemGit.query(for: "git@gitee.com:u/r.git") == nil, "an SSH address is not asked about")
            let parsed = SystemGit.parse("username=a\npassword=b\n")
            try expectEqual(parsed?.username, "a")
            try expectEqual(parsed?.password, "b")
            try expect(SystemGit.parse("username=a\npassword=\n") == nil)

            // The same ask the app makes, against a Git that stores credentials in a file.
            guard SystemGit.executable() != nil else { return }
            let home = root.appendingPathComponent("home")
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            let store = root.appendingPathComponent("creds")
            try "https://someone:secret@example.com\n".write(to: store, atomically: true, encoding: .utf8)
            try "[credential]\n\thelper = store --file=\(store.path)\n".write(
                to: home.appendingPathComponent(".gitconfig"), atomically: true, encoding: .utf8)
            let environment = ["HOME": home.path, "GIT_CONFIG_NOSYSTEM": "1"]
            guard case .credentials(let found) = SystemGit.credentials(for: "https://example.com/notes.git", environment: environment) else {
                throw TestFailure(description: "nothing came back from the system Git")
            }
            try expectEqual(found.username, "someone")
            try expectEqual(found.password, "secret")
            // Another host has nothing stored: the app must hear "no", not a hang.
            guard case .none = SystemGit.credentials(for: "https://example.org/notes.git", environment: environment) else {
                throw TestFailure(description: "a credential appeared for a host that has none")
            }
        },

        TestCase("sshAddressesAreToldApartFromTheOthers") { _ in
            try expect(TransferContext.isSSH("git@gitee.com:shitoupapa/skills.git"))
            try expect(TransferContext.isSSH("ssh://git@gitee.com/shitoupapa/skills.git"))
            try expect(!TransferContext.isSSH("https://gitee.com/shitoupapa/skills.git"))
            try expect(!TransferContext.isSSH("file:///tmp/x.git"))
            try expect(!TransferContext.isSSH("/tmp/x.git"))
            try expectEqual(NotebookGit.host(of: "git@gitee.com:shitoupapa/skills.git"), "gitee.com")
            try expectEqual(NotebookGit.host(of: "ssh://git@github.com:22/leon-mason/jitnote.git"), "github.com")
        },

        TestCase("aRefusedSshLoginSaysWhatToDo") { _ in
            let url = "git@gitee.com:shitoupapa/skills.git"
            let unknownHost = NotebookGit.classifySSH(GitError(code: GIT_ECERTIFICATE.rawValue, message: "invalid or unknown remote ssh hostkey"), url: url)
            try expectEqual(unknownHost?.kind, .network)
            try expect(unknownHost?.message.contains("还没连过「gitee.com」") == true, unknownHost?.message ?? "")
            let noKey = NotebookGit.classifySSH(GitError(code: GIT_EAUTH.rawValue, message: "no error"), url: url)
            try expectEqual(noKey?.kind, .auth)
            try expect(noKey?.message.contains("终端") == true, noKey?.message ?? "")
            // Errors from anywhere else keep the ordinary wording.
            try expect(NotebookGit.classifySSH(GitError(code: GIT_ENOTFOUND.rawValue, message: "x"), url: url) == nil)
            try expect(NotebookGit.classifySSH(GitError(code: GIT_EAUTH.rawValue, message: "x"), url: nil) == nil)
        },

        TestCase("openingAWorkingCopyChangesNoneOfItsFilesOrSettings") { root in
            let folder = root.appendingPathComponent("mine")
            let git = try workingCopy(folder)
            try setConfig(git, "user.name", "Someone")
            try setConfig(git, "user.email", "someone@example.com")
            try write(git, "note.md", "hello")
            try sync(git)
            try withRepo(git) { repo in
                var remote: OpaquePointer?
                try Git2.check(git_remote_create(&remote, repo, "origin", "https://example.com/mine.git"))
                git_remote_free(remote)
            }

            let config = try String(contentsOf: folder.appendingPathComponent(".git/config"), encoding: .utf8)
            let note = try String(contentsOf: folder.appendingPathComponent("note.md"), encoding: .utf8)
            let opened = NotebookGit(workTree: folder)
            try expectEqual(try opened.originUrl(), "https://example.com/mine.git")
            _ = try opened.localAuthor()
            _ = try opened.hasUnsyncedWork()
            try expectEqual(try String(contentsOf: folder.appendingPathComponent(".git/config"), encoding: .utf8), config)
            try expectEqual(try String(contentsOf: folder.appendingPathComponent("note.md"), encoding: .utf8), note)
        },
    ]
}
