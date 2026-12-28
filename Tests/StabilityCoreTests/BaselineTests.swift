import Testing
@testable import StabilityCore

private func baseline(_ source: String) -> Baseline {
    Baseline(reports: Analyzer.analyze([SourceFile(path: "V.swift", text: source)]))
}

@Test func baselineRoundTrips() throws {
    let original = baseline("""
    struct V<T>: View {
        let title: String
        let map: [String: Int]
        let item: T
        let onTap: () -> Void
        var body: some View { EmptyView() }
    }
    """)
    let parsed = try Baseline(parsing: original.render())
    #expect(parsed == original)
}

@Test func becomingUnstableIsARegression() {
    let before = baseline("struct V: View { let a: Int; var body: some View { EmptyView() } }")
    let after = baseline("struct V: View { let a: AnyView; var body: some View { EmptyView() } }")
    let changes = before.changes(to: after)
    #expect(changes.map(\.line) == ["~ V: skippable yes → skippable no", "~ V.a: Int stable → AnyView unstable"])
    #expect(changes.allSatisfy { $0.regression })
}

@Test func improvementsAndRemovalsAreNotRegressions() {
    let before = baseline("""
    struct V: View { let a: () -> Int; var body: some View { EmptyView() } }
    struct Old: View { var body: some View { EmptyView() } }
    """)
    let after = baseline("struct V: View { let a: Int; var body: some View { EmptyView() } }")
    let changes = before.changes(to: after)
    #expect(!changes.isEmpty)
    #expect(changes.allSatisfy { !$0.regression })
}

@Test func newUnskippableViewIsARegression() {
    let before = baseline("")
    let after = baseline("struct V: View { let a: AnyView; var body: some View { EmptyView() } }")
    #expect(before.changes(to: after).map(\.regression) == [true])
}

@Test func malformedBaselineThrows() {
    #expect(throws: BaselineError.self) { _ = try Baseline(parsing: "V\n  nonsense") }
}

private let row = "struct Row: View { let tap: () -> Void; var body: some View { EmptyView() } }\n"

private func screen(rows: Int, comment: String = "") -> String {
    let calls = Array(repeating: "\(comment)\n        Row(tap: { n += 1 })", count: rows).joined(separator: "\n")
    return row + "struct V: View {\n    @State var n = 0\n    var body: some View {\n        Text(\"x\")\n\(calls)\n    }\n}"
}

@Test func warningsRoundTrip() throws {
    let original = baseline(screen(rows: 2))
    #expect(original.views["V"]?.warnings == ["closure-captures-self": 2])
    #expect(original.views["Row"]?.warnings == [:])  // `closure-property` is info
    #expect(try Baseline(parsing: original.render()) == original)
}

@Test func newWarningsAreRegressions() {
    let none = baseline(screen(rows: 0)), one = baseline(screen(rows: 1)), two = baseline(screen(rows: 2))
    #expect(none.changes(to: one).map(\.line) == ["+ V [closure-captures-self] (1)"])
    #expect(one.changes(to: two).map(\.line) == ["~ V [closure-captures-self]: 1 → 2"])
    #expect(two.changes(to: none).map(\.line) == ["- V [closure-captures-self]"])
    #expect(none.changes(to: one).allSatisfy { $0.regression })
    #expect(one.changes(to: two).allSatisfy { $0.regression })
    #expect(two.changes(to: none).allSatisfy { !$0.regression })
}

@Test func newViewWithAWarningIsARegression() {
    let changes = baseline(row).changes(to: baseline(screen(rows: 1)))
    #expect(changes.map(\.line) == ["+ V [closure-captures-self] (1)", "+ V (skippable: yes)"])
    #expect(changes.map(\.regression) == [true, false])
}

@Test func ignoredWarningsArentRecorded() {
    let ignored = baseline(screen(rows: 1, comment: "        // swiftui-stability:ignore closure-captures-self — cheap"))
    #expect(ignored.views["V"]?.warnings == [:])
}

@Test func olderBaselineDoesntReportExistingWarnings() throws {
    let current = baseline(screen(rows: 1))
    let old = current.render().split(separator: "\n", omittingEmptySubsequences: false)
        .filter { !$0.contains("format: 2") && !$0.contains("[closure-captures-self]") }.joined(separator: "\n")
    let parsed = try Baseline(parsing: old)
    #expect(!parsed.recordsWarnings)
    #expect(parsed.changes(to: current).isEmpty)
}

@Test func awkwardPropertiesRoundTrip() throws {
    let original = baseline("""
    struct V: View {
        let skippable: Bool
        let action: (
            Int,
            String
        ) -> Void
        var body: some View { EmptyView() }
    }
    """)
    #expect(try Baseline(parsing: original.render()) == original)
}

@Test func equatableViewsDontWarnAboutTheirInputs() {
    let reports = Analyzer.analyze([SourceFile(path: "V.swift", text: """
    struct V<Content: View>: View, Equatable {
        let erased: AnyView
        let content: () -> Content
        var body: some View { EmptyView() }
    }
    """)])
    #expect(reports.flatMap(\.findings).isEmpty)
}
