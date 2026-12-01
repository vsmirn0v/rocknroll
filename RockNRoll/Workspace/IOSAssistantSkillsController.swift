import ConferenceCore
import Foundation
import SwiftUI

/// Owns iOS Obsidian-backed assistant skills (`Skills/*.md`), core prompt files
/// (`Prompts/BasePersona.md`, `MeetingSummary.md`, `AttentionJudge.md`), `Knowledge/People.md`,
/// `Knowledge/TeamContext.md`, live filesystem watching, and optional Realtime credentials.
@MainActor
final class IOSAssistantSkillsController: ObservableObject {
    @Published private(set) var skills: [AssistantSkill] = []
    @Published private(set) var presets: [AssistantRolePreset] = []
    @Published private(set) var syncedVaultDestinations: [SyncedVaultDestinationDescriptor] = []
    @Published private(set) var prompts: [AssistantPromptDocument] = []
    @Published private(set) var people = AssistantPeopleDirectory()
    @Published private(set) var teamContext = AssistantTeamContextDocument()
    @Published private(set) var isObsidianBacked = false
    @Published private(set) var folderPath = ""
    @Published var storageError: String?

    @Published var realtimeProvider: RealtimeProviderKind {
        didSet {
            guard oldValue != realtimeProvider else { return }
            preferences.set(realtimeProvider.rawValue, forKey: Keys.realtimeProvider)
            notifyLocalCloudSyncableChange()
        }
    }
    @Published var realtimeModel: String {
        didSet {
            guard oldValue != realtimeModel else { return }
            preferences.set(realtimeModel, forKey: Keys.realtimeModel)
            notifyLocalCloudSyncableChange()
        }
    }
    @Published var realtimeVoice: String {
        didSet {
            guard oldValue != realtimeVoice else { return }
            preferences.set(realtimeVoice, forKey: Keys.realtimeVoice)
            notifyLocalCloudSyncableChange()
        }
    }
    @Published var realtimeEndpoint: String {
        didSet {
            guard oldValue != realtimeEndpoint else { return }
            preferences.set(realtimeEndpoint, forKey: Keys.realtimeEndpoint)
            notifyLocalCloudSyncableChange()
        }
    }
    @Published var realtimeFolderID: String {
        didSet {
            guard oldValue != realtimeFolderID else { return }
            preferences.set(realtimeFolderID, forKey: YandexRealtimePreferences.folderIDKey)
            if !suppressCredentialBroadcast {
                NotificationCenter.default.post(
                    name: YandexRealtimePreferences.credentialsChangedNotification,
                    object: self,
                    userInfo: ["isStandard": preferences === UserDefaults.standard]
                )
            }
            notifyLocalCloudSyncableChange()
        }
    }
    @Published var realtimeVoiceRole: String {
        didSet {
            guard oldValue != realtimeVoiceRole else { return }
            preferences.set(realtimeVoiceRole, forKey: YandexRealtimePreferences.voiceRoleKey)
            notifyLocalCloudSyncableChange()
        }
    }
    @Published var selectedSkillIDs: [String] {
        didSet {
            guard oldValue != selectedSkillIDs else { return }
            preferences.set(selectedSkillIDs, forKey: Keys.selectedSkillIDs)
            notifyLocalCloudSyncableChange()
        }
    }
    @Published var autonomousMeetingVoiceEnabled: Bool {
        didSet {
            guard oldValue != autonomousMeetingVoiceEnabled else { return }
            preferences.set(autonomousMeetingVoiceEnabled, forKey: Keys.autonomousMeetingVoice)
            notifyLocalCloudSyncableChange()
        }
    }
    @Published var lastBoardURL: String {
        didSet {
            guard oldValue != lastBoardURL else { return }
            preferences.set(lastBoardURL, forKey: Keys.lastBoardURL)
            notifyLocalCloudSyncableChange()
        }
    }
    @Published private(set) var keyedRealtimeProviders: Set<RealtimeProviderKind> = []

    var onLocalCloudSyncableChange: (() -> Void)?

    private enum Keys {
        static let vaultBookmark = "ios.assistant.obsidianVaultBookmark.v1"
        static let realtimeProvider = "ios.assistant.realtime.provider.v1"
        static let realtimeModel = "ios.assistant.realtime.model.v1"
        static let realtimeVoice = "ios.assistant.realtime.voice.v1"
        static let realtimeEndpoint = "ios.assistant.realtime.endpoint.v1"
        static let selectedSkillIDs = "ios.assistant.selectedSkillIDs.v1"
        static let autonomousMeetingVoice = "ios.assistant.autonomousMeetingVoice.v1"
        static let lastBoardURL = "ios.assistant.lastBoardURL.v1"
    }

    private weak var workspace: IOSWorkspaceCoordinator?
    private let preferences: UserDefaults
    private let keychain: WorkspaceAPIKeychain
    private let customRootURL: URL?
    private var folderWatcher: AssistantSkillFolderWatcher?
    private var watchedVaultURL: URL?
    private var hasLoadedOnce = false
    private var suppressCredentialBroadcast = false
    private var isApplyingRemoteCloudSync = false
    private var credentialObserver: NSObjectProtocol?
    private var initialLoadTask: Task<Void, Never>?
    private var mutatedRealtimeProviders: Set<RealtimeProviderKind> = []

