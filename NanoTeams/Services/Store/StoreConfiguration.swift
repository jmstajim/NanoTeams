import Foundation
import Observation
#if DEBUG
import Synchronization
#endif

// MARK: - Configuration Storage

/// Abstracts the persistence backend for `StoreConfiguration` (DIP).
/// `UserDefaults` conforms automatically — no additional code needed.
/// `nonisolated`: a pure storage abstraction with no UI dependency, and `Theme.current` — a
/// static read reached from AppKit's appearance-resolution thread — has to call it from a
/// nonisolated context. `UserDefaults`'s own methods are nonisolated in Foundation, so this
/// narrows nothing for the production conformer.
nonisolated protocol ConfigurationStorage {
    func string(forKey key: String) -> String?
    func bool(forKey key: String) -> Bool
    func data(forKey key: String) -> Data?
    func object(forKey key: String) -> Any?
    func set(_ value: Any?, forKey key: String)
    func removeObject(forKey key: String)
}

nonisolated extension UserDefaults: ConfigurationStorage {}

// MARK: - App Update Check Interval

/// User-selected cadence for the background "is there a newer NanoTeams release?"
/// check. The user-initiated "Check for Updates" button bypasses this entirely
/// — `force == true` always fires the network call regardless of the setting.
/// `nonisolated` per the house rule for pure value types: it is a `Codable` enum persisted into
/// UserDefaults with no UI dependency, so it has no business inheriting the app target's
/// `@MainActor` default isolation. Every sibling of this shape in `Domain/` is already marked.
nonisolated enum AppUpdateCheckInterval: String, CaseIterable, Identifiable, Codable, Hashable {
    case daily, weekly, biweekly, monthly, never

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .daily: return "Daily"
        case .weekly: return "Weekly"
        case .biweekly: return "Every 2 weeks"
        case .monthly: return "Monthly"
        case .never: return "Never"
        }
    }

    /// `nil` means background checks are disabled; the user can still trigger
    /// a forced check from the Updates settings tab.
    var seconds: TimeInterval? {
        switch self {
        case .daily: return 86_400
        case .weekly: return 7 * 86_400
        case .biweekly: return 14 * 86_400
        case .monthly: return 30 * 86_400
        case .never: return nil
        }
    }
}

// MARK: - Store Configuration

/// Manages UserDefaults-backed configuration settings for the store.
@Observable @MainActor
final class StoreConfiguration {

    @ObservationIgnored
    private var storage: any ConfigurationStorage

    var llmProvider: LLMProvider {
        didSet {
            commitUnreadableGlobalSlot()
            // Persisted LAST, after the restore below: the restore reads 2.0.0's own slot
            // (`olderReleaseGlobalSlot`), which the first persist of a split-ending flip folds
            // away (`persistGlobalSlot`).
            defer { persistGlobalSlot() }
            if oldValue != llmProvider {
                // Remember the OLD provider's endpoint before switching, then
                // restore the NEW provider's remembered endpoint (or its
                // defaults). A look at the other provider must never destroy
                // a customized URL + model — and because the bearer token is
                // Keychain-keyed by URL, restoring the URL also reconnects
                // the saved token. Blank/whitespace remembered values restore
                // the DEFAULTS: resurrecting an empty URL (cleared mid-edit
                // before the flip) would leave every request throwing
                // invalidBaseURL with no visible cause.
                rememberEndpoint(for: oldValue, url: llmBaseURLString, model: llmModelName)
                let restored = rememberedEndpoint(for: llmProvider)
                llmBaseURLString = Self.nonBlank(restored?.url) ?? llmProvider.defaultBaseURL
                llmModelName = Self.nonBlank(restored?.model) ?? llmProvider.defaultModel
                // A flip rewrites the URL programmatically, so there is no field
                // commit for endpoint-keyed views to observe. Bump for them.
                noteLLMEndpointCommitted()
            }
        }
    }

    /// Bumped when the LLM endpoint changes at a COMMIT boundary: the URL field's
    /// Return / focus-loss, a provider flip (which rewrites URL + model
    /// programmatically, so there is no commit event to observe), and
    /// `resetToDefaults`.
    ///
    /// Endpoint-keyed views key `.task(id:)` off this instead of the live
    /// `llmBaseURLString`, which the Settings URL `TextField` writes on EVERY
    /// keystroke — a live key re-fires the task per typed character, each time with
    /// a brand-new uncached key, producing one request per keystroke against
    /// half-typed hosts. Same rule the residency reconcile already follows
    /// ("reconcile from commit boundaries only").
    ///
    /// Session-scoped, deliberately not persisted: it identifies "which endpoint
    /// generation is this process on", which has no meaning across launches.
    private(set) var llmEndpointGeneration: Int = 0

    func noteLLMEndpointCommitted() {
        llmEndpointGeneration &+= 1
    }

    /// Last-used (URL, model) per provider — what makes the provider picker a
    /// reversible toggle instead of a destructive reset.
    nonisolated struct ProviderEndpoint: Codable, Equatable {
        var url: String
        var model: String
    }

    /// Keyed by the provider's RAW value, so an entry a newer build wrote for a provider this
    /// one does not know is kept, and written back whole with the next entry.
    @ObservationIgnored
    private var providerEndpointMemory: [String: ProviderEndpoint] = [:]

    private func rememberEndpoint(for provider: LLMProvider, url: String, model: String) {
        rememberEndpoint(forRawValue: provider.rawValue, url: url, model: model)
    }

    private func rememberEndpoint(forRawValue rawValue: String, url: String, model: String) {
        providerEndpointMemory[rawValue] = ProviderEndpoint(url: url, model: model)
        if let data = try? JSONEncoder().encode(providerEndpointMemory) {
            storage.set(data, forKey: Keys.llmProviderEndpoints)
        }
    }

    /// What a flip to `provider` restores. 2.0.0's own slot leads for ITS provider: while this
    /// build's slot is in the side key, the shared keys are where 2.0.0 last ran that provider —
    /// a model picked there after this build's flip away is newer than the memory's entry.
    private func rememberedEndpoint(for provider: LLMProvider) -> ProviderEndpoint? {
        if let older = olderReleaseGlobalSlot, older.provider == provider.rawValue {
            return ProviderEndpoint(url: older.baseURLString ?? "", model: older.modelName ?? "")
        }
        return providerEndpointMemory[provider.rawValue]
    }

    /// 2.0.0's own global slot — the provider, address and model in the keys it reads, the
    /// provider as 2.0.0 runs it (`olderReleaseGlobalSlot(asStored:)`) — while this build's slot
    /// names a provider 2.0.0 does not know and so lives in the side key
    /// (`OlderReleaseSlotStorage`, DEBTS Q-20). `nil` while the two builds share one slot.
    /// Read at launch and kept current by `persistGlobalSlot`, the one writer of either place.
    @ObservationIgnored
    private var olderReleaseGlobalSlot: OlderReleaseSlotStorage.ProviderSlot?

    /// Writes the global slot to its place (`OlderReleaseSlotStorage`). Called by each of the
    /// three `didSet`s, so the slot is written whole: never a provider beside an address typed
    /// for another.
    ///
    /// When the slot comes back to a provider 2.0.0 decodes, the shared keys are overwritten —
    /// so 2.0.0's own slot there is kept first as what a flip to its provider restores, unless it
    /// is the provider the person now runs on. A shared slot the side write CLEARS (a value 2.0.0
    /// cannot decode, left by a build from before the split) is kept the same way.
    private func persistGlobalSlot() {
        let slot = OlderReleaseSlotStorage.ProviderSlot(
            provider: llmProvider.rawValue, baseURLString: llmBaseURLString, modelName: llmModelName)
        let shared = OlderReleaseProviders.decodes(providerRawValue: slot.provider)
        if shared, let older = olderReleaseGlobalSlot {
            keepInMemory(older, unlessItIs: slot.provider)
        }
        if let cleared = OlderReleaseSlotStorage.write(slot, Slots.global, to: storage) {
            keepInMemory(cleared, unlessItIs: slot.provider)
        }
        olderReleaseGlobalSlot = shared
            ? nil : Self.olderReleaseGlobalSlot(asStored: OlderReleaseSlotStorage.read(Slots.global, from: storage).shared)
    }

    /// The addresses 2.0.0's own values hold in the keys it reads, for every slot whose value in
    /// this build is in the side key — 2.0.0 sends its prompts there, so they are named like any
    /// other (`llmServerBaseURLStrings`, rule #411). Read from storage, the one truth of both
    /// places.
    var olderReleaseBaseURLStrings: [String] {
        Slots.providerSlots.compactMap { OlderReleaseSlotStorage.sharedBaseURLBesideASideValue($0, in: storage) }
            + Slots.blobSlots.compactMap { OlderReleaseSlotStorage.sharedBaseURLBesideASideValue($0, in: storage) }
    }

    private func keepInMemory(_ slot: OlderReleaseSlotStorage.ProviderSlot, unlessItIs provider: String?) {
        guard let raw = slot.provider, raw != provider else { return }
        rememberEndpoint(forRawValue: raw, url: slot.baseURLString ?? "", model: slot.modelName ?? "")
    }

    /// Every address the provider memory and the sweep's own memory hold, for every provider they
    /// were written for — one this build does not know included, since the build that does will
    /// send prompts there. Sorted: both are dictionaries, and a list read per tool batch should
    /// not reorder itself.
    var rememberedLLMEndpointURLs: [String] {
        (providerEndpointMemory.values.map(\.url) + sweepEndpoints.values).sorted()
    }

    /// The address the person accepted for each provider's row on the benchmark sweep, keyed by
    /// the provider's RAW value (so a newer build's entry survives a write from this one). The
    /// sweep's OWN memory, apart from `providerEndpointMemory`: that one is Settings → LLM's —
    /// written by every provider flip with the live address — so a confirmation kept there was
    /// overwritten by the next flip away for the active provider, and for every other one changed
    /// what a later flip in Settings → LLM restored (until 2026-11-30).
    @ObservationIgnored
    private var sweepEndpoints: [String: String] = [:]

    /// The address accepted on the sweep for `provider`'s row, or `nil` — never confirmed there,
    /// or confirmed back to the live address Settings → LLM runs on.
    func sweepConfirmedEndpoint(for provider: LLMProvider) -> String? {
        sweepEndpoints[provider.rawValue]
    }

    /// Records `url` as where `provider`'s sweep row points — what "Use this address" does with an
    /// address the person read and accepted. The sweep seeds that row from it on the next launch
    /// (`knownLLMEndpoints` puts it first), and the address is NAMED from then on
    /// (`llmServerBaseURLStrings`, rule #411). Settings → LLM is not touched: neither the live
    /// slot nor its per-provider memory.
    ///
    /// For the ACTIVE provider, the live address takes the row back: the entry is removed and the
    /// row follows Settings → LLM again. A blank address is not an address.
    func confirmLLMEndpoint(_ url: String, for provider: LLMProvider) {
        guard let trimmed = Self.nonBlank(url)?.trimmingCharacters(in: .whitespacesAndNewlines) else { return }
        if provider == llmProvider, trimmed.normalizedBaseURL == llmBaseURLString.normalizedBaseURL {
            sweepEndpoints[provider.rawValue] = nil
        } else {
            sweepEndpoints[provider.rawValue] = trimmed
        }
        persistSweepEndpoints()
    }

    private func persistSweepEndpoints() {
        guard !sweepEndpoints.isEmpty else {
            storage.removeObject(forKey: Keys.benchmarkSweepEndpoints)
            return
        }
        if let data = try? JSONEncoder().encode(sweepEndpoints) {
            storage.set(data, forKey: Keys.benchmarkSweepEndpoints)
        }
    }

    // MARK: - Provider values this build does not know

    /// A provider slot as stored by a build that knows a provider this one does not — in the
    /// side key, where a newer build keeps every provider 2.0.0 does not know
    /// (`OlderReleaseSlotStorage`), or in the shared keys, written there by a hand or by a build
    /// from before the split. Kept so that loading never overwrites it: the slot runs on the
    /// fallback in memory, the person's setup stays on disk, and going back to the newer build
    /// restores it.
    nonisolated struct UnreadableProviderSlot: Equatable {
        let providerRawValue: String
        let baseURLString: String?
        let modelName: String?
    }

