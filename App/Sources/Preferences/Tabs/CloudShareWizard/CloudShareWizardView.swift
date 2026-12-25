// App/Sources/Preferences/Tabs/CloudShareWizard/CloudShareWizardView.swift
import AppKit
import Observation
import SwiftUI
import SharedKit
import ShareKit

// MARK: - Wizard layout constants

enum CloudShareWizardLayout {
    static let sheetWidth: CGFloat = 600
    static let minSheetHeight: CGFloat = 440
    static let idealSheetHeight: CGFloat = 520
    static let maxSheetHeight: CGFloat = 520
    static let errorDetailMaxHeight: CGFloat = 88
    static let retestButtonHeight: CGFloat = 32
    static let retestButtonCornerRadius: CGFloat = 7
    static let retestButtonVerticalPadding: CGFloat = 8
    static let retestButtonHorizontalPadding: CGFloat = 14
    static let retestButtonIconSpacing: CGFloat = 6
}

// MARK: - Wizard root

struct CloudShareWizardView: View {
    @Bindable var viewModel: PreferencesViewModel
    let onComplete: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var model: CloudShareWizardModel
    @State private var showingDiscardConfirmation = false

    init(viewModel: PreferencesViewModel, onComplete: @escaping () -> Void) {
        self.viewModel = viewModel
        self.onComplete = onComplete
        self._model = State(initialValue: CloudShareWizardModel(prefilling: viewModel))
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()

            ZStack {
                stepContent
                    .id(model.step)
                    .transition(reduceMotion ? .identity : .opacity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider()
            footer
        }
        .frame(
            minWidth: CloudShareWizardLayout.sheetWidth,
            idealWidth: CloudShareWizardLayout.sheetWidth,
            maxWidth: CloudShareWizardLayout.sheetWidth,
            minHeight: CloudShareWizardLayout.minSheetHeight,
            idealHeight: CloudShareWizardLayout.idealSheetHeight,
            maxHeight: CloudShareWizardLayout.maxSheetHeight
        )
        .background(Color(nsColor: .windowBackgroundColor))
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: model.step)
        .interactiveDismissDisabled(model.isSaving || model.shouldConfirmDiscardOnClose)
        .onDisappear {
            model.cancelPendingOperations()
        }
        .alert(
            String(localized: "Discard Unsaved Changes?"),
            isPresented: $showingDiscardConfirmation
        ) {
            Button(String(localized: "Keep Editing"), role: .cancel) {}
            Button(String(localized: "Discard"), role: .destructive) {
                guard !model.isSaving else { return }
                model.cancelPendingOperations()
                onComplete()
            }
            .disabled(model.isSaving)
        } message: {
            Text(String(localized: "Your entered Cloud Share settings haven't been saved yet."))
        }
    }

