import Foundation

struct WorkingFolder: Codable, Equatable, Identifiable {
    let path: String
    let identity: ProjectFolderIdentity

    init?(url: URL) {
        guard url.isFileURL else { return nil }
        let canonical = url.standardizedFileURL.resolvingSymlinksInPath()
        guard let identity = ProjectFolderIdentity(canonical) else { return nil }
        self.path = canonical.path
        self.identity = identity
    }

    var id: String { path }
    var url: URL { URL(fileURLWithPath: path, isDirectory: true) }
    var name: String { url.lastPathComponent }
    var isAvailable: Bool { ProjectFolderIdentity(url) == identity }
}

struct WorkingProject: Codable, Equatable, Identifiable {
    let id: UUID
    private(set) var name: String
    private(set) var folders: [WorkingFolder]
    private var selectedFolderPath: String

    init?(name: String, folders: [WorkingFolder]) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let folders = Self.uniqueFolders(folders)
        guard !name.isEmpty, let first = folders.first else { return nil }
        self.id = UUID()
        self.name = name
        self.folders = folders
        self.selectedFolderPath = first.path
    }

    var selectedFolder: WorkingFolder? {
        folders.first { $0.path == selectedFolderPath }
    }

    @discardableResult
    mutating func selectFolder(_ folder: WorkingFolder) -> Bool {
        guard folders.contains(folder), folder.isAvailable else { return false }
        selectedFolderPath = folder.path
        return true
    }

    @discardableResult
    mutating func update(name: String, folders: [WorkingFolder]) -> Bool {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let folders = Self.uniqueFolders(folders)
        guard !name.isEmpty, let first = folders.first else { return false }
        self.name = name
        self.folders = folders
        if selectedFolder == nil { selectedFolderPath = first.path }
        return true
    }

    private static func uniqueFolders(_ folders: [WorkingFolder]) -> [WorkingFolder] {
        var unique: [WorkingFolder] = []
        for folder in folders where !unique.contains(where: { $0.path == folder.path || $0.identity == folder.identity }) {
            unique.append(folder)
        }
        return unique
    }
}

struct WorkingProjects {
    static let storageKey = "WorkingProjects"

    private(set) var projects: [WorkingProject]

    init(data: Data = Data()) {
        projects = (try? JSONDecoder().decode([WorkingProject].self, from: data)) ?? []
    }

    var data: Data {
        (try? JSONEncoder().encode(projects)) ?? Data()
    }

    mutating func save(_ project: WorkingProject) {
        if let index = projects.firstIndex(where: { $0.id == project.id }) {
            projects[index] = project
        } else {
            projects.insert(project, at: 0)
        }
    }
}