    /// The global slot when its stored provider — in either place — is one this build does not
    /// know, until the person changes any of its three settings (`commitUnreadableGlobalSlot`).
    @ObservationIgnored
    private(set) var unreadableGlobalSlot: UnreadableProviderSlot?

    /// The Vision slot's twin of `unreadableGlobalSlot`.
    @ObservationIgnored
    private(set) var unreadableVisionSlot: UnreadableProviderSlot?

    /// The person changed the global provider, URL or model while the stored provider was one
    /// this build does not know. The newer build's address and model go into the provider memory
    /// under its own provider's name, so a flip back there restores them; the `didSet` that
    /// called this then writes the slot whole from what this build runs on (`persistGlobalSlot`),
    /// so the newer build never reads its own provider beside an address typed for the fallback.
    /// Called first by each of the three `didSet`s; a no-op once committed.
    private func commitUnreadableGlobalSlot() {
        guard let slot = unreadableGlobalSlot else { return }
        unreadableGlobalSlot = nil
        rememberEndpoint(
            forRawValue: slot.providerRawValue, url: slot.baseURLString ?? "", model: slot.modelName ?? "")
    }

    /// The Vision slot whole, to its place (`OlderReleaseSlotStorage`) — the Vision twin of
    /// `persistGlobalSlot`, called by each of its three `didSet`s. A setting the newer build kept
    /// here (`unreadableVisionSlot`) is replaced by the person's change, as any change to a
    /// setting replaces it: there is no Vision memory to keep it in.
    private func persistVisionSlot() {
        unreadableVisionSlot = nil
        OlderReleaseSlotStorage.write(
            .init(provider: visionProvider?.rawValue, baseURLString: visionBaseURLString, modelName: visionModelName),
            Slots.vision, to: storage)
    }

    /// Every endpoint this app KNOWS for `provider` — most-recently-intended first, blanks
    /// dropped, de-duplicated on `normalizedBaseURL`.
    ///
    /// Neither half of the pair can answer alone, which is why this lives here rather than at the
    /// caller: the ACTIVE provider's endpoint is in `llmBaseURLString`, and
    /// `providerEndpointMemory` only ever holds the endpoint of a provider the user has switched
    /// AWAY from (`llmProvider.didSet` remembers `oldValue`). This type owns both, so it is the
    /// Information Expert for "where have we been told this provider lives".
    ///
    /// Deliberately does NOT fall back to `provider.defaultBaseURL`. The question is what we know,
    /// and a default is not knowledge — it is a proposal. A caller that wants to propose one must
    /// do it on screen, where the user can see the address and change it before anything is sent
    /// there; merging it in here would make a guess indistinguishable from a fact at every call
    /// site, which is the shape `DEBTS.md` D-B1 §2 refused.
    ///
    /// The sweep's own confirmation leads: the sweep row is the one reader that takes `.first`,
    /// and an address the person accepted on that row is what the row was last pointed at.
    func knownLLMEndpoints(for provider: LLMProvider) -> [String] {
        let candidates = [
            sweepConfirmedEndpoint(for: provider),
            provider == llmProvider ? llmBaseURLString : nil,
            rememberedEndpoint(for: provider)?.url,
            benchmarkTarget?.provider == provider ? benchmarkTarget?.baseURLString : nil,
        ]
        var seen: Set<String> = []
        return candidates
            .compactMap { Self.nonBlank($0) }
            .filter { seen.insert($0.normalizedBaseURL).inserted }
    }

    /// `nil` for nil/empty/whitespace-only — restore-time filter so a blank
    /// remembered field falls through to the provider default.
    static func nonBlank(_ value: String?) -> String? {
        guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        return value
    }

    var llmBaseURLString: String {
        didSet {
            commitUnreadableGlobalSlot()
            persistGlobalSlot()
        }
    }

    var llmModelName: String {
        didSet {
            commitUnreadableGlobalSlot()
            persistGlobalSlot()
        }
    }

    var enterSendsMessage: Bool {
        didSet { storage.set(enterSendsMessage, forKey: Keys.enterSendsMessage) }
    }

    var embedFilesInPrompt: Bool {
        didSet { storage.set(embedFilesInPrompt, forKey: Keys.embedFilesInPrompt) }
    }

    var debugModeEnabled: Bool {
        didSet { storage.set(debugModeEnabled, forKey: Keys.debugModeEnabled) }
    }

    var loggingEnabled: Bool {
        didSet { storage.set(loggingEnabled, forKey: Keys.loggingEnabled) }
    }

    var sidebarTaskFilter: TaskFilter {
        didSet { storage.set(sidebarTaskFilter.rawValue, forKey: Keys.sidebarTaskFilter) }
    }

    var timelineClearedUpToDate: Date? {
        didSet {
            if let date = timelineClearedUpToDate {
                storage.set(date, forKey: Keys.timelineClearedUpToDate)
            } else {
                storage.removeObject(forKey: Keys.timelineClearedUpToDate)
            }
        }
    }

    /// Persisted Watchtower inbox dismissals. Each entry is
    /// `"<workFolderUUID>:<WatchtowerDismissKey.storageKey>"` — the same namespacing
    /// `seenSupervisorInputKeys` uses, and for the same reason (task IDs are
    /// per-folder sequential ints). Mutated only through the typed helpers below;
    /// `private(set)` so no caller can hand-roll an un-namespaced entry.
    ///
    /// Every helper checks membership before mutating (`contains` per key; the filtered
    /// count in `forgetDismissals`): `Set.insert` of a member, `Set.remove` of a
    /// non-member and a filter that drops nothing leave the set unchanged but still fire `didSet`, i.e.
    /// a whole-set re-serialisation to UserDefaults plus an observation tick — and the
    /// no-op IS the common case (every answer retires a key that is almost never there,
    /// `MainLayoutView` re-dismisses every visible banner on each chat open). A check
    /// that decides whether to write must not cost the write (CLAUDE.md #106); pinned by
    /// `DismissalStoreProbe`.
    private(set) var dismissedNotificationKeys: Set<String> {
        didSet {
            #if DEBUG
            DismissalStoreProbe.noteWrite()
            #endif
            storage.set(Array(dismissedNotificationKeys), forKey: Keys.dismissedNotificationIDs)
        }
    }

    func dismissNotification(workFolderID: UUID, key: WatchtowerDismissKey) {
        let entry = Self.dismissEntry(workFolderID: workFolderID, key: key)
        guard !dismissedNotificationKeys.contains(entry) else { return }
        dismissedNotificationKeys.insert(entry)
    }

    func undismissNotification(workFolderID: UUID, key: WatchtowerDismissKey) {
        let entry = Self.dismissEntry(workFolderID: workFolderID, key: key)
        guard dismissedNotificationKeys.contains(entry) else { return }
        dismissedNotificationKeys.remove(entry)
    }

    /// Batch form — one `didSet`, therefore one `UserDefaults` write and one
    /// observation tick, for a garbage-collection sweep that expires several keys.
    /// Membership is checked per KEY (O(|keys|) hashed lookups), never by walking the
    /// stored set; no hit ⇒ no write.
    func undismissNotifications(workFolderID: UUID, keys: Set<WatchtowerDismissKey>) {
        let hits = keys.map { Self.dismissEntry(workFolderID: workFolderID, key: $0) }
            .filter { dismissedNotificationKeys.contains($0) }
        guard !hits.isEmpty else { return }
        dismissedNotificationKeys.subtract(hits)
    }

    func isDismissed(workFolderID: UUID, key: WatchtowerDismissKey) -> Bool {
        dismissedNotificationKeys.contains(Self.dismissEntry(workFolderID: workFolderID, key: key))
    }

    /// Every dismissal recorded for one work folder, decoded back into keys.
    /// Entries that no longer parse (a format that predates `WatchtowerDismissKey`)
    /// are skipped rather than guessed at.
    func dismissedKeys(forWorkFolder workFolderID: UUID) -> Set<WatchtowerDismissKey> {
        let prefix = "\(workFolderID.uuidString):"
        var result: Set<WatchtowerDismissKey> = []
        for entry in dismissedNotificationKeys where entry.hasPrefix(prefix) {
            if let key = WatchtowerDismissKey(storageKey: String(entry.dropFirst(prefix.count))) {
                result.insert(key)
            }
        }
        return result
    }

    /// Drops every dismissal belonging to one task — called when the task is closed or
    /// deleted, so nothing of it rides the set into later sessions. A task that never had
    /// a banner dismissed is the common closed task, and a filter that drops nothing must
    /// not re-serialise the set (see the property's doc).
    func forgetDismissals(workFolderID: UUID, taskID: Int) {
        let prefix = "\(workFolderID.uuidString):t\(taskID)::"
        let kept = dismissedNotificationKeys.filter { !$0.hasPrefix(prefix) }
        // The filter is the membership check here; a count compare costs nothing more.
        guard kept.count != dismissedNotificationKeys.count else { return }
        dismissedNotificationKeys = kept
    }

    private static func dismissEntry(workFolderID: UUID, key: WatchtowerDismissKey) -> String {
        "\(workFolderID.uuidString):\(key.storageKey)"
    }

    /// Persisted sidebar "read" markers. Each entry is `"<workFolderUUID>:<taskID>"`.
    var seenSupervisorInputKeys: Set<String> {
        didSet {
            storage.set(Array(seenSupervisorInputKeys), forKey: Keys.seenSupervisorInputKeys)
        }
    }

    func markTaskSeen(workFolderID: UUID, taskID: Int) {
        seenSupervisorInputKeys.insert(Self.seenKey(workFolderID: workFolderID, taskID: taskID))
    }

    func unmarkTaskSeen(workFolderID: UUID, taskID: Int) {
        seenSupervisorInputKeys.remove(Self.seenKey(workFolderID: workFolderID, taskID: taskID))
    }

    func isTaskSeen(workFolderID: UUID, taskID: Int) -> Bool {
        seenSupervisorInputKeys.contains(Self.seenKey(workFolderID: workFolderID, taskID: taskID))
    }

    func seenTaskIDs(forWorkFolder workFolderID: UUID) -> Set<Int> {
        let prefix = "\(workFolderID.uuidString):"
        var result: Set<Int> = []
        for entry in seenSupervisorInputKeys where entry.hasPrefix(prefix) {
            let suffix = entry.dropFirst(prefix.count)
            if let id = Int(suffix) {
                result.insert(id)
            }
        }
        return result
    }

    private static func seenKey(workFolderID: UUID, taskID: Int) -> String {
        "\(workFolderID.uuidString):\(taskID)"
    }

    var dismissedFeatureTipIDs: Set<String> {
        didSet {
            storage.set(Array(dismissedFeatureTipIDs), forKey: Keys.dismissedFeatureTipIDs)
        }
    }

    func dismissFeatureTip(id: String) {
        dismissedFeatureTipIDs.insert(id)
    }

    func undismissFeatureTip(id: String) {
        dismissedFeatureTipIDs.remove(id)
    }

    func dismiss(_ tip: FeatureTipID) {
        dismissFeatureTip(id: tip.rawValue)
    }

    func isDismissed(_ tip: FeatureTipID) -> Bool {
        dismissedFeatureTipIDs.contains(tip.rawValue)
    }

    // MARK: - Vision Model

    /// User's intent to enable Vision — persisted independently from the
    /// concrete URL / model fields so the toggle survives tab switches even
    /// before the user fills in any override field. `isVisionConfigured`
    /// requires both `visionEnabled` AND a model to call: either an explicit
    /// override (`visionModelName`) or — when the picker shows "Use global"
    /// (empty `visionModelName`) — a non-empty `llmModelName` to inherit
    /// from. Without this fallback, picking "Use global" silently drops
    /// `analyze_image` from role toolsets even though the UI shows vision
    /// active (see `visionLLMConfig` for the request-time fallback).
    var visionEnabled: Bool {
        didSet { storage.set(visionEnabled, forKey: Keys.visionEnabled) }
    }

    var visionModelName: String {
        didSet { persistVisionSlot() }
    }

    var visionBaseURLString: String {
        didSet { persistVisionSlot() }
    }

    /// Which API family the Vision server speaks. `nil` = inherit the global
    /// provider. Needed because `visionBaseURLString` can point at a DIFFERENT
    /// server than the global chat LLM — after a global provider flip, an
    /// explicit LM Studio vision server must not be spoken to in Ollama wire
    /// format (and vice versa). Resolution lives in `resolvedVisionProvider`.
    var visionProvider: LLMProvider? {
        didSet { persistVisionSlot() }
    }

