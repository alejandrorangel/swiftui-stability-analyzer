import Testing
@testable import StabilityCore

private let row = "struct Row: View { let tap: () -> Void; var body: some View { EmptyView() } }\n"

/// Analyzes files named A.swift, B.swift…
private func analyze(_ sources: String...) -> [ViewReport] {
    Analyzer.analyze(zip("ABCDEF", sources).map { SourceFile(path: "\($0).swift", text: $1) })
}

private extension [ViewReport] {
    subscript(name: String) -> ViewReport? { first { $0.name == name } }
}

// MARK: Extensions

@Test func methodInAnExtensionCapturesSelf() {
    let views = analyze(row + "struct V: View { @State var n = 0; var body: some View { Row(tap: { bump() }) } }",
                        "extension V { func bump() { n += 1 } }")
    #expect(views["V"]?.findings.map(\.rule) == ["closure-captures-self"])
    #expect(views["V"]?.findings.first?.file == nil)
}

@Test func findingInAnotherFilesExtensionNamesThatFile() throws {
    let views = analyze(row + "struct V: View { @State var n = 0; var body: some View { content } }", """
    extension V {
        var content: some View {
            Row(tap: { n += 1 })
        }
    }
    """)
    let finding = try #require(views["V"]?.findings.first)
    #expect(finding.rule == "closure-captures-self")
    #expect(finding.file == "B.swift")
    #expect(finding.line == 3)
    #expect(XcodeDiagnostics.render(views).contains("/B.swift:3:1: warning: "))
    #expect(TextReport.render(views).contains("[closure-captures-self] line 3 of B.swift: "))
}

@Test func ignoreCommentWorksInAnotherFilesExtension() {
    let views = analyze(row + "struct V: View { @State var n = 0; var body: some View { content } }", """
    extension V {
        var content: some View {
            // swiftui-stability:ignore closure-captures-self — cheap child
            Row(tap: { n += 1 })
        }
    }
    """)
    #expect(views["V"]?.findings.isEmpty == true)
    #expect(views["V"]?.suppressed.map(\.rule) == ["closure-captures-self"])
}

@Test func extensionFindingsAreReportedOnceForIfBranches() {
    let views = analyze(row + """
    #if os(iOS)
    struct V: View { @State var n = 0; var body: some View { content } }
    #else
    struct V: View { @State var n = 0; var body: some View { content } }
    #endif
    extension V { var content: some View { Row(tap: { n += 1 }) } }
    """)
    #expect(views.filter { $0.name == "V" }.map(\.findings.count).sorted() == [0, 1])
}

@Test func localsHideAPropertyOnlyInTheirOwnMember() {
    let views = analyze(row + """
    struct V: View {
        @State var item = 0
        var body: some View { Row(tap: { item += 1 }) }
        func other() { let item = 3; print(item) }
        func row(item: Model) -> some View { Row(tap: { item.select() }) }
    }
    """)
    #expect(views["V"]?.findings.map(\.line) == [4])
}

@Test func stateReadsFollowWhatBodyUses() {
    let box = "final class Box { var offset = 0.0; func flush() {} }\n"
    let handler = analyze(box + "struct V: View { @State var box = Box(); var body: some View { Button(\"Save\", action: save) } }",
                          "extension V { func save() { box.flush() } }")
    #expect(handler["V"]?.findings.isEmpty == true)

    let called = analyze(box + "struct V: View { @State var box = Box(); var body: some View { header() } }",
                         "extension V { func header() -> some View { Text(\"\\(box.offset)\") } }")
    #expect(called["V"]?.findings.map(\.rule) == ["state-plain-class"])
    #expect(called["V"]?.findings.first?.message.contains("(line 1 of B.swift)") == true)
}

@Test func updateSourceInAnExtensionIsFound() {
    let views = analyze("""
    final class Player: ObservableObject { @Published var time = 0.0 }
    struct V: View { @ObservedObject var player: Player; var body: some View { EmptyView() } }
    """, "extension Player { func start() async { while true { try? await Task.sleep(for: .seconds(1)); time += 1 } } }")
    #expect(views["V"]?.findings.map(\.rule) == ["frequent-updates"])
}

