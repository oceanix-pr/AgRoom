import CoreGraphics
import CoreText
import Foundation
import Testing
import zlib
@testable import AgRoomCore

// MARK: - Synthetic Document Builders (In-Process, Zero External Tools)

private enum SyntheticZipBuilder {
    static func build(entries: [(name: String, data: Data, compress: Bool, flags: UInt16, corruptCRC: Bool)]) -> Data {
        var archive = Data()
        var centralDirectory = Data()
        for entry in entries {
            let localOffset = UInt32(archive.count)
            let nameData = Data(entry.name.utf8)
            var crc = entry.data.withUnsafeBytes { raw -> UInt32 in
                guard let base = raw.bindMemory(to: Bytef.self).baseAddress else { return 0 }
                return UInt32(zlib.crc32(0, base, uInt(entry.data.count)))
            }
            if entry.corruptCRC { crc ^= 0xdeadbeef }
            let payload: Data
            let method: UInt16
            if entry.compress {
                payload = deflateRaw(entry.data)
                method = 8
            } else {
                payload = entry.data
                method = 0
            }

            // Local File Header
            appendUInt32LE(&archive, 0x04034b50)
            appendUInt16LE(&archive, 20)
            appendUInt16LE(&archive, entry.flags)
            appendUInt16LE(&archive, method)
            appendUInt16LE(&archive, 0)
            appendUInt16LE(&archive, 0)
            appendUInt32LE(&archive, crc)
            appendUInt32LE(&archive, UInt32(payload.count))
            appendUInt32LE(&archive, UInt32(entry.data.count))
            appendUInt16LE(&archive, UInt16(nameData.count))
            appendUInt16LE(&archive, 0)
            archive.append(nameData)
            archive.append(payload)

            // Central Directory Header
            appendUInt32LE(&centralDirectory, 0x02014b50)
            appendUInt16LE(&centralDirectory, 20)
            appendUInt16LE(&centralDirectory, 20)
            appendUInt16LE(&centralDirectory, entry.flags)
            appendUInt16LE(&centralDirectory, method)
            appendUInt16LE(&centralDirectory, 0)
            appendUInt16LE(&centralDirectory, 0)
            appendUInt32LE(&centralDirectory, crc)
            appendUInt32LE(&centralDirectory, UInt32(payload.count))
            appendUInt32LE(&centralDirectory, UInt32(entry.data.count))
            appendUInt16LE(&centralDirectory, UInt16(nameData.count))
            appendUInt16LE(&centralDirectory, 0)
            appendUInt16LE(&centralDirectory, 0)
            appendUInt16LE(&centralDirectory, 0)
            appendUInt16LE(&centralDirectory, 0)
            appendUInt32LE(&centralDirectory, 0)
            appendUInt32LE(&centralDirectory, localOffset)
            centralDirectory.append(nameData)
        }
        let cdOffset = UInt32(archive.count)
        let cdSize = UInt32(centralDirectory.count)
        archive.append(centralDirectory)

        // End of Central Directory
        appendUInt32LE(&archive, 0x06054b50)
        appendUInt16LE(&archive, 0)
        appendUInt16LE(&archive, 0)
        appendUInt16LE(&archive, UInt16(entries.count))
        appendUInt16LE(&archive, UInt16(entries.count))
        appendUInt32LE(&archive, cdSize)
        appendUInt32LE(&archive, cdOffset)
        appendUInt16LE(&archive, 0)
        return archive
    }

