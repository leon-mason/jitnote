import Foundation

enum Provider: String, Codable, CaseIterable, Identifiable {
    case github = "GITHUB"
    case gitee = "GITEE"
    case other = "OTHER"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .github: "GitHub"
        case .gitee: "Gitee"
        case .other: "其他 Git 服务"
        }
    }

    /// Whether the app can create repositories on this host through its API.
    var canCreateRepos: Bool { self != .other }
}

/// A connected cloud account. Its token lives in the Keychain, see `TokenVault`.
struct Account: Codable, Identifiable, Equatable {
    let id: String
    let provider: Provider
    /// Platform login; also the HTTPS user name.
    let login: String
    /// Email written into commits.
    let email: String
    let createdAt: Int64
}

/// Where a notebook comes from. Cloud notebooks live in a connected account and sync with its token;
/// a local folder is one the user already has on this Mac and manages with their own tools
/// (design.md「用已有的仓库做笔记本」). The two differ in who commits, how the remote is authed, and
/// what removing the notebook does to the folder.
enum NotebookKind: String, Codable {
    case cloud = "CLOUD"
    case localFolder = "LOCAL_FOLDER"
}

struct Notebook: Codable, Identifiable, Equatable, Hashable {
    let id: String
    var name: String
    var kind: NotebookKind = .cloud
    /// The account a cloud notebook belongs to. nil for a local folder, which has no account.
    let accountId: String?
    /// Where the notebook is downloaded from. For a cloud notebook this is what it was made from. For a
    /// local folder it is what the folder itself says (nil when it has no remote); it is only shown and
    /// checked when the folder is found again — syncing follows whatever the folder is set up for.
    let remoteUrl: String?
    /// Working copy directory name under the app's notebooks folder.
    let dir: String
    let createdAt: Int64
    var lastSyncAt: Int64?
    var lastSyncError: String?
    /// Where the working copy is, as an absolute path, for notebooks made with a chosen or default place
    /// of their own (`NotebookFolders`). nil for the first notebooks: those live under the app's folder, in `dir`.
    /// Never changed after the notebook is created.
    var folderPath: String?
    /// The user picked this place instead of the default one. Removing the notebook then leaves the
    /// folder and everything in it alone. Always true for a local folder.
    var folderChosen = false
}

extension Notebook {
    /// Notebooks saved by earlier versions have neither `folderPath` nor `folderChosen`, neither `kind`,
    /// and a local folder did not exist: a record without `kind` is a cloud notebook.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        kind = (try? c.decodeIfPresent(NotebookKind.self, forKey: .kind)) ?? .cloud
        accountId = try c.decodeIfPresent(String.self, forKey: .accountId)
        remoteUrl = try c.decodeIfPresent(String.self, forKey: .remoteUrl)
        dir = try c.decode(String.self, forKey: .dir)
        createdAt = try c.decode(Int64.self, forKey: .createdAt)
        lastSyncAt = try c.decodeIfPresent(Int64.self, forKey: .lastSyncAt)
        lastSyncError = try c.decodeIfPresent(String.self, forKey: .lastSyncError)
        folderPath = try c.decodeIfPresent(String.self, forKey: .folderPath)
        folderChosen = try c.decodeIfPresent(Bool.self, forKey: .folderChosen) ?? false
    }
}

enum NoteSort: String, Codable, CaseIterable, Identifiable {
    case modifiedDesc = "MODIFIED_DESC"
    case modifiedAsc = "MODIFIED_ASC"
    case titleAsc = "TITLE_ASC"
    case titleDesc = "TITLE_DESC"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .modifiedDesc: "修改时间（新的在前）"
        case .modifiedAsc: "修改时间（旧的在前）"
        case .titleAsc: "名称（A → Z）"
        case .titleDesc: "名称（Z → A）"
        }
    }
}

/// How a note opens: in the editor, or read-only.
enum ViewMode: String, Codable {
    case edit = "EDIT"
    case preview = "PREVIEW"
}

/// The app's own small state, kept as one JSON file (same fields as on Android, minus the token).
struct AppState: Codable, Equatable {
    var accounts: [Account] = []
    var notebooks: [Notebook] = []
    /// The notebook the main window shows; the first one when unset or removed.
    var currentNotebookId: String?
    var fileSort: NoteSort = .titleAsc
    /// Open folders of the file tree, per notebook id.
    var expandedFolders: [String: Set<String>] = [:]
    var defaultViewMode: ViewMode = .edit
    /// List files and folders starting with "." (never .git), see `NoteIndex.isHidden`.
    var showHiddenFiles = false
    /// Sync the current notebook when the app comes to the foreground. Off by default. See design.md「同步规则」.
    var syncOnLaunch = false
    /// Last successful check for a new app version, see `AppUpdates`.
    var lastUpdateCheckAt: Int64?

    var currentNotebook: Notebook? {
        notebooks.first { $0.id == currentNotebookId } ?? notebooks.first
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        accounts = try c.decodeIfPresent([Account].self, forKey: .accounts) ?? []
        notebooks = try c.decodeIfPresent([Notebook].self, forKey: .notebooks) ?? []
        currentNotebookId = try c.decodeIfPresent(String.self, forKey: .currentNotebookId)
        fileSort = (try? c.decodeIfPresent(NoteSort.self, forKey: .fileSort)) ?? .titleAsc
        expandedFolders = try c.decodeIfPresent([String: Set<String>].self, forKey: .expandedFolders) ?? [:]
        defaultViewMode = (try? c.decodeIfPresent(ViewMode.self, forKey: .defaultViewMode)) ?? .edit
        showHiddenFiles = try c.decodeIfPresent(Bool.self, forKey: .showHiddenFiles) ?? false
        syncOnLaunch = try c.decodeIfPresent(Bool.self, forKey: .syncOnLaunch) ?? false
        lastUpdateCheckAt = try c.decodeIfPresent(Int64.self, forKey: .lastUpdateCheckAt)
    }
}

func nowMillis() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }
