import Foundation
import Testing
@testable import InterleaveMac

struct WorkingProjectsTests {
    @Test
    func storesNamedProjectAndSelectedFolderAcrossRelaunch() throws {
        let root = try temporaryWorkingFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let api = try workingFolder("API", under: root)
        let web = try workingFolder("Web", under: root)
        let alias = root.appendingPathComponent("Linked API")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: api.url)
        let sameFolder = try #require(WorkingFolder(url: alias))

        var project = try #require(WorkingProject(name: "  Release Planner  ", folders: [api, web, sameFolder]))
        #expect(project.name == "Release Planner")
        #expect(project.folders == [api, web])
        #expect(project.selectedFolder == api)
        let selected = project.selectFolder(web)
        #expect(selected)

        let suite = "WorkingProjectsTests." + UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        var catalog = WorkingProjects()
        catalog.save(project)
        preferences.set(catalog.data, forKey: WorkingProjects.storageKey)
        let saved = try #require(preferences.data(forKey: WorkingProjects.storageKey))
        #expect(WorkingProjects(data: saved).projects == [project])
        #expect(WorkingProjects(data: saved).projects.first?.selectedFolder == web)
    }

    @Test
    func keepsMissingOrReplacedFolderSelectedUntilUserChoosesAnother() throws {
        let root = try temporaryWorkingFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let api = try workingFolder("API", under: root)
        let web = try workingFolder("Web", under: root)
        var project = try #require(WorkingProject(name: "Example", folders: [api, web]))

        try FileManager.default.moveItem(at: api.url, to: root.appendingPathComponent("Original API"))
        #expect(project.selectedFolder == api)
        #expect(project.selectedFolder?.isAvailable == false)

        let replacement = try workingFolder("API", under: root)
        #expect(replacement.identity != api.identity)
        #expect(project.selectedFolder?.isAvailable == false)
        let selectedReplacement = project.selectFolder(replacement)
        #expect(!selectedReplacement)
        let selected = project.selectFolder(web)
        #expect(selected)
        #expect(project.selectedFolder == web)
    }

    @Test
    func canUpdateTheFolderListWhileRetainingTheSelectionByPath() throws {
        let root = try temporaryWorkingFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let api = try workingFolder("API", under: root)
        let web = try workingFolder("Web", under: root)
        let docs = try workingFolder("Docs", under: root)
        var project = try #require(WorkingProject(name: "Example", folders: [api, web]))
        let selected = project.selectFolder(web)
        #expect(selected)

        var catalog = WorkingProjects()
        catalog.save(project)
        let originalID = project.id
        let renamed = project.update(name: "  Renamed example ", folders: [docs, web, web])
        #expect(renamed)
        #expect(project.id == originalID)
        #expect(project.name == "Renamed example")
        #expect(project.folders == [docs, web])
        #expect(project.selectedFolder == web)
        let removed = project.update(name: project.name, folders: [docs])
        #expect(removed)
        #expect(project.selectedFolder == docs)
        let updated = project
        let acceptedEmptyName = project.update(name: "", folders: [web])
        #expect(!acceptedEmptyName)
        let acceptedEmptyFolders = project.update(name: "Another name", folders: [])
        #expect(!acceptedEmptyFolders)
        #expect(project == updated)
        catalog.save(project)
        #expect(catalog.projects == [project])
    }

    @Test
    func rejectsInvalidFolderAndProjectInputs() throws {
        let root = try temporaryWorkingFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = try workingFolder("API", under: root)
        let file = root.appendingPathComponent("README.txt")
        try Data().write(to: file)
        #expect(WorkingFolder(url: file) == nil)
        #expect(WorkingFolder(url: root.appendingPathComponent("Missing")) == nil)
        #expect(WorkingProject(name: "  ", folders: [folder]) == nil)
        #expect(WorkingProject(name: "Example", folders: []) == nil)
        #expect(WorkingProjects(data: Data("corrupt preference".utf8)).projects.isEmpty)
    }

    private func temporaryWorkingFolder() throws -> URL {
        let parent = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        return try createFixtureDirectory(parent.appendingPathComponent(UUID().uuidString, isDirectory: true))
    }

    private func workingFolder(_ name: String, under parent: URL) throws -> WorkingFolder {
        let url = try createFixtureDirectory(parent.appendingPathComponent(name, isDirectory: true))
        return try #require(WorkingFolder(url: url))
    }
}
