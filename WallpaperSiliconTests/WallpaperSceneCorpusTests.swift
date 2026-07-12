import Foundation
import UniformTypeIdentifiers
import XCTest
@testable import WallpaperSilicon

final class WallpaperSceneCorpusTests: XCTestCase {
    private static let batchCount = 16

    func testExampleScenesBatch0() async throws { try await runBatch(0) }
    func testExampleScenesBatch1() async throws { try await runBatch(1) }
    func testExampleScenesBatch2() async throws { try await runBatch(2) }
    func testExampleScenesBatch3() async throws { try await runBatch(3) }
    func testExampleScenesBatch4() async throws { try await runBatch(4) }
    func testExampleScenesBatch5() async throws { try await runBatch(5) }
    func testExampleScenesBatch6() async throws { try await runBatch(6) }
    func testExampleScenesBatch7() async throws { try await runBatch(7) }
    func testExampleScenesBatch8() async throws { try await runBatch(8) }
    func testExampleScenesBatch9() async throws { try await runBatch(9) }
    func testExampleScenesBatch10() async throws { try await runBatch(10) }
    func testExampleScenesBatch11() async throws { try await runBatch(11) }
    func testExampleScenesBatch12() async throws { try await runBatch(12) }
    func testExampleScenesBatch13() async throws { try await runBatch(13) }
    func testExampleScenesBatch14() async throws { try await runBatch(14) }
    func testExampleScenesBatch15() async throws { try await runBatch(15) }

    private func runBatch(_ batchIndex: Int) async throws {
        executionTimeAllowance = 600
        let repositoryRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let examplesRoot = repositoryRoot.appendingPathComponent("examples", isDirectory: true)
        let allProjectFiles = try discoverProjectFiles(under: examplesRoot)
        XCTAssertFalse(allProjectFiles.isEmpty, "No example project.json files were discovered")
        let projectFiles = allProjectFiles.enumerated().compactMap { offset, file in
            offset % Self.batchCount == batchIndex ? file : nil
        }

        var results: [SceneShaderCorpusResult] = []
        var discoveryFailures: [SceneShaderCorpusResult] = []

        for projectFile in projectFiles {
            let folder = projectFile.deletingLastPathComponent()
            do {
                let project = try WallpaperProjectLoader.loadProject(at: folder)
                guard project.kind == .scene || project.kind == .preset else { continue }
                let model = await MainActor.run { SceneWallpaperModel() }
                let result = await model.validateShaderCorpus(project: project)
                results.append(result)
                print(
                    "[SceneCorpus] \(result.succeeded ? "PASS" : "FAIL") "
                        + "\(folder.lastPathComponent): \(result.compiledPassCount)/\(result.passCount) passes")
            } catch {
                discoveryFailures.append(SceneShaderCorpusResult(
                    projectPath: folder.path,
                    title: folder.lastPathComponent,
                    passCount: 0,
                    compiledPassCount: 0,
                    failures: [],
                    loadFailure: error.localizedDescription))
            }
        }
        results.append(contentsOf: discoveryFailures)

        let reportData = try JSONEncoder.prettyPrinted.encode(results)
        let attachment = XCTAttachment(
            data: reportData,
            uniformTypeIdentifier: UTType.json.identifier)
        attachment.name = "Wallpaper-Silicon-Scene-Corpus-Batch-\(batchIndex).json"
        attachment.lifetime = .keepAlways
        add(attachment)

        let failures = results.filter { !$0.succeeded }
        let totalPasses = results.reduce(0) { $0 + $1.passCount }
        let compiledPasses = results.reduce(0) { $0 + $1.compiledPassCount }
        let summary = failures.prefix(80).map { result in
            let relativePath = result.projectPath.replacingOccurrences(
                of: repositoryRoot.path + "/", with: "")
            if let loadFailure = result.loadFailure {
                return "\(relativePath): load failed: \(loadFailure)"
            }
            return result.failures.prefix(5).map { failure in
                "\(relativePath) :: \(failure.effect) pass \(failure.passIndex) "
                    + "[\(failure.shaderName)]: \(failure.message)"
            }.joined(separator: "\n")
        }.joined(separator: "\n")

        XCTAssertTrue(
            failures.isEmpty,
            "Batch \(batchIndex + 1)/\(Self.batchCount): compiled "
                + "\(compiledPasses)/\(totalPasses) shader passes across "
                + "\(results.count) example scenes. \(failures.count) scenes failed.\n\(summary)")
    }

    private func discoverProjectFiles(under root: URL) throws -> [URL] {
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]) else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        var files: [URL] = []
        for case let url as URL in enumerator where url.lastPathComponent == "project.json" {
            files.append(url)
        }
        return files.sorted { $0.path < $1.path }
    }
}

private extension JSONEncoder {
    static var prettyPrinted: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return encoder
    }
}