    /// Called after `adoptServedModel` records a served-model reading so the orchestrator can mirror
    /// the reading (and its `vision` capability / memo invalidation) into `LLMExecutionService`
    /// even when `adoptServedModel` was triggered from a Settings card or a secondary Splash server
    /// that `LLMStatusMonitor` does not poll.
    @ObservationIgnored
    var onServedModelAdopted: (@MainActor (_ served: ServedModel, _ baseURL: String, _ provider: LLMProvider) -> Void)?

    /// Session-scoped (never persisted) definitive vision-capability verdicts observed from live
    /// servers — populated by `adoptServedModel` (Splash `/v1/models` `vision` field) and by
    /// `LLMExecutionService.onModelVisionObserved` (`modelSupportsVision` probes on any provider).
    /// Written only when the map changes so periodic reachability polls do not re-render observers.
    private(set) var observedModelVisionSupport: [ModelSlotReference: Bool] = [:]

    /// Records a server-chosen model's `vision` capability for every name it answers to, replacing
    /// any earlier entries recorded for `(provider, baseURL)`.
    func noteServedModelVision(_ served: ServedModel, baseURL: String, provider: LLMProvider) {
        let normalized = baseURL.normalizedBaseURL
        guard provider.modelChosenByServer, !normalized.isEmpty else { return }
        var next = observedModelVisionSupport.filter {
            !($0.key.provider == provider && $0.key.normalizedBase == normalized)
        }
        if let vision = served.vision {
            for name in served.names {
                next[ModelSlotReference(
                    modelName: name, normalizedBase: normalized, provider: provider)] = vision
            }
        }
        if next != observedModelVisionSupport {
            observedModelVisionSupport = next
        }
    }

    /// Records a definitive `modelSupportsVision` probe verdict for `config`.
    ///
    /// For server-chosen providers (Splash, one model per process), replaces any earlier entries
    /// recorded for `(provider, normalizedBase)` so stale verdicts from a prior model never leave
    /// conflicting values behind. For named-model providers (LM Studio/Ollama), replaces any
    /// casing-equivalent entry for the same `(provider, normalizedBase)`.
    func noteModelVisionSupport(_ supportsVision: Bool, for config: LLMConfig) {
        let normalized = config.baseURLString.normalizedBaseURL
        let model = config.modelName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty, !model.isEmpty else { return }
        let key = ModelSlotReference(
            modelName: model, normalizedBase: normalized, provider: config.provider)
        var next = observedModelVisionSupport.filter { entry in
            guard entry.key.provider == config.provider,
                  entry.key.normalizedBase == normalized
            else { return true }
            if config.provider.modelChosenByServer {
                return false
            }
            return !ChatModelEnsurer.sameModel(entry.key.modelName, model)
        }
        next[key] = supportsVision
        if next != observedModelVisionSupport {
            observedModelVisionSupport = next
        }
    }

    /// `true` when the global model — or, when `roleOverride` is supplied, that role's effective
    /// `(provider, baseURL, model)` — has a definitively observed `vision: true` verdict in this
    /// session.
    func modelSupportsVision(for roleOverride: LLMOverride? = nil) -> Bool {
        let provider = roleOverride?.provider ?? llmProvider
        let rawBase = roleOverride?.baseURLString?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let normalizedBase = (rawBase.isEmpty ? llmBaseURLString : rawBase).normalizedBaseURL
        guard !normalizedBase.isEmpty else { return false }
        let rawModel = roleOverride?.modelName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if provider.modelChosenByServer {
            if !rawModel.isEmpty {
                let exact = ModelSlotReference(
                    modelName: rawModel, normalizedBase: normalizedBase, provider: provider)
                if let verdict = observedModelVisionSupport[exact] {
                    return verdict
                }
            }
            // Splash serves one model per process and auto-resolves blank or stale slot names
            // (including un-adopted `teams.json` role overrides) to it. Both writers replace all
            // prior entries for `(provider, normalizedBase)`, so every matching entry agrees.
            return observedModelVisionSupport.first {
                $0.key.provider == provider && $0.key.normalizedBase == normalizedBase
            }?.value == true
        }
        let modelName = rawModel.isEmpty
            ? llmModelName.trimmingCharacters(in: .whitespacesAndNewlines)
            : rawModel
        guard !modelName.isEmpty else { return false }
        let exact = ModelSlotReference(
            modelName: modelName, normalizedBase: normalizedBase, provider: provider)
        if let verdict = observedModelVisionSupport[exact] {
            return verdict
        }
        return observedModelVisionSupport.first {
            $0.key.provider == provider
                && $0.key.normalizedBase == normalizedBase
                && ChatModelEnsurer.sameModel($0.key.modelName, modelName)
        }?.value == true
    }

    /// `true` when image analysis is available — either because the separate `Settings → Vision`
    /// slot is configured (`isVisionConfigured`) or because the global model natively supports
    /// vision (`modelSupportsVision(for: nil)`).
    ///
    /// Distinct from `isVisionConfigured`, which remains the strict gate for `visionLLMConfig`
    /// and residency pinning when `Settings → Vision` is enabled.
    var isVisionAvailable: Bool {
        isVisionAvailable(for: nil)
    }

    /// Role-aware counterpart of `isVisionAvailable`.
    func isVisionAvailable(for roleOverride: LLMOverride?) -> Bool {
        isVisionConfigured || modelSupportsVision(for: roleOverride)
    }

    var isVisionConfigured: Bool {
        guard visionEnabled else { return false }
        // On a server-chosen provider (Splash), the server selects its own model automatically
        // (`defaultModel` is blank until first probed), so a configured base URL is sufficient.
        if resolvedVisionProvider.modelChosenByServer {
            return !resolvedVisionBaseURL.isEmpty
        }
        // I3: trim both branches symmetrically. Pre-fix the override branch
        // accepted "   " as a real model name while the global-fallback
        // branch trimmed first — caller behaviour diverged on whitespace.
        let trimmedVision = visionModelName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedVision.isEmpty { return true }
        return !llmModelName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var visionLLMConfig: LLMConfig? {
        guard isVisionConfigured else { return nil }
        // I3: also gate on a non-empty base URL. Without this, a fully-blank
        // vision setup with an empty global URL still produced an LLMConfig
        // with `baseURLString == ""`, slipping past schema-time filtering and
        // failing later at request construction with a generic transport
        // error. The empty→global fallback (symmetric trimming on BOTH the URL
        // and the model name) lives in `StoreConfiguration+ModelResolution` so
        // the model-switch hook resolves it identically — a second, hand-rolled
        // copy in the view diverged on whitespace.
        let resolvedURL = resolvedVisionBaseURL
        guard !resolvedURL.isEmpty else { return nil }

        return LLMConfig(
            provider: resolvedVisionProvider,
            baseURLString: resolvedURL,
            modelName: resolvedVisionModel(for: visionModelName),
            requestTimeoutSeconds: llmRequestTimeoutSeconds,
            keepAliveSeconds: ollamaKeepAliveSeconds
        )
    }

    /// A stored benchmark target this build could not decode — a newer build's, on a provider
    /// this one does not know. Kept on disk until the person picks a target, so opening the
    /// benchmark screen (which seeds a missing target) does not overwrite it.
    @ObservationIgnored
    private(set) var unreadableStoredBenchmarkTarget: Data?

    /// That undecodable target as a newer build stored it — its provider, which this build does
    /// not know, and what can be read beside it. What the benchmark screen's notice names
    /// (`UnreadableSettingNotice`). `nil` when no such target is kept, or when it carries no
    /// provider at all: a target without one is damage, not a newer build's setting.
    var unreadableBenchmarkTarget: UnreadableProviderSlot? {
        guard let fields = unreadableBenchmarkTargetFields, let provider = fields.provider else { return nil }
        return UnreadableProviderSlot(
            providerRawValue: provider, baseURLString: fields.baseURLString, modelName: fields.modelName)
    }

    /// The address of that undecodable target — the build that wrote it sends the benchmark's
    /// prompts there, so it is NAMED (`llmServerBaseURLStrings`, rule #411) like every other slot
    /// a newer build stored with a provider this one does not know. `nil` when no such target is
    /// kept, or when not even its address can be read.
    var unreadableBenchmarkTargetBaseURLString: String? {
        unreadableBenchmarkTargetFields?.baseURLString
    }

    /// The kept target read field by field, each on its own, so one of the wrong type does not
    /// cost the others — the address above all, which reserves a port.
    private struct UnreadableBenchmarkTargetFields: Decodable {
        let provider: String?
        let baseURLString: String?
        let modelName: String?
        enum CodingKeys: String, CodingKey { case provider, baseURLString, modelName }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            provider = (try? c.decodeIfPresent(String.self, forKey: .provider)) ?? nil
            baseURLString = (try? c.decodeIfPresent(String.self, forKey: .baseURLString)) ?? nil
            modelName = (try? c.decodeIfPresent(String.self, forKey: .modelName)) ?? nil
        }
    }

    private var unreadableBenchmarkTargetFields: UnreadableBenchmarkTargetFields? {
        unreadableStoredBenchmarkTarget.flatMap {
            try? JSONCoderFactory.makeDateDecoder().decode(UnreadableBenchmarkTargetFields.self, from: $0)
        }
    }
    @ObservationIgnored
    private var isSeedingBenchmarkTargetInMemory = false

    /// Gives the benchmark screen a target when it has none, from the active settings. Persisted
    /// like any choice — except over a stored target this build could not read: the seed is then
    /// held in memory only, so the newer build's target is there when the person goes back to it.
    /// Picking a target here (or "Use app settings") replaces it, as a choice does.
    func seedBenchmarkTargetIfNeeded() {
        guard benchmarkTarget == nil else { return }
        let seed = BenchmarkTarget(seededFrom: globalLLMConfig)
        guard unreadableStoredBenchmarkTarget != nil else {
            benchmarkTarget = seed
            return
        }
        isSeedingBenchmarkTargetInMemory = true
        benchmarkTarget = seed
        isSeedingBenchmarkTargetInMemory = false
    }

    /// Maximum consecutive LLM server error retries before failing the step. 0 = unlimited.
    /// The benchmark screen's own target. `nil` until the user first opens the screen, which
    /// seeds it from the active LLM settings; from then on the two are independent, so measuring
    /// a model never switches the app onto it.
    var benchmarkTarget: BenchmarkTarget? {
        didSet {
            guard !isSeedingBenchmarkTargetInMemory else { return }
            unreadableStoredBenchmarkTarget = nil
            OlderReleaseSlotStorage.write(
                benchmarkTarget.flatMap { try? JSONCoderFactory.makePersistenceEncoder().encode($0) },
                Slots.benchmarkTarget, to: storage)
        }
    }

    /// Measured samples per benchmark run, excluding the warm-up.
    ///
    /// Clamped to the range the UI offers rather than trusted: a hand-edited default of 0 would
    /// make every run fail with "no usable samples", and a huge one would hold the machine for
    /// minutes with no way to tell that from a hang.
    /// Providers the user has switched OFF for the sweep.
    ///
    /// Persisted, unlike the rest of the sweep's screen state, because it is the one part that is
    /// a safety statement rather than a view: "measure what you like, but do not unload my
    /// Ollama". A preference that evaporated on relaunch would silently re-arm the unloads it was
    /// set to prevent, and the user would have no reason to look.
    var benchmarkExcludedProviders: Set<LLMProvider> {
        didSet {
            guard benchmarkExcludedProviders != oldValue else { return }
            OlderReleaseSlotStorage.writeSet(
                benchmarkExcludedProviders.map(\.rawValue) + unreadableExcludedProviders,
                Slots.benchmarkExclusions, to: storage)
        }
    }

    /// Excluded providers this build does not know — a newer build's — written back with the
    /// known ones, each to its place (`OlderReleaseSlotStorage.writeSet`). Toggling a provider
    /// here must not re-arm, on the newer build, the unloads its person switched off; until
    /// 2026-11-30 the write kept only the providers this build knew.
    @ObservationIgnored
    private var unreadableExcludedProviders: [String] = []

