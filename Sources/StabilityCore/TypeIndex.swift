import Foundation
import SwiftParser
import SwiftSyntax

/// A stored property as written in a type declaration.
struct StoredProperty {
    var name: String
    /// The declared type, or one inferred from a literal / initializer call / `@Environment(T.self)`.
    var type: TypeRef?
    var typeText: String
    var wrapper: String?
    var hasInitializer: Bool
    var line: Int
}

/// Members written in a type's declaration or in one of its extensions, which may be in another file.
struct MemberBlock {
    /// Members inside `#if` blocks included (every branch: the analyzer doesn't know the build settings).
    var items: [MemberBlockItemSyntax]
    var file: String
    var converter: SourceLocationConverter
    /// False for an extension's members on the second declaration of a name (`#if` branches): its findings are
    /// reported once, on the first.
    var isReported = true

    static func flatten(_ items: MemberBlockItemListSyntax) -> [MemberBlockItemSyntax] {
        items.flatMap { item -> [MemberBlockItemSyntax] in
            guard let ifConfig = item.decl.as(IfConfigDeclSyntax.self) else { return [item] }
            return ifConfig.clauses.flatMap { clause -> [MemberBlockItemSyntax] in
                if case .decls(let nested) = clause.elements { return flatten(nested) }
                return []
            }
        }
    }
}

/// Every type declared in the analyzed sources, so a view's property types can be followed across files.
struct TypeDecl {
    enum Kind { case `struct`, `enum`, `class`, actor, `protocol`, alias }

    var name: String
    var kind: Kind
    /// Declared `private` or `fileprivate` (or inside such a type): other files can't see it, and may declare their own.
    var isFilePrivate: Bool
    /// Inherited types from the declaration, its extensions and the protocols they refine, module prefixes removed.
    var conformances: Set<String>
    var attributes: Set<String>
    var genericParameters: Set<String>
    var storedProperties: [StoredProperty] = []
    var enumPayloads: [TypeRef] = []
    var aliased: TypeRef?
    var file: String
    var line: Int
    /// The declaration's members and its extensions', kept for structs (views' bodies are scanned for findings) and
    /// classes (scanned for update sources).
    var blocks: [MemberBlock] = []
    /// For classes: a line that looks like a high-frequency update source (display link, timer, sleep loop).
    var updateSource: UpdateSource?

    /// Unique among the analyzed types, unlike `name`: files can each have a private `Row`.
    var id: String { isFilePrivate ? "\(file):\(name)" : name }
    /// Where names written inside the type are looked up first.
    var scope: [String] { name.split(separator: ".").map(String.init) }

    /// What SwiftUI compares before re-running this type's body, if anything.
    var viewKind: ViewKind? {
        if !conformances.isDisjoint(with: ViewKind.representableProtocols) { return .representable }
        if conformances.contains("ViewModifier") { return .modifier }
        if conformances.contains("View") { return .view }
        return nil
    }
    var isEquatable: Bool { !conformances.isDisjoint(with: ["Equatable", "Hashable", "Comparable"]) }
    var isObservable: Bool { attributes.contains("Observable") || attributes.contains("Model") }
}

public struct SourceFile: Sendable {
    public var path: String
    public var text: String

    public init(path: String, text: String) {
        self.path = path
        self.text = text
    }
}

/// An extension as written, before it's matched to the type it extends.
private struct ExtensionDecl {
    var extended: String
    var conformances: Set<String>
    var block: MemberBlock
}

final class TypeIndex {
    /// Every declaration, including same-named ones from different `#if` branches.
    private(set) var declarations: [TypeDecl] = []
    /// Views, modifiers and representables, including same-named ones from different `#if` branches.
    private(set) var views: [TypeDecl] = []
    /// Declarations by `id`. Name resolution uses the first; every one is analyzed.
    private var indices: [String: [Int]] = [:]
    /// `MyKit.Row` is a module's type only if some file imports `MyKit`.
    private var importedModules: Set<String> = []