    private func requestClose() {
        guard !model.isSaving else { return }
        if model.shouldConfirmDiscardOnClose {
            showingDiscardConfirmation = true
        } else {
            model.cancelPendingOperations()
            onComplete()
        }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 10) {
            Text(String(localized: "Cloud Share Setup"))
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.primary)
            Spacer()
            FloatingCloseButton(action: requestClose)
                .disabled(model.isSaving)
                .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
    }

    // MARK: Body content

    @ViewBuilder
    private var stepContent: some View {
        ScrollView(.vertical, showsIndicators: true) {
            VStack(alignment: .leading, spacing: 0) {
                switch model.step {
                case .provider:
                    ProviderStep(model: model)
                case .credentials:
                    CredentialsAndTestStep(model: model)
                case .done:
                    DoneStep(model: model, onComplete: onComplete)
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: Footer

    private var footer: some View {
        HStack(spacing: 12) {
            ProgressDots(current: model.step.rawValue, total: CloudShareWizardModel.WizardStep.allCases.count)
            Text("\(model.step.rawValue + 1) of \(CloudShareWizardModel.WizardStep.allCases.count)")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
                .monospacedDigit()
            Spacer()

            if model.step == .credentials {
                Button(String(localized: "Back")) {
                    model.goBack()
                }
                .controlSize(.regular)
                .disabled(model.isSaving)
                // No .cancelAction here — the close (X) button owns Escape.
            }

            primaryActionButton
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    @ViewBuilder
    private var primaryActionButton: some View {
        switch model.step {
        case .provider:
            Button(String(localized: "Next")) {
                model.goNext()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.regular)
            .disabled(model.isSaving)
            .keyboardShortcut(.defaultAction)

        case .credentials:
            Button {
                model.startSave(to: viewModel)
            } label: {
                if model.isSaving {
                    HStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.small)
                        Text(String(localized: "Save & Finish"))
                    }
                } else {
                    Label(String(localized: "Save & Finish"), systemImage: "checkmark")
                }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.regular)
            .disabled(!model.canSave)
            .keyboardShortcut(model.credentialsReturnAction == .saveAndFinish ? .defaultAction : nil)

        case .done:
            Button {
                onComplete()
            } label: {
                Label(String(localized: "Done"), systemImage: "checkmark")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.regular)
            .keyboardShortcut(.defaultAction)
        }
    }
}

// MARK: - Credential persistence seam

struct CloudShareCredentialStore: Sendable {
    var hasCredentials: @Sendable (ShareProvider) -> Bool
    var load: @Sendable (ShareProvider) -> (accessKey: String, secretKey: String)?
    var save: @Sendable (ShareProvider, String, String) throws -> Void

    /// Builds a credential store backed by per-account `get`/`set`/`delete` closures
    /// that performs atomic credential-pair writes via `KeychainHelper.writePairAtomically`.
    /// Never uses `try?` before rollback, so real Keychain errors abort before mutation
    /// and pre-existing `accessKey` values are restored (never erroneously deleted) on
    /// `secretKey` write failure.
    static func atomicPairStore(
        get: @escaping @Sendable (ShareProvider, String) throws -> String?,
        set: @escaping @Sendable (ShareProvider, String, String) throws -> Void,
        delete: @escaping @Sendable (ShareProvider, String) throws -> Void
    ) -> CloudShareCredentialStore {
        CloudShareCredentialStore(
            hasCredentials: { provider in
                do {
                    let access = try get(provider, "accessKey")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let secret = try get(provider, "secretKey")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    return !access.isEmpty && !secret.isEmpty
                } catch {
                    return false
                }
            },
            load: { provider in
                do {
                    guard
                        let access = try get(provider, "accessKey"),
                        let secret = try get(provider, "secretKey")
                    else {
                        return nil
                    }
                    let trimmedAccess = access.trimmingCharacters(in: .whitespacesAndNewlines)
                    let trimmedSecret = secret.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmedAccess.isEmpty, !trimmedSecret.isEmpty else { return nil }
                    return (trimmedAccess, trimmedSecret)
                } catch {
                    return nil
                }
            },
            save: { provider, accessKey, secretKey in
                try KeychainHelper.writePairAtomically(
                    primaryValue: accessKey,
                    primaryAccount: "accessKey",
                    secondaryValue: secretKey,
                    secondaryAccount: "secretKey",
                    get: { try get(provider, $0) },
                    set: { try set(provider, $0, $1) },
                    delete: { try delete(provider, $0) }
                )
            }
        )
    }

    static let keychain = CloudShareCredentialStore.atomicPairStore(
        get: { provider, account in
            try KeychainHelper(service: "com.awesomemacapps.capso.share.\(provider.rawValue)")
                .get(account: account)
        },
        set: { provider, value, account in
            try KeychainHelper(service: "com.awesomemacapps.capso.share.\(provider.rawValue)")
                .set(value, account: account)
        },
        delete: { provider, account in
            try KeychainHelper(service: "com.awesomemacapps.capso.share.\(provider.rawValue)")
                .delete(account: account)
        }
    )
}

/// Serializes all Keychain I/O off the `@MainActor` onto a dedicated background queue
/// so blocking `SecItem*` IPC never stalls UI rendering or Swift's cooperative pool.
private final class CloudShareKeychainQueue: Sendable {
    private let queue = DispatchQueue(
        label: "com.awesomemacapps.capso.cloud-share.keychain",
        qos: .userInitiated
    )
    private let store: CloudShareCredentialStore

    init(store: CloudShareCredentialStore) {
        self.store = store
    }

    func hasCredentials(for provider: ShareProvider) async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async { [store] in
                continuation.resume(returning: store.hasCredentials(provider))
            }
        }
    }

    func load(for provider: ShareProvider) async -> (accessKey: String, secretKey: String)? {
        await withCheckedContinuation { continuation in
            queue.async { [store] in
                continuation.resume(returning: store.load(provider))
            }
        }
    }

    func save(provider: ShareProvider, accessKey: String, secretKey: String) async throws {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [store] in
                do {
                    try store.save(provider, accessKey, secretKey)
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}

struct CloudProviderDraft: Equatable, Sendable {
    var accountID: String = ""
    var region: String = ""
    var endpoint: String = ""
    var pathPrefix: String = ""
    var bucket: String = ""
    var accessKey: String = ""
    var secretKey: String = ""
    var urlPrefix: String = ""
}

// MARK: - View model

@MainActor
@Observable
final class CloudShareWizardModel {
    typealias ConnectionTester = @MainActor (
        ShareProvider,
        String,
        String,
        [String: String],
        String,
        String,
        NetworkPolicy
    ) async -> Result<TimeInterval, ShareError>

    static let defaultConnectionTester: ConnectionTester = {
        provider, urlPrefix, bucket, fields, accessKey, secretKey, networkPolicy in
        await CloudShareTester.runTest(
            provider: provider,
            urlPrefix: urlPrefix,
            bucket: bucket,
            fields: fields,
            accessKey: accessKey,
            secretKey: secretKey,
            networkPolicy: networkPolicy
        )
    }

    let networkPolicy: NetworkPolicy
    @ObservationIgnored private let keychainQueue: CloudShareKeychainQueue
    @ObservationIgnored private let connectionTester: ConnectionTester
    @ObservationIgnored private var initialSnapshot: FormSnapshot
    @ObservationIgnored private var drafts: [ShareProvider: CloudProviderDraft] = [:]
    @ObservationIgnored private var isRestoringDraft = false
    @ObservationIgnored private(set) var testTask: Task<Void, Never>?
    @ObservationIgnored private var testGeneration: UInt64 = 0
    @ObservationIgnored private(set) var credentialRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var credentialRefreshGeneration: UInt64 = 0
    @ObservationIgnored private(set) var saveTask: Task<Void, Never>?

    var step: WizardStep = .provider

    // Form state
    var provider: ShareProvider = .r2 {
        didSet {
            guard !isRestoringDraft, oldValue != provider else { return }
            if isSaving {
                isRestoringDraft = true
                provider = oldValue
                isRestoringDraft = false
                return
            }
            drafts[oldValue] = currentDraft
            applyDraft(drafts[provider] ?? CloudProviderDraft())
            blurredAccountID = false
            blurredBucket = false
            blurredAccessKey = false
            saveError = nil
            cancelConnectionTest()
            if testState != .idle {
                testState = .idle
            }
            refreshStoredCredentials(for: provider)
        }
    }
    var accountID: String = ""
    var region: String = ""
    var endpoint: String = ""
    var pathPrefix: String = ""
    var bucket: String = ""
    var accessKey: String = ""
    var secretKey: String = ""
    var urlPrefix: String = ""
    /// True when reconfiguring a provider whose credentials already exist in Keychain.
    /// Plaintext secrets are never loaded into `accessKey` / `secretKey`; leaving both
    /// fields blank reuses the stored Keychain pair during testing and saving.
    var hasStoredCredentials: Bool = false

    // Field-blur tracking for inline validation
    var blurredAccountID: Bool = false
    var blurredBucket: Bool = false
    var blurredAccessKey: Bool = false

    // Reveal toggle for the secret-access-key field
    var showSecret: Bool = false

    // Test-connection state machine (kept separate from Keychain save errors)
    var testState: TestState = .idle

    // Persistence state
    private(set) var isSaving: Bool = false
    var saveError: String?

    private struct FormSnapshot: Equatable {
        let provider: ShareProvider
        let draft: CloudProviderDraft
    }

    enum CredentialsReturnAction: Equatable {
        case testConnection
        case saveAndFinish
        case none
    }

    enum WizardStep: Int, CaseIterable {
        case provider = 0
        case credentials = 1
        case done = 2
    }

    enum TestState: Equatable {
        case idle
        case validating(phase: String)
        case success(roundTripSeconds: TimeInterval)
        case failure(ShareError)
    }

    init(
        networkPolicy: NetworkPolicy = .process,
        credentialStore: CloudShareCredentialStore = .keychain,
        connectionTester: @escaping ConnectionTester = CloudShareWizardModel.defaultConnectionTester
    ) {
        self.networkPolicy = networkPolicy
        self.keychainQueue = CloudShareKeychainQueue(store: credentialStore)
        self.connectionTester = connectionTester
        self.initialSnapshot = FormSnapshot(
            provider: .r2,
            draft: CloudProviderDraft()
        )
    }

    init(
        prefilling viewModel: PreferencesViewModel,
        credentialStore: CloudShareCredentialStore = .keychain,
        connectionTester: @escaping ConnectionTester = CloudShareWizardModel.defaultConnectionTester
    ) {
        self.networkPolicy = viewModel.networkPolicy
        self.keychainQueue = CloudShareKeychainQueue(store: credentialStore)
        self.connectionTester = connectionTester
        self.initialSnapshot = FormSnapshot(
            provider: .r2,
            draft: CloudProviderDraft()
        )
        prefill(from: viewModel)
    }

    private var currentDraft: CloudProviderDraft {
        CloudProviderDraft(
            accountID: accountID,
            region: region,
            endpoint: endpoint,
            pathPrefix: pathPrefix,
            bucket: bucket,
            accessKey: accessKey,
            secretKey: secretKey,
            urlPrefix: urlPrefix
        )
    }

    private func applyDraft(_ draft: CloudProviderDraft) {
        accountID = draft.accountID
        region = draft.region
        endpoint = draft.endpoint
        pathPrefix = draft.pathPrefix
        bucket = draft.bucket
        accessKey = draft.accessKey
        secretKey = draft.secretKey
        urlPrefix = draft.urlPrefix
    }

    /// Prefill existing non-secret values when re-opening `Configure…`.
    func prefill(from viewModel: PreferencesViewModel) {
        drafts = [:]
        let prefilledDraft = CloudProviderDraft(
            accountID: viewModel.cloudShareAccountID ?? "",
            region: viewModel.cloudShareRegion ?? "",
            endpoint: viewModel.cloudShareEndpoint ?? "",
            pathPrefix: viewModel.cloudSharePathPrefix ?? "",
            bucket: viewModel.cloudShareBucket ?? "",
            accessKey: "",
            secretKey: "",
            urlPrefix: viewModel.cloudShareURLPrefix ?? ""
        )

        if let raw = viewModel.cloudShareProvider, let existing = ShareProvider(rawValue: raw) {
            isRestoringDraft = true
            self.provider = existing
            applyDraft(prefilledDraft)
            isRestoringDraft = false
            drafts[existing] = prefilledDraft
            refreshStoredCredentials(for: existing)
        } else {
            applyDraft(prefilledDraft)
            drafts[provider] = prefilledDraft
            cancelCredentialRefresh()
            self.hasStoredCredentials = false
        }
        self.initialSnapshot = currentFormSnapshot
    }

    @discardableResult
    func refreshStoredCredentials(for targetProvider: ShareProvider? = nil) -> Task<Void, Never> {
        let expectedProvider = targetProvider ?? provider
        credentialRefreshGeneration &+= 1
        let generation = credentialRefreshGeneration
        credentialRefreshTask?.cancel()
        hasStoredCredentials = false

        let queue = keychainQueue
        let task = Task { @MainActor [weak self] in
            let stored = await queue.hasCredentials(for: expectedProvider)
            guard let self,
                  !Task.isCancelled,
                  self.credentialRefreshGeneration == generation,
                  self.provider == expectedProvider else {
                return
            }
            self.hasStoredCredentials = stored
        }
        credentialRefreshTask = task
        return task
    }

    func waitForStoredCredentialsRefresh() async {
        await credentialRefreshTask?.value
    }

    func cancelCredentialRefresh() {
        credentialRefreshGeneration &+= 1
        credentialRefreshTask?.cancel()
        credentialRefreshTask = nil
    }

    func cancelPendingOperations() {
        cancelConnectionTest()
        cancelCredentialRefresh()
    }

    private var currentFormSnapshot: FormSnapshot {
        FormSnapshot(
            provider: provider,
            draft: currentDraft
        )
    }

    var hasUnsavedEdits: Bool {
        currentFormSnapshot != initialSnapshot
    }

    var shouldConfirmDiscardOnClose: Bool {
        step == .credentials && hasUnsavedEdits
    }

    // MARK: Navigation & validation

    var trimmedAccessKey: String {
        accessKey.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var trimmedSecretKey: String {
        secretKey.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var isUsingStoredCredentials: Bool {
        hasStoredCredentials && trimmedAccessKey.isEmpty && trimmedSecretKey.isEmpty
    }

    var canAdvance: Bool {
        switch step {
        case .provider:
            return true
        case .credentials:
            return canSave
        case .done:
            return true
        }
    }

    var canSave: Bool {
        guard !isSaving, step != .done, credentialsValid, !urlPrefix.isEmpty, prefixError == nil else {
            return false
        }
        if case .success = testState { return true }
        return false
    }

    /// Determines which Step 2 control owns `Return` (`.defaultAction`):
    /// `Test Connection` / `Re-test` before a test succeeds, `Save & Finish` once verified,
    /// and `.none` while inputs are incomplete, testing is in flight, or saving is active.
    var credentialsReturnAction: CredentialsReturnAction {
        if canSave {
            return .saveAndFinish
        }
        if canTest {
            return .testConnection
        }
        return .none
    }

    var credentialsValid: Bool {
        let keysReady = isUsingStoredCredentials || (!trimmedAccessKey.isEmpty && !trimmedSecretKey.isEmpty)
        return providerSpecificFieldsValid
            && accountIDError == nil
            && bucketError == nil
            && accessKeyError == nil
            && !bucket.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && keysReady
    }

    var providerSpecificFieldsValid: Bool {
        switch provider {
        case .r2:
            return !accountID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .s3, .tencentCOS, .aliyunOSS:
            return !region.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    var providerDisplayName: String {
        provider.displayName
    }

    var regionLabel: String {
        switch provider {
        case .r2:
            return String(localized: "Account ID")
        case .s3, .tencentCOS:
            return String(localized: "Region")
        case .aliyunOSS:
            return String(localized: "Endpoint / Region")
        }
    }

    var regionPlaceholder: String {
        switch provider {
        case .r2:
            return String(localized: "32-character hex")
        case .s3:
            return "us-east-1"
        case .tencentCOS:
            return "ap-guangzhou"
        case .aliyunOSS:
            return "oss-cn-hangzhou"
        }
    }

    var accessKeyLabel: String {
        switch provider {
        case .tencentCOS:
            return "SecretId"
        case .aliyunOSS:
            return String(localized: "AccessKey ID")
        case .r2, .s3:
            return String(localized: "Access Key ID")
        }
    }

    var accessKeyPlaceholder: String {
        if hasStoredCredentials {
            return String(localized: "Stored in Keychain")
        }
        switch provider {
        case .r2:
            return String(localized: "32+ characters")
        case .s3:
            return "AKIA..."
        case .tencentCOS:
            return "AKID..."
        case .aliyunOSS:
            return "LTAI..."
        }
    }

    var secretKeyLabel: String {
        switch provider {
        case .aliyunOSS:
            return String(localized: "AccessKey Secret")
        case .r2, .s3, .tencentCOS:
            return String(localized: "Secret Access Key")
        }
    }

    var secretKeyPlaceholder: String {
        if hasStoredCredentials {
            return String(localized: "Stored in Keychain")
        }
        return secretKeyLabel
    }

    var endpointPlaceholder: String {
        switch provider {
        case .s3:
            return String(localized: "Optional for S3-compatible services")
        case .r2, .tencentCOS, .aliyunOSS:
            return ""
        }
    }

    var shouldShowEndpoint: Bool {
        provider == .s3
    }

    var providerDashboardURL: URL {
        switch provider {
        case .r2:
            return URL(string: "https://dash.cloudflare.com/?to=/:account/r2/overview")!
        case .s3:
            return URL(string: "https://s3.console.aws.amazon.com/s3/home")!
        case .tencentCOS:
            return URL(string: "https://console.cloud.tencent.com/cos")!
        case .aliyunOSS:
            return URL(string: "https://oss.console.aliyun.com/")!
        }
    }

    var configFields: [String: String] {
        var fields: [String: String] = [:]
        if provider == .r2 {
            let trimmed = accountID.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                fields["accountID"] = trimmed
            }
        } else {
            let trimmed = region.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                fields["region"] = trimmed
            }
        }
        if shouldShowEndpoint {
            let trimmed = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                fields["endpoint"] = trimmed
            }
        }
        let trimmedPath = pathPrefix.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedPath.isEmpty {
            fields["pathPrefix"] = trimmedPath
        }
        return fields
    }

    var previewLink: String {
        let prefix = urlPrefix.isEmpty ? "https://<your-prefix>" : ShareConfig.normalizePrefix(urlPrefix)
        let key = ShareConfig.normalizePathPrefix(pathPrefix) + "2026-04-25-screenshot.png"
        return "\(prefix)/\(key)"
    }

    func goNext() {
        guard !isSaving, let next = WizardStep(rawValue: step.rawValue + 1) else { return }
        step = next
    }

    func goBack() {
        guard !isSaving, let prev = WizardStep(rawValue: step.rawValue - 1) else { return }
        if step == .credentials {
            cancelConnectionTest()
            testState = .idle
            saveError = nil
        }
        step = prev
    }

    func advanceTo(_ s: WizardStep) {
        step = s
    }

    func copySampleLink(
        to pasteboard: NSPasteboard = .general,
        presentToast: @MainActor (String, ToastSurface) -> Void = { message, surface in
            ToastPresenter.shared.show(
                message: message,
                icon: "checkmark.circle.fill",
                iconColor: .systemGreen,
                surface: surface
            )
        }
    ) {
        pasteboard.clearContents()
        pasteboard.setString(previewLink, forType: .string)
        presentToast(String(localized: "Link copied to clipboard."), .adaptive)
    }

    // MARK: Inline validation (provider-scoped)

    /// Scoped strictly to Cloudflare R2 so non-R2 providers never suffer false errors.
    var accountIDError: String? {
        guard provider == .r2, blurredAccountID, !accountID.isEmpty else { return nil }
        let trimmed = accountID.trimmingCharacters(in: .whitespaces)
        let hex = CharacterSet(charactersIn: "0123456789abcdefABCDEF")
        let isAllHex = trimmed.unicodeScalars.allSatisfy { hex.contains($0) }
        if trimmed.count != 32 || !isAllHex {
            return String(localized: "Looks short — Cloudflare Account IDs are 32 hex characters")
        }
        return nil
    }

    var bucketError: String? {
        guard blurredBucket, !bucket.isEmpty else { return nil }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789-")
        let trimmed = bucket.trimmingCharacters(in: .whitespaces)
        if trimmed.unicodeScalars.contains(where: { !allowed.contains($0) }) {
            return String(localized: "Bucket names must be lowercase, no spaces")
        }
        return nil
    }

    /// R2-specific API-token heuristic is scoped strictly to Cloudflare R2.
    var accessKeyError: String? {
        guard provider == .r2, blurredAccessKey, !accessKey.isEmpty else { return nil }
        let trimmed = accessKey.trimmingCharacters(in: .whitespaces)
        if trimmed.count < 16 {
            return String(localized: "Cloudflare R2 Access Key IDs are typically 32+ chars. This looks like an API token instead — verify you created an R2 token, not a regular API token.")
        }
        return nil
    }

    var prefixError: String? {
        guard !urlPrefix.isEmpty else { return nil }
        do {
            try ShareConfig.validatePrefix(urlPrefix)
            return nil
        } catch let err as ShareError {
            if case .invalidURLPrefix(let reason) = err { return reason }
            return String(describing: err)
        } catch {
            return error.localizedDescription
        }
    }

    var canTest: Bool {
        guard !isSaving, credentialsValid, !urlPrefix.isEmpty, prefixError == nil else { return false }
        if case .validating = testState { return false }
        return true
    }

    // MARK: Test execution & persistence

    func startConnectionTest() {
        guard canTest else { return }
        cancelConnectionTest()
        testState = .validating(phase: String(localized: "Testing connection..."))
        testTask = Task { [weak self] in
            await self?.runConnectionTest()
        }
    }

    func cancelConnectionTest() {
        testGeneration &+= 1
        testTask?.cancel()
        testTask = nil
        if case .validating = testState {
            testState = .idle
        }
    }

    func handleFormEdited() {
        guard !isSaving else { return }
        cancelConnectionTest()
        if testState != .idle {
            testState = .idle
        }
        if saveError != nil {
            saveError = nil
        }
    }

    func runConnectionTest() async {
        guard !Task.isCancelled else { return }
        testGeneration &+= 1
        let generation = testGeneration
        saveError = nil

        // Freeze all test inputs synchronously before crossing any `await` so
        // concurrent edits cannot produce a mixed pre-/post-await snapshot,
        // and flip `testState` immediately so `canTest`/`canSave` go false
        // while Keychain loads.
        let activeProvider = provider
        let frozenAccessKey = trimmedAccessKey
        let frozenSecretKey = trimmedSecretKey
        let frozenURLPrefix = urlPrefix
        let frozenBucket = bucket.trimmingCharacters(in: .whitespacesAndNewlines)
        let frozenConfigFields = configFields
        let useStored = isUsingStoredCredentials
        let frozenNetworkPolicy = networkPolicy
        let queue = keychainQueue
        testState = .validating(phase: String(localized: "Testing connection..."))

        let resolvedAccessKey: String
        let resolvedSecretKey: String
        if useStored {
            let loaded = await queue.load(for: activeProvider)
            guard !Task.isCancelled, testGeneration == generation, provider == activeProvider else { return }
            guard let loaded, !loaded.accessKey.isEmpty, !loaded.secretKey.isEmpty else {
                hasStoredCredentials = false
                testTask = nil
                testState = .failure(.invalidCredentials)
                return
            }
            resolvedAccessKey = loaded.accessKey
            resolvedSecretKey = loaded.secretKey
        } else {
            resolvedAccessKey = frozenAccessKey
            resolvedSecretKey = frozenSecretKey
        }

        testState = .validating(phase: String(localized: "Uploading test file…"))

        let narrator = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 700_000_000)
            guard !Task.isCancelled, self.testGeneration == generation else { return }
            if case .validating = self.testState {
                self.testState = .validating(phase: String(localized: "Fetching public URL…"))
            }
            try? await Task.sleep(nanoseconds: 700_000_000)
            guard !Task.isCancelled, self.testGeneration == generation else { return }
            if case .validating = self.testState {
                self.testState = .validating(phase: String(localized: "Cleaning up…"))
            }
        }

        let result = await connectionTester(
            activeProvider,
            frozenURLPrefix,
            frozenBucket,
            frozenConfigFields,
            resolvedAccessKey,
            resolvedSecretKey,
            frozenNetworkPolicy
        )

        narrator.cancel()
        guard !Task.isCancelled, testGeneration == generation, provider == activeProvider else { return }
        testTask = nil

        switch result {
        case .success(let dt): testState = .success(roundTripSeconds: dt)
        case .failure(let err): testState = .failure(err)
        }
    }

    func startSave(
        to viewModel: PreferencesViewModel,
        refreshCoordinator: @escaping @MainActor () -> Void = { AppDelegate.shared?.refreshShareCoordinator() }
    ) {
        guard !isSaving, canSave else { return }
        saveTask = Task { @MainActor [weak self] in
            guard let self else { return }
            _ = await self.save(to: viewModel, refreshCoordinator: refreshCoordinator)
            self.saveTask = nil
        }
    }

    @discardableResult
    func save(
        to viewModel: PreferencesViewModel,
        refreshCoordinator: @MainActor () -> Void = { AppDelegate.shared?.refreshShareCoordinator() }
    ) async -> Bool {
        guard !isSaving, canSave else { return false }

        // Freeze the entire tested draft snapshot synchronously before crossing any `await`,
        // and lock `isSaving` so concurrent Save / Discard / Provider switches cannot
        // mutate or corrupt the committed settings.
        let frozenProvider = provider
        let frozenDraft = currentDraft
        let frozenUseStoredCredentials = isUsingStoredCredentials
        let frozenTrimmedAccessKey = frozenDraft.accessKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let frozenTrimmedSecretKey = frozenDraft.secretKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let frozenSnapshot = FormSnapshot(provider: frozenProvider, draft: frozenDraft)

        isSaving = true
        saveError = nil
        defer { isSaving = false }

        // Step 1: Serialized off-@MainActor Keychain write — preserve stored
        // credentials untouched when reconfiguring without re-entering keys;
        // otherwise persist trimmed keys atomically and abort on failure without
        // invalidating the passing network testState.
        if !frozenUseStoredCredentials {
            do {
                try await keychainQueue.save(
                    provider: frozenProvider,
                    accessKey: frozenTrimmedAccessKey,
                    secretKey: frozenTrimmedSecretKey
                )
            } catch {
                saveError = Self.formattedSaveError(for: error)
                return false
            }
        }

        // Step 2: Publish non-secret values strictly from the committed frozen snapshot
        // so @Observable mutations fire cleanly and mid-save edits cannot leak.
        viewModel.cloudShareProvider = frozenProvider.rawValue
        viewModel.cloudShareURLPrefix = ShareConfig.normalizePrefix(frozenDraft.urlPrefix)
        viewModel.cloudShareAccountID = frozenProvider == .r2
            ? frozenDraft.accountID.trimmingCharacters(in: .whitespacesAndNewlines)
            : nil
        viewModel.cloudShareRegion = frozenProvider == .r2
            ? nil
            : frozenDraft.region.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedEndpoint = frozenDraft.endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        viewModel.cloudShareEndpoint = (frozenProvider == .s3 && !trimmedEndpoint.isEmpty) ? trimmedEndpoint : nil
        let trimmedPath = frozenDraft.pathPrefix.trimmingCharacters(in: .whitespacesAndNewlines)
        viewModel.cloudSharePathPrefix = trimmedPath.isEmpty ? nil : trimmedPath
        viewModel.cloudShareBucket = frozenDraft.bucket.trimmingCharacters(in: .whitespacesAndNewlines)

        // Align the wizard's draft and stored-credential state with the committed snapshot
        // so Step 3 summary, Re-test, and Copy Sample Link reflect exact committed values.
        isRestoringDraft = true
        provider = frozenProvider
        applyDraft(frozenDraft)
        isRestoringDraft = false
        drafts[frozenProvider] = frozenDraft
        hasStoredCredentials = true

        // Step 3: Rebuild the live ShareCoordinator with the new credentials.
        refreshCoordinator()

        // Step 4: Mark state clean and advance to the completion step.
        initialSnapshot = frozenSnapshot
        advanceTo(.done)
        return true
    }

    private static func formattedSaveError(for error: Error) -> String {
        if case let KeychainError.rollbackFailed(writeError, rollbackError) = error {
            return String(
                format: String(localized: "Could not save Secret Access Key (%@), and restoring the previous Access Key ID also failed (%@). Verify your Keychain entries before retrying."),
                writeError,
                rollbackError
            )
        }
        return String(
            format: String(localized: "Could not save credentials to Keychain: %@"),
            error.localizedDescription
        )
    }
}

// MARK: - Step 1: Provider

private struct ProviderStep: View {
    @Bindable var model: CloudShareWizardModel

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            StepHeader(
                stepLabel: String(localized: "Step 1 — Provider"),
                title: String(localized: "Choose a storage provider"),
                subtitle: String(localized: "Capso uploads directly to your own bucket and copies the public share link. Files stay in your account — never on our servers.")
            )

            VStack(spacing: 10) {
                ProviderCard(
                    badge: "R2",
                    badgeColor: Color(red: 0.96, green: 0.45, blue: 0.10),
                    name: String(localized: "Cloudflare R2"),
                    sub: String(localized: "10 GB free · $0 egress · S3-compatible"),
                    pillText: String(localized: "RECOMMENDED"),
                    pillColor: .green,
                    selected: model.provider == .r2
                ) {
                    model.provider = .r2
                }
                ProviderCard(
                    badge: "S3",
                    badgeColor: Color(red: 0.62, green: 0.40, blue: 0.20),
                    name: String(localized: "Amazon S3"),
                    sub: String(localized: "AWS buckets and S3-compatible endpoints"),
                    pillText: nil,
                    pillColor: .secondary,
                    selected: model.provider == .s3
                ) {
                    model.provider = .s3
                }
                ProviderCard(
                    badge: "COS",
                    badgeColor: Color(red: 0.20, green: 0.50, blue: 0.92),
                    name: String(localized: "Tencent COS"),
                    sub: String(localized: "Tencent Cloud object storage"),
                    pillText: nil,
                    pillColor: .secondary,
                    selected: model.provider == .tencentCOS
                ) {
                    model.provider = .tencentCOS
                }
                ProviderCard(
                    badge: "OSS",
                    badgeColor: Color(red: 0.92, green: 0.34, blue: 0.16),
                    name: String(localized: "Aliyun OSS"),
                    sub: String(localized: "Alibaba Cloud object storage"),
                    pillText: nil,
                    pillColor: .secondary,
                    selected: model.provider == .aliyunOSS
                ) {
                    model.provider = .aliyunOSS
                }
            }
            .disabled(model.isSaving)

            HStack(spacing: 8) {
                Image(systemName: "lock.shield.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(.green)
                Text(String(localized: "Credentials are stored encrypted in macOS Keychain and never leave this Mac."))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            .padding(.top, 4)
        }
    }
}

// MARK: - Step 2: Credentials & Test

private struct CredentialsAndTestStep: View {
    @Bindable var model: CloudShareWizardModel

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var focused: Field?
    @State private var showKeyGuide = false

    enum Field: Hashable {
        case accountID, region, endpoint, pathPrefix, bucket, accessKey, secretKey, urlPrefix
    }

    private var formFingerprint: [String] {
        [
            model.provider.rawValue,
            model.accountID,
            model.region,
            model.endpoint,
            model.bucket,
            model.accessKey,
            model.secretKey,
            model.pathPrefix,
            model.urlPrefix,
        ]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            StepHeader(
                stepLabel: String(localized: "Step 2 — Credentials & Test"),
                title: String(format: String(localized: "Connect %@"), model.providerDisplayName),
                subtitle: String(localized: "Enter your bucket credentials and public HTTPS prefix, then run a quick connection test before saving.")
            )

            // Collapsible preparation helper + dashboard shortcut
            DisclosureGroup(isExpanded: $showKeyGuide) {
                VStack(alignment: .leading, spacing: 8) {
                    guideBullet(1, String(format: String(localized: "Create or choose a bucket in %@ with public read access or a connected custom domain/CDN."), model.providerDisplayName))
                    guideBullet(2, String(localized: "Create an access key pair with object read/write permission scoped to this bucket."))
                    guideBullet(3, String(localized: "Paste the bucket, credentials, and public HTTPS URL prefix below."))

                    HStack {
                        Spacer()
                        Button {
                            NSWorkspace.shared.open(model.providerDashboardURL)
                        } label: {
                            Label(String(localized: "Open Provider Dashboard"), systemImage: "safari")
                        }
                        .controlSize(.small)
                    }
                    .padding(.top, 2)
                }
                .padding(.top, 8)
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "key.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(Color.accentColor)
                    Text(String(localized: "Need keys? Setup guide"))
                        .font(.system(size: 12, weight: .medium))
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5)
            )

            // Provider-scoped credentials
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top, spacing: 12) {
                    if model.provider == .r2 {
                        FieldGroup(label: model.regionLabel, error: model.accountIDError) {
                            MonoTextField(text: $model.accountID, placeholder: model.regionPlaceholder)
                                .focused($focused, equals: .accountID)
                                .onChange(of: focused) { _, newValue in
                                    if newValue != .accountID && !model.accountID.isEmpty {
                                        model.blurredAccountID = true
                                    }
                                }
                        }
                    } else {
                        FieldGroup(label: model.regionLabel, error: nil) {
                            MonoTextField(text: $model.region, placeholder: model.regionPlaceholder)
                                .focused($focused, equals: .region)
                        }
                    }

                    FieldGroup(label: String(localized: "Bucket name"), error: model.bucketError) {
                        MonoTextField(text: $model.bucket, placeholder: String(localized: "lowercase, hyphens OK"))
                            .focused($focused, equals: .bucket)
                            .onChange(of: focused) { _, newValue in
                                if newValue != .bucket && !model.bucket.isEmpty {
                                    model.blurredBucket = true
                                }
                            }
                    }
                }

                if model.shouldShowEndpoint {
                    FieldGroup(label: String(localized: "Endpoint"), error: nil) {
                        MonoTextField(text: $model.endpoint, placeholder: model.endpointPlaceholder)
                            .focused($focused, equals: .endpoint)
                    }
                }

                HStack(alignment: .top, spacing: 12) {
                    FieldGroup(label: model.accessKeyLabel, error: model.accessKeyError) {
                        MonoTextField(text: $model.accessKey, placeholder: model.accessKeyPlaceholder)
                            .focused($focused, equals: .accessKey)
                            .onChange(of: focused) { _, newValue in
                                if newValue != .accessKey && !model.accessKey.isEmpty {
                                    model.blurredAccessKey = true
                                }
                            }
                    }
                    FieldGroup(label: model.secretKeyLabel, icon: "lock.fill", error: nil) {
                        SecretField(
                            text: $model.secretKey,
                            isRevealed: $model.showSecret,
                            placeholder: model.secretKeyPlaceholder
                        )
                        .focused($focused, equals: .secretKey)
                    }
                }

                HStack(alignment: .top, spacing: 12) {
                    FieldGroup(label: String(localized: "Public URL prefix"), icon: "link", error: model.prefixError) {
                        MonoTextField(text: $model.urlPrefix, placeholder: "https://cdn.example.com")
                            .focused($focused, equals: .urlPrefix)
                    }
                    FieldGroup(label: String(localized: "Path prefix"), error: nil) {
                        MonoTextField(text: $model.pathPrefix, placeholder: String(localized: "Optional, e.g. captures"))
                            .focused($focused, equals: .pathPrefix)
                    }
                    .frame(width: 190)
                }
            }
            .disabled(model.isSaving)

            // Live sample share link
            VStack(alignment: .leading, spacing: 4) {
                Text(String(localized: "Sample share link"))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .textCase(.uppercase)
                    .tracking(0.5)
                Text(model.previewLink)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(model.urlPrefix.isEmpty ? .tertiary : .primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5)
                    )
            }

            // Inline connection test panel
            testResultPanel
                .frame(maxWidth: .infinity)

            if let saveError = model.saveError {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 15))
                        .foregroundStyle(.red)
                        .padding(.top, 1)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(String(localized: "Couldn't save credentials"))
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(.primary)
                        PreferencesBoundedErrorText(
                            text: saveError,
                            maxHeight: CloudShareWizardLayout.errorDetailMaxHeight
                        )
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(Color.red.opacity(0.10), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.red.opacity(0.32), lineWidth: 0.5)
                )
            }
        }
        .onChange(of: formFingerprint) { _, _ in
            model.handleFormEdited()
        }
        .onDisappear {
            model.cancelConnectionTest()
        }
    }

    private func guideBullet(_ number: Int, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text("\(number).")
                .font(.system(size: 11, weight: .semibold).monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 14, alignment: .trailing)
            Text(text)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func runTest() {
        model.startConnectionTest()
    }

    @ViewBuilder
    private var testResultPanel: some View {
        switch model.testState {
        case .idle:
            HStack {
                HStack(spacing: 6) {
                    Image(systemName: "lock.shield.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.green)
                    Text(String(localized: "Test uploads and deletes a tiny verification object."))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    runTest()
                } label: {
                    Label(String(localized: "Test Connection"), systemImage: "bolt.fill")
                }
                .controlSize(.regular)
                .disabled(!model.canTest)
                .keyboardShortcut(model.credentialsReturnAction == .testConnection ? .defaultAction : nil)
            }

        case .validating(let phase):
            HStack(spacing: 10) {
                ProgressView()
                    .controlSize(.small)
                Text(phase)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.primary)
                    .id(phase)
                    .transition(reduceMotion ? .identity : .opacity)
                Spacer()
                Button(String(localized: "Cancel")) {
                    model.cancelConnectionTest()
                }
                .controlSize(.small)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5)
            )
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: phase)

        case .success(let dt):
            HStack(spacing: 10) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 18))
                    .foregroundStyle(.green)
                VStack(alignment: .leading, spacing: 2) {
                    Text(String(localized: "Connection works."))
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.primary)
                    Text(String(format: String(localized: "Round-trip in %.1fs · Test file written and removed cleanly."), dt))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    runTest()
                } label: {
                    HStack(spacing: CloudShareWizardLayout.retestButtonIconSpacing) {
                        Image(systemName: "arrow.clockwise")
                        Text(String(localized: "Re-test"))
                    }
                }
                .buttonStyle(CloudShareRetestButtonStyle(prominent: false))
                .disabled(!model.canTest)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(Color.green.opacity(0.10), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color.green.opacity(0.32), lineWidth: 0.5)
            )

        case .failure(let err):
            let feedback = err.localizedWizardFeedback
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 16))
                        .foregroundStyle(Color(nsColor: .recoveryWarning))
                    VStack(alignment: .leading, spacing: 3) {
                        Text(feedback.headline)
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(.primary)
                        PreferencesBoundedErrorText(
                            text: feedback.detail,
                            maxHeight: CloudShareWizardLayout.errorDetailMaxHeight
                        )
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                HStack {
                    Spacer()
                    Button {
                        runTest()
                    } label: {
                        HStack(spacing: CloudShareWizardLayout.retestButtonIconSpacing) {
                            Image(systemName: "arrow.clockwise")
                            Text(String(localized: "Re-test"))
                        }
                    }
                    .buttonStyle(CloudShareRetestButtonStyle(prominent: true))
                    .disabled(!model.canTest)
                    .keyboardShortcut(model.credentialsReturnAction == .testConnection ? .defaultAction : nil)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(Color(nsColor: .recoveryWarning).opacity(0.10), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color(nsColor: .recoveryWarning).opacity(0.32), lineWidth: 0.5)
            )
        }
    }
}