    var benchmarkRepeats: Int {
        didSet {
            let clamped = min(max(benchmarkRepeats, AppDefaults.benchmarkRepeatsRange.lowerBound),
                              AppDefaults.benchmarkRepeatsRange.upperBound)
            if clamped != benchmarkRepeats {
                benchmarkRepeats = clamped
                return
            }
            storage.set(benchmarkRepeats, forKey: Keys.benchmarkRepeats)
        }
    }

    var maxLLMRetries: Int {
        didSet {
            let clamped = max(0, maxLLMRetries)
            if clamped != maxLLMRetries {
                maxLLMRetries = clamped
                return
            }
            storage.set(maxLLMRetries, forKey: Keys.maxLLMRetries)
        }
    }

    /// How tools reach the model — `auto` follows the provider's capability report, the two
    /// explicit values override it (`ToolCallingPreference`). Read per request by
    /// `LLMExecutionService.resolveToolCallingMode`; a change takes effect on the next STEP
    /// that starts, never mid-step, because the mode is pinned on the step with its transcript.
    var toolCallingPreference: ToolCallingPreference {
        didSet { storage.set(toolCallingPreference.rawValue, forKey: Keys.toolCallingPreference) }
    }

    /// Whether a step replaces its own conversation with a summary when it crosses
    /// `autoCompactBudgetPercent` of the model's loaded window.
    ///
    /// On by default: the alternative to compacting is not "a longer conversation" but a
    /// silently truncated head or a refused request, and both arrive with the conversation
    /// already past saving. Off leaves today's behaviour exactly — warn, then fail — and
    /// leaves the manual compaction click available.
    var autoCompactEnabled: Bool {
        didSet { storage.set(autoCompactEnabled, forKey: Keys.autoCompactEnabled) }
    }

    /// How many of a task's roles the engine may run at the same time.
    ///
    /// Global rather than per-team: the resource it rations is ONE local inference server,
    /// shared by every team in the folder. A copy in `teams.json` would travel with an
    /// exported team to a machine whose hardware it knows nothing about.
    ///
    /// Default `.providerLimited` — exactly today's behaviour, so the setting adds a choice
    /// without moving anyone's runs.
    var roleConcurrencyMode: RoleConcurrencyMode {
        didSet { storage.set(roleConcurrencyMode.rawValue, forKey: Keys.roleConcurrencyMode) }
    }

    /// Share of the model's loaded context window one step may occupy before automatic
    /// compaction fires, as a percentage. Clamped to `AppDefaults.autoCompactBudgetPercentRange`.
    var autoCompactBudgetPercent: Int {
        didSet {
            let clamped = min(
                max(autoCompactBudgetPercent, AppDefaults.autoCompactBudgetPercentRange.lowerBound),
                AppDefaults.autoCompactBudgetPercentRange.upperBound)
            if clamped != autoCompactBudgetPercent {
                autoCompactBudgetPercent = clamped
                return
            }
            storage.set(autoCompactBudgetPercent, forKey: Keys.autoCompactBudgetPercent)
        }
    }

    /// Streaming HTTP request timeout in seconds. 0 = no timeout (wait indefinitely).
    /// Applied to every streaming LLM call.
    var llmRequestTimeoutSeconds: Int {
        didSet {
            if llmRequestTimeoutSeconds < 0 {
                llmRequestTimeoutSeconds = 0
                return
            }
            storage.set(llmRequestTimeoutSeconds, forKey: Keys.llmRequestTimeoutSeconds)
        }
    }

    /// Seconds Ollama is asked to keep the model (and its KV prefix cache) resident.
    /// Only reaches the wire for Ollama — LM Studio residency is managed explicitly by
    /// `ChatModelEnsurer`. `0` unloads immediately; negative keeps it loaded indefinitely.
    var ollamaKeepAliveSeconds: Int {
        didSet {
            storage.set(ollamaKeepAliveSeconds, forKey: Keys.ollamaKeepAliveSeconds)
        }
    }

    /// A settings override to its place (`OlderReleaseSlotStorage`): one naming a provider
    /// NanoTeams 2.0.0 does not know goes to the side key, beside 2.0.0's own; an empty one clears
    /// the slot.
    private func persistOverride(_ override: LLMOverride?, _ keys: OlderReleaseSlotStorage.BlobSlotKeys) {
        let data = override.flatMap { $0.isEmpty ? nil : try? JSONCoderFactory.makePersistenceEncoder().encode($0) }
        OlderReleaseSlotStorage.write(data, keys, to: storage)
    }

    // MARK: - Team Generation

    /// Per-team-generation LLM override. nil = use global config.
    var teamGenLLMOverride: LLMOverride? {
        didSet {
            persistOverride(teamGenLLMOverride, Slots.teamGenOverride)
        }
    }

    /// LM Studio chat instances this app manages, persisted so they survive a
    /// relaunch. Without this the ledger is in-memory only, and a model the app
    /// loaded in a previous session becomes permanently unreclaimable: it is no
    /// longer referenced by any slot, so adoption skips it, and residency
    /// reconciliation only ever unloads what it owns. Entries are re-claimed on
    /// open ONLY if the instance is still resident (see `ChatModelEnsurer.restore`).
    var chatModelLedger: [OwnedChatModel] {
        didSet {
            if chatModelLedger.isEmpty {
                storage.removeObject(forKey: Keys.chatModelLedger)
            } else if let data = try? JSONCoderFactory.makePersistenceEncoder()
                .encode(chatModelLedger) {
                storage.set(data, forKey: Keys.chatModelLedger)
            }
        }
    }

    /// Custom system prompt for team generation. Empty = use built-in default.
    var teamGenSystemPrompt: String {
        didSet {
            if teamGenSystemPrompt.isEmpty {
                storage.removeObject(forKey: Keys.teamGenSystemPrompt)
            } else {
                storage.set(teamGenSystemPrompt, forKey: Keys.teamGenSystemPrompt)
            }
        }
    }

    /// Trimmed prompt or nil when empty — passed to `TeamGenerationService.generate`.
    var teamGenSystemPromptOrNil: String? {
        let t = teamGenSystemPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }

    /// Forced supervisor mode applied post-generation. nil = use whatever the LLM chose.
    var teamGenForcedSupervisorMode: SupervisorMode? {
        didSet {
            if let v = teamGenForcedSupervisorMode {
                storage.set(v.rawValue, forKey: Keys.teamGenForcedSupervisorMode)
            } else {
                storage.removeObject(forKey: Keys.teamGenForcedSupervisorMode)
            }
        }
    }

    /// Forced acceptance mode applied post-generation. nil = use whatever the LLM chose.
    var teamGenForcedAcceptanceMode: AcceptanceMode? {
        didSet {
            if let v = teamGenForcedAcceptanceMode {
                storage.set(v.rawValue, forKey: Keys.teamGenForcedAcceptanceMode)
            } else {
                storage.removeObject(forKey: Keys.teamGenForcedAcceptanceMode)
            }
        }
    }

    // MARK: - Global LLM Context

    /// App-wide instruction injected into the system prompt of every TOOL-LOOP
    /// LLM call. Exactly three consumers: step execution, `ask_teammate`
    /// consultation, team meetings. One-shot calls — supervisor auto-answer,
    /// work-folder context generation, team generation, vision — deliberately do
    /// NOT receive it. Defaults to `AppDefaults.globalContext`; an empty value
    /// emits no `## Global guidance` section at all rather than a bodyless header.
    ///
    /// Persistence semantics intentionally diverge from `teamGenSystemPrompt`:
    /// empty string is persisted AS empty (not removed) so the user can clear
    /// the field and have the cleared state stick. First launch with no stored
    /// key reads `AppDefaults.globalContext` via `object(forKey:) as? String ??
    /// AppDefaults.globalContext`, and that fallback does NOT persist (`didSet`
    /// never fires during `init`) — which is the only reason a new default reaches
    /// an untouched install at all.
    ///
    /// A stored copy of a default is what PINS an install: assigning the default
    /// fires `didSet` and persists it, after which no future default can reach it.
    /// Both former offenders are fixed — `resetToDefaults()` re-removes the key
    /// after its assignment, and the settings card routes through
    /// `resetGlobalContextToDefault()` instead of assigning directly.
    /// `purgeStaleDefaultGlobalContext` unwinds the installs already pinned by the
    /// old behaviour, byte-exactly, without discarding a real customisation.
    ///
    /// LM Studio session caveat: changes only take effect on fresh sessions
    /// (new run, restart role, revision, HTTP 400 fallback). `system_prompt` is
    /// omitted on stateful continuations, so an in-flight step's response chain
    /// still uses the value baked in at session start.
    var globalContext: String {
        didSet { storage.set(globalContext, forKey: Keys.globalContext) }
    }

    /// Restore `globalContext` to the shipped default WITHOUT pinning a copy of it.
    ///
    /// The obvious `config.globalContext = AppDefaults.globalContext` is the exact
    /// move that created the pinned cohort `purgeStaleDefaultGlobalContext` exists
    /// to unwind: `didSet` persists the assigned value, so the install stops
    /// following the shipped default from that click onward. Assign (for the
    /// in-memory value and the observation it publishes), then drop the key so the
    /// `init` fallback owns the value again on the next launch.
    func resetGlobalContextToDefault() {
        globalContext = AppDefaults.globalContext
        storage.removeObject(forKey: Keys.globalContext)
    }

    // MARK: - Bash (shell command execution)

    /// How the `bash` tool resolves an "ask" command. Default `.manual`.
    var bashMode: BashExecutionMode {
        didSet { storage.set(bashMode.rawValue, forKey: Keys.bashMode) }
    }
    /// Whether the LLM judge evaluates `.ask` commands in Auto mode (and applies custom strictness/override to "Ask AI"). Default on.
    var bashJudgeEnabled: Bool {
        didSet { storage.set(bashJudgeEnabled, forKey: Keys.bashJudgeEnabled) }
    }
    /// Strictness fed to the Auto judge. Default `.standard`.
    var bashRestrictionLevel: BashRestrictionLevel {
        didSet { storage.set(bashRestrictionLevel.rawValue, forKey: Keys.bashRestrictionLevel) }
    }
    /// Patterns that force allow (after deny). Ordered list.
    var bashAllowRules: [String] {
        didSet { storage.set(bashAllowRules, forKey: Keys.bashAllowRules) }
    }
    /// Patterns that force review.
    var bashAskRules: [String] {
        didSet { storage.set(bashAskRules, forKey: Keys.bashAskRules) }
    }
    /// Patterns that force deny (highest priority).
    var bashDenyRules: [String] {
        didSet { storage.set(bashDenyRules, forKey: Keys.bashDenyRules) }
    }
    /// Confine commands in a macOS Seatbelt sandbox. Default on.
    var bashSandboxEnabled: Bool {
        didSet {
            storage.set(bashSandboxEnabled, forKey: Keys.bashSandboxEnabled)
            // A background command started while the sandbox was off runs unconfined for its
            // whole life; switching the sandbox on must not leave it so (review 2026-11-08).
            if bashSandboxEnabled, !oldValue {
                BackgroundBashRegistry.shared.stopUnconfinedCommands()
            }
        }
    }
    /// Per-folder read/write grants for the sandbox. Persisted as JSON.
    var bashSandboxPermissions: BashSandboxPermissions {
        didSet {
            if let data = try? JSONCoderFactory.makePersistenceEncoder().encode(bashSandboxPermissions) {
                storage.set(data, forKey: Keys.bashSandboxPermissions)
            }
        }
    }
    /// Fall back to running unsandboxed if the Seatbelt wrapper fails to launch. Default off.
    var bashAllowUnsandboxedFallback: Bool {
        didSet { storage.set(bashAllowUnsandboxedFallback, forKey: Keys.bashAllowUnsandboxedFallback) }
    }
    /// Optional dedicated LLM override (URL + model; token via Keychain by URL)
    /// for the Auto judge. `nil` = use the role's / global config. Persisted as
    /// JSON, mirroring `teamGenLLMOverride`.
    var bashJudgeLLMOverride: LLMOverride? {
        didSet {
            persistOverride(bashJudgeLLMOverride, Slots.bashJudgeOverride)
        }
    }

    /// Assembled `BashPolicy` surfaced to the LLM execution layer via
    /// `LLMStateDelegate.bashPolicy`.
    var bashPolicy: BashPolicy {
        BashPolicy(
            mode: bashMode,
            judgeEnabled: bashJudgeEnabled,
            restrictionLevel: bashRestrictionLevel,
            allowRules: bashAllowRules,
            askRules: bashAskRules,
            denyRules: bashDenyRules,
            sandboxEnabled: bashSandboxEnabled,
            sandboxPermissions: bashSandboxPermissions,
            allowUnsandboxedFallback: bashAllowUnsandboxedFallback,
            judgeOverride: bashJudgeLLMOverride
        )
    }