// MARK: Conformances through protocols

@Test func conformanceThroughProtocolsCounts() {
    let views = analyze("""
    protocol Screen: View {}
    protocol Entity: Identifiable, Equatable {}
    typealias EquatableScreen = Screen & Equatable
    struct Item: Entity { let id: Int; let action: () -> Void }
    struct A: Screen { let item: Item; var body: some View { EmptyView() } }
    struct B: EquatableScreen { let action: () -> Void; var body: some View { EmptyView() } }
    struct C: View & Equatable { let action: () -> Void; var body: some View { EmptyView() } }
    """)
    #expect(views.map(\.name) == ["A", "B", "C"])
    #expect(views.allSatisfy { $0.skippable == .yes })
    #expect(views.map(\.customEquality) == [false, true, true])
}

@Test func protocolCyclesTerminate() {
    #expect(analyze("protocol P: Q {}\nprotocol Q: P {}\ntypealias A = A.B\nstruct V: P { let a: A }").isEmpty)
}

// MARK: Name lookup

@Test func unknownQualifiedTypesAreNotGuessed() {
    let views = analyze("""
    struct Foo { struct Thing { let content: AnyView } }
    struct V: View { let a: Other.Thing; let b: Thing; let c: Foo.Thing; var body: some View { EmptyView() } }
    """)
    #expect(views["V"]?.properties.map(\.stability) == [.unknown, .unknown, .unstable])
}

@Test func importedModuleAndAliasPrefixesResolve() {
    let views = analyze("""
    import MyKit
    struct Thing { struct Inner { let content: AnyView } }
    typealias Alias = Thing
    struct V: View { let a: MyKit.Thing.Inner; let b: Alias.Inner; var body: some View { EmptyView() } }
    """)
    #expect(views["V"]?.properties.map(\.stability) == [.unstable, .unstable])
}

@Test func ownTypeHidesTheSDKs() {
    let views = analyze("""
    struct Image { let content: AnyView }
    struct V: View { let own: Image; let sdk: SwiftUI.Image; var body: some View { EmptyView() } }
    """)
    #expect(views["V"]?.properties.map(\.stability) == [.unstable, .stable])
}

@Test func privateTypesStayInTheirFile() {
    let views = analyze("""
    private struct Item { let content: AnyView }
    struct A: View { let item: Item; var body: some View { EmptyView() } }
    """, """
    private struct Item { let title: String }
    struct B: View { let item: Item; var body: some View { EmptyView() } }
    """, "struct C: View { let item: Item; var body: some View { EmptyView() } }")
    #expect(views.map(\.skippable) == [.no, .yes, .depends])
}

@Test func extensionOfAPrivateTypeAppliesToItsOwnFile() {
    let view = "private struct Cell: View { let tap: () -> Void; var body: some View { EmptyView() } }\n"
    let views = analyze(view, view + "extension Cell: Equatable {}")
    #expect(views.map(\.customEquality) == [false, true])
}

@Test func nestedChildViewsAreRecognized() {
    let views = analyze("""
    enum Settings { \(row) }
    struct V: View { @State var n = 0; var body: some View { Settings.Row(tap: { n += 1 }) } }
    """)
    #expect(views["V"]?.findings.map(\.rule) == ["closure-captures-self"])
}

// MARK: Fixes

@Test func captureSeesExtensionMembers() throws {
    let source = row + """
    struct V: View {
        let model: Model
        var body: some View { Row(tap: { save() }) }
    }
    extension V {
        func save() {}
        var footer: some View { Row(tap: { model.go() }) }
    }
    """
    #expect(throws: FixError.self) { try Fixes.captureClosureDependencies(in: source, line: 4) }
    #expect(try Fixes.captureClosureDependencies(in: source, line: 8).contains("Row(tap: { [model] in model.go() })"))
}
