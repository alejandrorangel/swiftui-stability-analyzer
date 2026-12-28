# swiftui-stability-analyzer

Tells you which SwiftUI views can skip `body` when their parent re-renders, which inputs prevent it, and catches regressions in CI. It's the SwiftUI counterpart of [compose-stability-analyzer](https://github.com/skydoves/compose-stability-analyzer). See [PLAN.md](PLAN.md) for the model, its open questions and the roadmap (build tool plugin, Xcode Source Editor Extension, Instruments-based runtime checks).

Requires Xcode 16 or later (Swift 6); tested with Xcode 27 on macOS 27.

## Add it to your project

There are two ways to use the tool:
- **Xcode build tool plugin:** warnings show up in Xcode as you build. No install needed; Xcode fetches the package.
- **Command-line tool:** for terminal and AI agent use, and for a CI check against a committed baseline.

### 1. Xcode app project (build tool plugin)

1. In Xcode: **File → Add Package Dependencies…**, paste `https://github.com/alejandrorangel/swiftui-stability-analyzer`, choose **Up to Next Major Version** from `0.8.0`, and click **Add Package**.
2. In **Choose Package Products**, set **Add to Target** to **None** for `swiftui-stability` and `StabilityCore`. Nothing gets linked into your app. Set `SwiftUIStabilityPlugin` to your app target, or to **None** and add it in step 3.
3. Select your app target → **Build Phases** → **Run Build Tool Plug-ins** → **+** → `SwiftUIStabilityPlugin`. If you picked the target in step 2, it's already there. Repeat for each target (app, frameworks) that contains SwiftUI views.
4. Build (⌘B). Xcode asks you once to **Trust & Enable** the plugin: until you do, the build stops with "Plugin SwiftUIStabilityPlugin … must be enabled before it can be used" in the Issue navigator; click **Trust & Enable** on that error and build again (command-line `xcodebuild -skipPackagePluginValidation` builds skip this step, so they can work while Xcode's don't). Warnings appear inline and in the Issue navigator, ending in `[stability]` or a rule name such as `[closure-captures-self]`. The build log (Report navigator → the build → "SwiftUI stability: <target>") has a summary: totals, the views that can't skip with their unstable inputs, warnings by rule, and the path of the full JSON report.

The first build compiles the analyzer and swift-syntax for your Mac: about 12 s for a Debug build and about 2 minutes for a Release build or Archive (measured on an Apple silicon Mac); later builds reuse it. After that the analyzer runs on every build: parsing only, nothing is compiled into your app. `xcodebuild` on CI needs `-skipPackagePluginValidation`, the command-line version of Trust & Enable.

To remove it, delete the plugin from **Run Build Tool Plug-ins** and the package from the project's **Package Dependencies**.

Unrelated to the plugin but easy to mix up with it: opening an older project in a newer Xcode can offer "Update to recommended settings", which changes things like the deployment target and `LastUpgradeCheck`. Review that diff separately before committing the plugin change.

### 2. Swift package target

```swift
dependencies: [
    .package(url: "https://github.com/alejandrorangel/swiftui-stability-analyzer", from: "0.8.0"),
],
targets: [
    .target(
        name: "MyFeature",
        plugins: [.plugin(name: "SwiftUIStabilityPlugin", package: "swiftui-stability-analyzer")]
    ),
]
```

`swift build` or Xcode then report the warnings. [`Examples/PluginDemo`](Examples/PluginDemo) is a working example.

### 3. Command-line tool (and agent skill)

```sh
git clone https://github.com/alejandrorangel/swiftui-stability-analyzer
cd swiftui-stability-analyzer
scripts/install.sh --skill     # ~/.local/bin/swiftui-stability; --skill also installs the Claude Code skill
swiftui-stability --version
```

Re-run `git pull && scripts/install.sh --skill` to update. The skill (`~/.claude/skills/swiftui-stability`) tells AI agents when to run the analyzer, how to read its output, and how to fix each rule. Leave out `--skill` to install only the command.

### 4. Xcode Source Editor Extension (one-click fixes)

```sh
scripts/install-extension.sh   # builds it, signs it, installs ~/Applications/SwiftUI Stability.app, opens it once
```