    init(files: [SourceFile]) {
        var extensions: [ExtensionDecl] = []
        for file in files {
            let tree = Parser.parse(source: file.text)
            let converter = SourceLocationConverter(fileName: file.path, tree: tree)
            let collector = DeclarationCollector(file: file.path, converter: converter)
            collector.walk(tree)
            for decl in collector.decls {
                indices[decl.id, default: []].append(declarations.count)
                declarations.append(decl)
            }
            extensions += collector.extensions
            importedModules.formUnion(collector.imports)
        }
        // Extensions are merged after every file is read: `extension Foo: Equatable` may come before `Foo`.
        for ext in extensions {
            guard let target = resolve(ext.extended, scope: [], file: ext.block.file) else { continue }
            for (position, i) in indices[target.id, default: []].enumerated() {
                declarations[i].conformances.formUnion(ext.conformances)
                guard [.struct, .class, .actor].contains(declarations[i].kind) else { continue }
                var block = ext.block
                block.isReported = position == 0
                declarations[i].blocks.append(block)
            }
        }
        let conformances = declarations.map(inheritedConformances)
        for i in declarations.indices {
            declarations[i].conformances = conformances[i]
            if [.class, .actor].contains(declarations[i].kind) {
                let decl = declarations[i]
                // Observed state: @Published properties, or every stored property of an @Observable class.
                let tracked = decl.storedProperties.filter {
                    $0.wrapper == "Published" || (decl.isObservable && $0.wrapper != "ObservationIgnored")
                }.map(\.name)
                declarations[i].updateSource = UpdateSourceFinder(type: decl, tracked: Set(tracked)).find()
            }
        }
        views = declarations.filter { $0.kind == .struct && $0.viewKind != nil }
            .sorted { ($0.name, $0.file, $0.line) < ($1.name, $1.file, $1.line) }
    }

    /// Resolves a name written in `file` as Swift would, innermost scope first: inside `Outer`, `Inner` is
    /// `Outer.Inner`. Returns nil rather than guess: an unknown `Other.Row` isn't some other type's `Row`.
    func resolve(_ name: String, scope: [String], file: String) -> TypeDecl? {
        resolve(name, scope: scope, file: file, aliasDepth: 0)
    }

    private func resolve(_ name: String, scope: [String], file: String, aliasDepth: Int) -> TypeDecl? {
        // `SwiftUI.Image` is the SDK's, even when the app declares an `Image`.
        guard stripModule(name) == name, aliasDepth < 8 else { return nil }
        var prefix = scope
        while true {
            if let decl = lookUp((prefix + [name]).joined(separator: "."), file: file) { return decl }
            guard !prefix.isEmpty else { break }
            // Types nested in a superclass or in a protocol's extension are visible in the types that inherit them.
            for inherited in lookUp(prefix.joined(separator: "."), file: file)?.conformances.sorted() ?? [] {
                if let decl = lookUp("\(inherited).\(name)", file: file) { return decl }
            }
            prefix.removeLast()
        }
        let parts = name.split(separator: ".", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return nil }
        if importedModules.contains(parts[0]) {
            return resolve(parts[1], scope: [], file: file, aliasDepth: aliasDepth)
        }
        // `Alias.Inner`, where `typealias Alias = Outer`.
        if let alias = resolve(parts[0], scope: scope, file: file, aliasDepth: aliasDepth + 1), alias.kind == .alias,
           case .named(let target, _)? = alias.aliased {
            return resolve("\(target).\(parts[1])", scope: alias.scope.dropLast(), file: alias.file, aliasDepth: aliasDepth + 1)
        }
        return nil
    }

    private func lookUp(_ qualified: String, file: String) -> TypeDecl? {
        (indices["\(file):\(qualified)"] ?? indices[qualified])?.first.map { declarations[$0] }
    }

    /// Adds what a type's protocols, their aliases (`typealias Screen = View & Equatable`) and its superclass
    /// conform to: with `protocol Screen: View`, a `struct Home: Screen` is a view.
    private func inheritedConformances(_ decl: TypeDecl) -> Set<String> {
        var result = decl.conformances
        var visited: Set<String> = [decl.id]
        var pending = [decl]
        while let next = pending.popLast() {
            for name in next.conformances {
                result.insert(name)
                guard let parent = resolve(name, scope: next.scope, file: next.file),
                      [.protocol, .alias, .class].contains(parent.kind), visited.insert(parent.id).inserted else { continue }
                pending.append(parent)
            }
        }
        return result
    }
}

public enum ViewKind: String, Codable, Sendable {
    case view, modifier, representable

    static let representableProtocols: Set<String> = [
        "UIViewRepresentable", "UIViewControllerRepresentable", "NSViewRepresentable", "NSViewControllerRepresentable",
    ]