    // MARK: - Computer Use (screen control)

    /// How computer-use actions are resolved. Default `.manual`.
    var computerUseMode: ComputerUseMode {
        didSet { storage.set(computerUseMode.rawValue, forKey: Keys.computerUseMode) }
    }
    /// Whether the LLM judge evaluates mutating actions in Auto mode. Default on.
    var computerUseJudgeEnabled: Bool {
        didSet { storage.set(computerUseJudgeEnabled, forKey: Keys.computerUseJudgeEnabled) }
    }
    /// Strictness fed to the Auto judge. Default `.standard`.
    var computerUseRestrictionLevel: ComputerUseRestrictionLevel {
        didSet { storage.set(computerUseRestrictionLevel.rawValue, forKey: Keys.computerUseRestrictionLevel) }
    }
    /// Bundle ids / app names the tools may target. Empty = any app.
    var computerUseTargetAppAllowlist: [String] {
        didSet { storage.set(computerUseTargetAppAllowlist, forKey: Keys.computerUseTargetAppAllowlist) }
    }
    /// Patterns that force-deny `ui_type`. Empty by default.
    var computerUseBlockedTypingPatterns: [String] {
        didSet { storage.set(computerUseBlockedTypingPatterns, forKey: Keys.computerUseBlockedTypingPatterns) }
    }
    /// Patterns that force-deny `ui_key`. Empty by default.
    var computerUseBlockedKeyCombos: [String] {
        didSet { storage.set(computerUseBlockedKeyCombos, forKey: Keys.computerUseBlockedKeyCombos) }
    }
    /// Activate + raise the target window before a click/type. Default on.
    var computerUseRaiseTargetWindowBeforeClick: Bool {
        didSet { storage.set(computerUseRaiseTargetWindowBeforeClick, forKey: Keys.computerUseRaiseTargetWindowBeforeClick) }
    }
    /// Gate only the first `screen_capture` per run, then auto-allow. Default on.
    var computerUseGateFirstCaptureOnly: Bool {
        didSet { storage.set(computerUseGateFirstCaptureOnly, forKey: Keys.computerUseGateFirstCaptureOnly) }
    }
    /// Optional dedicated LLM override for the Auto judge (token via Keychain by URL).
    var computerUseJudgeLLMOverride: LLMOverride? {
        didSet {
            persistOverride(computerUseJudgeLLMOverride, Slots.computerUseJudgeOverride)
        }
    }

    /// Assembled `ComputerUsePolicy` surfaced to the LLM execution layer.
    var computerUsePolicy: ComputerUsePolicy {
        ComputerUsePolicy(
            mode: computerUseMode,
            judgeEnabled: computerUseJudgeEnabled,
            restrictionLevel: computerUseRestrictionLevel,
            targetAppAllowlist: computerUseTargetAppAllowlist,
            blockedTypingPatterns: computerUseBlockedTypingPatterns,
            blockedKeyCombos: computerUseBlockedKeyCombos,
            raiseTargetWindowBeforeClick: computerUseRaiseTargetWindowBeforeClick,
            gateFirstCaptureOnly: computerUseGateFirstCaptureOnly,
            judgeOverride: computerUseJudgeLLMOverride
        )
    }

    // MARK: - MCP Judge

    /// Optional dedicated LLM override for the MCP Auto judge and the approval card's
    /// "Ask AI" advisory (token via Keychain by URL). `nil` = use the role's / global config.
    var mcpJudgeLLMOverride: LLMOverride? {
        didSet {
            persistOverride(mcpJudgeLLMOverride, Slots.mcpJudgeOverride)
        }
    }

    // MARK: - Native macOS Integrations (Autovisor only)

    /// Permission matrix, allowlists, and judge switches for `macos_calendar`, `macos_reminders`,
    /// and `macos_contacts`. `judgeOverride` is persisted separately through `Slots.macOSJudgeOverride`
    /// so newer providers stay isolated under `OlderReleaseSlotStorage` (DEBTS Q-20).
    var macOSIntegrationsPolicy: MacOSIntegrationPolicy {
        didSet {
            let stripped = macOSIntegrationsPolicy.withoutJudgeOverride()
            if let data = try? JSONCoderFactory.makePersistenceEncoder().encode(stripped) {
                storage.set(data, forKey: Keys.macOSIntegrationsPolicy)
            }
        }
    }

    /// Optional dedicated LLM override for the macOS Auto judge and "Ask AI" card advice.
    var macOSJudgeLLMOverride: LLMOverride? {
        didSet {
            persistOverride(macOSJudgeLLMOverride, Slots.macOSJudgeOverride)
        }
    }

    /// Live `MacOSIntegrationPolicy` with `macOSJudgeLLMOverride` attached.
    var effectiveMacOSIntegrationsPolicy: MacOSIntegrationPolicy {
        var policy = macOSIntegrationsPolicy
        policy.judgeOverride = macOSJudgeLLMOverride
        return policy
    }

    // MARK: - App Update

    /// Timestamp of the last successful GitHub releases check. Used to throttle
    /// the daily (default) automatic refresh; nil means "never checked".
    var lastAppUpdateCheckAt: Date? {
        didSet {
            if let date = lastAppUpdateCheckAt {
                storage.set(date, forKey: Keys.lastAppUpdateCheckAt)
            } else {
                storage.removeObject(forKey: Keys.lastAppUpdateCheckAt)
            }
        }
    }

    /// Release tags the user dismissed via the Watchtower app-update card.
    var skippedAppUpdateTags: Set<String> {
        didSet {
            storage.set(Array(skippedAppUpdateTags), forKey: Keys.skippedAppUpdateTags)
        }
    }

    /// Last successfully-fetched release payload, persisted so the Watchtower
    /// card re-appears on relaunch within the active throttle window (otherwise
    /// `refresh()` skips the network call and `availableRelease` stays nil).
    /// Cleared when the user skips the tag or when the check yields no newer
    /// release.
    var cachedAppUpdateRelease: AppUpdateChecker.Release? {
        didSet {
            if let release = cachedAppUpdateRelease,
               let data = try? JSONCoderFactory.makePersistenceEncoder().encode(release)
            {
                storage.set(data, forKey: Keys.cachedAppUpdateRelease)
            } else {
                storage.removeObject(forKey: Keys.cachedAppUpdateRelease)
            }
        }
    }

    /// User-selected cadence for the background app-update probe.
    var appUpdateCheckInterval: AppUpdateCheckInterval {
        didSet {
            storage.set(appUpdateCheckInterval.rawValue, forKey: Keys.appUpdateCheckInterval)
        }
    }

    // MARK: - Exploratory Search

    /// Gates the exploratory-search feature: when true, `search(exploratory: true)`
    /// calls through to the semantic vector index (per-token + whole-phrase
    /// embeddings) and appends the terms it returns to the grep; when false, it
    /// falls back to a plain search. Proactive indexing (and the on-disk
    /// `search_index.json`, `vocab_vectors.*`) is also gated on this flag.
    var exploratorySearchEnabled: Bool {
        didSet { storage.set(exploratorySearchEnabled, forKey: Keys.exploratorySearchEnabled) }
    }

    /// Per-exploratory-search embedding-model config. `nil` = use the default
    /// (`EmbeddingConfig.defaultNomicLMStudio`). Powers the offline vector
    /// index build AND the query-time whole-phrase expansion call.
    var exploratorySearchEmbeddingConfig: EmbeddingConfig? {
        didSet {
            if let config = exploratorySearchEmbeddingConfig,
               let data = try? JSONCoderFactory.makePersistenceEncoder().encode(config) {
                storage.set(data, forKey: Keys.exploratorySearchEmbeddingConfig)
            } else {
                storage.removeObject(forKey: Keys.exploratorySearchEmbeddingConfig)
            }
        }
    }

    /// Effective embedding config — user override or the built-in default.
    var effectiveEmbeddingConfig: EmbeddingConfig {
        exploratorySearchEmbeddingConfig ?? .defaultNomicLMStudio
    }

    /// Cosine threshold for per-token vector expansion (queries that have at
    /// least one token already in the vocab). 0.0-1.0. Higher = stricter.
    var exploratorySearchPerTokenThreshold: Double {
        didSet {
            storage.set(exploratorySearchPerTokenThreshold,
                        forKey: Keys.exploratorySearchPerTokenThreshold)
        }
    }

    /// Cosine threshold for whole-phrase expansion (multi-word or OOV queries
    /// that fire one /v1/embeddings round-trip). Typically lower than
    /// `exploratorySearchPerTokenThreshold` because a phrase vector is a noisier
    /// signal than a specific token's stored vector.
    var exploratorySearchPhraseThreshold: Double {
        didSet {
            storage.set(exploratorySearchPhraseThreshold,
                        forKey: Keys.exploratorySearchPhraseThreshold)
        }
    }

    /// When `true`, `search` calls without an explicit `exploratory` argument
    /// run in exploratory mode by default. Independent of `exploratorySearchEnabled`:
    /// this flag only controls the default for missing args; if the feature is
    /// disabled the processor still falls back to plain search.
    var searchExploratoryByDefault: Bool {
        didSet { storage.set(searchExploratoryByDefault, forKey: Keys.searchExploratoryByDefault) }
    }

    /// FSEvents debounce window for the exploratory-search index watcher.
    /// Larger values coalesce bursty writes into one rebuild; smaller values
    /// pick up changes sooner. Clamped on assignment to
    /// `[AppDefaults.searchIndexWatcherDebounceSecondsMin, ...Max]` so the
    /// persisted value always sits inside the UI bounds.
    /// **Note:** read once at coordinator construction (folder open / toggle
    /// flip). Live editing of this value during a session does not retune
    /// the active watcher — close/reopen the folder or toggle the feature.
    var searchIndexWatcherDebounceSeconds: TimeInterval {
        didSet {
            let clamped = min(
                max(searchIndexWatcherDebounceSeconds, AppDefaults.searchIndexWatcherDebounceSecondsMin),
                AppDefaults.searchIndexWatcherDebounceSecondsMax
            )
            if clamped != searchIndexWatcherDebounceSeconds {
                searchIndexWatcherDebounceSeconds = clamped
                return
            }
            storage.set(searchIndexWatcherDebounceSeconds, forKey: Keys.searchIndexWatcherDebounceSeconds)
        }
    }

    // MARK: - Tools

    /// Hard line limit enforced by `read_file`. Files exceeding this return an
    /// error directing the LLM to use `read_lines` with explicit ranges.
    /// Clamped to `[AppDefaults.readFileMaxLinesMin, AppDefaults.readFileMaxLinesMax]`
    /// on assignment so the persisted value can never violate the UI bounds.
    var readFileMaxLines: Int {
        didSet {
            let clamped = min(max(readFileMaxLines, AppDefaults.readFileMaxLinesMin), AppDefaults.readFileMaxLinesMax)
            if clamped != readFileMaxLines {
                readFileMaxLines = clamped
                return
            }
            storage.set(readFileMaxLines, forKey: Keys.readFileMaxLines)
        }
    }

    /// Default cap on `search` results when the LLM omits `max_results`.
    /// Clamped to `[AppDefaults.searchMaxResultsMin, AppDefaults.searchMaxResultsMax]`
    /// on assignment so the persisted value can never violate the UI bounds.
    var searchMaxResults: Int {
        didSet {
            let clamped = min(max(searchMaxResults, AppDefaults.searchMaxResultsMin), AppDefaults.searchMaxResultsMax)
            if clamped != searchMaxResults {
                searchMaxResults = clamped
                return
            }
            storage.set(searchMaxResults, forKey: Keys.searchMaxResults)
        }
    }

    /// Default number of source lines to include before each `search` match
    /// when the LLM omits `context_before`. Clamped to
    /// `[AppDefaults.searchContextMin, AppDefaults.searchContextMax]`.
    var searchContextBefore: Int {
        didSet {
            let clamped = min(max(searchContextBefore, AppDefaults.searchContextMin), AppDefaults.searchContextMax)
            if clamped != searchContextBefore {
                searchContextBefore = clamped
                return
            }
            storage.set(searchContextBefore, forKey: Keys.searchContextBefore)
        }
    }

