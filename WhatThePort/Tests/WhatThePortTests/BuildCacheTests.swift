import Foundation
import Testing
@testable import WhatThePort

/// Serialized: the store tests share the folders preference.
@Suite(.serialized) struct BuildCacheTests {
    @Test func classifiesByNameAndManifest() {
        let cases: [(String, Set<String>, ArtifactKind?)] = [
            ("node_modules", [], .nodeModules), (".next", [], .next), (".turbo", [], .turbo),
            ("target", ["Cargo.toml"], .rust), ("target", ["pom.xml"], .java), ("target", ["README.md"], nil),
            (".build", ["Package.swift"], .swift), (".build", [], nil),
            ("Pods", ["Podfile"], .cocoaPods), ("Pods", [], nil),
            ("DerivedData", [], .xcode), ("__pycache__", [], .pythonCache),
            ("dist", ["package.json"], .webBuild), ("dist", [], nil), ("vendor", ["composer.json"], nil),
            ("build", ["build.gradle.kts"], .java), ("build", ["App.xcodeproj"], .xcode), ("src", ["package.json"], nil),
        ]
        for (name, siblings, expected) in cases {
            #expect(BuildCacheScanner.classify(name, path: "/nonexistent/\(name)", siblings: siblings)?.kind == expected, "\(name) beside \(siblings)")
        }
    }

    @Test func findsArtifactsAndSkipsWhatIsntOne() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let found = Set(BuildCacheScanner.gitFilter(BuildCacheScanner.discover(roots: [fixture.root])).map(\.path))
        let expected = ["web/node_modules", "web/.next", "rusty/target", "tagged/cache-store", "py/__pycache__", "py/.venv"]
        for path in expected { #expect(found.contains(fixture.root + "/" + path), "missing \(path)") }
        for path in ["web/src", "web/linked", "py/venv", "web/node_modules/pkg/node_modules"] {
            #expect(!found.contains(fixture.root + "/" + path), "unexpected \(path)")
        }
        if BuildCacheScanner.gitPath != nil {
            #expect(found.contains(fixture.root + "/web/dist"), "dist is ignored by git")
            #expect(!found.contains(fixture.root + "/web/build"), "build is not ignored, so it may be committed output")
        }
    }