    init(
        workspace: IOSWorkspaceCoordinator?,
        preferences: UserDefaults = .standard,
        keychain: WorkspaceAPIKeychain? = nil,
        customRootURL: URL? = nil,
        preloadSynchronously: Bool? = nil
    ) {
        self.workspace = workspace
        self.preferences = preferences
        self.keychain = keychain ?? workspace?.keychain ?? WorkspaceAPIKeychain()
        self.customRootURL = customRootURL

        self.realtimeProvider = preferences.string(forKey: Keys.realtimeProvider)
            .flatMap(RealtimeProviderKind.init(rawValue:)) ?? .disabled
        self.realtimeModel = preferences.string(forKey: Keys.realtimeModel) ?? ""
        self.realtimeVoice = preferences.string(forKey: Keys.realtimeVoice) ?? ""
        self.realtimeEndpoint = preferences.string(forKey: Keys.realtimeEndpoint) ?? ""
        self.realtimeFolderID = preferences.string(forKey: YandexRealtimePreferences.folderIDKey) ?? ""
        self.realtimeVoiceRole = preferences.string(forKey: YandexRealtimePreferences.voiceRoleKey) ?? ""
        self.selectedSkillIDs = preferences.stringArray(forKey: Keys.selectedSkillIDs) ?? ["scrum-master"]
        self.autonomousMeetingVoiceEnabled = preferences.object(forKey: Keys.autonomousMeetingVoice) as? Bool ?? false
        self.lastBoardURL = preferences.string(forKey: Keys.lastBoardURL) ?? ""

        let syncPreload = preloadSynchronously ?? (customRootURL != nil || preferences !== UserDefaults.standard)
        if syncPreload {
            refreshRealtimeKeyIndicators()
            refresh()
            startWatcher()
        } else {
            let keychain = self.keychain
            initialLoadTask = Task { @MainActor [weak self] in
                let loaded = await Task.detached(priority: .userInitiated) {
                    Self.loadRealtimeKeyIndicators(keychain: keychain)
                }.value
                guard !Task.isCancelled, let self else { return }
                var next = loaded
                for kind in self.mutatedRealtimeProviders {
                    if self.keyedRealtimeProviders.contains(kind) { next.insert(kind) }
                    else { next.remove(kind) }
                }
                if self.keyedRealtimeProviders != next {
                    self.keyedRealtimeProviders = next
                }
                await self.refreshAsync()
                guard !Task.isCancelled else { return }
                await self.startWatcherAsync()
            }
        }
        workspace?.skillsController = self
        credentialObserver = NotificationCenter.default.addObserver(
            forName: YandexRealtimePreferences.credentialsChangedNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let posterIsStandard = (note.userInfo?["isStandard"] as? Bool) ?? false
            let posterObject = note.object as AnyObject?
            Task { @MainActor [weak self] in
                guard let self, posterObject !== self else { return }
                guard self.preferences === UserDefaults.standard && posterIsStandard else { return }
                self.suppressCredentialBroadcast = true
                defer { self.suppressCredentialBroadcast = false }
                let updatedFolder = self.preferences.string(forKey: YandexRealtimePreferences.folderIDKey) ?? ""
                if self.realtimeFolderID != updatedFolder {
                    self.realtimeFolderID = updatedFolder
                }
                self.refreshRealtimeKeyIndicators()
            }
        }
    }

    deinit {
        initialLoadTask?.cancel()
        folderWatcher?.stop()
        watchedVaultURL?.stopAccessingSecurityScopedResource()
        if let credentialObserver {
            NotificationCenter.default.removeObserver(credentialObserver)
        }
    }

    // MARK: - Storage Resolution & Watcher

    private struct LoadedRepositorySnapshot: Sendable {
        let skills: [AssistantSkill]
        let presets: [AssistantRolePreset]
        let prompts: [AssistantPromptDocument]
        let people: AssistantPeopleDirectory
        let teamContext: AssistantTeamContextDocument
        let isObsidianBacked: Bool
        let folderPath: String
        let refreshedBookmark: Data?
    }

    nonisolated private static func loadRepositorySnapshot(
        customRootURL: URL?,
        bookmark: Data?
    ) -> LoadedRepositorySnapshot {
        var resolvedVaultURL: URL?
        var stopAccess = false
        var refreshedBookmark: Data?
        let repo: AssistantSkillRepository
        if let customRootURL {
            repo = AssistantSkillRepository(rootURL: customRootURL)
        } else if let bookmark {
            var stale = false
            if let vaultURL = try? URL(
                resolvingBookmarkData: bookmark,
                options: [],
                relativeTo: nil,
                bookmarkDataIsStale: &stale
            ) {
                stopAccess = vaultURL.startAccessingSecurityScopedResource()
                if stale, let refreshed = try? vaultURL.bookmarkData(
                    options: .minimalBookmark,
                    includingResourceValuesForKeys: nil,
                    relativeTo: nil
                ) {
                    refreshedBookmark = refreshed
                }
                resolvedVaultURL = vaultURL
                repo = AssistantSkillRepository(rootURL: vaultURL.appendingPathComponent("Rock Assistant", isDirectory: true))
            } else {
                repo = AssistantSkillRepository(rootURL: defaultLocalRootURL())
            }
        } else {
            repo = AssistantSkillRepository(rootURL: defaultLocalRootURL())
        }
        defer {
            if stopAccess {
                resolvedVaultURL?.stopAccessingSecurityScopedResource()
            }
        }
        try? repo.ensureDefaultsInstalled()
        return LoadedRepositorySnapshot(
            skills: repo.listSkills(),
            presets: repo.listPresets(),
            prompts: repo.listPrompts(),
            people: repo.loadPeople(),
            teamContext: repo.loadTeamContext(),
            isObsidianBacked: resolvedVaultURL != nil,
            folderPath: repo.rootURL.path,
            refreshedBookmark: refreshedBookmark
        )
    }