    /// Default number of source lines to include after each `search` match
    /// when the LLM omits `context_after`. Clamped to
    /// `[AppDefaults.searchContextMin, AppDefaults.searchContextMax]`.
    var searchContextAfter: Int {
        didSet {
            let clamped = min(max(searchContextAfter, AppDefaults.searchContextMin), AppDefaults.searchContextMax)
            if clamped != searchContextAfter {
                searchContextAfter = clamped
                return
            }
            storage.set(searchContextAfter, forKey: Keys.searchContextAfter)
        }
    }

    // MARK: - Dictation

    /// Locale identifiers the user explicitly enabled for dictation. Empty
    /// means no dictation language is configured — `DictationService.start`
    /// surfaces a friendly error in that case and the mic button routes the
    /// user to Settings → Dictation. There is NO `Locale.preferredLanguages`
    /// fallback. Only the intersection with installed on-device models is
    /// actually used at runtime; this array just expresses user intent.
    /// Identifiers are normalized to `Locale(identifier:).identifier` form
    /// on load (see `init`) so legacy hyphenated entries (`ru-RU`) and
    /// canonical underscored entries (`ru_RU`) compare equal.
    var dictationLocaleIdentifiers: [String] {
        didSet {
            storage.set(dictationLocaleIdentifiers, forKey: Keys.dictationLocales)
        }
    }

    // MARK: - External Agents (§6, §7.1)

    /// Optional hook wired by `NTMSOrchestrator` so toggling `externalAgentsEnabled` or changing
    /// `externalAgentsPort` starts, stops, or rebinds the hosted MCP listener.
    @ObservationIgnored
    var onExternalAgentsSettingsChanged: (() -> Void)?

    /// Which beta features the person has acknowledged — `BetaFeature.rawValue` strings, so a
    /// feature that stops being beta simply stops being asked about and its entry is inert.
    /// Written through `acknowledgeBeta`, never emptied by the app: an acknowledgement the person
    /// gave is theirs until they reset all settings.
    var acknowledgedBetaFeatures: Set<String> {
        didSet {
            guard acknowledgedBetaFeatures != oldValue else { return }
            // Empty REMOVES rather than storing `[]`: retiring the last beta feature should
            // leave no key behind, and a reset must not re-create one it just deleted.
            if acknowledgedBetaFeatures.isEmpty {
                storage.removeObject(forKey: Keys.acknowledgedBetaFeatures)
            } else {
                storage.set(Array(acknowledgedBetaFeatures).sorted(), forKey: Keys.acknowledgedBetaFeatures)
            }
        }
    }

    func hasAcknowledgedBeta(_ feature: BetaFeature) -> Bool {
        acknowledgedBetaFeatures.contains(feature.rawValue)
    }

    func acknowledgeBeta(_ feature: BetaFeature) {
        acknowledgedBetaFeatures.insert(feature.rawValue)
    }

    /// Whether the loopback External Agents MCP server is enabled (`false` by default — opt-in,
    /// §6).
    var externalAgentsEnabled: Bool {
        didSet {
            guard externalAgentsEnabled != oldValue else { return }
            storage.set(externalAgentsEnabled, forKey: Keys.externalAgentsEnabled)
            onExternalAgentsSettingsChanged?()
        }
    }

    /// Loopback TCP port for the hosted External Agents MCP server (`1024...65535`, default
    /// `47321`).
    var externalAgentsPort: Int {
        didSet {
            let clamped = min(max(externalAgentsPort, AppDefaults.externalAgentsPortMin), AppDefaults.externalAgentsPortMax)
            if clamped != externalAgentsPort {
                externalAgentsPort = clamped
                return
            }
            guard externalAgentsPort != oldValue else { return }
            storage.set(externalAgentsPort, forKey: Keys.externalAgentsPort)
            MCPEndpointPolicy.setConfiguredHostedServerPort(UInt16(externalAgentsPort))
            onExternalAgentsSettingsChanged?()
        }
    }

    /// The provider of a fresh install, of a reset, and of a stored provider this build does not
    /// know.
    static let defaultLLMProvider = LLMProvider.lmStudio

    private static var defaultLoggingEnabled: Bool {
        #if DEBUG
        return true
        #else
        return false
        #endif
    }

    /// Vision is ON out of the box: with an empty `visionModelName` the
    /// request-time fallback in `visionLLMConfig` inherits the global model,
    /// so enabling by default makes `analyze_image` work as soon as the
    /// global LLM is configured. An explicitly stored toggle value always
    /// wins over this default.
    private static let defaultVisionEnabled = true