**Signing:** Xcode only loads extensions signed with an Apple-issued certificate; an ad-hoc signature is silently ignored (Console shows `Xcode Extension does not meet code signing requirement`). The script signs with the **Apple Development** certificate in your keychain (or `SWIFTUI_STABILITY_SIGNING_IDENTITY="<name or SHA-1>"`), manually and without a provisioning profile, so nothing is registered with Apple. No certificate yet? Xcode → Settings → Accounts → your Apple ID (a free Personal Team works) → Manage Certificates → + Apple Development.

Then turn it on in **System Settings → General → Login Items & Extensions → Xcode Source Editor**, restart Xcode, and use **Editor → SwiftUI Stability** with the cursor on the code (assign shortcuts in Xcode → Settings → Key Bindings):

| Command | What it does |
|---|---|
| Capture What the Closure Needs | Fixes `closure-captures-self`: `{ model.select(item) }` → `{ [model] in model.select(item) }`. Explains instead when the closure writes the view's state or calls its methods |
| Make Equatable Without Closures | Adds `Equatable` and a `nonisolated static func ==` comparing every input except closures and SwiftUI-owned state (`===` for objects) |
| Toggle Self._printChanges() | Adds or removes `let _ = Self._printChanges()` at the top of the view's `body` (or a modifier's `body(content:)`) |
| Ignore Finding on This Line | Inserts `// swiftui-stability:ignore <rule> — ` above the line, for the reason |

Xcode gives an extension only the current file, so the commands analyze that file alone; types declared elsewhere show as unknown there. For whole-module results use the build plugin: warnings in the Issue navigator and a summary in the build log.

Not showing up in the Editor menu? Check that it's enabled under **Xcode Source Editor** (in the By App view it's listed under SwiftUI Stability, not Xcode), that Xcode was restarted, and Console (filter "IDEExtension") for a signing error.

## Use the command-line tool

```sh
swiftui-stability analyze MyApp/                  # report (pass a whole module so types resolve across files)
swiftui-stability analyze MyApp/ --unstable-only  # only what needs attention
swiftui-stability analyze MyApp/ --json           # for agents and scripts
swiftui-stability analyze MyApp/ --format xcode   # file:line: warning: … lines, as the plugin prints

swiftui-stability dump MyApp/                     # writes stability/baseline.stability — commit it
swiftui-stability check MyApp/                    # exit 1 on changes; --ignore-non-regressive to fail only on regressions
```

Example (`Examples/Sample`):

```
ProfileView  skippable: depends  Examples/Sample/Views.swift:22
  stable   user: User  — Equatable
  stable   theme: Theme  — all stored properties are stable
  runtime  onTap: () -> Void  — closure: equal unless the caller's closure captures changing state (e.g. its `self`)
  owned    @State isExpanded: Bool  — owned by SwiftUI, not compared; writes re-run body
  owned    @Environment model: ProfileModel  — not compared; re-runs body only when properties it reads change
  info [closure-property] line 25: `onTap` is a closure. SwiftUI compares closures by what they capture: …

ProfileScreen  skippable: yes  Examples/Sample/Views.swift:62
  owned    @State taps: Int  — owned by SwiftUI, not compared; writes re-run body
  stable   user: User  — Equatable
  warning [closure-captures-self] line 68: The closure passed to `ProfileView` as `onTap:` reads `taps`, so it
    captures `self` and differs whenever `ProfileScreen`'s own state or inputs change: `ProfileView` re-runs each time. …
```

- **skippable:** `yes` means every compared input is stable, or the type is `Equatable`. `depends` means a generic input, a closure (it depends on what callers capture), or a type from another module. `no` means an input never compares equal.
- **Property levels:** `stable`, `runtime` (depends on the caller: a generic or a closure), `unknown` and `unstable` describe properties SwiftUI compares.
- **Call sites:** whether a closure compares equal is decided where it's written, so `closure-captures-self` is reported on the parent's line that passes it.

The rules are measured, not guessed: [Validation/RESULTS.md](Validation/RESULTS.md) has how SwiftUI really behaves (iOS 27) and how the predictions compare (40/40), reproducible with `Validation/run.sh`. `owned` is SwiftUI's own storage (`@State`, `@Environment`…): it isn't compared, but changes to it invalidate the view directly.