// MARK: - Step 3: Done

private struct DoneStep: View {
    let model: CloudShareWizardModel
    let onComplete: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 16) {
            Spacer(minLength: 8)

            Image(systemName: "checkmark.seal.fill")
                .font(.system(size: 56, weight: .regular))
                .foregroundStyle(.green)

            Text(String(localized: "Cloud Share is ready"))
                .font(.system(size: 21, weight: .bold))
                .foregroundStyle(.primary)

            Text(String(localized: "Click the cloud icon in Quick Access or recording preview to upload and copy a share link immediately."))
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .lineSpacing(3)
                .padding(.horizontal, 28)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 6) {
                summaryRow(String(localized: "Provider"), model.providerDisplayName)
                Divider()
                summaryRow(String(localized: "Bucket"), model.bucket)
                Divider()
                summaryRow(String(localized: "Public URL Prefix"), ShareConfig.normalizePrefix(model.urlPrefix))
            }
            .padding(12)
            .frame(maxWidth: 440)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5)
            )

            doneTestStatusBanner

            HStack(spacing: 10) {
                Button {
                    onComplete()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.20) {
                        AppDelegate.shared?.captureCoordinator?.captureArea()
                    }
                } label: {
                    HStack(spacing: CloudShareWizardLayout.retestButtonIconSpacing) {
                        Image(systemName: "camera.viewfinder")
                        Text(String(localized: "Take a Test Capture"))
                    }
                }
                .buttonStyle(CloudShareRetestButtonStyle(prominent: false))

                Button {
                    model.startConnectionTest()
                } label: {
                    HStack(spacing: CloudShareWizardLayout.retestButtonIconSpacing) {
                        Image(systemName: "arrow.clockwise")
                        Text(String(localized: "Re-test"))
                    }
                }
                .buttonStyle(CloudShareRetestButtonStyle(prominent: false))
                .disabled(!model.canTest)

                Button {
                    model.copySampleLink()
                } label: {
                    HStack(spacing: CloudShareWizardLayout.retestButtonIconSpacing) {
                        Image(systemName: "doc.on.doc")
                        Text(String(localized: "Copy Sample Link"))
                    }
                }
                .buttonStyle(CloudShareRetestButtonStyle(prominent: false))
            }

            Spacer(minLength: 8)
        }
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private var doneTestStatusBanner: some View {
        switch model.testState {
        case .idle, .success:
            EmptyView()
        case .validating(let phase):
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text(phase)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .id(phase)
                    .transition(reduceMotion ? .identity : .opacity)
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: phase)
        case .failure(let err):
            let feedback = err.localizedWizardFeedback
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(Color(nsColor: .recoveryWarning))
                Text(feedback.headline)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(maxWidth: 440, alignment: .leading)
            .background(Color(nsColor: .recoveryWarning).opacity(0.10), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color(nsColor: .recoveryWarning).opacity(0.32), lineWidth: 0.5)
            )
        }
    }

    private func summaryRow(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .font(.system(size: 12, weight: .medium, design: .monospaced))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }
}