    init(storage: any ConfigurationStorage = UserDefaults.standard) {
        self.storage = storage
        Self.purgeStaleDefaultGlobalContext(storage)
        let endpointMemory = storage.data(forKey: Keys.llmProviderEndpoints)
            .flatMap { try? JSONDecoder().decode([String: ProviderEndpoint].self, from: $0) }
            ?? [:]
        self.providerEndpointMemory = endpointMemory
        self.sweepEndpoints = storage.data(forKey: Keys.benchmarkSweepEndpoints)
            .flatMap { try? JSONDecoder().decode([String: String].self, from: $0) }
            ?? [:]
        // Loading writes nothing: a slot this build cannot read stays the person's setup on the
        // build that can (`loadGlobalSlot`), and 2.0.0's own slot stays 2.0.0's.
        let global = Self.loadGlobalSlot(
            OlderReleaseSlotStorage.read(Slots.global, from: storage), memory: endpointMemory)
        self.unreadableGlobalSlot = global.unreadable
        self.olderReleaseGlobalSlot = global.olderRelease
        self.llmProvider = global.provider
        self.llmBaseURLString = global.baseURLString
        self.llmModelName = global.modelName
        self.enterSendsMessage = (storage.object(forKey: Keys.enterSendsMessage) as? Bool) ?? true
        self.embedFilesInPrompt = storage.bool(forKey: Keys.embedFilesInPrompt)
        self.debugModeEnabled = storage.bool(forKey: Keys.debugModeEnabled)
        self.loggingEnabled = (storage.object(forKey: Keys.loggingEnabled) as? Bool) ?? Self.defaultLoggingEnabled
        self.sidebarTaskFilter = storage.string(forKey: Keys.sidebarTaskFilter)
            .flatMap(TaskFilter.init(rawValue:)) ?? .all
        self.benchmarkRepeats = (storage.object(forKey: Keys.benchmarkRepeats) as? Int)
            ?? AppDefaults.benchmarkRepeats
        let loadedTarget = Self.loadBenchmarkTarget(OlderReleaseSlotStorage.read(Slots.benchmarkTarget, from: storage))
        self.benchmarkTarget = loadedTarget.target
        self.unreadableStoredBenchmarkTarget = loadedTarget.unreadable
        let storedExclusions = OlderReleaseSlotStorage.readSet(Slots.benchmarkExclusions, from: storage)
        self.benchmarkExcludedProviders = Set(storedExclusions.compactMap(LLMProvider.init(rawValue:)))
        self.unreadableExcludedProviders = storedExclusions.filter { LLMProvider(rawValue: $0) == nil }
        self.maxLLMRetries = (storage.object(forKey: Keys.maxLLMRetries) as? Int) ?? LLMConstants.defaultMaxLLMRetries
        self.autoCompactEnabled = (storage.object(forKey: Keys.autoCompactEnabled) as? Bool) ?? true
        // Fail toward `.auto` on an unreadable value: an unknown rawValue must not pin an
        // install to either protocol.
        self.toolCallingPreference = storage.string(forKey: Keys.toolCallingPreference)
            .flatMap(ToolCallingPreference.init(rawValue:)) ?? .auto
        // Fail OPEN on an unreadable value: an unknown rawValue (a downgrade, a hand-edited
        // plist) must not silently serialize every run to one role at a time.
        self.roleConcurrencyMode = storage.string(forKey: Keys.roleConcurrencyMode)
            .flatMap(RoleConcurrencyMode.init(rawValue:)) ?? .providerLimited
        self.autoCompactBudgetPercent =
            (storage.object(forKey: Keys.autoCompactBudgetPercent) as? Int)
                ?? AppDefaults.autoCompactBudgetPercent
        self.llmRequestTimeoutSeconds = (storage.object(forKey: Keys.llmRequestTimeoutSeconds) as? Int) ?? LLMConstants.defaultLLMRequestTimeoutSeconds
        self.ollamaKeepAliveSeconds = (storage.object(forKey: Keys.ollamaKeepAliveSeconds) as? Int) ?? LLMConstants.defaultOllamaKeepAliveSeconds
        self.timelineClearedUpToDate = storage.object(forKey: Keys.timelineClearedUpToDate) as? Date
        let vision = Self.loadVisionSlot(OlderReleaseSlotStorage.read(Slots.vision, from: storage))
        self.unreadableVisionSlot = vision.unreadable
        self.visionModelName = vision.modelName
        self.visionBaseURLString = vision.baseURLString
        self.visionProvider = vision.provider
        // An explicitly stored toggle value (user touched the setting) always
        // wins; while the key is absent — fresh installs and upgrades that
        // never opened Vision settings — Vision defaults to ON. This subsumes
        // the old back-compat rule (ON only when a vision model was stored).
        self.visionEnabled = (storage.object(forKey: Keys.visionEnabled) as? Bool)
            ?? Self.defaultVisionEnabled
        let rawIDs = (storage.object(forKey: Keys.dismissedNotificationIDs) as? [String]) ?? []
        self.dismissedNotificationKeys = Set(rawIDs)
        // One-shot: `.v1` held bare `dismissID` strings with no task scope, so they
        // can neither be matched nor expired under the new format. Delete rather than
        // leave permanent garbage; the visible cost is that a handful of pre-upgrade
        // dismissals reappear once, which is the safe direction (a banner returning
        // beats a banner suppressed forever).
        // TODO(2026-Q4): remove once all live installs have purged.
        storage.removeObject(forKey: Keys.legacyDismissedNotificationIDsV1)
        let rawTipIDs = (storage.object(forKey: Keys.dismissedFeatureTipIDs) as? [String]) ?? []
        self.dismissedFeatureTipIDs = Set(rawTipIDs)
        let rawSeenKeys = (storage.object(forKey: Keys.seenSupervisorInputKeys) as? [String]) ?? []
        self.seenSupervisorInputKeys = Set(rawSeenKeys)
        self.chatModelLedger = storage.data(forKey: Keys.chatModelLedger)
            .flatMap { try? JSONCoderFactory.makeDateDecoder().decode([OwnedChatModel].self, from: $0) }
            ?? []
        self.teamGenLLMOverride = Self.loadOverride(OlderReleaseSlotStorage.read(Slots.teamGenOverride, from: storage))
        self.teamGenSystemPrompt = storage.string(forKey: Keys.teamGenSystemPrompt) ?? ""
        self.teamGenForcedSupervisorMode = storage.string(forKey: Keys.teamGenForcedSupervisorMode)
            .flatMap(SupervisorMode.init(rawValue:))
        self.teamGenForcedAcceptanceMode = storage.string(forKey: Keys.teamGenForcedAcceptanceMode)
            .flatMap(AcceptanceMode.init(rawValue:))
        self.lastAppUpdateCheckAt = storage.object(forKey: Keys.lastAppUpdateCheckAt) as? Date
        let rawSkippedTags = (storage.object(forKey: Keys.skippedAppUpdateTags) as? [String]) ?? []
        self.skippedAppUpdateTags = Set(rawSkippedTags)
        if let data = storage.data(forKey: Keys.cachedAppUpdateRelease),
           let decoded = try? JSONCoderFactory.makeDateDecoder().decode(AppUpdateChecker.Release.self, from: data)
        {
            self.cachedAppUpdateRelease = decoded
        } else {
            self.cachedAppUpdateRelease = nil
        }
        self.appUpdateCheckInterval = storage.string(forKey: Keys.appUpdateCheckInterval)
            .flatMap(AppUpdateCheckInterval.init(rawValue:)) ?? .daily
        // Normalize-and-dedupe on load.
        //
        // On macOS 26, Foundation's plain `Locale.identifier` PRESERVES the
        // input form — both `"ru-RU"` and `"ru_RU"` round-trip unchanged.
        // The only way to actually canonicalize is `.identifier(.bcp47)`,
        // which always emits hyphenated form (`ru-RU`).
        //
        // Without this, a legacy `["en_US","ru_RU"]` can't be matched against
        // a `model.id == "en-US"` row id on macOS 26 — the English row shows
        // unchecked while the engine still receives the `en_US` entry from
        // the provider. Worse, toggling Russian appends `ru-RU` next to the
        // legacy `ru_RU`, accumulating duplicate slots across launches.
        let storedDictationLocales = (storage.object(forKey: Keys.dictationLocales) as? [String]) ?? []
        var seenDictationLocales: Set<String> = []
        let normalizedDictationLocales = storedDictationLocales
            .map { Locale(identifier: $0).identifier(.bcp47) }
            .filter { seenDictationLocales.insert($0).inserted }
        self.dictationLocaleIdentifiers = normalizedDictationLocales
        if storedDictationLocales != normalizedDictationLocales {
            storage.set(normalizedDictationLocales, forKey: Keys.dictationLocales)
        }
        self.exploratorySearchEnabled = storage.bool(forKey: Keys.exploratorySearchEnabled)
        if let data = storage.data(forKey: Keys.exploratorySearchEmbeddingConfig),
           let decoded = try? JSONCoderFactory.makeDateDecoder().decode(EmbeddingConfig.self, from: data) {
            self.exploratorySearchEmbeddingConfig = decoded
        } else {
            self.exploratorySearchEmbeddingConfig = nil
        }
        // Defaults tuned from the plan. Kept as `Double` (`UserDefaults` has
        // first-class `double(forKey:)`) but applied as `Float` at the vector
        // site — Accelerate and nomic both use Float32.
        self.exploratorySearchPerTokenThreshold =
            (storage.object(forKey: Keys.exploratorySearchPerTokenThreshold) as? Double) ?? 0.75
        self.exploratorySearchPhraseThreshold =
            (storage.object(forKey: Keys.exploratorySearchPhraseThreshold) as? Double) ?? 0.70
        self.searchExploratoryByDefault = storage.bool(forKey: Keys.searchExploratoryByDefault)
        let storedReadFileMaxLines = (storage.object(forKey: Keys.readFileMaxLines) as? Int) ?? AppDefaults.readFileMaxLines
        self.readFileMaxLines = min(max(storedReadFileMaxLines, AppDefaults.readFileMaxLinesMin), AppDefaults.readFileMaxLinesMax)
        let storedSearchMaxResults = (storage.object(forKey: Keys.searchMaxResults) as? Int) ?? AppDefaults.searchMaxResults
        self.searchMaxResults = min(max(storedSearchMaxResults, AppDefaults.searchMaxResultsMin), AppDefaults.searchMaxResultsMax)
        let storedSearchContextBefore = (storage.object(forKey: Keys.searchContextBefore) as? Int) ?? AppDefaults.searchContextBefore
        self.searchContextBefore = min(max(storedSearchContextBefore, AppDefaults.searchContextMin), AppDefaults.searchContextMax)
        let storedSearchContextAfter = (storage.object(forKey: Keys.searchContextAfter) as? Int) ?? AppDefaults.searchContextAfter
        self.searchContextAfter = min(max(storedSearchContextAfter, AppDefaults.searchContextMin), AppDefaults.searchContextMax)
        // `object(forKey:) as? String` (not `string(forKey:)`) — distinguishes
        // "key absent" (default applies) from "stored empty string" (cleared
        // by user, must persist).
        self.globalContext = (storage.object(forKey: Keys.globalContext) as? String)
            ?? AppDefaults.globalContext
        let storedSearchIndexWatcherDebounce = (storage.object(forKey: Keys.searchIndexWatcherDebounceSeconds) as? Double)
            ?? AppDefaults.searchIndexWatcherDebounceSeconds
        self.searchIndexWatcherDebounceSeconds = min(
            max(storedSearchIndexWatcherDebounce, AppDefaults.searchIndexWatcherDebounceSecondsMin),
            AppDefaults.searchIndexWatcherDebounceSecondsMax
        )
        self.bashMode = storage.string(forKey: Keys.bashMode)
            .flatMap(BashExecutionMode.init(rawValue:)) ?? BashConstants.defaultMode
        self.bashJudgeEnabled = (storage.object(forKey: Keys.bashJudgeEnabled) as? Bool)
            ?? BashConstants.defaultJudgeEnabled
        self.bashRestrictionLevel = storage.string(forKey: Keys.bashRestrictionLevel)
            .flatMap(BashRestrictionLevel.init(rawValue:)) ?? BashConstants.defaultRestrictionLevel
        self.bashAllowRules = (storage.object(forKey: Keys.bashAllowRules) as? [String]) ?? []
        self.bashAskRules = (storage.object(forKey: Keys.bashAskRules) as? [String]) ?? []
        self.bashDenyRules = (storage.object(forKey: Keys.bashDenyRules) as? [String]) ?? []
        // sandbox defaults ON — `object(forKey:) as? Bool` distinguishes "absent"
        // (apply default true) from a stored `false`.
        self.bashSandboxEnabled = (storage.object(forKey: Keys.bashSandboxEnabled) as? Bool)
            ?? BashConstants.defaultSandboxEnabled
        if let data = storage.data(forKey: Keys.bashSandboxPermissions),
           let decoded = try? JSONCoderFactory.makeDateDecoder().decode(BashSandboxPermissions.self, from: data) {
            self.bashSandboxPermissions = decoded
        } else {
            self.bashSandboxPermissions = BashSandboxPermissions()
        }
        self.bashAllowUnsandboxedFallback = storage.bool(forKey: Keys.bashAllowUnsandboxedFallback)
        // One-shot migration of the legacy plain `bashJudgeModel` string into the
        // override struct. Shipped 2026-06-27; carried no date until 2026-09-05, which
        // is why the scan that guards dated obligations could not see it (DEBTS.md D-32).
        // TODO(2026-Q4): remove once all live installs have migrated.
        if let decoded = Self.loadOverride(OlderReleaseSlotStorage.read(Slots.bashJudgeOverride, from: storage)) {
            self.bashJudgeLLMOverride = decoded
        } else if let legacyModel = storage.string(forKey: Keys.bashJudgeModel),
                  !legacyModel.trimmingCharacters(in: .whitespaces).isEmpty {
            let migrated = LLMOverride(modelName: legacyModel)
            self.bashJudgeLLMOverride = migrated
            // Write through ONCE and drop the legacy key (didSet doesn't fire during
            // init) — without this the migration re-runs every launch and could
            // resurrect an override the user later cleared.
            if let data = try? JSONCoderFactory.makePersistenceEncoder().encode(migrated) {
                storage.set(data, forKey: Keys.bashJudgeLLMOverride)
            }
            storage.removeObject(forKey: Keys.bashJudgeModel)
        } else {
            self.bashJudgeLLMOverride = nil
        }
        self.computerUseMode = storage.string(forKey: Keys.computerUseMode)
            .flatMap(ComputerUseMode.init(rawValue:)) ?? ComputerUseConstants.defaultMode
        self.computerUseJudgeEnabled = (storage.object(forKey: Keys.computerUseJudgeEnabled) as? Bool)
            ?? ComputerUsePolicy.defaultJudgeEnabled
        self.computerUseRestrictionLevel = storage.string(forKey: Keys.computerUseRestrictionLevel)
            .flatMap(ComputerUseRestrictionLevel.init(rawValue:)) ?? ComputerUseConstants.defaultRestrictionLevel
        self.computerUseTargetAppAllowlist = (storage.object(forKey: Keys.computerUseTargetAppAllowlist) as? [String]) ?? []
        self.computerUseBlockedTypingPatterns = (storage.object(forKey: Keys.computerUseBlockedTypingPatterns) as? [String]) ?? []
        self.computerUseBlockedKeyCombos = (storage.object(forKey: Keys.computerUseBlockedKeyCombos) as? [String]) ?? []
        self.computerUseRaiseTargetWindowBeforeClick = (storage.object(forKey: Keys.computerUseRaiseTargetWindowBeforeClick) as? Bool) ?? true
        self.computerUseGateFirstCaptureOnly = (storage.object(forKey: Keys.computerUseGateFirstCaptureOnly) as? Bool) ?? true
        self.computerUseJudgeLLMOverride = Self.loadOverride(
            OlderReleaseSlotStorage.read(Slots.computerUseJudgeOverride, from: storage))
        self.mcpJudgeLLMOverride = Self.loadOverride(OlderReleaseSlotStorage.read(Slots.mcpJudgeOverride, from: storage))
        if let rawPolicy = storage.object(forKey: Keys.macOSIntegrationsPolicy) as? Data,
           let decoded = try? JSONCoderFactory.makeDateDecoder().decode(MacOSIntegrationPolicy.self, from: rawPolicy) {
            self.macOSIntegrationsPolicy = decoded.withoutJudgeOverride()
        } else {
            self.macOSIntegrationsPolicy = .default
        }
        self.macOSJudgeLLMOverride = Self.loadOverride(
            OlderReleaseSlotStorage.read(Slots.macOSJudgeOverride, from: storage))
        self.acknowledgedBetaFeatures = Set(
            (storage.object(forKey: Keys.acknowledgedBetaFeatures) as? [String]) ?? [])
        self.externalAgentsEnabled = (storage.object(forKey: Keys.externalAgentsEnabled) as? Bool)
            ?? AppDefaults.externalAgentsEnabled
        let explicitStoredPort = storage.object(forKey: Keys.externalAgentsPort) as? Int
        let rawExternalAgentsPort = explicitStoredPort ?? AppDefaults.externalAgentsPort
        let clampedExternalAgentsPort = min(
            max(rawExternalAgentsPort, AppDefaults.externalAgentsPortMin),
            AppDefaults.externalAgentsPortMax
        )
        self.externalAgentsPort = clampedExternalAgentsPort
        if explicitStoredPort != nil {
            MCPEndpointPolicy.setConfiguredHostedServerPort(UInt16(clampedExternalAgentsPort))
        }
    }

    // MARK: - Migration

    /// One-shot: drop a stored `globalContext` byte-identical to any RETIRED
    /// default, so the current `AppDefaults.globalContext` applies again.
    ///
    /// Concretely this is what frees an install still carrying the
    /// `Exception: 2–3 genuinely independent reads` escape clause — the text the
    /// current bare rule exists to replace, and the one a reasoning model spends
    /// its turn adjudicating.
    ///
    /// A user who never touched the setting has no stored key at all (the
    /// `?? AppDefaults.globalContext` fallback in `init` does not persist —
    /// `didSet` never fires during `init`), so they pick up a new default for
    /// free. The pinned cohort is everyone who clicked "Reset to Default" or ran
    /// `resetToDefaults()` back when both ASSIGNED the then-current default and
    /// persisted a copy of it through `didSet`. Both paths are fixed now (they
    /// share `resetGlobalContextToDefault()`, which drops the key after assigning),
    /// so the cohort is closed and this purge only unwinds the installs in it.
    ///
    /// Removing the KEY rather than overwriting it with today's default is what
    /// makes those installs track FUTURE defaults too.
    ///
    /// Matching byte-exactly is the whole safety property: a value equal to a
    /// shipped default is a copy, never a choice, so removing it cannot discard
    /// a customisation. Bumping the key to `.v2` would — that is why this is a
    /// targeted purge and not a version bump.
    /// Idempotent. Deliberately carries NO `TODO(<year>-Q<n>)`: every future retirement
    /// of a `globalContext` default re-arms this purge by adding a literal to
    /// `AppDefaults.retiredGlobalContextDefaults`, so the only action a date could ever
    /// prompt is extending it — and a date that can only be extended is noise in the scan
    /// that guards real deadlines. What discharges this is the roster going empty, not a
    /// quarter passing (DEBTS.md D-32, 2026-09-05).
    private static func purgeStaleDefaultGlobalContext(_ storage: any ConfigurationStorage) {
        // Unwrap BEFORE the roster lookup. The old `Optional<String> == String`
        // comparison typechecked; `[String].contains` does not, and the shortcut
        // fix (`?? ""`) would make an accidental empty roster entry match every
        // untouched install.
        guard let stored = storage.object(forKey: Keys.globalContext) as? String,
              AppDefaults.retiredGlobalContextDefaults.contains(stored) else { return }
        storage.removeObject(forKey: Keys.globalContext)
    }

    // MARK: - Reset

