import Foundation
import Testing

#if canImport(PcodeMobile)
@testable import PcodeMobile
#else
@testable import Pcode
#endif

@MainActor private final class FakeBackend: SiriPromptBackend {
    var known: [ProjectEntity]
    private(set) var started: [(prompt: String, project: String, show: Bool)] = []

    init(_ known: [ProjectEntity]) { self.known = known }

    func projects() async throws -> [ProjectEntity] { known }

    func start(_ prompt: String, in project: ProjectEntity, show: Bool) async throws -> String {
        started.append((prompt, project.id, show))
        return "Started in \(project.name)."
    }
}

@MainActor struct SiriPromptServiceTests {
    private nonisolated static func project(_ path: String) -> ProjectEntity {
        ProjectEntity(id: path, name: String(path.split(separator: "/").last ?? ""), location: path)
    }

    private let projects = ["/p/pcode-docs", "/p/pcode", "/p/My-App", "/work/Caf\u{e9}", "/work/retry_tests"].map(project)

    private func names(_ spoken: String) -> [String] {
        SiriPromptService.matches(for: spoken, in: projects).map(\.name)
    }

    @Test func aWholeNameBeatsLongerOnes() {
        #expect(names("pcode") == ["pcode"])
        #expect(names("PCODE") == ["pcode"])
        #expect(names("p code") == ["pcode"])
    }

    @Test func partOfANameListsAllItCanMeanLastUsedFirst() {
        #expect(names("pco") == ["pcode-docs", "pcode"])
        #expect(names("docs") == ["pcode-docs"])
    }

    @Test func aNameIsFoundTheWayItIsSaid() {
        #expect(names("my app") == ["My-App"])
        #expect(names("cafe") == ["Caf\u{e9}"])
        #expect(names("tests retry") == ["retry_tests"])
    }

    @Test func aFolderIsTheLastResort() {
        #expect(names("work") == ["Caf\u{e9}", "retry_tests"])
        #expect(names("nothing like it").isEmpty)
    }

    @Test func savedProjectsKeepTheirOrderAndMissingOnesGo() async throws {
        let service = SiriPromptService(backend: FakeBackend(projects))
        let found = try await service.projects(withIDs: ["/p/pcode", "/gone", "/p/pcode-docs"])
        #expect(found.map(\.id) == ["/p/pcode", "/p/pcode-docs"])
    }

    @Test func aPromptGoesToItsProjectTrimmed() async throws {
        let backend = FakeBackend(projects)
        let said = try await SiriPromptService(backend: backend).start("  Fix the flaky tests\n", in: projects[1])
        #expect(said == "Started in pcode.")
        #expect(backend.started.map(\.prompt) == ["Fix the flaky tests"])
        #expect(backend.started.map(\.project) == ["/p/pcode"])
        #expect(backend.started.map(\.show) == [false])
    }

    @Test func anEmptyPromptStartsNothing() async {
        let backend = FakeBackend(projects)
        await #expect(throws: SiriPromptError.emptyText) {
            try await SiriPromptService(backend: backend).start(" \n", in: projects[1])
        }
        #expect(backend.started.isEmpty)
    }
}