    nonisolated private static func resolveWatcherRoot(
        customRootURL: URL?,
        bookmark: Data?
    ) -> (watchRoot: URL, watchedVaultURL: URL?) {
        if customRootURL == nil, let bookmark {
            var stale = false
            if let vaultURL = try? URL(
                resolvingBookmarkData: bookmark,
                options: [],
                relativeTo: nil,
                bookmarkDataIsStale: &stale
            ), vaultURL.startAccessingSecurityScopedResource() {
                let candidate = vaultURL.appendingPathComponent("Rock Assistant", isDirectory: true)
                let repo = AssistantSkillRepository(rootURL: candidate)
                try? repo.ensureDefaultsInstalled()
                return (candidate, vaultURL)
            }
        }
        let watchRoot = customRootURL ?? defaultLocalRootURL()
        let repo = AssistantSkillRepository(rootURL: watchRoot)
        try? repo.ensureDefaultsInstalled()
        return (watchRoot, nil)
    }

    nonisolated static func defaultLocalRootURL() -> URL {
        let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("Rock Assistant", isDirectory: true)
    }

    private func resolveRepositoryContext() -> (repo: AssistantSkillRepository, vaultURL: URL?, stopAccess: Bool) {
        if let customRootURL {
            let repo = AssistantSkillRepository(rootURL: customRootURL)
            try? repo.ensureDefaultsInstalled()
            return (repo, nil, false)
        }
        if let bookmark = preferences.data(forKey: Keys.vaultBookmark) {
            var stale = false
            if let vaultURL = try? URL(
                resolvingBookmarkData: bookmark,
                options: [],
                relativeTo: nil,
                bookmarkDataIsStale: &stale
            ) {
                let accessed = vaultURL.startAccessingSecurityScopedResource()
                if stale, let refreshed = try? vaultURL.bookmarkData(
                    options: .minimalBookmark,
                    includingResourceValuesForKeys: nil,
                    relativeTo: nil
                ) {
                    preferences.set(refreshed, forKey: Keys.vaultBookmark)
                }
                let root = vaultURL.appendingPathComponent("Rock Assistant", isDirectory: true)
                let repo = AssistantSkillRepository(rootURL: root)
                try? repo.ensureDefaultsInstalled()
                return (repo, vaultURL, accessed)
            }
        }
        let repo = AssistantSkillRepository(rootURL: Self.defaultLocalRootURL())
        try? repo.ensureDefaultsInstalled()
        return (repo, nil, false)
    }

    func withRepository<T>(_ operation: (AssistantSkillRepository, URL?) throws -> T) rethrows -> T {
        let context = resolveRepositoryContext()
        defer {
            if context.stopAccess {
                context.vaultURL?.stopAccessingSecurityScopedResource()
            }
        }
        return try operation(context.repo, context.vaultURL)
    }

    func setObsidianFolder(url: URL) throws {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        let bookmark = try url.bookmarkData(
            options: .minimalBookmark,
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        preferences.set(bookmark, forKey: Keys.vaultBookmark)
        storageError = nil
        refresh()
        startWatcher()
        notifyLocalCloudSyncableChange()
    }

    func clearObsidianFolder() {
        preferences.removeObject(forKey: Keys.vaultBookmark)
        storageError = nil
        refresh()
        startWatcher()
        notifyLocalCloudSyncableChange()
    }

    func refresh() {
        withRepository { repo, vaultURL in
            self.skills = repo.listSkills()
            self.presets = repo.listPresets()
            self.prompts = repo.listPrompts()
            self.people = repo.loadPeople()
            self.teamContext = repo.loadTeamContext()
            self.isObsidianBacked = vaultURL != nil
            self.folderPath = repo.rootURL.path
            self.hasLoadedOnce = true
        }
    }

    func refreshAsync() async {
        let customRoot = customRootURL
        let bookmark = customRoot == nil ? preferences.data(forKey: Keys.vaultBookmark) : nil
        let snapshot = await Task.detached(priority: .utility) {
            Self.loadRepositorySnapshot(customRootURL: customRoot, bookmark: bookmark)
        }.value
        guard !Task.isCancelled else { return }
        if customRoot == nil,
           let refreshed = snapshot.refreshedBookmark,
           preferences.data(forKey: Keys.vaultBookmark) == bookmark {
            preferences.set(refreshed, forKey: Keys.vaultBookmark)
        }
        skills = snapshot.skills
        presets = snapshot.presets
        prompts = snapshot.prompts
        people = snapshot.people
        teamContext = snapshot.teamContext
        isObsidianBacked = snapshot.isObsidianBacked
        folderPath = snapshot.folderPath
        hasLoadedOnce = true
    }

    @discardableResult
    func savePreset(_ preset: AssistantRolePreset) throws -> AssistantRolePreset {
        let saved = try withRepository { repo, _ in
            try repo.savePreset(preset)
        }
        refresh()
        notifyLocalCloudSyncableChange()
        return saved
    }

    func deletePreset(skillID: String, id: String) throws {
        try withRepository { repo, _ in
            try repo.deletePreset(skillID: skillID, id: id)
        }
        refresh()
        notifyLocalCloudSyncableChange()
    }

    func startWatcher() {
        stopWatcher()
        var watchRoot = customRootURL ?? Self.defaultLocalRootURL()
        if customRootURL == nil, let bookmark = preferences.data(forKey: Keys.vaultBookmark) {
            var stale = false
            if let vaultURL = try? URL(
                resolvingBookmarkData: bookmark,
                options: [],
                relativeTo: nil,
                bookmarkDataIsStale: &stale
            ), vaultURL.startAccessingSecurityScopedResource() {
                watchedVaultURL = vaultURL
                let candidate = vaultURL.appendingPathComponent("Rock Assistant", isDirectory: true)
                let repo = AssistantSkillRepository(rootURL: candidate)
                try? repo.ensureDefaultsInstalled()
                watchRoot = candidate
            }
        } else {
            let repo = AssistantSkillRepository(rootURL: watchRoot)
            try? repo.ensureDefaultsInstalled()
        }

        let watcher = AssistantSkillFolderWatcher(rootURL: watchRoot) { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.refreshAsync()
                self.notifyLocalCloudSyncableChange()
            }
        }
        watcher.start()
        folderWatcher = watcher
    }