    func resetToDefaults() {
        // A reset discards everything, a newer build's slots and 2.0.0's own included: nothing
        // is committed, nothing is folded into the provider memory, and every side key goes.
        unreadableGlobalSlot = nil
        unreadableVisionSlot = nil
        unreadableExcludedProviders = []
        unreadableStoredBenchmarkTarget = nil
        olderReleaseGlobalSlot = nil
        for key in Slots.sideKeys { storage.removeObject(forKey: key) }
        storage.removeObject(forKey: Keys.llmProvider)
        storage.removeObject(forKey: Keys.llmProviderEndpoints)
        storage.removeObject(forKey: Keys.llmBaseURL)
        storage.removeObject(forKey: Keys.llmModel)
        storage.removeObject(forKey: Keys.enterSendsMessage)
        storage.removeObject(forKey: Keys.embedFilesInPrompt)
        storage.removeObject(forKey: Keys.debugModeEnabled)
        storage.removeObject(forKey: Keys.loggingEnabled)
        storage.removeObject(forKey: Keys.benchmarkRepeats)
        storage.removeObject(forKey: Keys.benchmarkTarget)
        storage.removeObject(forKey: Keys.benchmarkExcludedProviders)
        storage.removeObject(forKey: Keys.benchmarkSweepEndpoints)
        sweepEndpoints = [:]
        storage.removeObject(forKey: Keys.maxLLMRetries)
        storage.removeObject(forKey: Keys.autoCompactEnabled)
        storage.removeObject(forKey: Keys.toolCallingPreference)
        storage.removeObject(forKey: Keys.roleConcurrencyMode)
        storage.removeObject(forKey: Keys.autoCompactBudgetPercent)
        storage.removeObject(forKey: Keys.llmRequestTimeoutSeconds)
        storage.removeObject(forKey: Keys.ollamaKeepAliveSeconds)
        storage.removeObject(forKey: Keys.visionEnabled)
        storage.removeObject(forKey: Keys.visionModelName)
        storage.removeObject(forKey: Keys.visionBaseURL)
        storage.removeObject(forKey: Keys.visionProvider)
        storage.removeObject(forKey: Keys.dismissedNotificationIDs)
        storage.removeObject(forKey: Keys.dismissedFeatureTipIDs)
        storage.removeObject(forKey: Keys.seenSupervisorInputKeys)
        storage.removeObject(forKey: Keys.sidebarTaskFilter)
        storage.removeObject(forKey: Keys.teamGenLLMOverride)
        storage.removeObject(forKey: Keys.teamGenSystemPrompt)
        storage.removeObject(forKey: Keys.teamGenForcedSupervisorMode)
        storage.removeObject(forKey: Keys.teamGenForcedAcceptanceMode)
        storage.removeObject(forKey: Keys.lastAppUpdateCheckAt)
        storage.removeObject(forKey: Keys.skippedAppUpdateTags)
        storage.removeObject(forKey: Keys.cachedAppUpdateRelease)
        storage.removeObject(forKey: Keys.appUpdateCheckInterval)
        storage.removeObject(forKey: Keys.dictationLocales)
        storage.removeObject(forKey: Keys.exploratorySearchEnabled)
        storage.removeObject(forKey: Keys.exploratorySearchEmbeddingConfig)
        storage.removeObject(forKey: Keys.exploratorySearchPerTokenThreshold)
        storage.removeObject(forKey: Keys.exploratorySearchPhraseThreshold)
        storage.removeObject(forKey: Keys.searchExploratoryByDefault)
        storage.removeObject(forKey: Keys.readFileMaxLines)
        storage.removeObject(forKey: Keys.searchMaxResults)
        storage.removeObject(forKey: Keys.searchContextBefore)
        storage.removeObject(forKey: Keys.searchContextAfter)
        storage.removeObject(forKey: Keys.searchIndexWatcherDebounceSeconds)
        storage.removeObject(forKey: Keys.globalContext)
        storage.removeObject(forKey: Keys.bashMode)
        storage.removeObject(forKey: Keys.bashJudgeEnabled)
        storage.removeObject(forKey: Keys.bashRestrictionLevel)
        storage.removeObject(forKey: Keys.bashAllowRules)
        storage.removeObject(forKey: Keys.bashAskRules)
        storage.removeObject(forKey: Keys.bashDenyRules)
        storage.removeObject(forKey: Keys.bashSandboxEnabled)
        storage.removeObject(forKey: Keys.bashSandboxPermissions)
        storage.removeObject(forKey: Keys.bashAllowUnsandboxedFallback)
        storage.removeObject(forKey: Keys.bashJudgeModel)
        storage.removeObject(forKey: Keys.bashJudgeLLMOverride)
        storage.removeObject(forKey: Keys.computerUseMode)
        storage.removeObject(forKey: Keys.computerUseJudgeEnabled)
        storage.removeObject(forKey: Keys.computerUseRestrictionLevel)
        storage.removeObject(forKey: Keys.computerUseTargetAppAllowlist)
        storage.removeObject(forKey: Keys.computerUseBlockedTypingPatterns)
        storage.removeObject(forKey: Keys.computerUseBlockedKeyCombos)
        storage.removeObject(forKey: Keys.computerUseRaiseTargetWindowBeforeClick)
        storage.removeObject(forKey: Keys.computerUseGateFirstCaptureOnly)
        storage.removeObject(forKey: Keys.computerUseJudgeLLMOverride)
        storage.removeObject(forKey: Keys.mcpJudgeLLMOverride)
        storage.removeObject(forKey: Keys.macOSIntegrationsPolicy)
        storage.removeObject(forKey: Keys.macOSJudgeLLMOverride)
        storage.removeObject(forKey: Keys.externalAgentsEnabled)
        acknowledgedBetaFeatures = []
        storage.removeObject(forKey: Keys.acknowledgedBetaFeatures)
        storage.removeObject(forKey: Keys.externalAgentsPort)

        let provider = Self.defaultLLMProvider
        // Wipe BEFORE the provider assignment (whose didSet would re-remember
        // the outgoing endpoint) AND re-remove the key after it, so a reset
        // from a non-default provider leaves no endpoint memory behind.
        providerEndpointMemory = [:]
        llmProvider = provider
        providerEndpointMemory = [:]
        storage.removeObject(forKey: Keys.llmProviderEndpoints)
        llmBaseURLString = provider.defaultBaseURL
        llmModelName = provider.defaultModel
        enterSendsMessage = true
        embedFilesInPrompt = false
        debugModeEnabled = false
        loggingEnabled = Self.defaultLoggingEnabled
        benchmarkRepeats = AppDefaults.benchmarkRepeats
        benchmarkTarget = nil
        benchmarkExcludedProviders = []
        maxLLMRetries = LLMConstants.defaultMaxLLMRetries
        autoCompactEnabled = true
        toolCallingPreference = .auto
        roleConcurrencyMode = .providerLimited
        autoCompactBudgetPercent = AppDefaults.autoCompactBudgetPercent
        llmRequestTimeoutSeconds = LLMConstants.defaultLLMRequestTimeoutSeconds
        ollamaKeepAliveSeconds = LLMConstants.defaultOllamaKeepAliveSeconds
        visionEnabled = Self.defaultVisionEnabled
        visionProvider = nil
        visionModelName = ""
        visionBaseURLString = ""
        observedModelVisionSupport = [:]
        dismissedNotificationKeys = []
        dismissedFeatureTipIDs = []
        seenSupervisorInputKeys = []
        sidebarTaskFilter = .all
        teamGenLLMOverride = nil
        teamGenSystemPrompt = ""
        teamGenForcedSupervisorMode = nil
        teamGenForcedAcceptanceMode = nil
        lastAppUpdateCheckAt = nil
        skippedAppUpdateTags = []
        cachedAppUpdateRelease = nil
        appUpdateCheckInterval = .daily
        dictationLocaleIdentifiers = []
        exploratorySearchEnabled = false
        exploratorySearchEmbeddingConfig = nil
        exploratorySearchPerTokenThreshold = 0.75
        exploratorySearchPhraseThreshold = 0.70
        searchExploratoryByDefault = false
        readFileMaxLines = AppDefaults.readFileMaxLines
        searchMaxResults = AppDefaults.searchMaxResults
        searchContextBefore = AppDefaults.searchContextBefore
        searchContextAfter = AppDefaults.searchContextAfter
        searchIndexWatcherDebounceSeconds = AppDefaults.searchIndexWatcherDebounceSeconds
        // NOT a bare `globalContext = AppDefaults.globalContext`: that assignment's
        // `didSet` re-persists the default and undoes the removal near the top of
        // this function, pinning the install to today's text. The helper assigns
        // and then drops the key again — same contract as the settings card's
        // Reset button, so the two can't drift.
        resetGlobalContextToDefault()
        bashMode = BashConstants.defaultMode
        bashJudgeEnabled = BashConstants.defaultJudgeEnabled
        bashRestrictionLevel = BashConstants.defaultRestrictionLevel
        bashAllowRules = []
        bashAskRules = []
        bashDenyRules = []
        bashSandboxEnabled = BashConstants.defaultSandboxEnabled
        bashSandboxPermissions = BashSandboxPermissions()
        bashAllowUnsandboxedFallback = false
        bashJudgeLLMOverride = nil
        computerUseMode = ComputerUseConstants.defaultMode
        computerUseJudgeEnabled = ComputerUsePolicy.defaultJudgeEnabled
        computerUseRestrictionLevel = ComputerUseConstants.defaultRestrictionLevel
        computerUseTargetAppAllowlist = []
        computerUseBlockedTypingPatterns = []
        computerUseBlockedKeyCombos = []
        computerUseRaiseTargetWindowBeforeClick = true
        computerUseGateFirstCaptureOnly = true
        computerUseJudgeLLMOverride = nil
        mcpJudgeLLMOverride = nil
        macOSIntegrationsPolicy = .default
        storage.removeObject(forKey: Keys.macOSIntegrationsPolicy)
        macOSJudgeLLMOverride = nil
        externalAgentsEnabled = AppDefaults.externalAgentsEnabled
        externalAgentsPort = AppDefaults.externalAgentsPort
        // The URL and model above were reset programmatically. `llmProvider`'s
        // `didSet` bumps only when the provider actually CHANGED, so a reset that
        // leaves the provider alone would otherwise strand endpoint-keyed views on
        // the pre-reset generation.
        noteLLMEndpointCommitted()
    }

    // MARK: - Work Folder Path

    /// Last-opened project folder path, persisted for session restore.
    var lastOpenedWorkFolderPath: String? {
        get { storage.string(forKey: UserDefaultsKeys.lastOpenedWorkFolderPath) }
        set {
            if let newValue {
                storage.set(newValue, forKey: UserDefaultsKeys.lastOpenedWorkFolderPath)
            } else {
                storage.removeObject(forKey: UserDefaultsKeys.lastOpenedWorkFolderPath)
            }
        }
    }

    // MARK: - Convenience Aliases

    var llmBaseURL: String {
        get { llmBaseURLString }
        set { llmBaseURLString = newValue }
    }

    /// Builds a global LLMConfig from current settings.
    var globalLLMConfig: LLMConfig {
        LLMConfig(
            provider: llmProvider,
            baseURLString: llmBaseURLString,
            modelName: llmModelName,
            requestTimeoutSeconds: llmRequestTimeoutSeconds,
            keepAliveSeconds: ollamaKeepAliveSeconds
        )
    }
    nonisolated deinit {}
}

#if DEBUG
/// Work-bound seam for the persisted dismissal set: how many times `didSet`
/// re-serialised the WHOLE set to UserDefaults since the last reset.
///
/// It lives inside the `didSet`, not beside a call site, for the reason CLAUDE.md #62
/// records: the defect being pinned is a mutation that changes nothing and still
/// writes, and a counter placed at the helper's entry would count calls whether or
/// not they wrote. A regression here is invisible in OUTPUT — a redundant identical
/// write returns exactly the same dismissal state — which is why the pin is a
/// counter, not an assertion on the set.
nonisolated enum DismissalStoreProbe {
    private static let _writes = Atomic<Int>(0)
    static func noteWrite() { _writes.wrappingAdd(1, ordering: .relaxed) }
    static func _testWrites() -> Int { _writes.load(ordering: .relaxed) }
    static func _testReset() { _writes.store(0, ordering: .relaxed) }
}
#endif