    /// What re-runs when an input compares as changed.
    var entryPoint: String {
        switch self {
        case .view: "body"
        case .modifier: "body(content:)"
        case .representable: "update…(_:context:)"
        }
    }
}

private let knownModules: Set<String> = ["Swift", "SwiftUI", "SwiftUICore", "Foundation", "Observation", "Combine", "SwiftData", "UIKit", "AppKit", "CoreGraphics"]

func stripModule(_ name: String) -> String {
    let parts = name.split(separator: ".", maxSplits: 1)
    if parts.count == 2, knownModules.contains(String(parts[0])) { return String(parts[1]) }
    return name
}

private final class DeclarationCollector: SyntaxVisitor {
    let file: String
    let converter: SourceLocationConverter
    var decls: [TypeDecl] = []
    var extensions: [ExtensionDecl] = []
    var imports: Set<String> = []
    /// The enclosing types, and whether each is hidden from other files.
    private var enclosing: [(name: String, isFilePrivate: Bool)] = []

    init(file: String, converter: SourceLocationConverter) {
        self.file = file
        self.converter = converter
        super.init(viewMode: .sourceAccurate)
    }

    private func line(_ node: some SyntaxProtocol) -> Int {
        node.startLocation(converter: converter).line
    }

    private func add(
        _ kind: TypeDecl.Kind, name: TokenSyntax, inheritance: InheritanceClauseSyntax?,
        attributes: AttributeListSyntax, modifiers: DeclModifierListSyntax, generics: GenericParameterClauseSyntax?,
        members: MemberBlockSyntax?, node: some SyntaxProtocol
    ) {
        var decl = TypeDecl(
            name: (enclosing.map(\.name) + [name.text]).joined(separator: "."),
            kind: kind,
            isFilePrivate: isFilePrivate(modifiers),
            conformances: conformances(inheritance),
            attributes: Set(attributes.compactMap { $0.as(AttributeSyntax.self)?.attributeName.trimmedDescription }),
            genericParameters: Set(generics?.parameters.map(\.name.text) ?? []),
            file: file,
            line: line(node)
        )
        if let members {
            let items = MemberBlock.flatten(members.members)
            decl.storedProperties = items.compactMap { $0.decl.as(VariableDeclSyntax.self) }
                .flatMap { storedProperties(of: $0) }
            if kind == .enum {
                decl.enumPayloads = items.compactMap { $0.decl.as(EnumCaseDeclSyntax.self) }
                    .flatMap(\.elements)
                    .flatMap { $0.parameterClause?.parameters.map { TypeRef($0.type) } ?? [] }
            }
            if [.struct, .class, .actor].contains(kind) {
                decl.blocks = [MemberBlock(items: items, file: file, converter: converter)]
            }
        }
        decls.append(decl)
    }

    private func isFilePrivate(_ modifiers: DeclModifierListSyntax) -> Bool {
        enclosing.last?.isFilePrivate == true || modifiers.contains { ["private", "fileprivate"].contains($0.name.text) }
    }

    private func conformances(_ clause: InheritanceClauseSyntax?) -> Set<String> {
        Set(clause?.inheritedTypes.flatMap { conformances($0.type) } ?? [])
    }

    /// `View & Equatable` is both; `@MainActor Equatable` and `@unchecked Sendable` are what they annotate.
    private func conformances(_ type: TypeSyntax) -> [String] {
        if let composition = type.as(CompositionTypeSyntax.self) { return composition.elements.flatMap { conformances($0.type) } }
        if let attributed = type.as(AttributedTypeSyntax.self) { return conformances(attributed.baseType) }
        return [stripModule(type.trimmedDescription)]
    }

    override func visit(_ node: ImportDeclSyntax) -> SyntaxVisitorContinueKind {
        if let module = node.path.first?.name.text { imports.insert(module) }
        return .skipChildren
    }

    override func visit(_ node: StructDeclSyntax) -> SyntaxVisitorContinueKind {
        add(.struct, name: node.name, inheritance: node.inheritanceClause, attributes: node.attributes,
            modifiers: node.modifiers, generics: node.genericParameterClause, members: node.memberBlock, node: node)
        enclosing.append((node.name.text, isFilePrivate(node.modifiers)))
        return .visitChildren
    }
    override func visitPost(_ node: StructDeclSyntax) { enclosing.removeLast() }