    @Test func groupsByProjectAndMeasures() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let projects = BuildCacheScanner.scan(roots: [fixture.root])
        let web = try #require(projects.first { $0.root == fixture.root + "/web" })
        let modules = try #require(web.artifacts.first { $0.kind == .nodeModules })
        #expect(modules.size >= 64 * 1024)
        #expect(modules.reclaimable <= modules.size)
        #expect(web.relativePath(of: modules) == "node_modules")
        // Folders without a repository group under their top-level folder.
        #expect(projects.contains { $0.root == fixture.root + "/rusty" && $0.artifacts.contains { $0.kind == .rust } })
    }

    @Test func reusesUnchangedMeasurements() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let first = BuildCacheScanner.scan(roots: [fixture.root]).flatMap(\.artifacts)
        var reuse: [String: BuildArtifact] = [:]
        for var artifact in first {
            artifact.size = 42
            reuse[artifact.path] = artifact
        }
        let second = BuildCacheScanner.scan(roots: [fixture.root], reuse: reuse).flatMap(\.artifacts)
        #expect(!second.isEmpty && second.allSatisfy { $0.size == 42 })
    }

    @Test func deletesOnlyArtifactsInsideScannedFolders() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let artifacts = BuildCacheScanner.scan(roots: [fixture.root]).flatMap(\.artifacts)
        let modules = try #require(artifacts.first { $0.path == fixture.root + "/web/node_modules" })

        // Outside the scanned folders.
        #expect(!BuildCacheScanner.remove(modules, roots: [fixture.root + "/rusty"]))
        // Replaced by a symlink since the scan.
        let moved = fixture.root + "/web/modules-real"
        try FileManager.default.moveItem(atPath: modules.path, toPath: moved)
        try FileManager.default.createSymbolicLink(atPath: modules.path, withDestinationPath: moved)
        #expect(!BuildCacheScanner.remove(modules, roots: [fixture.root]))
        #expect(FileManager.default.fileExists(atPath: moved + "/pkg/index.js"))
        try FileManager.default.removeItem(atPath: modules.path)
        try FileManager.default.moveItem(atPath: moved, toPath: modules.path)
        // Turned into a repository of its own.
        try FileManager.default.createDirectory(atPath: modules.path + "/.git", withIntermediateDirectories: true)
        #expect(!BuildCacheScanner.remove(modules, roots: [fixture.root]))
        try FileManager.default.removeItem(atPath: modules.path + "/.git")

        #expect(BuildCacheScanner.remove(modules, roots: [fixture.root]))
        #expect(!FileManager.default.fileExists(atPath: modules.path))
        #expect(FileManager.default.fileExists(atPath: fixture.root + "/web/package.json"))
        #expect(FileManager.default.fileExists(atPath: fixture.root + "/web/src/index.ts"))
    }

    /// The page's flow: scan in the background, delete what's picked, free the space.
    @MainActor @Test func storeScansAndDeletes() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let saved = UserDefaults.standard.object(forKey: Preferences.cacheFolders)
        defer { UserDefaults.standard.set(saved, forKey: Preferences.cacheFolders) }
        let store = BuildCacheStore()
        store.setFolders([fixture.root])
        store.scan(force: true)
        for _ in 0..<200 where store.isScanning { try await Task.sleep(for: .milliseconds(25)) }
        #expect(!store.isScanning)
        let modules = fixture.root + "/web/node_modules", next = fixture.root + "/web/.next"
        #expect(store.projects.flatMap(\.artifacts).contains { $0.path == modules })

        store.delete([modules, next])
        #expect(!store.projects.flatMap(\.artifacts).contains { $0.path == modules || $0.path == next })
        #expect(store.cleanup?.jobs.map(\.id).sorted() == [next, modules].sorted())
        for _ in 0..<200 where store.cleanup?.isFinished == false { try await Task.sleep(for: .milliseconds(25)) }
        let cleanup = try #require(store.cleanup)
        #expect(cleanup.isFinished && cleanup.failed == 0)
        #expect(cleanup.freed > 0 && cleanup.freed == cleanup.total && cleanup.progress == 1)
        #expect(!FileManager.default.fileExists(atPath: modules) && !FileManager.default.fileExists(atPath: next))
        #expect(FileManager.default.fileExists(atPath: fixture.root + "/rusty/target"))
        #expect(FileManager.default.fileExists(atPath: fixture.root + "/web/src/index.ts"))
    }

    /// Deleting works through a queue one folder at a time; cancelling puts
    /// the folders that haven't started back in the list, untouched.
    @MainActor @Test func cancelsQueuedDeletes() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let saved = UserDefaults.standard.object(forKey: Preferences.cacheFolders)
        defer { UserDefaults.standard.set(saved, forKey: Preferences.cacheFolders) }
        let store = BuildCacheStore()
        store.setFolders([fixture.root])
        store.scan(force: true)
        for _ in 0..<200 where store.isScanning { try await Task.sleep(for: .milliseconds(25)) }
        let paths = ["/web/node_modules", "/rusty/target", "/py/__pycache__"].map { fixture.root + $0 }
        #expect(Set(paths).isSubset(of: store.projects.flatMap(\.artifacts).map(\.path)))

        store.delete(Set(paths))
        let jobs = try #require(store.cleanup?.jobs)
        #expect(jobs.count == 3 && jobs.filter { $0.state == .deleting }.count == 1 && store.cleanup?.queued == 2)
        let started = try #require(store.cleanup?.current?.id)
        store.cancelQueued()
        #expect(store.cleanup?.jobs.map(\.id) == [started])
        let restored = paths.filter { $0 != started }
        #expect(Set(restored).isSubset(of: store.projects.flatMap(\.artifacts).map(\.path)))

        for _ in 0..<200 where store.cleanup?.isFinished == false { try await Task.sleep(for: .milliseconds(25)) }
        #expect(store.cleanup?.isFinished == true)
        #expect(!FileManager.default.fileExists(atPath: started))
        #expect(restored.allSatisfy { FileManager.default.fileExists(atPath: $0) })
    }

    @Test func reportsProgressWhileRemoving() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let modules = try #require(BuildCacheScanner.scan(roots: [fixture.root]).flatMap(\.artifacts).first { $0.name == "node_modules" })
        var reported: [Double] = []
        #expect(BuildCacheScanner.remove(modules, roots: [fixture.root]) { reported.append($0) })
        #expect(!reported.isEmpty && reported == reported.sorted() && reported.last == 1)
        #expect(!FileManager.default.fileExists(atPath: modules.path))
    }

    /// Worktrees take space beyond their caches: their own checkout. It's
    /// measured without the caches inside, and worktrees without caches are
    /// still listed so you can see what they take.
    @Test func measuresWorktreeCheckouts() throws {
        guard let git = BuildCacheScanner.gitPath else { return }
        let root = (NSTemporaryDirectory() as NSString).appendingPathComponent("wtp-worktrees-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(atPath: root) }
        func write(_ path: String, bytes: Int) throws {
            let url = URL(fileURLWithPath: root + "/" + path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try String(repeating: "x", count: bytes).write(to: url, atomically: false, encoding: .utf8)
        }
        func run(_ arguments: String...) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: git)
            process.arguments = ["-C", root + "/shop", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "core.hooksPath=/dev/null"] + arguments
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            #expect(process.terminationStatus == 0, "git \(arguments.joined(separator: " "))")
        }
        try write("shop/package.json", bytes: 2)
        try write("shop/src/app.ts", bytes: 16 * 1024)
        try run("init", "-q")
        try run("add", ".")
        try run("commit", "-qm", "init")
        try run("worktree", "add", "-q", "-b", "cart", root + "/shop-cart")
        try run("worktree", "add", "-q", "-b", "search", root + "/shop-search")
        try write("shop-cart/node_modules/pkg/index.js", bytes: 256 * 1024)
        try write("shop-search/assets/hero.png", bytes: 128 * 1024)

        let projects = BuildCacheScanner.scan(roots: [root])
        let cart = try #require(projects.first { $0.name == "shop-cart" })
        let search = try #require(projects.first { $0.name == "shop-search" })
        #expect(cart.repository == "shop" && search.repository == "shop")
        #expect(cart.repositoryRoot.map { ($0 as NSString).lastPathComponent } == "shop")
        // The checkout leaves out node_modules, which is counted as a cache.
        let cartCheckout = try #require(cart.checkout)
        #expect(cartCheckout.reclaimable >= 16 * 1024 && cartCheckout.reclaimable < 128 * 1024)
        #expect(cart.reclaimable >= 256 * 1024)
        // No caches, but its files still take space.
        #expect(search.artifacts.isEmpty && search.checkoutBytes >= 128 * 1024)
        // The main repository has neither.
        #expect(!projects.contains { $0.name == "shop" })

        // Unchanged worktrees keep their measurement.
        var reuse: [String: WorktreeCheckout] = [:]
        for project in projects { if var checkout = project.checkout { checkout.reclaimable = 7; reuse[project.root] = checkout } }
        let again = BuildCacheScanner.scan(roots: [root], reuseCheckouts: reuse)
        #expect(again.compactMap(\.checkout).allSatisfy { $0.reclaimable == 7 })
    }

    /// Removing a worktree: git's status decides what is kept and what to warn
    /// about, the branch stays, and tracked changes are never thrown away.
    @Test func removesWorktreesOnlyWhenNothingTrackedIsLost() throws {
        guard BuildCacheScanner.gitPath != nil else { return }
        let root = (NSTemporaryDirectory() as NSString).appendingPathComponent("wtp-remove-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(atPath: root) }
        func write(_ path: String, _ contents: String = "x") throws {
            let url = URL(fileURLWithPath: root + "/" + path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try contents.write(to: url, atomically: false, encoding: .utf8)
        }
        func git(_ arguments: String...) {
            let result = BuildCacheScanner.git(["-c", "user.name=t", "-c", "user.email=t@t"] + arguments, in: root + "/shop")
            #expect(result.status == 0, "git \(arguments.joined(separator: " "))")
        }
        try write("shop/package.json", "{}")
        try write("shop/.gitignore", "node_modules/\n.env\n")
        try write("shop/src/app.ts")
        git("init", "-q")
        git("add", ".")
        git("commit", "-qm", "init")
        for name in ["clean", "loose", "busy"] { git("worktree", "add", "-q", "-b", name, root + "/shop-" + name) }
        try write("shop-clean/node_modules/pkg/index.js", String(repeating: "x", count: 4096))
        try write("shop-loose/NOTES.md")
        try write("shop-loose/.env", "TOKEN=1")
        try write("shop-busy/src/app.ts", "changed")

        let projects = BuildCacheScanner.scan(roots: [root])
        func project(_ name: String) throws -> CacheProject { try #require(projects.first { $0.name == name }) }
        func status(_ name: String) throws -> WorktreeStatus {
            let worktree = try project(name)
            return try #require(BuildCacheScanner.worktreeStatus(worktree.root, artifacts: worktree.artifacts.map(\.path)))
        }
        let clean = try status("shop-clean"), loose = try status("shop-loose"), busy = try status("shop-busy")
        // node_modules is a cache, not untracked work.
        #expect(clean.blocker == nil && !clean.hasWarnings)
        #expect(loose.blocker == nil && loose.untracked == ["NOTES.md"] && loose.secrets == [".env"])
        #expect(busy.blocker == .changes(1))
        #expect(BuildCacheScanner.looksSecret(".env.local") && !BuildCacheScanner.looksSecret(".env.example") && !BuildCacheScanner.looksSecret("index.ts"))

        #expect(BuildCacheScanner.removeWorktree(try project("shop-clean"), roots: [root]))
        #expect(BuildCacheScanner.removeWorktree(try project("shop-loose"), roots: [root]))
        #expect(!BuildCacheScanner.removeWorktree(try project("shop-busy"), roots: [root]))
        #expect(!FileManager.default.fileExists(atPath: root + "/shop-clean") && !FileManager.default.fileExists(atPath: root + "/shop-loose"))
        #expect(FileManager.default.fileExists(atPath: root + "/shop-busy/src/app.ts"))
        // Outside the scanned folders, nothing happens.
        #expect(!BuildCacheScanner.removeWorktree(try project("shop-busy"), roots: [root + "/elsewhere"]))
        // The branches stay, and git no longer lists the removed worktrees.
        let branches = BuildCacheScanner.git(["branch", "--format=%(refname:short)"], in: root + "/shop").lines
        #expect(Set(["clean", "loose", "busy"]).isSubset(of: branches))
        let listed = BuildCacheScanner.git(["worktree", "list", "--porcelain"], in: root + "/shop").lines.filter { $0.hasPrefix("worktree ") }
        #expect(listed.count == 2)
    }

    /// The page's flow for worktrees: check with git, queue the removal, and
    /// the worktree leaves the list and the disk.
    @MainActor @Test func storeRemovesWorktrees() async throws {
        guard BuildCacheScanner.gitPath != nil else { return }
        let root = (NSTemporaryDirectory() as NSString).appendingPathComponent("wtp-store-wt-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(atPath: root) }
        try FileManager.default.createDirectory(atPath: root + "/app", withIntermediateDirectories: true)
        try "x".write(toFile: root + "/app/README.md", atomically: false, encoding: .utf8)
        for arguments in [["init", "-q"], ["add", "."], ["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "init"],
                          ["worktree", "add", "-q", "-b", "old", root + "/app-old"]] {
            #expect(BuildCacheScanner.git(arguments, in: root + "/app").status == 0)
        }
        let saved = UserDefaults.standard.object(forKey: Preferences.cacheFolders)
        defer { UserDefaults.standard.set(saved, forKey: Preferences.cacheFolders) }
        let store = BuildCacheStore()
        store.setFolders([root])
        store.scan(force: true)
        for _ in 0..<200 where store.isScanning { try await Task.sleep(for: .milliseconds(25)) }
        let worktree = try #require(store.projects.first { $0.name == "app-old" })
        store.checkWorktrees([worktree])
        for _ in 0..<200 where store.worktreeStatuses[worktree.root] == nil { try await Task.sleep(for: .milliseconds(25)) }
        #expect(store.worktreeStatuses[worktree.root]?.blocker == nil)

        store.delete([], worktrees: [worktree.root])
        #expect(!store.projects.contains { $0.root == worktree.root })
        #expect(store.cleanup?.jobs.first?.isWorktree == true)
        for _ in 0..<200 where store.cleanup?.isFinished == false { try await Task.sleep(for: .milliseconds(25)) }
        #expect(store.cleanup?.failed == 0)
        #expect(!FileManager.default.fileExists(atPath: worktree.root))
        #expect(FileManager.default.fileExists(atPath: root + "/app/README.md"))
    }

    /// A repository and its worktrees share one row, placed by everything they take.
    @Test func groupsWorktreesWithTheirRepository() {
        func project(_ root: String, caches: UInt64, checkout: UInt64? = nil, repository: String? = nil) -> CacheProject {
            let artifacts = caches == 0 ? [] : [BuildArtifact(path: root + "/node_modules", kind: .nodeModules, size: caches, reclaimable: caches, modified: .distantPast)]
            return CacheProject(root: root, name: (root as NSString).lastPathComponent, repository: repository.map { ($0 as NSString).lastPathComponent },
                                repositoryRoot: repository, branch: nil, lastUsed: .distantPast, artifacts: artifacts,
                                checkout: checkout.map { WorktreeCheckout(reclaimable: $0, stamp: nil) })
        }
        let projects = [
            project("/p/shop", caches: 500),
            project("/p/blog", caches: 400),
            project("/p/shop-a", caches: 10, checkout: 300, repository: "/p/shop"),
            project("/p/shop-b", caches: 0, checkout: 300, repository: "/p/shop"),
            project("/p/solo-a", caches: 0, checkout: 100, repository: "/p/solo"),
        ]
        let items = CacheRowItem.items(projects.sorted(by: CacheProject.largerFirst))
        #expect(items.map(\.id) == ["worktrees:/p/shop", "/p/blog", "/p/solo-a"])
        guard case .worktrees(let shop) = items[0] else { return #expect(Bool(false)) }
        #expect(shop.main?.root == "/p/shop" && shop.members.map(\.root) == ["/p/shop", "/p/shop-a", "/p/shop-b"])
        #expect(shop.reclaimable == 510 && shop.checkoutBytes == 600)
        #expect(items[0].segments == [.kind(.nodeModules), .worktrees] && items[1].segments == [.kind(.nodeModules)])
    }

    @MainActor @Test func keepsOutermostFolders() {
        #expect(BuildCacheStore.outermost(["/a/b", "/a", "/c/", "/A", "/ab"]) == ["/a", "/ab", "/c"])
    }

    /// Parses Cargo's global config (`~/.cargo/config.toml` / `CARGO_TARGET_DIR`)
    /// so shared target folders outside project trees are discovered automatically.
    @Test func discoversExternalCargoTargetDirectories() throws {
        let toml = """
        # Shared Cargo build cache
        [net]
        target-dir = "/wrong/section"

        [build.nested]
        target-dir = "/wrong/nested"

        [build]
        # target-dir = "/commented/out"
        target-dir = "/Users/dev/.cache/cargo-target" # inline comment
        """
        #expect(BuildCacheScanner.parseCargoTargetDir(toml) == "/Users/dev/.cache/cargo-target")
        #expect(BuildCacheScanner.parseCargoTargetDir("build.target-dir = '~/cargo-shared'\n") == "~/cargo-shared")
        #expect(BuildCacheScanner.parseCargoTargetDir("[build]\ntarget-dir = '/tmp/rust#1'\n") == "/tmp/rust#1")

        let fakeHome = (NSTemporaryDirectory() as NSString).appendingPathComponent("wtp-cargo-home-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(atPath: fakeHome) }
        try FileManager.default.createDirectory(atPath: fakeHome + "/.cargo", withIntermediateDirectories: true)
        try "[build]\ntarget-dir = \"~/.cache/cargo-target\"\n".write(toFile: fakeHome + "/.cargo/config.toml", atomically: false, encoding: .utf8)
        try "[build]\ntarget-dir = \"~/.cache/ignored-legacy\"\n".write(toFile: fakeHome + "/.cargo/config", atomically: false, encoding: .utf8)

        let fromConfig = BuildCacheScanner.cargoTargetDirectories(home: fakeHome, environment: [:])
        #expect(fromConfig == [fakeHome + "/.cache/cargo-target"])

        let withEnv = BuildCacheScanner.cargoTargetDirectories(
            home: fakeHome,
            environment: ["CARGO_TARGET_DIR": fakeHome + "/.cache/env-target"]
        )
        #expect(withEnv == [fakeHome + "/.cache/env-target", fakeHome + "/.cache/cargo-target"])

        // Never returns home itself or paths inside ~/Library.
        let blocked = BuildCacheScanner.cargoTargetDirectories(
            home: fakeHome,
            environment: ["CARGO_TARGET_DIR": fakeHome + "/Library/Caches/cargo"]
        )
        #expect(blocked == [fakeHome + "/.cache/cargo-target"])
    }

    /// A scanned root that itself carries Cargo's `CACHEDIR.TAG` (like `~/.cache/cargo-target`)
    /// splits into its profile/target subdirectories (so `debug` can be deleted without wiping `native-dev`),
    /// tracks freshness inside profile folders, and falls back to the root when flat.
    @Test func scansAndDeletesRootCargoTargetDirectory() throws {
        let base = (NSTemporaryDirectory() as NSString).appendingPathComponent("wtp-cargo-root-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(atPath: base) }
        let target = base + "/cargo-target"
        try FileManager.default.createDirectory(atPath: target + "/debug/deps", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: target + "/native-dev", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: target + "/tmp", withIntermediateDirectories: true)
        let tag = """
        Signature: 8a477f597d28d172789f06886806bc55
        # This file is a cache directory tag created by cargo.
        """
        try tag.write(toFile: target + "/CACHEDIR.TAG", atomically: false, encoding: .utf8)
        try String(repeating: "r", count: 32 * 1024).write(toFile: target + "/debug/deps/app", atomically: false, encoding: .utf8)
        try String(repeating: "n", count: 16 * 1024).write(toFile: target + "/native-dev/app", atomically: false, encoding: .utf8)
        try "{}".write(toFile: target + "/.rustc_info.json", atomically: false, encoding: .utf8)

        // Make `debug` itself look old while `debug/deps` is recent.
        let oldDate = Date(timeIntervalSinceNow: -30 * 86_400)
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: target)
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: target + "/debug")

        let projects = BuildCacheScanner.scan(roots: [target])
        let project = try #require(projects.first { $0.root == target })
        #expect(Set(project.artifacts.map(\.name)) == ["debug", "native-dev"])
        let debug = try #require(project.artifacts.first { $0.name == "debug" })
        let nativeDev = try #require(project.artifacts.first { $0.name == "native-dev" })
        #expect(debug.kind == .rust && nativeDev.kind == .rust)
        #expect(debug.size >= 32 * 1024 && nativeDev.size >= 16 * 1024)
        #expect(Date().timeIntervalSince(debug.modified) < 60)

        // Also recognized as `.rust` when discovered beneath a parent root.
        let nested = BuildCacheScanner.scan(roots: [base])
        let nestedArtifact = try #require(nested.flatMap(\.artifacts).first { $0.path == target })
        #expect(nestedArtifact.kind == .rust)

        // Deleting `debug` frees it without touching `native-dev`.
        #expect(BuildCacheScanner.remove(debug, roots: [target]))
        #expect(!FileManager.default.fileExists(atPath: debug.path))
        #expect(FileManager.default.fileExists(atPath: nativeDev.path))
        #expect(FileManager.default.fileExists(atPath: target + "/CACHEDIR.TAG"))

        // Flat Cargo target directory (no profile subdirs) still scans and deletes as a whole.
        let flat = base + "/cargo-flat"
        try FileManager.default.createDirectory(atPath: flat, withIntermediateDirectories: true)
        try tag.write(toFile: flat + "/CACHEDIR.TAG", atomically: false, encoding: .utf8)
        try "{}".write(toFile: flat + "/.rustc_info.json", atomically: false, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: flat)
        let flatProjects = BuildCacheScanner.scan(roots: [flat])
        let flatArtifact = try #require(flatProjects.first?.artifacts.first)
        #expect(flatArtifact.path == flat && flatArtifact.kind == .rust)
        #expect(Date().timeIntervalSince(flatArtifact.modified) < 60)
        #expect(BuildCacheScanner.remove(flatArtifact, roots: [flat]))
        #expect(!FileManager.default.fileExists(atPath: flat))
    }

    /// Cargo home (`~/.cargo`) exposes only its tagged `registry` and `git` cache
    /// folders under one `.cargo` project, never touching `bin` or config files.
    @Test func scansCargoHomeRegistryAndGitCaches() throws {
        let fakeHome = (NSTemporaryDirectory() as NSString).appendingPathComponent("wtp-cargo-caches-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(atPath: fakeHome) }
        let cargoHome = fakeHome + "/.cargo"
        let tag = "Signature: 8a477f597d28d172789f06886806bc55\n# This file is a cache directory tag created by cargo.\n"
        try FileManager.default.createDirectory(atPath: cargoHome + "/registry/src", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: cargoHome + "/git/checkouts", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: cargoHome + "/bin", withIntermediateDirectories: true)
        try tag.write(toFile: cargoHome + "/registry/CACHEDIR.TAG", atomically: false, encoding: .utf8)
        try tag.write(toFile: cargoHome + "/git/CACHEDIR.TAG", atomically: false, encoding: .utf8)
        try String(repeating: "c", count: 16 * 1024).write(toFile: cargoHome + "/registry/src/crate.rs", atomically: false, encoding: .utf8)
        try String(repeating: "g", count: 8 * 1024).write(toFile: cargoHome + "/git/checkouts/repo.rs", atomically: false, encoding: .utf8)
        try "binary".write(toFile: cargoHome + "/bin/cargo-tool", atomically: false, encoding: .utf8)
        try "cache".write(toFile: cargoHome + "/.global-cache", atomically: false, encoding: .utf8)

        let discovered = BuildCacheScanner.cargoCacheDirectories(home: fakeHome, environment: [:])
        #expect(discovered == [cargoHome])

        let projects = BuildCacheScanner.scan(roots: discovered)
        let project = try #require(projects.first { $0.root == cargoHome })
        #expect(Set(project.artifacts.map(\.name)) == ["registry", "git"])
        #expect(project.artifacts.allSatisfy { $0.kind == .rust })
        let registry = try #require(project.artifacts.first { $0.name == "registry" })
        #expect(BuildCacheScanner.remove(registry, roots: discovered))
        #expect(!FileManager.default.fileExists(atPath: registry.path))
        #expect(FileManager.default.fileExists(atPath: cargoHome + "/bin/cargo-tool"))
    }

    /// Custom Next.js `distDir` folders (such as `.next-dev` or `.next_e2e`) beside
    /// `package.json` are recognized when they carry Next.js manifests, while lookalikes are ignored.
    @Test func detectsCustomNextDistDirAndSkipsLookalikes() throws {
        let root = (NSTemporaryDirectory() as NSString).appendingPathComponent("wtp-next-dist-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(atPath: root) }
        func write(_ path: String, _ contents: String) throws {
            let url = URL(fileURLWithPath: root + "/" + path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try contents.write(to: url, atomically: false, encoding: .utf8)
        }
        try write("web/package.json", "{}")
        try write("web/.next-dev/build-manifest.json", "{}")
        try write("web/.next-dev/cache/data", String(repeating: "a", count: 16 * 1024))
        try write("web/.next_e2e/BUILD_ID", "abc123")
        try write("web/.next-docs/README.md", "keep me")

        let projects = BuildCacheScanner.scan(roots: [root])
        let artifacts = projects.flatMap(\.artifacts)
        let nextDev = try #require(artifacts.first { $0.path == root + "/web/.next-dev" })
        let nextE2e = try #require(artifacts.first { $0.path == root + "/web/.next_e2e" })
        #expect(nextDev.kind == .next && nextE2e.kind == .next)
        #expect(nextDev.size >= 16 * 1024)
        #expect(!artifacts.contains { $0.path == root + "/web/.next-docs" })

        #expect(BuildCacheScanner.remove(nextDev, roots: [root]))
        #expect(!FileManager.default.fileExists(atPath: nextDev.path))
        #expect(FileManager.default.fileExists(atPath: root + "/web/.next-docs/README.md"))
    }

    /// Custom Xcode `-derivedDataPath` directories (e.g. `ios/build-sim`) are classified
    /// as Xcode caches instead of worktree checkouts, while unrelated folders with `Build/` are untouched.
    @Test func detectsCustomXcodeDerivedDataAndSkipsLookalikes() throws {
        let root = (NSTemporaryDirectory() as NSString).appendingPathComponent("wtp-xcode-dd-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(atPath: root) }
        func write(_ path: String, _ contents: String) throws {
            let url = URL(fileURLWithPath: root + "/" + path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try contents.write(to: url, atomically: false, encoding: .utf8)
        }
        let derivedPlist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
            <key>WorkspacePath</key>
            <string>/tmp/App.xcworkspace</string>
        </dict></plist>
        """
        let appPlist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
            <key>CFBundleIdentifier</key>
            <string>com.example.app</string>
        </dict></plist>
        """
        try write("app/ios/build-sim/info.plist", derivedPlist)
        try write("app/ios/build-sim/Build/Products/app.bin", String(repeating: "x", count: 16 * 1024))
        try write("app/ios/build-sim/ModuleCache.noindex/cache.pcm", "m")
        // Lookalike without WorkspacePath must not be treated as DerivedData.
        try write("app/ios/custom-dir/info.plist", appPlist)
        try write("app/ios/custom-dir/Build/notes.txt", "keep")
        try write("app/ios/custom-dir/Logs/log.txt", "keep")

        let projects = BuildCacheScanner.scan(roots: [root])
        let artifacts = projects.flatMap(\.artifacts)
        let buildSim = try #require(artifacts.first { $0.path == root + "/app/ios/build-sim" })
        #expect(buildSim.kind == .xcode)
        #expect(buildSim.size >= 16 * 1024)
        #expect(!artifacts.contains { $0.path == root + "/app/ios/custom-dir" })

        #expect(BuildCacheScanner.remove(buildSim, roots: [root]))
        #expect(!FileManager.default.fileExists(atPath: buildSim.path))
        #expect(FileManager.default.fileExists(atPath: root + "/app/ios/custom-dir/Build/notes.txt"))
    }

    /// A folder of small projects in the temporary folder.
    private struct Fixture {
        let root: String

        init() throws {
            root = (NSTemporaryDirectory() as NSString).appendingPathComponent("wtp-caches-\(UUID().uuidString)")
            try file("web/package.json", "{}")
            try file("web/.gitignore", "dist/\n")
            try file("web/src/index.ts", "export {}\n")
            try file("web/node_modules/pkg/index.js", String(repeating: "x", count: 64 * 1024))
            try file("web/node_modules/pkg/node_modules/inner/index.js", "x")
            try file("web/.next/cache/data", String(repeating: "y", count: 8 * 1024))
            try file("web/dist/bundle.js", "z")
            try file("web/build/index.html", "<p>")
            try file("rusty/Cargo.toml", "[package]\nname = \"rusty\"\n")
            try file("rusty/target/debug/rusty", String(repeating: "r", count: 4096))
            try file("tagged/cache-store/CACHEDIR.TAG", "Signature: 8a477f597d28d172789f06886806bc55\n")
            try file("tagged/cache-store/blob", "b")
            try file("py/__pycache__/main.cpython-312.pyc", "c")
            try file("py/.venv/pyvenv.cfg", "home = /usr/bin\n")
            try file("py/venv/notes.txt", "Not a virtual environment")
            try FileManager.default.createSymbolicLink(atPath: root + "/web/linked", withDestinationPath: root + "/web/src")
            if let git = BuildCacheScanner.gitPath {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: git)
                process.arguments = ["init", "-q", root + "/web"]
                try process.run()
                process.waitUntilExit()
            }
        }

        private func file(_ path: String, _ contents: String) throws {
            let url = URL(fileURLWithPath: root + "/" + path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try contents.write(to: url, atomically: false, encoding: .utf8)
        }

        func remove() {
            try? FileManager.default.removeItem(atPath: root)
        }
    }
}
