import Foundation

/// Builds a macOS Seatbelt (`sandbox-exec`) profile and wraps a shell command so
/// it runs confined: by default reads are broad (the shell needs them) but
/// credential stores are unreadable, and **writes are limited to the work folder
/// and temporary directories**. Reads and writes are both configurable per scope
/// via `BashSandboxPermissions`.
///
/// The profile is intentionally permissive on reads/process-spawn/network so that
/// real development commands (build, test, package installs, git) work — the
/// confinement that matters here is "a command cannot write outside the project
/// or read your secrets". Pair it with the `BashPermissionService` rule layer
/// and the Auto judge for behavioral safety.
///
/// All paths are canonicalized via `realpath(3)` before being embedded — Seatbelt
/// matches on the real path, so a work folder reached through a symlink (`/tmp` →
/// `/private/tmp`, `/var` → `/private/var`, a relocated `$HOME`) would otherwise
/// escape both the allow-list AND the denies. This file claimed that invariant while
/// using `URL.resolvingSymlinksInPath()`, which hands back the SHORT form for exactly
/// those root-level symlinks — see `canonical(_:)` for the measurements.
nonisolated enum SeatbeltSandbox {

    /// The external agents' configuration folders (§10.2.3): where their agent tokens
    /// live and, for most of these clients, their own account credentials. A credential store
    /// like `~/.ssh`, in every profile, External Agents on or off — until 2026-11-08 they joined
    /// the list only while External Agents was on, but a token outlives the switch, and a step
    /// started with the switch off keeps that profile, background commands included (#375). Like
    /// every credential store they follow Settings → Bash → Credential stores: a person who grants
    /// those reads grants these; the token locations inside them do not
    /// (`externalAgentTokenLocations`).
    ///
    /// What no clause here can deny: another process's ENVIRONMENT. `sysctl` `KERN_PROCARGS2`
    /// reads the exec-time arguments and environment of any process of the same user, and
    /// neither `process-info*` narrowed to the sandbox nor `sysctl-read` denied (by name, or
    /// entirely) stops it — measured 2026-11-08 from inside this profile, against a running
    /// Claude Code. So a token must never reach a client as an environment variable or an
    /// argument; `SeatbeltSandboxTests` pins the limit.
    static func externalAgentCredentialSubpaths(home: String) -> [String] {
        [
            "\(home)/.claude.json",
            "\(home)/.claude",
            "\(home)/.codex",
            "\(home)/Library/Application Support/Claude",
            "\(home)/.cursor",
            "\(home)/.gemini",
            "\(home)/Library/Application Support/Code/User",
            "\(home)/.vscode",
        ]
    }

    /// Every credential store a role is kept from: the user's own (`~/.ssh`, cloud CLIs, the
    /// Keychains) and the agent clients' configuration folders. The profile denies them unless
    /// Settings → Bash grants credential reads; `SandboxPathResolver` hides the ones inside a work
    /// folder from the file tools, which have no such grant.
    static func credentialStoreSubpaths(home: String) -> [String] {
        bothSpellings([
            "\(home)/.ssh", "\(home)/.aws", "\(home)/.gnupg", "\(home)/.config/gh",
            "\(home)/.config/gcloud", "\(home)/.kube", "\(home)/.docker",
            "\(home)/Library/Keychains", "/Library/Keychains",
        ] + externalAgentCredentialSubpaths(home: home))
    }

    /// The credential stores that are single files.
    static func credentialStoreLiterals(home: String) -> [String] {
        bothSpellings(["\(home)/.netrc"])
    }

    /// Internal application state and machine storage subpaths that must be completely denied
    /// from sandboxed bash for both reading and writing (Features 1 & 2 / V1).
    static func privateStateSubpaths(work: String, home: String) -> [String] {
        // Both from `NTMSPaths` (F6 S9): the deny list and the stores read one table, so a new
        // store cannot exist without being denied here.
        var subpaths: [String] = [
            (work as NSString).appendingPathComponent(NTMSPaths.internalRelativePath)
        ]
        let defaultStoragePath = canonical(
            NTMSPaths.defaultStorageURL(home: URL(fileURLWithPath: home, isDirectory: true)))
        let storeNames = NTMSPaths.MachineStore.allCases.map(\.directoryName)
        if work == defaultStoragePath || SandboxPathResolver.isWithin(realPath: work, realContainer: defaultStoragePath) {
            subpaths.append(contentsOf: storeNames.map {
                (work as NSString).appendingPathComponent($0)
            })
        }
        // Deny machine stores under home whenever home could be reached
        subpaths.append(contentsOf: storeNames.map {
            (defaultStoragePath as NSString).appendingPathComponent($0)
        })
        return bothSpellings(Array(Set(subpaths)).sorted())
    }

    /// Literal nodes protected from rename and unlink, because Seatbelt matches PATHS, not
    /// inodes — a node moved to another name leaves every rule that names it behind:
    /// - `.nanoteams` and `.git` in the work folder (Feature 2 / V1);
    /// - the work folder ITSELF and each of its ancestors up to `/` (F6 S3, D-M19, 2026-11-12):
    ///   `mv "$PWD" "$PWD-x"` moved the folder out from under every `(subpath <work> …)` deny —
    ///   `.nanoteams/internal`, `.git/hooks` — and recreating an empty folder at the old name
    ///   handed the next step a tree the app never wrote. A role has no reason to rename or
    ///   remove the folder it works in, or anything above it.
    static func ancestorLockLiterals(work: String) -> [String] {
        var nodes = [
            (work as NSString).appendingPathComponent(NTMSPaths.nanoteamsDirName),
            (work as NSString).appendingPathComponent(".git"),
        ]
        var node = (work as NSString).standardizingPath
        while true {
            nodes.append(node)
            let parent = (node as NSString).deletingLastPathComponent
            guard !parent.isEmpty, parent != node else { break }
            node = parent
        }
        return bothSpellings(nodes)
    }

    /// Where git, in the work folder's own repository, reads a command to run or another
    /// repository to use — writable by nothing a role runs (F6 S2, D-M19, 2026-11-12).
    ///
    /// `.git/hooks` and `.git/config` were the first two (2026-11-08: `core.fsmonitor` is a shell
    /// command the NEXT `git status` runs, in the app's process, outside this sandbox). The live
    /// probe of the F6 acceptance found the rest open: `config.worktree` (read on top of
    /// `config` once `extensions.worktreeConfig` is set — another `core.fsmonitor`),
    /// `commondir` and `worktrees/` (redirect the repository's objects and refs elsewhere),
    /// `modules/` (a submodule's own config and hooks), the four `info/` files git reads as
    /// rules (`exclude`, `attributes` — whose `filter` / `diff` drivers name commands —,
    /// `sparse-checkout`, `grafts`) and `objects/info/{alternates,http-alternates}` (borrow
    /// objects from another store). And the `.git` NODE: created by a role, as a directory or as
    /// a gitfile `gitdir: <elsewhere>`, it points every later git in this folder — the person's
    /// own, the app's git tools — at a repository the role chose. So `git init` in the work
    /// folder's root is refused to a role; everything else under `.git` stays writable, or
    /// `git commit` / `merge` / `rebase` / `gc` (which write 25+ other entries there) would fail.
    /// A deny list of channels, not an allow list of git's own writes, for that reason.
    static func repositoryChannelDeny(work: String) -> (subpaths: [String], literals: [String]) {
        let git = (work as NSString).appendingPathComponent(".git")
        func inGit(_ relative: String) -> String { (git as NSString).appendingPathComponent(relative) }
        return (
            subpaths: bothSpellings(["hooks", "modules", "worktrees"].map(inGit)),
            literals: bothSpellings([git] + [
                "config", "config.worktree", "commondir",
                "info/exclude", "info/attributes", "info/sparse-checkout", "info/grafts",
                "objects/info/alternates", "objects/info/http-alternates",
            ].map(inGit)))
    }

    /// Each path as written AND, when it differs, where it really is.
    ///
    /// Seatbelt matches the path the KERNEL resolved, so a deny written on a link protects the
    /// link and nothing else — and a dotfiles manager (stow, dotbot, rcm, Mackup) links exactly
    /// these: `~/.claude` to `~/dotfiles/claude`, or `~/.codex/config.toml` file by file. Both
    /// spellings are emitted, so neither route reaches a store or a token (#376).
    static func bothSpellings(_ paths: [String]) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []
        for path in paths {
            for candidate in [path, SandboxPathResolver.canonicalPath(path)]
                where seen.insert(candidate).inserted {
                result.append(candidate)
            }
        }
        return result
    }

    /// The user-level files where the MCP clients people run keep their servers — and so where
    /// a bearer pasted into one by hand would sit in cleartext. Defence in depth beside the token
    /// folder, not a promise: NanoTeams generates no configuration for any of these clients
    /// (2026-11-09 — it hands out the connection facts and lets the person or their assistant
    /// write the client's own format), so a client not on this list simply keeps its file under
    /// the credential-store rule of its folder, where the folder is one. A plain list, kept
    /// short on purpose: nothing in the app reads it but the profile and the file tools.
    static func externalAgentUserConfigurationFiles(home: String) -> [String] {
        [
            "\(home)/.claude.json",
            "\(home)/.codex/config.toml",
            "\(home)/.cursor/mcp.json",
            "\(home)/.gemini/settings.json",
            "\(home)/Library/Application Support/Code/User/mcp.json",
        ]
    }

    /// Where an agent token sits on disk: the one folder NanoTeams writes token files into
    /// (`HostedMCPClientTokenFile.folder`), and the user-level client files a pasted bearer would
    /// sit in (`externalAgentUserConfigurationFiles`). Denied to every role's `bash` in EVERY
    /// profile — reads and writes, whatever Settings → Bash grants, the credential-store toggle
    /// included — and kept from the file tools by `SandboxPathResolver` (#375). One source for
    /// the folder: the token file type says where it is, so a moved folder cannot leave this
    /// list behind.
    static func externalAgentTokenLocations(home: String) -> (subpaths: [String], literals: [String]) {
        let homeURL = URL(fileURLWithPath: home, isDirectory: true)
        return (
            subpaths: bothSpellings([HostedMCPClientTokenFile.folder(home: homeURL).path]),
            literals: bothSpellings(externalAgentUserConfigurationFiles(home: home)))
    }

    /// The External Agents ports a role may neither connect to nor listen on: the port the server
    /// uses or would use, and the default one every client configuration starts from. Guarded
    /// whether or not External Agents is on — a role listening there while the server is off would
    /// receive the bearer of every client that connects over HTTP; only the `--mcp-stdio` bridge
    /// checks `/identify` before it sends one (#375).
    static func guardedExternalAgentsPorts(_ port: UInt16?) -> [UInt16] {
        Array(Set([port, HostedMCPConstants.defaultPort].compactMap { $0 }.filter { $0 > 0 })).sorted()
    }

    /// Every loopback port a role may neither connect to nor listen on: the External Agents ports
    /// above, the port of every configured MCP server on this machine (`mcpServerPorts(of:)`) and
    /// of every LLM server on it (`llmServerPorts(of:)`). Sorted, each port once; 0 names no port.
    static func guardedLoopbackPorts(
        externalAgentsPort: UInt16?, mcpServerPorts: [UInt16], llmServerPorts: [UInt16]
    ) -> [UInt16] {
        effectiveGuardedPorts(guardedExternalAgentsPorts(externalAgentsPort) + mcpServerPorts + llmServerPorts)
    }

    /// `ports` with the default External Agents port added — the floor no profile goes below,
    /// whoever assembled the list — sorted, each once, 0 dropped. What `profile` writes clauses
    /// for, and what a background command records it was launched under
    /// (`LoopbackPortReservations.reserve`).
    static func effectiveGuardedPorts(_ ports: [UInt16]) -> [UInt16] {
        Array(Set((ports + [HostedMCPConstants.defaultPort]).filter { $0 > 0 })).sorted()
    }

    /// The host part of a reserved port's outbound deny: `*`, every address. `localhost` covers
    /// 127.0.0.1, ::1, `0.0.0.0`, `::`, `::ffff:127.0.0.1` and this Mac's own addresses, but NOT the
    /// IPv4-mapped unspecified address: `connect([::ffff:0.0.0.0]:P)` reached a server listening on
    /// 127.0.0.1:P from inside a profile that denied `localhost:P`, stock curl included (measured
    /// 2026-11-08, review of this change). A role is therefore kept off P on every host — its
    /// `curl https://host:P/` to some remote service included, which is the price. Except the web's
    /// own ports, 80 and 443: there `*` would cut a role off HTTP and HTTPS everywhere, so a server
    /// on this machine on one of those keeps the `localhost` clause and the mapped-address route
    /// stays open (DEBTS.md D-M16). The bind deny is on every address for every port.
    static func outboundDenyHost(for port: UInt16) -> String {
        port == 80 || port == 443 ? "localhost" : "*"
    }

    /// The ports of the configured MCP servers that listen on THIS machine, sorted, each once.
    ///
    /// Why a role's `bash` must neither reach nor stand in for such a server: NanoTeams puts the
    /// server's stored bearer on every request (`MCPAuthorizer`) and redials a server that is
    /// down every 30 s, forever (`MCPConstants.reconnectBackoff`). A role listening on the port
    /// would receive that bearer — while the server is down, or beside it on the other address
    /// family, since a `localhost` URL reaches `::1` first (measured 2026-11-08 with a listener on
    /// each) — the class #375 closed for the External Agents port; and a role that can connect
    /// could call the server's tools directly, past the approval gate and the tool pins, with a
    /// token read from a `security`-made Keychain item (D-M16).
    ///
    /// Every configured server counts, switched on or off: switching one on dials it with its
    /// bearer at once, and a command a role started earlier keeps the profile it was launched
    /// with. The list is read per tool batch (`NTMSOrchestrator.seatbeltGuardedLoopbackPorts`),
    /// and a background command launched before a port joined it is stopped before that port is
    /// dialled (`LoopbackPortReservations.reserve`).
    static func mcpServerPorts(
        of configs: [MCPServerConfig],
        interfaceAddresses: Set<[UInt8]> = LoopbackHost.interfaceAddresses()
    ) -> [UInt16] {
        Array(Set(configs.compactMap { mcpServerPort(of: $0, interfaceAddresses: interfaceAddresses) })).sorted()
    }

    /// The port `config` is dialled on when that lands on this machine, or `nil` — for a remote
    /// host, a transport this build cannot run, and an address the transport would refuse: the
    /// URL is the one `MCPEndpointPolicy.validate` hands the transport (`StreamableHTTPTransport`),
    /// so what is guarded is what is dialled, and a refused URL, dialled by nobody, guards nothing.
    static func mcpServerPort(
        of config: MCPServerConfig,
        interfaceAddresses: Set<[UInt8]> = LoopbackHost.interfaceAddresses()
    ) -> UInt16? {
        guard case .http(let http) = config.transport,
              let dialled = try? MCPEndpointPolicy.validate(http.urlString)
        else { return nil }
        return loopbackPort(of: dialled, interfaceAddresses: interfaceAddresses)
    }

    /// The ports of the LLM servers on THIS machine among `baseURLStrings`, sorted, each once.
    ///
    /// Why: NanoTeams sends every prompt of every task to that server — with the LM Studio token
    /// from the Keychain — and the replies drive every role's tool calls, the Supervisor
    /// auto-answer and the Auto judges. A role listening on the port while the server is down —
    /// for its own reasons; until 2026-11-08 a role could also stop it, since `(allow signal)`
    /// reached any process of the user — would read all of it and answer as the model, the judge
    /// that approves its own next command included. Which URLs count:
    /// `NTMSOrchestrator.seatbeltLLMServerPorts`.
    static func llmServerPorts(
        of baseURLStrings: [String],
        interfaceAddresses: Set<[UInt8]> = LoopbackHost.interfaceAddresses()
    ) -> [UInt16] {
        Array(Set(baseURLStrings.compactMap { baseURLString -> UInt16? in
            let trimmed = baseURLString.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, let url = URL(string: trimmed) else { return nil }
            return loopbackPort(of: url, interfaceAddresses: interfaceAddresses)
        })).sorted()
    }

    /// The port a connection to `url` uses when it lands on this machine
    /// (`LoopbackHost.reachesThisMachine`: loopback in any spelling, the unspecified addresses,
    /// and the Mac's own interface addresses) — the scheme's default when the address names none
    /// — or `nil`: for any other host, a scheme other than HTTP(S) or WebSocket, a port outside
    /// 1…65535, and a port written that `URL` could not read (`:99999999999999999999` parses with
    /// no port at all, measured 2026-11-08; reading that as the default would guard port 80 for a
    /// server nobody can dial).
    ///
    /// The clauses written for the port are on every host (`outboundDenyHost(for:)`), so neither a
    /// spelling of this machine nor the IPv4-mapped unspecified address reaches such a server from a
    /// role's `bash`, and no role can stand in for it on any address.
    static func loopbackPort(
        of url: URL,
        interfaceAddresses: Set<[UInt8]> = LoopbackHost.interfaceAddresses()
    ) -> UInt16? {
        guard let scheme = url.scheme?.lowercased(), let host = url.host, !host.isEmpty,
              LoopbackHost.reachesThisMachine(host, interfaceAddresses: interfaceAddresses)
        else { return nil }
        let defaultPort: Int
        switch scheme {
        case "http", "ws": defaultPort = 80
        case "https", "wss": defaultPort = 443
        default: return nil
        }
        let port: Int
        if let written = url.port {
            port = written
        } else if URLComponents(url: url, resolvingAgainstBaseURL: false)?.rangeOfPort != nil {
            // A port was written that `URL` could not read — too large for a port, say — and
            // that is not the scheme's default: nothing dials `:80` for it. `rangeOfPort` is
            // where the written port stands, read or not (`nil` for `host:` with nothing after
            // the colon, which `URL` reads as no port) — Foundation's own parse of the
            // authority, in place of a second one here.
            return nil
        } else {
            port = defaultPort
        }
        guard (1...Int(UInt16.max)).contains(port) else { return nil }
        return UInt16(port)
    }

    /// Builds the SBPL profile text honoring the per-scope read/write grants in
    /// `permissions`. The default `permissions` reproduces the original profile:
    /// writes confined to the work folder + temp dirs, broad reads, credential
    /// reads blocked.
    static func profile(
        workFolderRoot: URL,
        permissions: BashSandboxPermissions = BashSandboxPermissions()
    ) -> String {
        profile(workFolderRoot: workFolderRoot, permissions: permissions, guardedLoopbackPorts: [])
    }

    /// `guardedLoopbackPorts` are the loopback ports no command may connect to or listen on
    /// (`guardedLoopbackPorts(externalAgentsPort:mcpServerPorts:llmServerPorts:)`); the default
    /// External Agents port is added whatever the list holds (`effectiveGuardedPorts`). `home` is
    /// the home folder whose stores and token locations are denied — `nil`, this process's own,
    /// everywhere but a test that builds a fake one to run the profile against.
    private struct ProfileContext {
        let work: String
        let home: String
        let tempPaths: [String]
        let credentialSubpaths: [String]
        let credentialLiterals: [String]
        let workCoversCredential: Bool
        let workCoveredByTemp: Bool
        let workInsideCredential: Bool
        let credentialInsideWork: [String]
        let credentialLiteralsInsideWork: [String]
    }

    private static func makeProfileContext(workFolderRoot: URL, home homeFolder: URL?) -> ProfileContext {
        let work = canonical(workFolderRoot)
        let tmp = canonical(URL(fileURLWithPath: NSTemporaryDirectory()))
        let home = canonical(homeFolder ?? URL(fileURLWithPath: NSHomeDirectory()))
        // Do NOT grant broad /private/var/folders or /private/var/tmp; `tmp` already covers $TMPDIR/mktemp.
        let tempPaths = [tmp, "/private/tmp"]
        let credentialSubpaths = credentialStoreSubpaths(home: home)
        let credentialLiterals = credentialStoreLiterals(home: home)
        let workURL = URL(fileURLWithPath: work)
        let workCoversCredential = (credentialSubpaths + credentialLiterals).contains {
            SandboxPathResolver.isWithin(candidate: URL(fileURLWithPath: $0), container: workURL)
        }
        let workCoveredByTemp = tempPaths.contains {
            SandboxPathResolver.isWithin(candidate: workURL, container: URL(fileURLWithPath: $0))
        }
        let workInsideCredential = credentialSubpaths.contains {
            $0 != work && SandboxPathResolver.isWithin(candidate: workURL, container: URL(fileURLWithPath: $0))
        }
        let credentialInsideWork = credentialSubpaths.filter {
            SandboxPathResolver.isWithin(candidate: URL(fileURLWithPath: $0), container: workURL)
        }
        let credentialLiteralsInsideWork = credentialLiterals.filter {
            SandboxPathResolver.isWithin(candidate: URL(fileURLWithPath: $0), container: workURL)
        }
        return ProfileContext(
            work: work,
            home: home,
            tempPaths: tempPaths,
            credentialSubpaths: credentialSubpaths,
            credentialLiterals: credentialLiterals,
            workCoversCredential: workCoversCredential,
            workCoveredByTemp: workCoveredByTemp,
            workInsideCredential: workInsideCredential,
            credentialInsideWork: credentialInsideWork,
            credentialLiteralsInsideWork: credentialLiteralsInsideWork
        )
    }

    private static func baseHeaderClauses() -> [String] {
        [
            "(version 1)",
            "(deny default)",
            "(allow process*)",
            // Only processes of THIS sandbox (review 2026-11-08).
            "(allow signal (target same-sandbox))",
            "(allow sysctl-read)",
            "(allow mach-lookup)",
            "(allow ipc-posix-shm)",
            "(allow network*)",
        ]
    }

    private static func appendWorkReallowInsideCredential(
        _ operation: String, granted: Bool, context: ProfileContext, into clauses: inout [String]
    ) {
        guard granted, context.workInsideCredential, let workClause = subpathClause([context.work]) else { return }
        clauses.append("(allow \(operation)\n\(workClause))")
        if let inner = optionalDenyClause(
            operation,
            subpaths: context.credentialInsideWork,
            literals: context.credentialLiteralsInsideWork
        ) {
            clauses.append(inner)
        }
    }

    private static func appendGlobalSkillRootReallow(
        granted: Bool, home: String, into clauses: inout [String]
    ) {
        guard granted else { return }
        // As WRITTEN only — `bothSpellings` on an allow would widen a symlinked skills root.
        let roots = AgentSkillsScanner.sources.compactMap(\.globalSubpath).map { "\(home)/\($0)" }
        guard let allow = subpathClause(roots) else { return }
        clauses.append("(allow file-read*\n\(allow))")
    }

    private static func readAllowClause(
        permissions: BashSandboxPermissions, context: ProfileContext
    ) -> String? {
        if permissions.everythingElseRead { return "(allow file-read*)" }
        var readSubpaths: [String] = []
        var readLiterals: [String] = []
        if permissions.workFolderRead { readSubpaths.append(context.work) }
        if permissions.tempRead { readSubpaths.append(contentsOf: context.tempPaths) }
        if permissions.homeRead { readSubpaths.append(context.home) }
        if permissions.credentialRead {
            readSubpaths.append(contentsOf: context.credentialSubpaths)
            readLiterals.append(contentsOf: context.credentialLiterals)
        }
        guard let allow = subpathClause(readSubpaths, literals: readLiterals) else { return nil }
        return "(allow file-read*\n\(allow))"
    }

    private static func writeAllowClause(
        permissions: BashSandboxPermissions, context: ProfileContext
    ) -> String {
        let writeSubpaths: [String]
        if permissions.everythingElseWrite {
            writeSubpaths = ["/"]
        } else {
            var paths: [String] = []
            if permissions.workFolderWrite { paths.append(context.work) }
            if permissions.tempWrite { paths.append(contentsOf: context.tempPaths) }
            if permissions.homeWrite { paths.append(context.home) }
            writeSubpaths = paths
        }
        var clause = "(allow file-write*"
        if let encoded = subpathClause(writeSubpaths) { clause += "\n\(encoded)" }
        clause += """

            (literal "/dev/null")
            (literal "/dev/zero")
            (literal "/dev/dtracehelper")
            (literal "/dev/tty")
            (literal "/dev/stdout")
            (literal "/dev/stderr")
            (regex #"^/dev/fd/[0-9]+$")
            (regex #"^/dev/ttys[0-9]+$"))
        """
        return clause
    }

    private static func appendBroadAccessDenies(
        operation: String,
        allowTemp: Bool,
        allowHome: Bool,
        allowWork: Bool,
        context: ProfileContext,
        into clauses: inout [String]
    ) {
        var denySubpaths: [String] = []
        if !allowTemp { denySubpaths.append(contentsOf: context.tempPaths) }
        if !allowHome { denySubpaths.append(context.home) }
        if !allowWork { denySubpaths.append(context.work) }
        if let accessDeny = optionalDenyClause(operation, subpaths: denySubpaths) {
            clauses.append(accessDeny)
        }
        if allowWork, !denySubpaths.isEmpty, let workClause = subpathClause([context.work]) {
            clauses.append("(allow \(operation)\n\(workClause))")
        }
    }

    private static func appendBroadReadDenies(
        permissions: BashSandboxPermissions, context: ProfileContext, into clauses: inout [String]
    ) {
        appendBroadAccessDenies(
            operation: "file-read*",
            allowTemp: permissions.tempRead,
            allowHome: permissions.homeRead,
            allowWork: permissions.workFolderRead,
            context: context,
            into: &clauses
        )
        appendBroadCredentialReadClauses(permissions: permissions, context: context, into: &clauses)
    }

    private static func appendBroadCredentialReadClauses(
        permissions: BashSandboxPermissions, context: ProfileContext, into clauses: inout [String]
    ) {
        if !permissions.credentialRead {
            if let credentialDeny = optionalDenyClause(
                "file-read*", subpaths: context.credentialSubpaths, literals: context.credentialLiterals
            ) {
                clauses.append(credentialDeny)
            }
            appendGlobalSkillRootReallow(granted: permissions.homeRead, home: context.home, into: &clauses)
            appendWorkReallowInsideCredential(
                "file-read*", granted: permissions.workFolderRead, context: context, into: &clauses)
        } else if !permissions.homeRead,
                  let credentialAllow = subpathClause(context.credentialSubpaths, literals: context.credentialLiterals) {
            clauses.append("(allow file-read*\n\(credentialAllow))")
        }
    }

    private static func appendNarrowReadDenies(
        permissions: BashSandboxPermissions, context: ProfileContext, into clauses: inout [String]
    ) {
        var denySubpaths: [String] = []
        var denyLiterals: [String] = []
        if !permissions.workFolderRead, isWorkCoveredByOtherScope(
            homeAllowed: permissions.homeRead, tempAllowed: permissions.tempRead, context: context
        ) {
            denySubpaths.append(context.work)
        }
        let credentialsDenied = !permissions.credentialRead && isWorkCoveredByOtherScope(
            homeAllowed: permissions.homeRead,
            tempAllowed: permissions.workFolderRead && context.workCoversCredential,
            context: context,
            treatTempFlagDirectly: true
        )
        if credentialsDenied {
            denySubpaths.append(contentsOf: context.credentialSubpaths)
            denyLiterals.append(contentsOf: context.credentialLiterals)
        }
        if let readDeny = optionalDenyClause("file-read*", subpaths: denySubpaths, literals: denyLiterals) {
            clauses.append(readDeny)
        }
        if credentialsDenied {
            appendGlobalSkillRootReallow(granted: permissions.homeRead, home: context.home, into: &clauses)
            appendWorkReallowInsideCredential(
                "file-read*", granted: permissions.workFolderRead, context: context, into: &clauses)
        }
    }

    private static func isWorkCoveredByOtherScope(
        homeAllowed: Bool,
        tempAllowed: Bool,
        context: ProfileContext,
        treatTempFlagDirectly: Bool = false
    ) -> Bool {
        homeAllowed || (treatTempFlagDirectly ? tempAllowed : (tempAllowed && context.workCoveredByTemp))
    }

    private static func appendBroadWriteDenies(
        permissions: BashSandboxPermissions, context: ProfileContext, into clauses: inout [String]
    ) {
        appendBroadAccessDenies(
            operation: "file-write*",
            allowTemp: permissions.tempWrite,
            allowHome: permissions.homeWrite,
            allowWork: permissions.workFolderWrite,
            context: context,
            into: &clauses
        )
        // Credential writes are ALWAYS blocked.
        if let credentialDeny = optionalDenyClause(
            "file-write*", subpaths: context.credentialSubpaths, literals: context.credentialLiterals
        ) {
            clauses.append(credentialDeny)
        }
        appendWorkReallowInsideCredential(
            "file-write*", granted: permissions.workFolderWrite, context: context, into: &clauses)
    }

    private static func appendNarrowWriteDenies(
        permissions: BashSandboxPermissions, context: ProfileContext, into clauses: inout [String]
    ) {
        var denySubpaths: [String] = []
        var denyLiterals: [String] = []
        if !permissions.workFolderWrite, isWorkCoveredByOtherScope(
            homeAllowed: permissions.homeWrite, tempAllowed: permissions.tempWrite, context: context
        ) {
            denySubpaths.append(context.work)
        }
        let credentialWritesDenied = permissions.homeWrite
            || (permissions.workFolderWrite && context.workCoversCredential)
        if credentialWritesDenied {
            denySubpaths.append(contentsOf: context.credentialSubpaths)
            denyLiterals.append(contentsOf: context.credentialLiterals)
        }
        if let writeDeny = optionalDenyClause("file-write*", subpaths: denySubpaths, literals: denyLiterals) {
            clauses.append(writeDeny)
        }
        if credentialWritesDenied {
            appendWorkReallowInsideCredential(
                "file-write*", granted: permissions.workFolderWrite, context: context, into: &clauses)
        }
    }

    private static func appendMandatoryProtections(
        context: ProfileContext, guardedLoopbackPorts: [UInt16], into clauses: inout [String]
    ) {
        let tokenLocations = externalAgentTokenLocations(home: context.home)
        let privateSubpaths = privateStateSubpaths(work: context.work, home: context.home)
        if let tokenAndPrivateDeny = optionalDenyClause(
            "file-read* file-write*",
            subpaths: tokenLocations.subpaths + privateSubpaths,
            literals: tokenLocations.literals
        ) {
            clauses.append(tokenAndPrivateDeny)
        }
        let ancestorLiterals = ancestorLockLiterals(work: context.work)
        if let ancestorDeny = optionalDenyClause("file-write-unlink", subpaths: [], literals: ancestorLiterals) {
            clauses.append(ancestorDeny)
        }
        let repositoryChannels = repositoryChannelDeny(work: context.work)
        let configLiterals = bothSpellings(
            SandboxPathResolver.projectAgentConfigurationPaths.map {
                (context.work as NSString).appendingPathComponent($0)
            }
        ) + repositoryChannels.literals
        if let configDeny = optionalDenyClause(
            "file-write*", subpaths: repositoryChannels.subpaths, literals: configLiterals
        ) {
            clauses.append(configDeny)
        }
        for port in effectiveGuardedPorts(guardedLoopbackPorts) {
            clauses.append("(deny network-outbound (remote tcp \"\(outboundDenyHost(for: port)):\(port)\"))")
            clauses.append("(deny network-bind (local tcp \"*:\(port)\"))")
        }
    }

    static func profile(
        workFolderRoot: URL,
        permissions: BashSandboxPermissions = BashSandboxPermissions(),
        guardedLoopbackPorts: [UInt16],
        home homeFolder: URL? = nil
    ) -> String {
        let context = makeProfileContext(workFolderRoot: workFolderRoot, home: homeFolder)
        var clauses = baseHeaderClauses()
        if let readAllow = readAllowClause(permissions: permissions, context: context) {
            clauses.append(readAllow)
        }
        clauses.append(writeAllowClause(permissions: permissions, context: context))
        if permissions.everythingElseRead {
            appendBroadReadDenies(permissions: permissions, context: context, into: &clauses)
        } else {
            appendNarrowReadDenies(permissions: permissions, context: context, into: &clauses)
        }
        if permissions.everythingElseWrite {
            appendBroadWriteDenies(permissions: permissions, context: context, into: &clauses)
        } else {
            appendNarrowWriteDenies(permissions: permissions, context: context, into: &clauses)
        }
        appendMandatoryProtections(
            context: context, guardedLoopbackPorts: guardedLoopbackPorts, into: &clauses)
        return clauses.joined(separator: "\n")
    }

    // MARK: - SBPL clause builders

    /// Formats a list of paths as indented `(subpath …)` / `(literal …)` lines, or
    /// `nil` when both lists are empty.
    private static func subpathClause(_ subpaths: [String], literals: [String] = []) -> String? {
        let lines = subpaths.map { "    (subpath \(quote($0)))" }
            + literals.map { "    (literal \(quote($0)))" }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    private static func denyClause(_ operation: String, subpaths: [String], literals: [String]) -> String {
        "(deny \(operation)\n\(subpathClause(subpaths, literals: literals) ?? ""))"
    }

    private static func optionalDenyClause(_ operation: String, subpaths: [String], literals: [String] = []) -> String? {
        guard subpathClause(subpaths, literals: literals) != nil else { return nil }
        return denyClause(operation, subpaths: subpaths, literals: literals)
    }

    /// Wraps a shell invocation in `sandbox-exec -p <profile>`. Returns the
    /// executable + arguments for `ProcessRunner`.
    static func wrap(
        profile: String,
        shell: String,
        command: String
    ) -> (executable: String, arguments: [String]) {
        (
            executable: BashConstants.sandboxExecPath,
            arguments: ["-p", profile, shell, "-lc", command]
        )
    }

    /// Does this exit code + stderr look like `sandbox-exec` diagnosing its OWN fault?
    ///
    /// **Read the input contract first: this is applied to a PROBE's stderr, not to the
    /// stderr of the command under judgement.** The wrapper and the child it launches share
    /// one stderr pipe (`ProcessRunner` gives the single `Process` one `Pipe`), so when the
    /// wrapper does NOT fail the first bytes belong to the child — and a child can therefore
    /// author whatever this rule looks for. Measured on macOS 26:
    ///
    ///     sandbox-exec -p '(version 1)(allow default)' /bin/zsh -lc \
    ///       'echo "sandbox-exec: fake denial" >&2; exit 1'
    ///     → exit 1, stderr head exactly `sandbox-exec: fake denial`
    ///
    /// With `allowUnsandboxedFallback` on that re-ran the command with NO profile; with it off
    /// (the default) it produced a `bashDenied` envelope claiming "The command was not run"
    /// about a command that had run, discarding its real stdout and stderr.
    ///
    /// `probeSandboxLaunch` closes that by asking the wrapper the question directly — it
    /// re-launches the SAME invocation with a no-op command, so the stderr this rule reads is
    /// a stream the judged command never touched. Narrowing `contains` to `hasPrefix` (which
    /// is what the position argument below buys) killed ACCIDENTAL misclassification; only the
    /// separate stream kills the deliberate one.
    ///
    /// The discriminator is POSITION, not vocabulary: `sandbox-exec` reports its own faults before
    /// the child produces anything, so its diagnostic is the FIRST thing on stderr. Measured on
    /// macOS 26 — every wrapper failure opens with `sandbox-exec: `:
    ///
    ///     bad profile             exit 65  `sandbox-exec: undefined sharp expression`
    ///     missing profile file    exit 65  `sandbox-exec: /tmp/x.sb: No such file or directory`
    ///     unreadable profile file exit 65  `sandbox-exec: /tmp/x.sb: Permission denied`
    ///     execvp failure          exit 71  `sandbox-exec: execvp() of '…' failed: …`
    ///
    /// while confined children that fail on their own do not:
    ///
    ///     `cat /usr/bin/sandbox-exec/nope`      exit 1  `cat: …: Not a directory`
    ///     `set -x; grep -rn "sandbox-exec" …`   exit 2  `+zsh:1> grep -rn sandbox-exec …`
    ///
    /// A profile that compiles but denies the system reads the shell needs is exit 134 with EMPTY
    /// stderr. That is a genuinely CONFINED failure, not a wrapper fault, so it must not license a
    /// retry. It is now a NAMED state (`LaunchVerdict.confinedBeforeStart`) rather than something
    /// this prefix rule declines: the Bool could not express it, so it was reported as an ordinary
    /// command failure with an empty result — the least useful of the three available answers.
    ///
    /// No exit-code allowlist: 65 and 71 are the codes observed today, and pinning them would make
    /// an unobserved wrapper code fail OPEN. Position plus a non-zero exit is the whole rule.
    ///
    /// `sandbox_apply:` rides alongside because it is the other wrapper-side identifier this
    /// project has recorded; it was not reproduced on macOS 26, and it is kept because the
    /// discriminator is the position of a WRAPPER identifier, not the specific spelling. Both
    /// directions of error are asymmetric and the conservative one is chosen deliberately: failing
    /// to recognise a wrapper fault means no retry and the command's real output is reported
    /// (honest), while a false positive means an unconfined execution (not).
    private static let wrapperDiagnosticPrefixes = ["sandbox-exec:", "sandbox_apply:"]

    /// Renamed from `isSandboxDenialFailure` on 2026-08-25. The rule is unchanged; what changed
    /// is WHOSE stderr it reads, and the old name described the question ("was this a sandbox
    /// denial?") rather than the evidence ("is this a wrapper diagnostic?"), which is what let it
    /// be pointed at a stream the command controls.
    static func isWrapperDiagnostic(exitCode: Int32, stderr: String) -> Bool {
        guard exitCode != 0 else { return false }
        let head = stderr.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return wrapperDiagnosticPrefixes.contains { head.hasPrefix($0) }
    }

    /// Why a sandboxed run failed, distinguished by asking the WRAPPER rather than by reading a
    /// stream the command can write to.
    enum LaunchVerdict: Equatable {
        /// The wrapper launched the child; whatever failed is the command's own doing. Its
        /// stdout/stderr are real output and must be reported verbatim.
        case childRan
        /// `sandbox-exec` refused — bad or unreadable profile, `execvp` failure. Nothing ran.
        /// This is the only state that may license an unconfined retry.
        case wrapperRejected
        /// The profile compiled and the wrapper exec'd, but the confinement killed the shell
        /// before the command could start (measured: exit 134, empty stderr). Nothing ran, and
        /// it is a CONFINED failure — retrying unconfined would defeat the profile the user
        /// asked for.
        case confinedBeforeStart
    }

    /// What a launch verdict obliges the caller to do about it.
    enum LaunchResponse: Equatable {
        /// Report the process result as the command's own. Covers `.childRan`, every
        /// unsandboxed run, and `.confinedBeforeStart` — the last of those is a real result
        /// (exit 134, no output) that a warning explains rather than replaces.
        case reportTheResult
        /// The wrapper refused AND the policy permits it: re-run with no profile.
        case retryUnconfined
        /// The wrapper refused and no fallback is allowed. NOTHING ran, and the caller must say
        /// so instead of reporting an exit code the command never produced.
        case reportNothingRan
    }

    /// One owner for "what does a wrapper rejection oblige us to do", consulted by BOTH sites
    /// that used to decide it with hand-written conditions: the retry gate inside
    /// `BashTool.runForeground` and the envelope arm in `BashTool.handle`.
    ///
    /// They ask about the SAME verdict and the SAME policy flag, and a rule split across two
    /// sites is a rule that can disagree with itself (CLAUDE.md #51/#60) — here the disagreement
    /// would be the worst kind: a command reported as "not run" that in fact ran unconfined, or
    /// the reverse. Pure and `nonisolated` so it is reachable without a process, which is also
    /// what makes the `reportNothingRan` arm testable at all — through `BashTool` it is not,
    /// because the profile is built internally and no `BashSandboxPermissions` value can make
    /// `sandbox-exec` refuse it.
    ///
    /// `ranSandboxed` is load-bearing: after a fallback the command demonstrably DID run, and
    /// the stale verdict from the first attempt must not speak for the second.
    static func response(
        ranSandboxed: Bool,
        launch: LaunchVerdict,
        fallbackAllowed: Bool
    ) -> LaunchResponse {
        guard ranSandboxed, launch == .wrapperRejected else { return .reportTheResult }
        return fallbackAllowed ? .retryUnconfined : .reportNothingRan
    }

    /// The probe invocation: byte-identical to `wrap` except the command is a shell no-op.
    ///
    /// Derived from `wrap` rather than spelled out, so a flag added there applies here too
    /// instead of leaving the probe testing a different invocation than the one that failed.
    static func probeInvocation(profile: String, shell: String) -> (executable: String, arguments: [String]) {
        wrap(profile: profile, shell: shell, command: ":")
    }

    // MARK: - Helpers

    /// The path the KERNEL sees — which is the only thing Seatbelt matches a
    /// `(subpath …)` against.
    ///
    /// Must be `realpath(3)`, NOT `URL.resolvingSymlinksInPath()`. Foundation's resolver
    /// does the OPPOSITE for macOS's root-level symlinks: it strips a leading `/private`
    /// when the result exists, so it hands back the SHORT form. Measured on macOS 26:
    ///
    ///     input                      resolvingSymlinksInPath   realpath(3)
    ///     /tmp                       /tmp                      /private/tmp
    ///     /var                       /var                      /private/var
    ///     $TMPDIR (/var/folders/…/T) /var/folders/…/T          /private/var/folders/…/T
    ///     /Users/alex                /Users/alex               /Users/alex   (agree)
    ///
    /// Seatbelt resolves the ACCESSED path to `/private/…` before matching, so a
    /// short-form subpath matches nothing — and it fails silently in both directions.
    /// Measured live with the profile this file generates: a work folder under `$TMPDIR`
    /// was NOT writable despite `workFolderWrite: true`, and with `everythingElseWrite:
    /// true, tempWrite: false` a write into `$TMPDIR` SUCCEEDED despite the explicit deny.
    /// The allow direction merely breaks the tool; the deny direction is a grant the user
    /// switched off still being in force, and the same arithmetic applies to the
    /// credential denies whenever `$HOME` is reached through a symlink.
    ///
    /// `FileSystemWatcher.canonicalPath(for:)` already records this trap and works around
    /// it by rewriting three known prefixes. `realpath` supersedes that here on purpose: a
    /// security boundary must not depend on a hand-maintained list of symlinks, and the
    /// same defect reaches any symlinked ancestor (`/Volumes/…`, a relocated `$HOME`).
    ///
    /// `realpath` requires every component to exist, and the fallback keeps the path as
    /// written — which is the right answer for a path that does not exist (no access can reach
    /// it) but was the WRONG premise about the credential paths: being interpolated from a
    /// canonical `home` does not make `$HOME/.claude` canonical, because `.claude` itself may be
    /// a link, and a deny written on a link protects the link. Those paths now go through
    /// `bothSpellings`, which canonicalizes each one in addition to keeping it (#376).
    private static func canonical(_ url: URL) -> String {
        let standardized = url.standardizedFileURL.path
        if let resolved = realpath(standardized, nil) {
            defer { free(resolved) }
            return String(cString: resolved)
        }
        return url.resolvingSymlinksInPath().standardizedFileURL.path
    }

    /// SBPL double-quoted string literal with backslash + quote escaping.
    private static func quote(_ path: String) -> String {
        let escaped = path
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }
}