/// 32 pt Cloud Share action button (`Re-test`, `Copy Sample Link`, `Take a Test Capture`).
/// Matches `.stitch/DESIGN.md`: `32 pt` height, `7 pt` continuous corner radius,
/// `8 pt` vertical / `14 pt` horizontal padding, `12 pt` label with `6 pt` icon-label gap,
/// `#007AFF` (Light) / `#0A84FF` (Dark) fill when `prominent`, neutral fill otherwise.
struct CloudShareRetestButtonStyle: ButtonStyle {
    let prominent: Bool

    func makeBody(configuration: Configuration) -> some View {
        CloudShareRetestButtonBody(configuration: configuration, prominent: prominent)
    }
}

private struct CloudShareRetestButtonBody: View {
    let configuration: ButtonStyle.Configuration
    let prominent: Bool

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isEnabled) private var isEnabled

    private var fillColor: Color {
        if prominent {
            return colorScheme == .dark ? CapsoPalette.darkAccent : CapsoPalette.lightAccent
        }
        return colorScheme == .dark ? Color.white.opacity(0.11) : Color.black.opacity(0.06)
    }

    private var borderColor: Color {
        prominent ? Color.clear : Color(nsColor: .separatorColor)
    }

    var body: some View {
        let shape = RoundedRectangle(
            cornerRadius: CloudShareWizardLayout.retestButtonCornerRadius,
            style: .continuous
        )
        configuration.label
            .font(.system(size: 12, weight: prominent ? .semibold : .medium))
            .foregroundStyle(prominent ? Color.white : Color.primary)
            .padding(.vertical, CloudShareWizardLayout.retestButtonVerticalPadding)
            .padding(.horizontal, CloudShareWizardLayout.retestButtonHorizontalPadding)
            .frame(minHeight: CloudShareWizardLayout.retestButtonHeight)
            .background(fillColor, in: shape)
            .overlay(shape.strokeBorder(borderColor, lineWidth: prominent ? 0 : 0.5))
            .contentShape(shape)
            .opacity(!isEnabled ? 0.45 : (configuration.isPressed ? 0.75 : 1.0))
    }
}