`check` after a model type in another file becomes unstable:

```
~ ProfileView.user: User stable → User unstable   ← regression
```

What's analyzed: structs conforming to `View`, `ViewModifier` (`body(content:)`), and `UIViewRepresentable` / `UIViewControllerRepresentable` / their AppKit equivalents (SwiftUI compares their stored properties before calling `update…`). Conformance through your own protocols and typealiases counts (`protocol Screen: View`), and so do members in extensions, in any analyzed file: a finding there is reported at the extension's line, with its own `file` in `--json`. All `#if` branches are read, since the analyzer doesn't know your build settings; two declarations with the same name in different branches are both reported (the second as `Name #2` in the baseline).

In Xcode, only `warning` findings and views that can't skip are reported (Xcode drops info-level notes from plugins); `info` findings appear only in `analyze` output, and totals in the build-log summary. Each plugin run also writes the full JSON report (`<Target>.stability.json`) to the plugin's output directory in DerivedData (`…/BuildToolPluginIntermediates/…/SwiftUIStabilityPlugin/`).

## Rules

| Rule | Severity | What |
|---|---|---|
| `closure-captures-self` | warning | At a call site: a closure (or a method reference) passed to a child reads the parent's state or methods, so it captures `self`, differs on every parent update, and re-runs the child. Measured. Fix: `{ [model] in model.select(item) }` |
| `stored-view-builder` | warning | `let content: () -> Content`: callers' content usually captures their `self`; store `Content` instead |
| `any-view` | warning / info | A stored `AnyView` never compares equal (measured), so the view re-runs on every parent update (warning); `AnyView(…)` in a body (info) |
| `closure-property` | info | A stored closure: stable only if callers pass closures that don't capture their `self` |
| `observed-object-initialized` | warning | `@ObservedObject var x = X()` is recreated by the parent |
| `state-plain-class` | warning | `@State` holds a plain class and `body` reads it (`box.offset`): changing it won't re-run `body`. Holding one only for event handlers or to pass on is fine |
| `state-observable-object` | warning | `@State` holds an ObservableObject and `body` reads it: `@State` doesn't subscribe. Use `@StateObject`, or read it in a child with `@ObservedObject`. Passing it to children is fine |
| `frequent-updates` | warning / info | An observed object whose class has a display link, timer or sleep loop that writes observed state on each tick (directly or through its own methods; one-shot writes followed by `break`/`return` don't count). Each tick re-runs `body`. Warning for an ObservableObject (whole body), info for `@Observable` |
| `foreach-inline-transform` | warning | `ForEach(items.filter …)` recomputed every body |
| `foreach-indices` | warning | `ForEach(items.indices)` ties identity to position |
| `foreach-id-self` | info | `id: \.self` identifies rows by value |
| `observable-object` | info | ObservableObject invalidates on any `@Published` change |

### Measure at runtime: `trace`

`trace` records the app with Instruments' View Body instrument (no code changes), counts `body` runs and time per view, and with `--sources` compares each view with the static analysis:

```sh
swiftui-stability trace --app path/to/MyApp.app --device "iPhone 17" --sources MyApp/   # launch and record 10 s
swiftui-stability trace --attach MyApp --device "iPhone 17" --time-limit 30s --sources MyApp/   # use the app meanwhile
swiftui-stability trace --trace recording.trace --sources MyApp/   # a recording made in Instruments
```

```
Runs  Total ms  View                                Verdict
  21      0.68  AnyViewInput                        confirmed  — skippable: no (content)
  21      0.58  ClosureCapturingParentInput         confirmed  — ContentView passes a closure capturing `self` (line 40)
  21      0.61  ChangingInput                       unexplained  — a changing input: value
   2      0.64  ArrayInput                          quiet
```

- **confirmed:** predicted to re-run with its parent, and it's hot (`--hot`, default 10 runs).
- **unexplained:** hot without a predicted cause. The hint lists what it owns, observes or receives; confirm with `let _ = Self._printChanges()`.
- **not-rerunning:** predicted, but cold: the parent rarely updates (nothing to fix), or a wrong prediction worth reporting.
- `--json` for agents. Works on simulators and devices; the per-view counts match the views' own counters exactly (checked on StabilityLab). Release builds give the most realistic times.

### Suppressing a finding

When a finding is intended, say so next to the code with `// swiftui-stability:ignore <rule> — reason`:

```swift
// swiftui-stability:ignore state-plain-class — holds a weak scroll view and the last handled row;
// its changes must not re-render.
@State private var tracker = ScrollTracker()

let onTap: () -> Void  // swiftui-stability:ignore closure-property
```

- **In a comment above the code**, it can be on any line of the comment block (so the reason can wrap) and applies to the first code line after the block, including attribute lines such as `@MainActor`. A blank line between the comment and the code detaches it.
- **At the end of a line**, it applies to that line.

List several rules separated by commas, or leave out the rule to silence every finding on that line. `// swiftui-stability:ignore stability` on a type's declaration silences its "can't skip" warning in Xcode. The baseline still records the type, so `check` still catches it getting worse. Suppressed findings are listed in `analyze` output and in `--json` (`suppressed`).

## CI (GitHub Actions)

Commit a baseline (`swiftui-stability dump MyApp/` → `stability/baseline.stability`), then fail pull requests that make views less stable or add warnings:

```yaml
- name: SwiftUI stability
  run: |
    git clone --depth 1 --branch 0.8.0 https://github.com/alejandrorangel/swiftui-stability-analyzer /tmp/ssa
    swift build -c release --package-path /tmp/ssa --product swiftui-stability
    /tmp/ssa/.build/release/swiftui-stability check MyApp/ --ignore-non-regressive
```

The baseline has each view's skippability, its properties' stability, and how many warnings it has per rule (`[closure-captures-self] 2`). Info and ignored findings aren't recorded, nor is `any-view` (its property is already recorded as unstable), and neither are line numbers, so moving code doesn't change the file. `check` reports a new warning as `+ ProfileScreen [closure-captures-self] (1)   ← regression`.

To accept an intended change, run `dump` again and commit the updated baseline together with the code. Baselines from 0.8 and earlier don't record warnings: `check` still works with them, but says so and skips that part until you run `dump`. Older versions can't read the new file, so update the version your CI uses at the same time.

### Xcode Cloud and other CI building with the plugin

Build tool plugins need to be trusted once (Xcode's Trust & Enable). `xcodebuild` takes `-skipPackagePluginValidation`; on Xcode Cloud, which runs its own `xcodebuild`, the usual approach is a `ci_scripts/ci_post_clone.sh` that sets Xcode's (misspelled) default:

```sh
#!/bin/sh
defaults write com.apple.dt.Xcode IDESkipPackagePluginFingerprintValidatation -bool YES
```

If you'd rather not add the plugin to a CI-built project, run `swiftui-stability check` as a CI step instead (above): it needs no project change.

## Develop

```sh
swift build
swift test
xcodebuild -project EditorExtension/SwiftUIStability.xcodeproj -scheme SwiftUIStability CODE_SIGN_IDENTITY=- build   # builds; Xcode won't load an ad-hoc build
Validation/run.sh "iPhone 17"   # the measured rules still hold
```

## Inspiration

This project is inspired by [compose-stability-analyzer](https://github.com/skydoves/compose-stability-analyzer) by [Jaewoong Eum (skydoves)](https://github.com/skydoves), which does this for Jetpack Compose. It borrows that project's ideas and vocabulary: the four stability levels (stable, runtime, unknown, unstable), a committed baseline checked in CI (`dump` / `check`, with `~ + -` change notation), inline IDE feedback, and runtime tracing as the next step. The implementation is separate, and this project isn't affiliated with it.

SwiftUI's diffing rules are undocumented. The model started from public write-ups and is now checked against measurements ([Validation/RESULTS.md](Validation/RESULTS.md)); the write-ups were chiefly [Airbnb's Understanding and Improving SwiftUI Performance](https://airbnb.tech/web/understanding-and-improving-swiftui-performance/) and [Chris Eidhof's notes on SwiftUI view equality](https://chris.eidhof.nl/note/swiftui-view-equality); see [PLAN.md](PLAN.md) for what still needs verifying.