    override func visit(_ node: ClassDeclSyntax) -> SyntaxVisitorContinueKind {
        add(.class, name: node.name, inheritance: node.inheritanceClause, attributes: node.attributes,
            modifiers: node.modifiers, generics: node.genericParameterClause, members: node.memberBlock, node: node)
        enclosing.append((node.name.text, isFilePrivate(node.modifiers)))
        return .visitChildren
    }
    override func visitPost(_ node: ClassDeclSyntax) { enclosing.removeLast() }

    override func visit(_ node: ActorDeclSyntax) -> SyntaxVisitorContinueKind {
        add(.actor, name: node.name, inheritance: node.inheritanceClause, attributes: node.attributes,
            modifiers: node.modifiers, generics: node.genericParameterClause, members: node.memberBlock, node: node)
        enclosing.append((node.name.text, isFilePrivate(node.modifiers)))
        return .visitChildren
    }
    override func visitPost(_ node: ActorDeclSyntax) { enclosing.removeLast() }

    override func visit(_ node: EnumDeclSyntax) -> SyntaxVisitorContinueKind {
        add(.enum, name: node.name, inheritance: node.inheritanceClause, attributes: node.attributes,
            modifiers: node.modifiers, generics: node.genericParameterClause, members: node.memberBlock, node: node)
        enclosing.append((node.name.text, isFilePrivate(node.modifiers)))
        return .visitChildren
    }
    override func visitPost(_ node: EnumDeclSyntax) { enclosing.removeLast() }

    override func visit(_ node: ProtocolDeclSyntax) -> SyntaxVisitorContinueKind {
        add(.protocol, name: node.name, inheritance: node.inheritanceClause, attributes: node.attributes,
            modifiers: node.modifiers, generics: nil, members: nil, node: node)
        return .skipChildren
    }

    override func visit(_ node: TypeAliasDeclSyntax) -> SyntaxVisitorContinueKind {
        add(.alias, name: node.name, inheritance: nil, attributes: node.attributes,
            modifiers: node.modifiers, generics: node.genericParameterClause, members: nil, node: node)
        decls[decls.count - 1].aliased = TypeRef(node.initializer.value)
        decls[decls.count - 1].conformances = Set(conformances(node.initializer.value))
        return .skipChildren
    }

    override func visit(_ node: ExtensionDeclSyntax) -> SyntaxVisitorContinueKind {
        let extended = node.extendedType.trimmedDescription
        extensions.append(ExtensionDecl(
            extended: extended, conformances: conformances(node.inheritanceClause),
            block: MemberBlock(items: MemberBlock.flatten(node.memberBlock.members), file: file, converter: converter)
        ))
        enclosing.append((stripModule(extended), isFilePrivate(node.modifiers)))
        return .visitChildren
    }
    override func visitPost(_ node: ExtensionDeclSyntax) { enclosing.removeLast() }

    // Locals inside functions and closures aren't members; skip them.
    override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind { .skipChildren }
    override func visit(_ node: ClosureExprSyntax) -> SyntaxVisitorContinueKind { .skipChildren }

    private static let nonWrapperAttributes: Set<String> = [
        "MainActor", "Sendable", "IBOutlet", "IBInspectable", "GKInspectable", "NSManaged", "NSCopying",
    ]

    private func storedProperties(of variable: VariableDeclSyntax) -> [StoredProperty] {
        let modifiers = Set(variable.modifiers.map(\.name.text))
        guard modifiers.isDisjoint(with: ["static", "class"]) else { return [] }
        // The property wrapper, skipping attributes that aren't one (`@MainActor`, `@available`, `@objc`…).
        let wrapperAttribute = variable.attributes.compactMap { $0.as(AttributeSyntax.self) }.first { attribute in
            let name = stripModule(attribute.attributeName.trimmedDescription)
            return name.first?.isUppercase == true && !Self.nonWrapperAttributes.contains(name)
        }
        let wrapper = wrapperAttribute.map { stripModule($0.attributeName.trimmedDescription) }

        return variable.bindings.compactMap { binding -> StoredProperty? in
            guard let name = binding.pattern.as(IdentifierPatternSyntax.self)?.identifier.text else { return nil }
            if let accessors = binding.accessorBlock?.accessors {
                switch accessors {
                case .getter: return nil
                case .accessors(let list):
                    let observers: Set<String> = ["willSet", "didSet"]
                    if !list.allSatisfy({ observers.contains($0.accessorSpecifier.text) }) { return nil }
                }
            }
            var type = binding.typeAnnotation.map { TypeRef($0.type) }
            var typeText = binding.typeAnnotation?.type.trimmedDescription
            if type == nil, let value = binding.initializer?.value, let inferred = inferType(value) {
                (type, typeText) = inferred
            }
            if type == nil, let inferred = wrapperAttribute.flatMap(metatypeArgument) {
                (type, typeText) = inferred
            }
            return StoredProperty(
                name: name, type: type, typeText: typeText ?? "?", wrapper: wrapper,
                hasInitializer: binding.initializer != nil, line: line(binding)
            )
        }
    }