// MARK: - Shared native adaptive components

private struct StepHeader: View {
    let stepLabel: String
    let title: String
    let subtitle: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(stepLabel)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
                .tracking(0.8)
            Text(title)
                .font(.system(size: 20, weight: .bold))
                .foregroundStyle(.primary)
            Text(subtitle)
                .font(.system(size: 12.5))
                .foregroundStyle(.secondary)
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct ProviderCard: View {
    let badge: String
    let badgeColor: Color
    let name: String
    let sub: String
    let pillText: String?
    let pillColor: Color
    let selected: Bool
    let onTap: () -> Void

    @State private var hovered = false

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(badgeColor)
                        .frame(width: 42, height: 42)
                    Text(badge)
                        .font(.system(size: 13.5, weight: .heavy, design: .rounded))
                        .foregroundStyle(.white)
                }

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text(name)
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(.primary)
                        if let pillText {
                            StatusPill(text: pillText, color: pillColor)
                        }
                    }
                    Text(sub)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                Spacer()

                if selected {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 16))
                        .foregroundStyle(Color.accentColor)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(
                        selected
                            ? Color.accentColor.opacity(0.10)
                            : (hovered ? Color.primary.opacity(0.05) : Color(nsColor: .controlBackgroundColor))
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(
                        selected ? Color.accentColor : Color(nsColor: .separatorColor),
                        lineWidth: selected ? 1.5 : 0.5
                    )
            )
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
    }
}