    func startWatcherAsync() async {
        let customRoot = customRootURL
        let bookmark = customRoot == nil ? preferences.data(forKey: Keys.vaultBookmark) : nil
        let resolved = await Task.detached(priority: .utility) {
            Self.resolveWatcherRoot(customRootURL: customRoot, bookmark: bookmark)
        }.value
        guard !Task.isCancelled,
              (customRoot != nil || preferences.data(forKey: Keys.vaultBookmark) == bookmark) else {
            resolved.watchedVaultURL?.stopAccessingSecurityScopedResource()
            return
        }
        stopWatcher()
        watchedVaultURL = resolved.watchedVaultURL
        let watcher = AssistantSkillFolderWatcher(rootURL: resolved.watchRoot) { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.refreshAsync()
                self.notifyLocalCloudSyncableChange()
            }
        }
        watcher.start()
        folderWatcher = watcher
    }

    func stopWatcher() {
        folderWatcher?.stop()
        folderWatcher = nil
        if let vaultURL = watchedVaultURL {
            vaultURL.stopAccessingSecurityScopedResource()
            watchedVaultURL = nil
        }
    }

    // MARK: - Skills, Core Prompts & People CRUD

    private func notifyLocalCloudSyncableChange() {
        guard !isApplyingRemoteCloudSync else { return }
        onLocalCloudSyncableChange?()
    }

    @discardableResult
    func saveSkill(_ skill: AssistantSkill) throws -> AssistantSkill {
        let saved = try withRepository { repo, _ in
            try repo.saveSkill(skill)
        }
        refresh()
        notifyLocalCloudSyncableChange()
        return saved
    }

    func deleteSkill(id: String) throws {
        try withRepository { repo, _ in
            try repo.deleteSkill(id: id)
        }
        selectedSkillIDs.removeAll { $0 == id }
        refresh()
        notifyLocalCloudSyncableChange()
    }

    func restoreDefaultSkill(id: String? = nil) throws {
        try withRepository { repo, _ in
            if let id {
                _ = try repo.restoreDefaultSkill(id: id)
            } else {
                try repo.restoreAllDefaultSkills()
            }
        }
        refresh()
        notifyLocalCloudSyncableChange()
    }

    @discardableResult
    func savePrompt(_ kind: AssistantPromptKind, content: String) throws -> AssistantPromptDocument {
        let saved = try withRepository { repo, _ in
            try repo.savePrompt(kind, content: content)
        }
        refresh()
        notifyLocalCloudSyncableChange()
        return saved
    }

    @discardableResult
    func restoreDefaultPrompt(_ kind: AssistantPromptKind) throws -> AssistantPromptDocument {
        let restored = try withRepository { repo, _ in
            try repo.restoreDefaultPrompt(kind)
        }
        refresh()
        notifyLocalCloudSyncableChange()
        return restored
    }

    func promptText(for kind: AssistantPromptKind) -> String {
        if let cached = prompts.first(where: { $0.kind == kind }) {
            return cached.content
        }
        return withRepository { repo, _ in
            repo.loadPrompt(kind).content
        }
    }

    @discardableResult
    func upsertPerson(_ entry: AssistantPersonEntry, allowPrivilegeChange: Bool = true) throws -> AssistantPeopleDirectory {
        let updated = try withRepository { repo, _ in
            try repo.upsertPerson(entry, allowPrivilegeChange: allowPrivilegeChange)
        }
        refresh()
        mirrorJiraMappingIfConfirmed(entry)
        notifyLocalCloudSyncableChange()
        return updated
    }

    func savePeople(_ directory: AssistantPeopleDirectory) throws {
        try withRepository { repo, _ in
            try repo.savePeople(directory)
        }
        refresh()
        for entry in directory.entries {
            mirrorJiraMappingIfConfirmed(entry)
        }
        notifyLocalCloudSyncableChange()
    }

    @discardableResult
    func removePerson(id: String) throws -> AssistantPeopleDirectory {
        let updated = try withRepository { repo, _ in
            try repo.removePerson(id: id)
        }
        refresh()
        notifyLocalCloudSyncableChange()
        return updated
    }

    func saveTeamContext(_ doc: AssistantTeamContextDocument) throws {
        var normalized = doc
        let rawURL = normalized.defaultJiraBoardURL.trimmingCharacters(in: .whitespacesAndNewlines)
        normalized.defaultJiraBoardURL = rawURL.isEmpty
            ? ""
            : (SyncedMeetingContextSettings.normalizedBoardURLString(from: rawURL) ?? rawURL)
        let normalizedKeys = SyncedMeetingContextSettings.normalizedJiraProjectKeys(from: normalized.defaultJiraProjectKey)
        normalized.defaultJiraProjectKey = normalizedKeys.first
            ?? normalized.defaultJiraProjectKey.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        try withRepository { repo, _ in
            try repo.saveTeamContext(normalized)
        }
        refresh()
        notifyLocalCloudSyncableChange()
    }

    private func mirrorJiraMappingIfConfirmed(_ entry: AssistantPersonEntry) {
        let handle = entry.jiraAccountID ?? entry.jiraUsername
        guard let handle, !handle.isEmpty, let workspace else { return }
        let appPerson = entry.toAppContactPerson()
        if let existing = workspace.taskSync.preferences.contactMappings.first(where: { $0.appContactKey == appPerson.key }),
           existing.isConfirmedByUser,
           existing.jiraIdentifier == handle {
            return
        }
        let jiraUser = JiraUserContact(
            identifier: handle,
            username: entry.jiraUsername ?? handle,
            accountId: entry.jiraAccountID,
            displayName: entry.displayName,
            emailAddress: entry.email,
            isServerOrDC: entry.jiraAccountID == nil
        )
        Task { @MainActor in
            await workspace.taskSync.setManualContactMapping(appContact: appPerson, jiraUser: jiraUser)
        }
    }

    func currentCloudSyncInputAsync() async -> AssistantCloudSync.LocalSnapshotInput {
        await waitForInitialLoad()
        if !hasLoadedOnce {
            await refreshAsync()
        }
        return makeCloudSyncInput()
    }

    func currentCloudSyncInput() -> AssistantCloudSync.LocalSnapshotInput {
        if !hasLoadedOnce {
            refresh()
        }
        return makeCloudSyncInput()
    }

    private func makeCloudSyncInput() -> AssistantCloudSync.LocalSnapshotInput {
        AssistantCloudSync.LocalSnapshotInput(
            people: people,
            teamContext: teamContext,
            skills: skills,
            presets: presets,
            prompts: prompts,
            preferences: LocalAssistantPortablePreferences(
                selectedSkillIDs: selectedSkillIDs,
                autonomousMeetingVoiceEnabled: autonomousMeetingVoiceEnabled,
                realtimeProvider: realtimeProvider.rawValue,
                realtimeModel: realtimeModel,
                realtimeVoice: realtimeVoice,
                realtimeEndpoint: realtimeEndpoint,
                realtimeFolderID: realtimeFolderID,
                realtimeVoiceRole: realtimeVoiceRole,
                lastBoardURL: lastBoardURL
            ),
            vaultDestinations: syncedVaultDestinations
        )
    }

    @discardableResult
    func applyRemoteCloudSync(
        settings: [String: SyncedMeetingContextSettings],
        previousBaseline: AssistantLocalSyncBaseline?
    ) -> AssistantLocalSyncBaseline? {
        guard let plan = AssistantCloudSync.planRemoteApplication(
            from: settings,
            currentInput: currentCloudSyncInput(),
            previousBaseline: previousBaseline
        ) else {
            return previousBaseline
        }
        if let updated = plan.updatedVaultDestinations, !updated.isEmpty, syncedVaultDestinations != updated {
            syncedVaultDestinations = updated
        }
        guard plan.hasAnyChange else {
            return plan.updatedBaseline
        }
        isApplyingRemoteCloudSync = true
        defer { isApplyingRemoteCloudSync = false }

        do {
            try withRepository { repo, _ in
                try AssistantCloudSync.applyRepositoryChanges(from: plan, to: repo)
            }
        } catch {
            storageError = error.localizedDescription
        }

        if let prefs = plan.updatedPreferences {
            if selectedSkillIDs != prefs.selectedSkillIDs { selectedSkillIDs = prefs.selectedSkillIDs }
            if autonomousMeetingVoiceEnabled != prefs.autonomousMeetingVoiceEnabled {
                autonomousMeetingVoiceEnabled = prefs.autonomousMeetingVoiceEnabled
            }
            let nextProvider = RealtimeProviderKind(rawValue: prefs.realtimeProvider) ?? .disabled
            if realtimeProvider != nextProvider { realtimeProvider = nextProvider }
            if realtimeModel != prefs.realtimeModel { realtimeModel = prefs.realtimeModel }
            if realtimeVoice != prefs.realtimeVoice { realtimeVoice = prefs.realtimeVoice }
            if realtimeEndpoint != prefs.realtimeEndpoint { realtimeEndpoint = prefs.realtimeEndpoint }
            if realtimeFolderID != prefs.realtimeFolderID { realtimeFolderID = prefs.realtimeFolderID }
            if realtimeVoiceRole != prefs.realtimeVoiceRole { realtimeVoiceRole = prefs.realtimeVoiceRole }
            if lastBoardURL != prefs.lastBoardURL { lastBoardURL = prefs.lastBoardURL }
        }

        refresh()
        if let updatedPeople = plan.updatedPeople {
            for entry in updatedPeople.entries {
                mirrorJiraMappingIfConfirmed(entry)
            }
        }
        return plan.updatedBaseline
    }

    func searchKnowledge(query: String, limit: Int = 8) -> [AssistantKnowledgeSearchHit] {
        withRepository { repo, vaultURL in
            repo.searchKnowledge(query: query, extraVaultRoot: vaultURL, limit: limit)
        }
    }

    func searchKnowledgeAsync(query: String, limit: Int = 8) async -> [AssistantKnowledgeSearchHit] {
        let context = resolveRepositoryContext()
        defer {
            if context.stopAccess {
                context.vaultURL?.stopAccessingSecurityScopedResource()
            }
        }
        let repo = context.repo
        let vaultURL = context.vaultURL
        return await Task.detached(priority: .userInitiated) {
            repo.searchKnowledge(query: query, extraVaultRoot: vaultURL, limit: limit)
        }.value
    }

    func renderPromptContext(
        explicitSkillIDs: [String] = [],
        meetingTitle: String = "",
        commandText: String = ""
    ) -> (instructions: String, selectedSkills: [AssistantSkill], people: AssistantPeopleDirectory, teamContext: AssistantTeamContextDocument, basePersona: String) {
        let preferred = explicitSkillIDs.isEmpty ? selectedSkillIDs : explicitSkillIDs
        if hasLoadedOnce {
            let basePersona = prompts.first(where: { $0.kind == .basePersona })?.content ?? ""
            return AssistantSkillRepository.renderPromptContext(
                skills: skills,
                people: people,
                teamContext: teamContext,
                basePersona: basePersona,
                explicitSkillIDs: preferred,
                meetingTitle: meetingTitle,
                commandText: commandText
            )
        }
        return withRepository { repo, _ in
            repo.renderPromptContext(
                explicitSkillIDs: preferred,
                meetingTitle: meetingTitle,
                commandText: commandText
            )
        }
    }

    // MARK: - Realtime API Keys

    func realtimeAPIKey(for kind: RealtimeProviderKind? = nil) -> String? {
        let target = kind ?? realtimeProvider
        guard target != .disabled else { return nil }
        if let specific = keychain.readRealtime(provider: target)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !specific.isEmpty {
            return specific
        }
        if target == .openAIRealtime,
           let openAIKey = keychain.read(kind: .openAI)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !openAIKey.isEmpty {
            return openAIKey
        }
        return nil
    }

    @discardableResult
    func setRealtimeAPIKey(_ value: String, for kind: RealtimeProviderKind? = nil) -> Bool {
        let target = kind ?? realtimeProvider
        guard target != .disabled else { return false }
        let clean = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let saved = clean.isEmpty
            ? keychain.deleteRealtime(provider: target)
            : keychain.writeRealtime(clean, provider: target)
        mutatedRealtimeProviders.insert(target)
        refreshRealtimeKeyIndicators()
        if saved && target == .yandexRealtime && !suppressCredentialBroadcast {
            NotificationCenter.default.post(
                name: YandexRealtimePreferences.credentialsChangedNotification,
                object: self,
                userInfo: ["isStandard": preferences === UserDefaults.standard]
            )
        }
        return saved
    }

    nonisolated private static func loadRealtimeKeyIndicators(
        keychain: WorkspaceAPIKeychain
    ) -> Set<RealtimeProviderKind> {
        var present: Set<RealtimeProviderKind> = []
        for kind in RealtimeProviderKind.allCases where kind != .disabled {
            if let existing = keychain.readRealtime(provider: kind),
               !existing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                present.insert(kind)
            }
        }
        return present
    }

    func waitForInitialLoad() async {
        await initialLoadTask?.value
    }

    func refreshRealtimeKeyIndicators() {
        let present = Self.loadRealtimeKeyIndicators(keychain: keychain)
        if keyedRealtimeProviders != present {
            keyedRealtimeProviders = present
        }
    }

    // MARK: - Workspace Actions with People.md Resolution

    func resolvedOwnerName(_ rawOwner: String?) -> String {
        let clean = (rawOwner ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return "" }
        if let person = people.resolvePerson(matching: clean) {
            return person.displayName
        }
        return clean
    }

    func createTaskWithPeopleResolution(
        sessionID: UUID?,
        title: String,
        owner: String?,
        dueDay: String? = nil,
        syncToJira: Bool = false
    ) async -> (resolvedTitle: String, resolvedOwner: String, jiraSynced: Bool)? {
        guard let result = await createTaskDetailedWithPeopleResolution(
            sessionID: sessionID,
            title: title,
            owner: owner,
            dueDay: dueDay,
            syncToJira: syncToJira
        ) else {
            return nil
        }
        return (result.resolvedTitle, result.resolvedOwner, result.jiraSynced)
    }

    func createTaskDetailedWithPeopleResolution(
        sessionID: UUID?,
        title: String,
        owner: String?,
        dueDay: String? = nil,
        syncToJira: Bool = false
    ) async -> (resolvedTitle: String, resolvedOwner: String, jiraSynced: Bool, alreadyExisted: Bool)? {
        guard let workspace else { return nil }
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty else { return nil }
        let ownerName = resolvedOwnerName(owner)
        let targetSessionID = sessionID
            ?? workspace.historySessions.first?.id
            ?? TaskExtendedMetadata.externalImportsSessionID
        guard let result = await workspace.addTask(
            sessionID: targetSessionID,
            text: cleanTitle,
            owner: ownerName,
            dueDay: dueDay,
            reminderAt: nil
        ) else {
            return nil
        }
        var syncedJira = false
        if syncToJira && workspace.taskSync.preferences.jira.enabled {
            await workspace.taskSync.runSync(explicitTaskIDs: [result.item.id], automaticTrigger: true)
            syncedJira = true
        }
        return (result.item.text, result.item.owner, syncedJira, !result.created)
    }

    func updateTaskWithPeopleResolution(
        taskID: String? = nil,
        query: String? = nil,
        done: Bool? = nil,
        newTitle: String? = nil,
        owner: String? = nil,
        dueDay: String? = nil,
        syncToJira: Bool = false
    ) async -> (id: UUID, title: String, done: Bool, owner: String)? {
        guard let workspace else { return nil }
        var matched: IOSMeetingTaskItem?
        if let rawID = taskID?.trimmingCharacters(in: .whitespacesAndNewlines),
           let uuid = UUID(uuidString: rawID) {
            matched = workspace.tasks.first(where: { $0.id == uuid })
        }
        if matched == nil,
           let q = query?.trimmingCharacters(in: .whitespacesAndNewlines),
           !q.isEmpty {
            let needle = q.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            let openFirst = workspace.tasks.filter { !$0.done } + workspace.tasks.filter(\.done)
            matched = openFirst.first(where: {
                $0.text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).contains(needle)
            })
        }
        guard var task = matched else { return nil }

        let now = Date()
        if let newTitle, !newTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            task.text = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let owner, !owner.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            task.owner = resolvedOwnerName(owner)
        }
        if let dueDay {
            let cleanDue = dueDay.trimmingCharacters(in: .whitespacesAndNewlines)
            task.dueDay = cleanDue.isEmpty ? nil : cleanDue
        }
        if let done {
            task.done = done
            task.completedAt = done ? now : nil
            if done { task.reminderAt = nil }
            task.extended.applyDoneFlag(done)
        }
        task.updatedAt = now

        guard await workspace.updateTask(task) else { return nil }
        if syncToJira && workspace.taskSync.preferences.jira.enabled {
            await workspace.taskSync.runSync(explicitTaskIDs: [task.id], automaticTrigger: true)
        }
        return (task.id, task.text, task.done, task.owner)
    }

    func updateMeetingArtifacts(
        sessionID: UUID?,
        summaryAppend: String? = nil,
        replaceSummary: String? = nil,
        decisions: [String] = [],
        openQuestions: [String] = [],
        actionItems: [(text: String, owner: String, dueDay: String?)] = []
    ) async -> Bool {
        await updateMeetingArtifactsDetailed(
            sessionID: sessionID,
            summaryAppend: summaryAppend,
            replaceSummary: replaceSummary,
            decisions: decisions,
            openQuestions: openQuestions,
            actionItems: actionItems
        ).updated
    }

    func updateMeetingArtifactsDetailed(
        sessionID: UUID?,
        summaryAppend: String? = nil,
        replaceSummary: String? = nil,
        decisions: [String] = [],
        openQuestions: [String] = [],
        actionItems: [(text: String, owner: String, dueDay: String?)] = []
    ) async -> (updated: Bool, createdTaskCount: Int, deduplicatedTaskCount: Int) {
        guard let workspace else { return (false, 0, 0) }
        let sid = sessionID ?? workspace.historySessions.first?.id
        guard let sid else { return (false, 0, 0) }

        let existing = workspace.outcomesBySession[sid]
        var summary = existing?.summary ?? ""
        if let replaceSummary, !replaceSummary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            summary = replaceSummary.trimmingCharacters(in: .whitespacesAndNewlines)
        } else if let summaryAppend, !summaryAppend.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let chunk = summaryAppend.trimmingCharacters(in: .whitespacesAndNewlines)
            if summary.isEmpty {
                summary = chunk
            } else if !summary.localizedCaseInsensitiveContains(chunk) {
                summary = summary + "\n" + chunk
            }
        }

        var mergedDecisions = existing?.decisions ?? []
        for item in decisions {
            let clean = item.trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty, !mergedDecisions.contains(clean) {
                mergedDecisions.append(clean)
            }
        }
        var mergedQuestions = existing?.openQuestions ?? []
        for q in openQuestions {
            let clean = q.trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty, !mergedQuestions.contains(clean) {
                mergedQuestions.append(clean)
            }
        }

        await workspace.saveEditedOutcome(
            sessionID: sid,
            summary: summary,
            decisions: mergedDecisions,
            openQuestions: mergedQuestions
        )
        var createdCount = 0
        var dedupCount = 0
        for item in actionItems {
            let clean = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty else { continue }
            if let result = await workspace.addTask(
                sessionID: sid,
                text: clean,
                owner: resolvedOwnerName(item.owner),
                dueDay: item.dueDay,
                reminderAt: nil
            ) {
                if result.created {
                    createdCount += 1
                } else {
                    dedupCount += 1
                }
            }
        }
        return (true, createdCount, dedupCount)
    }

    func scheduleCalendarMeeting(
        title: String,
        startAt: Date,
        endAt: Date,
        meetingURL: String? = nil,
        agendaNotes: String = ""
    ) async throws -> TaskLinkedDiscussionMeeting? {
        guard let workspace else { return nil }
        let cleanCal = teamContext.defaultCalendarIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        let draft = TaskCalendarEventDraft(
            calendarIdentifier: cleanCal.isEmpty ? nil : cleanCal,
            title: title,
            startAt: startAt,
            endAt: endAt,
            meetingURL: meetingURL,
            agendaNotes: agendaNotes
        )
        return try await workspace.taskSync.createTaskDiscussionCalendarEvent(draft, forTaskID: UUID())
    }

    func resolvedJiraJQL(
        rawJQL: String?,
        query: String?,
        assigneeIdentifier: String? = nil,
        projectKeys: [String] = []
    ) -> String {
        let explicit = (rawJQL ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !explicit.isEmpty {
            if let assigneeIdentifier, !assigneeIdentifier.isEmpty {
                return WorkspaceTaskSyncController.injectAssignee(assigneeIdentifier, intoJQL: explicit)
            }
            return explicit
        }
        let normalizedExplicit = SyncedMeetingContextSettings.normalizedJiraProjectKeys(from: projectKeys)
        let teamProject = teamContext.defaultJiraProjectKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let jiraProject = workspace?.taskSync.preferences.jira.cleanProjectKey ?? ""
        let fallbackProject = teamProject.isEmpty ? jiraProject : teamProject
        let effectiveProjects = !normalizedExplicit.isEmpty
            ? normalizedExplicit
            : SyncedMeetingContextSettings.normalizedJiraProjectKeys(from: [fallbackProject])
        let cleanQuery = (query ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\"", with: "")
        var clauses: [String] = []
        if effectiveProjects.count == 1, let single = effectiveProjects.first {
            clauses.append("project = \(single)")
        } else if effectiveProjects.count > 1 {
            let list = effectiveProjects
                .map { "\"\(WorkspaceTaskSyncController.escapedJQLString($0))\"" }
                .joined(separator: ", ")
            clauses.append("project in (\(list))")
        }
        if let assigneeIdentifier, !assigneeIdentifier.isEmpty {
            clauses.append("assignee = \"\(WorkspaceTaskSyncController.escapedJQLString(assigneeIdentifier))\"")
        }
        if !cleanQuery.isEmpty { clauses.append("text ~ \"\(cleanQuery)\"") }
        return clauses.isEmpty ? "ORDER BY updated DESC" : (clauses.joined(separator: " AND ") + " ORDER BY updated DESC")
    }

    func searchJiraUsers(query: String, maxResults: Int = 15) async throws -> [JiraUserContact] {
        guard let workspace else { return [] }
        let teamProject = teamContext.defaultJiraProjectKey.trimmingCharacters(in: .whitespacesAndNewlines)
        return try await workspace.taskSync.searchJiraUsers(
            query: query,
            projectKey: teamProject.isEmpty ? nil : teamProject,
            maxResults: max(1, min(maxResults, 50))
        )
    }

    func resolveJiraAssignee(_ assignee: String) async -> WorkspaceTaskSyncController.JiraAssigneeResolution? {
        guard let workspace else { return nil }
        return await workspace.taskSync.resolveJiraAssignee(
            assignee,
            people: people,
            defaultProjectKey: teamContext.defaultJiraProjectKey
        )
    }

    func searchJiraIssues(jql: String, maxResults: Int = 15) async throws -> [JiraRemoteIssue] {
        guard let workspace else { return [] }
        return try await workspace.taskSync.searchJiraIssues(jql: jql, maxResults: max(1, min(maxResults, 50)))
    }

    func searchJiraIssues(
        jql: String?,
        query: String?,
        assigneeIdentifier: String? = nil,
        projectKeys: [String] = [],
        maxResults: Int = 15
    ) async throws -> [JiraRemoteIssue] {
        let resolved = resolvedJiraJQL(
            rawJQL: jql,
            query: query,
            assigneeIdentifier: assigneeIdentifier,
            projectKeys: projectKeys
        )
        return try await searchJiraIssues(jql: resolved, maxResults: maxResults)
    }

    func commentOnJiraIssue(key: String, comment: String) async throws {
        guard let workspace else { return }
        try await workspace.taskSync.commentOnJiraIssue(key: key, comment: comment)
    }

    var isJiraConnected: Bool {
        guard let workspace else { return false }
        return (try? workspace.taskSync.activeJiraConnector()) != nil
    }

    func fetchJiraBoardUsersAndIssues(maxResults: Int = 50) async throws -> (users: [JiraUserContact], issues: [JiraRemoteIssue]) {
        guard let workspace else { return ([], []) }
        return try await workspace.taskSync.fetchBoardUsersAndIssues(maxResults: maxResults)
    }

    func copyJiraUserFromIssue(
        issueKey: String?,
        searchQuery: String?,
        role: String = "assignee"
    ) async throws -> (user: JiraUserContact, issueKey: String) {
        guard let workspace else {
            throw JiraConnectorError.badRequest(L("Workspace is unavailable."))
        }
        return try await workspace.taskSync.copyJiraUserFromIssue(
            issueKey: issueKey,
            searchQuery: searchQuery,
            role: role
        )
    }

    func transitionJiraIssue(key: String, status: String, comment: String? = nil) async throws -> JiraRemoteIssue {
        guard let workspace else {
            throw JiraConnectorError.badRequest(L("Workspace is unavailable."))
        }
        return try await workspace.taskSync.transitionJiraIssue(key: key, targetStatus: status, comment: comment)
    }

    func assignJiraIssue(key: String, assignee: JiraUserContact?) async throws -> JiraRemoteIssue {
        guard let workspace else {
            throw JiraConnectorError.badRequest(L("Workspace is unavailable."))
        }
        return try await workspace.taskSync.assignJiraIssue(key: key, assignee: assignee)
    }

    func createJiraIssueDirect(
        summary: String,
        description: String = "",
        projectKey: String? = nil,
        issueKind: TaskIssueKind = .task,
        assignee: JiraUserContact? = nil,
        priority: TaskPriorityLevel? = nil,
        parentEpicKey: String? = nil
    ) async throws -> JiraRemoteIssue {
        guard let workspace else {
            throw JiraConnectorError.badRequest(L("Workspace is unavailable."))
        }
        return try await workspace.taskSync.createJiraIssueDirect(
            summary: summary,
            description: description,
            projectKey: projectKey,
            issueKind: issueKind,
            assignee: assignee,
            priority: priority,
            parentEpicKey: parentEpicKey
        )
    }
}