    /// `let x = 0`, `= "a"`, `= Foo(...)`, `= { ... }`.
    private func inferType(_ expr: ExprSyntax) -> (TypeRef, String)? {
        if expr.is(IntegerLiteralExprSyntax.self) { return (.named("Int", []), "Int") }
        if expr.is(FloatLiteralExprSyntax.self) { return (.named("Double", []), "Double") }
        if expr.is(StringLiteralExprSyntax.self) { return (.named("String", []), "String") }
        if expr.is(BooleanLiteralExprSyntax.self) { return (.named("Bool", []), "Bool") }
        if expr.is(ClosureExprSyntax.self) { return (.function, "closure") }
        if let call = expr.as(FunctionCallExprSyntax.self),
           let callee = call.calledExpression.as(DeclReferenceExprSyntax.self),
           callee.baseName.text.first?.isUppercase == true {
            return (.named(callee.baseName.text, []), callee.baseName.text)
        }
        return nil
    }

    /// `@Environment(Model.self) var model` declares its type only in the attribute.
    private func metatypeArgument(_ attribute: AttributeSyntax) -> (TypeRef, String)? {
        guard case .argumentList(let args) = attribute.arguments,
              let member = args.first?.expression.as(MemberAccessExprSyntax.self),
              member.declName.baseName.text == "self",
              let base = member.base?.trimmedDescription else { return nil }
        return (.named(base, []), base)
    }
}

extension TypeRef {
    init(_ syntax: TypeSyntax) {
        if let identifier = syntax.as(IdentifierTypeSyntax.self) {
            self = .named(identifier.name.text, Self.arguments(identifier.genericArgumentClause))
        } else if let member = syntax.as(MemberTypeSyntax.self) {
            let base = TypeRef(member.baseType)
            let baseName = if case .named(let name, _) = base { name } else { member.baseType.trimmedDescription }
            self = .named("\(baseName).\(member.name.text)", Self.arguments(member.genericArgumentClause))
        } else if let optional = syntax.as(OptionalTypeSyntax.self) {
            self = .optional(TypeRef(optional.wrappedType))
        } else if let iuo = syntax.as(ImplicitlyUnwrappedOptionalTypeSyntax.self) {
            self = .optional(TypeRef(iuo.wrappedType))
        } else if let array = syntax.as(ArrayTypeSyntax.self) {
            self = .array(TypeRef(array.element))
        } else if let dictionary = syntax.as(DictionaryTypeSyntax.self) {
            self = .dictionary(TypeRef(dictionary.key), TypeRef(dictionary.value))
        } else if syntax.is(FunctionTypeSyntax.self) {
            self = .function
        } else if let attributed = syntax.as(AttributedTypeSyntax.self) {
            self = TypeRef(attributed.baseType)
        } else if let tuple = syntax.as(TupleTypeSyntax.self) {
            let elements = tuple.elements.map { TypeRef($0.type) }
            // `(() -> Void)` is just parentheses.
            self = elements.count == 1 && tuple.elements.first?.firstName == nil ? elements[0] : .tuple(elements)
        } else if let someOrAny = syntax.as(SomeOrAnyTypeSyntax.self) {
            self = .existential(someOrAny.constraint.trimmedDescription)
        } else if syntax.is(CompositionTypeSyntax.self) {
            self = .existential(syntax.trimmedDescription)
        } else if syntax.is(MetatypeTypeSyntax.self) {
            self = .metatype
        } else {
            self = .unparsed(syntax.trimmedDescription)
        }
    }

    private static func arguments(_ clause: GenericArgumentClauseSyntax?) -> [TypeRef] {
        clause?.arguments.compactMap { argument in
            if case .type(let type) = argument.argument { return TypeRef(type) }
            return nil
        } ?? []
    }
}