private struct StatusPill: View {
    let text: String
    let color: Color

    var body: some View {
        Text(text)
            .font(.system(size: 9, weight: .heavy, design: .rounded))
            .foregroundStyle(.white)
            .tracking(0.6)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(color))
    }
}

private struct FieldGroup<Content: View>: View {
    let label: String
    var icon: String? = nil
    let error: String?
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 4) {
                if let icon {
                    Image(systemName: icon)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
                Text(label)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .textCase(.uppercase)
                    .tracking(0.5)
            }
            content
            if let error {
                HStack(alignment: .top, spacing: 5) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(.red)
                        .padding(.top, 1)
                    Text(error)
                        .font(.system(size: 11))
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

private struct MonoTextField: View {
    @Binding var text: String
    let placeholder: String

    var body: some View {
        TextField(placeholder, text: $text)
            .textFieldStyle(.roundedBorder)
            .font(.system(size: 12.5, design: .monospaced))
    }
}

private struct SecretField: View {
    @Binding var text: String
    @Binding var isRevealed: Bool
    let placeholder: String

    var body: some View {
        HStack(spacing: 4) {
            Group {
                if isRevealed {
                    TextField(placeholder, text: $text)
                } else {
                    SecureField(placeholder, text: $text)
                }
            }
            .textFieldStyle(.roundedBorder)
            .font(.system(size: 12.5, design: .monospaced))

            Button {
                isRevealed.toggle()
            } label: {
                Image(systemName: isRevealed ? "eye.slash" : "eye")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .help(isRevealed ? String(localized: "Hide secret") : String(localized: "Reveal secret"))
        }
    }
}

private struct ProgressDots: View {
    let current: Int
    let total: Int

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 6) {
            ForEach(0..<total, id: \.self) { i in
                Circle()
                    .fill(i == current ? Color.accentColor : Color.primary.opacity(0.20))
                    .frame(width: i == current ? 8 : 6, height: i == current ? 8 : 6)
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: current)
            }
        }
    }
}