    private static func deflateRaw(_ input: Data) -> Data {
        var stream = z_stream()
        _ = deflateInit2_(&stream, Z_DEFAULT_COMPRESSION, Z_DEFLATED, -MAX_WBITS, 8, Z_DEFAULT_STRATEGY,
                          ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        defer { deflateEnd(&stream) }
        var out = Data(count: max(64, input.count + 128))
        let outCount = out.count
        var produced = 0
        input.withUnsafeBytes { inBytes in
            out.withUnsafeMutableBytes { outBytes in
                stream.next_in = UnsafeMutablePointer(mutating: inBytes.bindMemory(to: Bytef.self).baseAddress)
                stream.avail_in = uInt(input.count)
                stream.next_out = outBytes.bindMemory(to: Bytef.self).baseAddress
                stream.avail_out = uInt(outCount)
                _ = deflate(&stream, Z_FINISH)
                produced = Int(stream.total_out)
            }
        }
        return out.prefix(produced)
    }

    private static func appendUInt16LE(_ data: inout Data, _ value: UInt16) {
        data.append(UInt8(value & 0xff))
        data.append(UInt8((value >> 8) & 0xff))
    }

    private static func appendUInt32LE(_ data: inout Data, _ value: UInt32) {
        data.append(UInt8(value & 0xff))
        data.append(UInt8((value >> 8) & 0xff))
        data.append(UInt8((value >> 16) & 0xff))
        data.append(UInt8((value >> 24) & 0xff))
    }

    static func samplePPTX() -> Data {
        let contentTypes = #"<?xml version="1.0" encoding="UTF-8"?><Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"></Types>"#
        // Deliberately order slide2 before slide1 in presentation.xml to verify canonical ordering.
        let presentation = #"""
        <?xml version="1.0" encoding="UTF-8"?>
        <p:presentation xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
          <p:sldIdLst>
            <p:sldId id="256" r:id="rId2"/>
            <p:sldId id="257" r:id="rId1"/>
          </p:sldIdLst>
        </p:presentation>
        """#
        let presRels = #"""
        <?xml version="1.0" encoding="UTF-8"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
          <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/slide" Target="slides/slide1.xml"/>
          <Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/slide" Target="slides/slide2.xml"/>
        </Relationships>
        """#
        let slide2 = #"""
        <?xml version="1.0" encoding="UTF-8"?>
        <p:sld xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main" xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" xmlns:c="http://schemas.openxmlformats.org/drawingml/2006/chart">
          <p:cSld><p:spTree>
            <p:sp><p:txBody><a:p><a:r><a:t>Developer Community V19 Cover</a:t></a:r></a:p></p:txBody></p:sp>
            <p:pic/>
            <c:chart/>
          </p:spTree></p:cSld>
        </p:sld>
        """#
        let slide2Rels = #"""
        <?xml version="1.0" encoding="UTF-8"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
          <Relationship Id="rIdN1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/notesSlide" Target="../notesSlides/notesSlide2.xml"/>
        </Relationships>
        """#
        let notesSlide2 = #"""
        <?xml version="1.0" encoding="UTF-8"?>
        <p:notes xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main" xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main">
          <p:cSld><p:spTree><p:sp><p:txBody><a:p><a:r><a:t>Presenter reminder: verify Q4 metrics.</a:t></a:r></a:p></p:txBody></p:sp></p:spTree></p:cSld>
        </p:notes>
        """#
        let slide1 = #"""
        <?xml version="1.0" encoding="UTF-8"?>
        <p:sld xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main" xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main">
          <p:cSld><p:spTree>
            <p:sp><p:txBody><a:p><a:r><a:t>Roadmap Metrics</a:t></a:r></a:p></p:txBody></p:sp>
            <a:tbl>
              <a:tr>
                <a:tc><a:txBody><a:p><a:r><a:t>Quarter</a:t></a:r></a:p></a:txBody></a:tc>
                <a:tc><a:txBody><a:p><a:r><a:t>Target</a:t></a:r></a:p></a:txBody></a:tc>
              </a:tr>
              <a:tr>
                <a:tc><a:txBody><a:p><a:r><a:t>Q4</a:t></a:r></a:p></a:txBody></a:tc>
                <a:tc><a:txBody><a:p><a:r><a:t>1200 devs</a:t></a:r></a:p></a:txBody></a:tc>
              </a:tr>
            </a:tbl>
          </p:spTree></p:cSld>
        </p:sld>
        """#
        return build(entries: [
            ("[Content_Types].xml", Data(contentTypes.utf8), true, 0, false),
            ("ppt/presentation.xml", Data(presentation.utf8), true, 0, false),
            ("ppt/_rels/presentation.xml.rels", Data(presRels.utf8), false, 0, false),
            ("ppt/slides/slide1.xml", Data(slide1.utf8), true, 0, false),
            ("ppt/slides/slide2.xml", Data(slide2.utf8), true, 0, false),
            ("ppt/slides/_rels/slide2.xml.rels", Data(slide2Rels.utf8), true, 0, false),
            ("ppt/notesSlides/notesSlide2.xml", Data(notesSlide2.utf8), true, 0, false),
        ])
    }

    static func samplePDF(pages: [String]) -> Data {
        let output = NSMutableData()
        var mediaBox = CGRect(x: 0, y: 0, width: 612, height: 792)
        guard let consumer = CGDataConsumer(data: output as CFMutableData),
              let context = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else {
            return Data()
        }
        let font = CTFontCreateWithName("Helvetica" as CFString, 18, nil)
        for text in pages {
            context.beginPDFPage(nil)
            let attrs: [NSAttributedString.Key: Any] = [.font: font]
            let attributed = NSAttributedString(string: text, attributes: attrs)
            let line = CTLineCreateWithAttributedString(attributed)
            context.textPosition = CGPoint(x: 72, y: 700)
            CTLineDraw(line, context)
            context.endPDFPage()
        }
        context.closePDF()
        return output as Data
    }
}

// MARK: - Joint Review Scenario Fixtures

private struct JointReviewWorker: TeamWorker {
    let name: String
    let result: TeamSubtaskResult
    func run() async throws -> TeamSubtaskResult { result }
}

private actor JointReviewScenarioFactory: TeamWorkerFactory {
    enum Mode {
        case fullConsensus
        case staleDigestOnB
        case unresolvedBlockingIssue
        case changesRequestedByB
    }

    let mode: Mode
    let reader: DispatcherTeamWorkerFactory?
    var observedLedgers: [String: [TeamReviewIssue]] = [:]

    init(mode: Mode, reader: DispatcherTeamWorkerFactory? = nil) {
        self.mode = mode
        self.reader = reader
    }

    func preparePlan(_ plan: TeamPlan) async throws -> TeamPlan {
        if let reader { return try await reader.preparePlan(plan) }
        return plan
    }

    func makeWorker(taskID: UUID, plan: TeamPlan, subtask: TeamSubtask, inputs: [TeamArtifact], budget: TeamBudget) async throws -> any TeamWorker {
        try await makeWorker(taskID: taskID, plan: plan, subtask: subtask, inputs: inputs, budget: budget, budgetLedger: nil, issueLedger: [])
    }

    func makeWorker(taskID: UUID, plan: TeamPlan, subtask: TeamSubtask, inputs: [TeamArtifact],
                    budget: TeamBudget, budgetLedger: ExecutionBudgetLedger?, issueLedger: [TeamReviewIssue]) async throws -> any TeamWorker {
        observedLedgers[subtask.title] = issueLedger
        let sourceDigest = subtask.preparedInputs?.first?.sha256 ?? ""
        let revisionArtifact = inputs.last { $0.title == "Revised V19 Deck Notes" }
        let revisionDigest = revisionArtifact?.contentDigest ?? ""

        switch subtask.title {
        case "Review A":
            return JointReviewWorker(name: "Reviewer A", result: TeamSubtaskResult(
                subtaskID: subtask.id,
                summary: "Identified missing Q4 metric source on Slide 1",
                artifacts: [.init(kind: "review", title: "Review A Report", content: "Slide 1 needs metric source.")],
                evidence: ["Source SHA-256 \(sourceDigest)"],
                reviewIssues: [.init(id: "ISS-1", severity: .blocking, location: "Slide 1",
                                     description: "Q4 metric lacks citation", status: .open, targetDigest: sourceDigest)]
            ))
        case "Review B":
            return JointReviewWorker(name: "Reviewer B", result: TeamSubtaskResult(
                subtaskID: subtask.id,
                summary: "Identified table header ambiguity on Slide 2",
                artifacts: [.init(kind: "review", title: "Review B Report", content: "Slide 2 table needs unit label.")],
                evidence: ["Source SHA-256 \(sourceDigest)"],
                reviewIssues: [.init(id: "ISS-2", severity: .major, location: "Slide 2",
                                     description: "Roadmap table lacks unit clarification", status: .open, targetDigest: sourceDigest)]
            ))
        case "Revision":
            let iss1Status: TeamReviewIssue.Status = mode == .unresolvedBlockingIssue ? .open : .resolved
            return JointReviewWorker(name: "Editor", result: TeamSubtaskResult(
                subtaskID: subtask.id,
                summary: "Addressed reviewer findings in revised specification",
                artifacts: [.init(kind: "report", title: "Revised V19 Deck Notes",
                                  content: "Slide 1 cites Q4 report; Slide 2 specifies active developer count.")],
                evidence: ["Resolved ISS-1 and ISS-2 against \(sourceDigest)"],
                reviewIssues: [
                    .init(id: "ISS-1", severity: .blocking, location: "Slide 1", description: "Q4 metric lacks citation",
                          status: iss1Status, resolutionNote: iss1Status == .resolved ? "Added Q4 citation" : nil),
                    .init(id: "ISS-2", severity: .major, location: "Slide 2", description: "Roadmap table lacks unit clarification",
                          status: .resolved, resolutionNote: "Clarified active developers unit"),
                ]
            ))
        case "Recheck A":
            return JointReviewWorker(name: "Reviewer A", result: TeamSubtaskResult(
                subtaskID: subtask.id,
                summary: "Verified revision addresses ISS-1 and ISS-2",
                artifacts: [.init(kind: "review", title: "Recheck A", content: "Approved revision \(revisionDigest)")],
                evidence: ["Verified revision \(revisionDigest)"],
                reviewSignoff: .init(targetDigest: revisionDigest, decision: .approved,
                                     resolvedIssueIDs: ["ISS-1", "ISS-2"], openIssueIDs: [],
                                     rationale: "Both issues resolved cleanly")
            ))
        case "Recheck B":
            let targetDigest = mode == .staleDigestOnB ? String(repeating: "0", count: 64) : revisionDigest
            let decision: TeamReviewSignoff.Decision = mode == .changesRequestedByB ? .changesRequested : .approved
            let openIDs = mode == .changesRequestedByB ? ["ISS-2"] : []
            return JointReviewWorker(name: "Reviewer B", result: TeamSubtaskResult(
                subtaskID: subtask.id,
                summary: decision == .approved ? "Verified revision addresses ISS-1 and ISS-2" : "Requested further changes",
                artifacts: [.init(kind: "review", title: "Recheck B", content: "Signoff \(decision.rawValue) for \(targetDigest)")],
                evidence: ["Checked revision \(targetDigest)"],
                reviewSignoff: .init(targetDigest: targetDigest, decision: decision,
                                     resolvedIssueIDs: decision == .approved ? ["ISS-1", "ISS-2"] : ["ISS-1"],
                                     openIssueIDs: openIDs,
                                     rationale: decision == .approved ? "Agreed on final revision" : "Table wording still unclear")
            ))
        default:
            return JointReviewWorker(name: subtask.title, result: TeamSubtaskResult(subtaskID: subtask.id, summary: "Done"))
        }
    }
}

// MARK: - Tests

@Suite("Native PPTX/PDF team input preparation")
struct TeamDocumentInputPreparationTests {
    @Test("Native PPTX preparation extracts canonical slide order, tables, speaker notes and visual markers")
    func nativePPTXExtraction() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let pptxURL = root.appendingPathComponent("V19.pptx")
        try SyntheticZipBuilder.samplePPTX().write(to: pptxURL)

        let files = FileAreaService(baseDirectory: root).scoped(to: [root])
        let agent = Agent(name: "Reviewer")
        let provider = CloudProvider(config: .init(name: "Synthetic", endpoint: "http://localhost/pptx", model: "fixture"), apiKey: "synthetic")
        let factory = DispatcherTeamWorkerFactory(provider: provider, agents: [agent], fileAreaService: files)
        let stage = TeamSubtask(title: "Review", objective: "Review V19", assigneeID: agent.id,
                                inputFiles: [.init(path: pptxURL.path)])
        var plan = try await factory.preparePlan(TeamPlan(goal: "Review V19", subtasks: [stage]))
        let snapshot = try #require(plan.subtasks[0].preparedInputs?.first)
        #expect(snapshot.pageCount == 2)
        #expect(snapshot.sha256.count == 64)
        #expect(snapshot.parser.contains("pptx-openxml-v1"))
        #expect(snapshot.parser.contains("no slide rasterization"))
        // Verify canonical presentation.xml order: slide2 (Cover) is # Slide 1, slide1 (Roadmap) is # Slide 2.
        let coverRange = try #require(snapshot.content.range(of: "Developer Community V19 Cover"))
        let roadmapRange = try #require(snapshot.content.range(of: "Roadmap Metrics"))
        #expect(coverRange.lowerBound < roadmapRange.lowerBound)
        #expect(snapshot.content.contains("Presenter reminder: verify Q4 metrics."))
        #expect(snapshot.content.contains("| Quarter | Target |"))
        #expect(snapshot.content.contains("| Q4 | 1200 devs |"))
        #expect(snapshot.content.contains("1 image(s), 1 chart(s)"))

        // SHA-256 pinning matches unchanged PPTX and blocks if the PPTX is modified.
        plan.subtasks[0].inputFiles = [.init(path: pptxURL.path, sha256: snapshot.sha256)]
        _ = try await factory.preparePlan(plan)
        try Data(SyntheticZipBuilder.samplePPTX() + Data([0])).write(to: pptxURL)
        await #expect(throws: TeamError.self) { try await factory.preparePlan(plan) }
    }

    @Test("Hardened ZIP reader rejects encrypted entries, path traversal and CRC mismatches")
    func hardenedZipDefenses() throws {
        let encrypted = SyntheticZipBuilder.build(entries: [
            ("[Content_Types].xml", Data("<Types/>".utf8), false, 0x0001, false)
        ])
        #expect(throws: TeamError.self) {
            try PPTXOpenXMLParser.extract(data: encrypted, path: "/tmp/enc.pptx", sha256: "abc")
        }
        let traversal = SyntheticZipBuilder.build(entries: [
            ("../evil.xml", Data("<x/>".utf8), false, 0, false)
        ])
        #expect(throws: TeamError.self) {
            try PPTXOpenXMLParser.extract(data: traversal, path: "/tmp/trav.pptx", sha256: "abc")
        }
        let badCRC = SyntheticZipBuilder.build(entries: [
            ("[Content_Types].xml", Data("<Types/>".utf8), true, 0, true),
            ("ppt/slides/slide1.xml", Data("<p:sld/>".utf8), true, 0, true)
        ])
        #expect(throws: TeamError.self) {
            try PPTXOpenXMLParser.extract(data: badCRC, path: "/tmp/crc.pptx", sha256: "abc")
        }
    }

    @Test("Native PDF preparation extracts pages and renders version-pinned visual snapshots")
    func nativePDFExtractionAndVisuals() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let pdfURL = root.appendingPathComponent("spec.pdf")
        let pdfData = SyntheticZipBuilder.samplePDF(pages: [
            "Architecture Overview: Multi-Agent Consensus Protocol",
            "Section 2: Deterministic Sign-off Requirements and SHA-256 Verification"
        ])
        try pdfData.write(to: pdfURL)

        let files = FileAreaService(baseDirectory: root).scoped(to: [root])
        let prepared = try await TeamDocumentInputPreparation.prepareDocument(pdfURL.path, service: files)
        #expect(prepared.pageCount == 2)
        #expect(prepared.visualPages == [1, 2])
        #expect(prepared.content.contains("# Page 1"))
        #expect(prepared.content.contains("Multi-Agent Consensus Protocol"))
        #expect(prepared.content.contains("# Page 2"))
        #expect(prepared.content.contains("Deterministic Sign-off Requirements"))

        // Visual snapshots render valid JPEGs while SHA-256 matches.
        let visuals = await TeamDocumentInputPreparation.renderVisualSnapshots(for: [prepared], service: files)
        #expect(visuals.count == 2)
        #expect(visuals.allSatisfy { $0.mimeType == "image/jpeg" && !$0.data.isEmpty })

        // If the PDF changes on disk after preparation, visual snapshots refuse to render a drifted version.
        try SyntheticZipBuilder.samplePDF(pages: ["Drifted content"]).write(to: pdfURL)
        let drifted = await TeamDocumentInputPreparation.renderVisualSnapshots(for: [prepared], service: files)
        #expect(drifted.isEmpty)
    }
}

@Suite("Mechanical issue ledger, mutual sign-off and consensus state")
struct TeamJointReviewConsensusTests {
    private func jointReviewPlan(pptxPath: String) -> TeamPlan {
        let reviewA = TeamSubtask(title: "Review A", objective: "Review V19 independently", role: .reviewer,
                                  inputFiles: [.init(path: pptxPath)])
        let reviewB = TeamSubtask(title: "Review B", objective: "Review V19 independently", role: .reviewer,
                                  inputFiles: [.init(path: pptxPath)])
        let revision = TeamSubtask(title: "Revision", objective: "Resolve all ledger issues", role: .synthesizer,
                                   dependsOn: [reviewA.id, reviewB.id], inputFiles: [.init(path: pptxPath)])
        let recheckA = TeamSubtask(title: "Recheck A", objective: "Verify revision and submit signoff", role: .reviewer,
                                   dependsOn: [revision.id])
        let recheckB = TeamSubtask(title: "Recheck B", objective: "Verify revision and submit signoff", role: .reviewer,
                                   dependsOn: [revision.id])
        var plan = TeamPlan(goal: "Jointly review V19.pptx until both reviewers reach consensus",
                            subtasks: [reviewA, reviewB, revision, recheckA, recheckB], workflow: .custom)
        plan.requireConsensus = true
        return plan
    }

    @Test("End-to-end PPTX dual-reviewer joint review reaches deterministic consensus and passes hostCheck")
    func endToEndPPTXConsensusReached() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let pptxURL = root.appendingPathComponent("V19.pptx")
        try SyntheticZipBuilder.samplePPTX().write(to: pptxURL)

        let files = FileAreaService(baseDirectory: root).scoped(to: [root])
        let provider = CloudProvider(config: .init(name: "Synthetic", endpoint: "http://localhost/joint", model: "fixture"), apiKey: "synthetic")
        let reader = DispatcherTeamWorkerFactory(provider: provider, agents: [Agent(name: "Reviewer A"), Agent(name: "Reviewer B")],
                                                 fileAreaService: files)
        let factory = JointReviewScenarioFactory(mode: .fullConsensus, reader: reader)
        let plan = jointReviewPlan(pptxPath: pptxURL.path)
        let report = try await TeamRunTool(factory: factory).run(plan: plan, parentTaskID: nil)

        #expect(report.status == .completed)
        let consensus = try #require(report.consensus)
        #expect(consensus.status == .reached)
        #expect(consensus.blockingIssues.isEmpty)
        #expect(consensus.issues.count == 2)
        #expect(consensus.issues.allSatisfy { $0.status == .resolved })
        #expect(consensus.signoffs.count == 2)
        #expect(consensus.signoffs.allSatisfy { $0.decision == .approved })
        #expect(consensus.targetDigest != nil)
        #expect(report.digest().contains("Consensus: reached"))

        // Revision stage received both reviewers' mechanical ledger issues.
        let revisionLedger = await factory.observedLedgers["Revision"] ?? []
        #expect(Set(revisionLedger.map(\.id)) == ["ISS-1", "ISS-2"])

        // Deterministic hostCheck also passes for this report.
        #expect(DispatcherTeamVerifier.hostCheck(plan: plan, artifacts: report.artifacts, subtasks: report.subtasks).isEmpty)
    }

    @Test("Stale digest sign-off, unresolved blocking issue, and changesRequested fail closed deterministically")
    func consensusFailureModes() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let pptxURL = root.appendingPathComponent("V19.pptx")
        try SyntheticZipBuilder.samplePPTX().write(to: pptxURL)

        let cases: [(JointReviewScenarioFactory.Mode, TeamConsensusStatus)] = [
            (.staleDigestOnB, .incomplete),
            (.unresolvedBlockingIssue, .disputed),
            (.changesRequestedByB, .disputed),
        ]
        for (mode, expectedStatus) in cases {
            let plan = jointReviewPlan(pptxPath: pptxURL.path)
            let report = try await TeamRunTool(factory: JointReviewScenarioFactory(mode: mode)).run(plan: plan, parentTaskID: nil)
            #expect(report.status == .failed)
            let consensus = try #require(report.consensus)
            #expect(consensus.status == expectedStatus)
            #expect(!consensus.blockingIssues.isEmpty)
            #expect(report.digest().contains("Consensus: \(expectedStatus.rawValue)"))
            let hostIssues = DispatcherTeamVerifier.hostCheck(plan: plan, artifacts: report.artifacts, subtasks: report.subtasks)
            #expect(!hostIssues.isEmpty)
        }
    }

    @Test("TeamSubmitResultTool parses structured issues and signoff and rejects invalid payloads")
    func submitResultToolStructuredReview() async throws {
        let box = TeamResultBox()
        let tool = TeamSubmitResultTool(box: box)
        let validJSON = #"""
        {
          "summary": "Verified final revision",
          "outcome": "succeeded",
          "issues": [
            {"id": "ISS-1", "severity": "blocking", "location": "Slide 1", "description": "Missing source", "status": "resolved", "resolution_note": "Added citation"}
          ],
          "signoff": {
            "target_digest": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            "decision": "approved",
            "resolved_issue_ids": ["ISS-1"],
            "open_issue_ids": [],
            "rationale": "Verified all issues fixed"
          }
        }
        """#
        _ = try await tool.execute(argumentsJSON: validJSON)
        let draft = try #require(box.take())
        #expect(draft.reviewIssues.count == 1 && draft.reviewIssues[0].id == "ISS-1" && draft.reviewIssues[0].status == .resolved)
        #expect(draft.reviewSignoff?.decision == .approved)

        // Invalid decision must throw
        let invalidJSON = #"""
        {"summary": "Bad signoff", "outcome": "succeeded", "signoff": {"target_digest": "abc", "decision": "maybe", "rationale": "unsure"}}
        """#
        await #expect(throws: LLMError.self) {
            _ = try await tool.execute(argumentsJSON: invalidJSON)
        }
    }

    @Test("FilesReadTool natively reads PPTX with pagination, exact binary SHA-256, and drift rejection")
    func filesReadToolNativeDocuments() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let pptxURL = root.appendingPathComponent("V20.pptx")
        try SyntheticZipBuilder.samplePPTX().write(to: pptxURL)

        let files = FileAreaService(baseDirectory: root).scoped(to: [root])
        let tool = FilesReadTool(service: files)
        struct DocPage: Decodable {
            let path: String
            let sha256: String
            let total_characters: Int
            let offset: Int
            let next_cursor: String?
            let content: String
            let parser: String
            let page_count: Int?
        }

        struct ReadArgs: Encodable {
            let path: String
            let cursor: String?
            let max_chars: Int?
        }

        for args in [ReadArgs(path: pptxURL.path, cursor: nil, max_chars: 4001),
                     ReadArgs(path: pptxURL.path, cursor: "invalid", max_chars: nil)] {
            await #expect(throws: ToolExecutionFailure.self) {
                _ = try await tool.execute(argumentsJSON: CodingJSON.encode(args))
            }
        }
        #expect(await tool.documentCache.extractions == 0)
        let firstJSON = try await tool.execute(argumentsJSON: try CodingJSON.encode(ReadArgs(path: pptxURL.path, cursor: nil, max_chars: 80)))
        let first = try JSONDecoder().decode(DocPage.self, from: Data(firstJSON.utf8))
        #expect(first.sha256.count == 64)
        #expect(first.page_count == 2)
        #expect(first.parser.contains("pptx-openxml-v1"))
        #expect(first.offset == 0)
        let cursor = try #require(first.next_cursor)

        var collected = first.content
        var nextCursor: String? = cursor
        while let currentCursor = nextCursor {
            let pageJSON = try await tool.execute(argumentsJSON: try CodingJSON.encode(ReadArgs(path: pptxURL.path, cursor: currentCursor, max_chars: 4000)))
            let page = try JSONDecoder().decode(DocPage.self, from: Data(pageJSON.utf8))
            #expect(page.sha256 == first.sha256)
            collected += page.content
            nextCursor = page.next_cursor
        }
        #expect(collected.count == first.total_characters)
        #expect(collected.contains("Developer Community V19 Cover"))
        #expect(collected.contains("| Q4 | 1200 devs |"))

        #expect(await tool.documentCache.extractions == 1)
        let isolated = root.appendingPathComponent("isolated")
        try FileManager.default.createDirectory(at: isolated, withIntermediateDirectories: true)
        let other = FilesReadTool(service: FileAreaService(baseDirectory: isolated).scoped(to: [isolated]))
        await #expect(throws: (any Error).self) {
            _ = try await other.execute(argumentsJSON: CodingJSON.encode(ReadArgs(path: pptxURL.path, cursor: cursor, max_chars: 80)))
        }
        #expect(await other.documentCache.extractions == 0)
        // Modifying the PPTX invalidates the old cursor.
        try Data(SyntheticZipBuilder.samplePPTX() + Data([0])).write(to: pptxURL)
        await #expect(throws: ToolExecutionFailure.self) {
            _ = try await tool.execute(argumentsJSON: try CodingJSON.encode(ReadArgs(path: pptxURL.path, cursor: cursor, max_chars: nil)))
        }
        #expect(await tool.documentCache.extractions == 1)
    }

    @Test("Blocked sign-off normalizes subtask outcome, deduplicates issues, validates 64-hex digest, and de-noises digest")
    func unifiedBlockedContractAndDigestDeduplication() async throws {
        // 1. TeamSubmitResultTool normalizes outcome "succeeded" to .blocked when signoff.decision == "blocked"
        let box = TeamResultBox()
        let tool = TeamSubmitResultTool(box: box)
        let blockedJSON = #"""
        {
          "summary": "Could not verify source",
          "outcome": "succeeded",
          "issues": [
            {"id": "DEV-1", "severity": "blocking", "location": "P3", "description": "Timeline gap", "status": "open", "decision_owner": "author"},
            {"id": "ECO-1", "severity": "blocking", "location": "P3", "description": "Duplicate timeline gap", "status": "open", "duplicate_of": "DEV-1"}
          ],
          "signoff": {
            "target_digest": "unavailable",
            "decision": "blocked",
            "rationale": "Missing verified digest"
          }
        }
        """#
        _ = try await tool.execute(argumentsJSON: blockedJSON)
        let draft = try #require(box.take())
        #expect(draft.outcome == .blocked)
        #expect(draft.reviewIssues[0].decisionOwner == "author")
        #expect(draft.reviewIssues[1].duplicateOf == "DEV-1")

        // 2. TeamIssueLedger marks duplicate issues as wontFix so only the canonical issue blocks consensus.
        var ledger = TeamIssueLedger()
        let stageID = UUID()
        ledger.merge(drafts: draft.reviewIssues, subtaskID: stageID, producer: "Reviewer B")
        #expect(ledger.issues.count == 2)
        #expect(ledger.issues[1].status == .wontFix)
        #expect(ledger.issues[1].duplicateOf == "DEV-1")

        // 3. TeamConsensusEvaluator rejects non-64-hex placeholder digests even without preparedInputs.
        let stage = TeamSubtask(id: stageID, title: "Review A", objective: "Review", role: .reviewer)
        var plan = TeamPlan(goal: "Review", subtasks: [stage], workflow: .custom)
        plan.requireConsensus = true
        let subtaskReport = TeamSubtaskReport(id: stageID, title: "Review A", role: "reviewer", outcome: .succeeded, summary: "Done")
        let badSignoff = TeamReviewSignoff(subtaskID: stageID, reviewer: "Reviewer A", targetDigest: "unavailable",
                                           decision: .approved, rationale: "Approved without digest")
        let consensus = try #require(TeamConsensusEvaluator.evaluate(
            plan: plan, artifacts: [], subtasks: [subtaskReport], ledger: ledger.issues, signoffs: [badSignoff]
        ))
        #expect(consensus.status == .incomplete)
        #expect(consensus.blockingIssues.contains { $0.contains("invalid, unrecognized, or stale") })
        #expect(consensus.blockingIssues.contains { $0.contains("DEV-1") && $0.contains("[owner: author]") })
        #expect(!consensus.blockingIssues.contains { $0.contains("ECO-1") })

        // 4. TeamTaskReport.digest deduplicates Errors against Consensus blockers and preserves Usage under truncation.
        let longArtifact = TeamArtifact(taskID: UUID(), subtaskID: stageID, kind: "report", title: "Long Report",
                                        content: String(repeating: "A", count: 3_000), producer: "Reviewer A")
        var report = TeamTaskReport(
            taskID: UUID(), goal: "Joint review", status: .failed, subtasks: [subtaskReport],
            artifacts: [longArtifact], usage: TeamUsage(tokens: 1234, inputTokens: 1000, outputTokens: 234, toolCalls: 5, duration: 2.5),
            openQuestions: [], errors: consensus.blockingIssues + ["Distinct runtime error"],
            startedAt: Date(), finishedAt: Date()
        )
        report.consensus = consensus
        let digest = report.digest(maxArtifactCharacters: 700, maxTotalCharacters: 1_200)
        #expect(digest.contains("[1 blocking]"))
        #expect(digest.contains("Distinct runtime error"))
        #expect(digest.contains("Usage: 1234 tokens"))
    }
}

@Test("PDF 缓存按工具限量，淘汰后重新提取")
func boundedDocumentCache() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let files = FileAreaService(baseDirectory: root).scoped(to: [root])
    let url = root.appendingPathComponent("test.pdf")
    try SyntheticZipBuilder.samplePDF(pages: (0..<40).map { "Page \($0) " + String(repeating: "sample ", count: 10) }).write(to: url)
    let tool = FilesReadTool(service: files)
    for _ in 0..<10 {
        _ = try await tool.execute(argumentsJSON: CodingJSON.encode(["path": url.path]))
    }
    #expect(await tool.documentCache.extractions == 1)
    for i in 1...3 {
        let next = root.appendingPathComponent("other-\(i).pdf")
        try FileManager.default.copyItem(at: url, to: next)
        _ = try await tool.execute(argumentsJSON: CodingJSON.encode(["path": next.path]))
    }
    _ = try await tool.execute(argumentsJSON: CodingJSON.encode(["path": url.path]))
    #expect(await tool.documentCache.extractions == 5)
    let task = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        return try await tool.execute(argumentsJSON: CodingJSON.encode(["path": url.path]))
    }
    await #expect(throws: CancellationError.self) { _ = try await task.value }
}