// MARK: - Test runner (shared between wizard step 2 and Delivery & Cloud settings)

@MainActor
enum CloudShareTester {
    static func runTest(
        provider: ShareProvider,
        urlPrefix: String,
        bucket: String,
        fields: [String: String],
        accessKey: String,
        secretKey: String,
        networkPolicy: NetworkPolicy = .process
    ) async -> Result<TimeInterval, ShareError> {
        guard !networkPolicy.isOffline else {
            return .failure(.offline)
        }
        do {
            try ShareConfig.validatePrefix(urlPrefix)
        } catch let err as ShareError {
            return .failure(err)
        } catch {
            return .failure(.unknown(error.localizedDescription))
        }

        let config = ShareConfig(
            provider: provider,
            urlPrefix: urlPrefix,
            bucket: bucket,
            fields: fields
        )
        let dest: any ShareDestination
        do {
            dest = try ShareDestinationFactory.make(
                config: config,
                accessKey: accessKey,
                secretKey: secretKey,
                networkPolicy: networkPolicy
            )
        } catch let err as ShareError {
            return .failure(err)
        } catch {
            return .failure(.unknown(error.localizedDescription))
        }

        let start = Date()
        do {
            try await dest.validateConfig()
            return .success(Date().timeIntervalSince(start))
        } catch let err as ShareError {
            return .failure(err)
        } catch {
            return .failure(.unknown(error.localizedDescription))
        }
    }
}
