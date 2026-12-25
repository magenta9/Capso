// App/Tests/CloudShareWizardAsyncTests.swift
import AppKit
import Foundation
import ShareKit
import SharedKit
import SwiftUI
import Synchronization
import XCTest
@testable import Capso

@MainActor
final class CloudShareWizardAsyncTests: XCTestCase {
    private func makeViewModel(_ name: String) throws -> (PreferencesViewModel, String) {
        let suite = "CloudShareWizardAsyncTests.\(name).\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        let settings = AppSettings(defaults: defaults)
        let viewModel = PreferencesViewModel(
            settings: settings,
            permissionManager: PermissionManager(),
            networkPolicy: NetworkPolicy(isOffline: false)
        )
        return (viewModel, suite)
    }

    // MARK: - 1. Per-Provider Draft Isolation

    func testPerProviderDraftIsolationPreservesAndRestoresEachProvidersFields() async throws {
        let (viewModel, suite) = try makeViewModel("draftIsolation")
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        let store = CloudShareCredentialStore(
            hasCredentials: { _ in false },
            load: { _ in nil },
            save: { _, _, _ in }
        )
        let model = CloudShareWizardModel(prefilling: viewModel, credentialStore: store)

        // Populate R2 draft
        model.provider = .r2
        await model.waitForStoredCredentialsRefresh()
        model.accountID = "0123456789abcdef0123456789abcdef"
        model.bucket = "r2-bucket"
        model.accessKey = "R2ACCESSKEY12345678"
        model.secretKey = "r2-secret"
        model.urlPrefix = "https://r2.example.com"
        model.pathPrefix = "r2-shots"
        model.blurredAccountID = true
        model.blurredBucket = true
        model.blurredAccessKey = true

        // Switch to S3 — fields must be isolated (clean empty draft) and blur state reset
        model.provider = .s3
        await model.waitForStoredCredentialsRefresh()
        XCTAssertEqual(model.accountID, "")
        XCTAssertEqual(model.region, "")
        XCTAssertEqual(model.endpoint, "")
        XCTAssertEqual(model.bucket, "")
        XCTAssertEqual(model.accessKey, "")
        XCTAssertEqual(model.secretKey, "")
        XCTAssertEqual(model.urlPrefix, "")
        XCTAssertEqual(model.pathPrefix, "")
        XCTAssertFalse(model.blurredAccountID)
        XCTAssertFalse(model.blurredBucket)
        XCTAssertFalse(model.blurredAccessKey)

        // Populate S3 draft
        model.region = "us-west-2"
        model.endpoint = "https://s3.custom.example"
        model.bucket = "s3-bucket"
        model.accessKey = "AKIA-S3"
        model.secretKey = "s3-secret"
        model.urlPrefix = "https://s3.example.com"
        model.pathPrefix = "s3-shots"

        // Switch to Tencent COS — clean empty draft
        model.provider = .tencentCOS
        await model.waitForStoredCredentialsRefresh()
        XCTAssertEqual(model.bucket, "")
        XCTAssertEqual(model.region, "")
        model.region = "ap-guangzhou"
        model.bucket = "cos-bucket"
        model.urlPrefix = "https://cos.example.com"

        // Switch back to R2 — exact R2 draft restored without S3/COS contamination
        model.provider = .r2
        await model.waitForStoredCredentialsRefresh()
        XCTAssertEqual(model.accountID, "0123456789abcdef0123456789abcdef")
        XCTAssertEqual(model.region, "")
        XCTAssertEqual(model.endpoint, "")
        XCTAssertEqual(model.bucket, "r2-bucket")
        XCTAssertEqual(model.accessKey, "R2ACCESSKEY12345678")
        XCTAssertEqual(model.secretKey, "r2-secret")
        XCTAssertEqual(model.urlPrefix, "https://r2.example.com")
        XCTAssertEqual(model.pathPrefix, "r2-shots")

        // Switch back to S3 — exact S3 draft restored
        model.provider = .s3
        await model.waitForStoredCredentialsRefresh()
        XCTAssertEqual(model.accountID, "")
        XCTAssertEqual(model.region, "us-west-2")
        XCTAssertEqual(model.endpoint, "https://s3.custom.example")
        XCTAssertEqual(model.bucket, "s3-bucket")
        XCTAssertEqual(model.accessKey, "AKIA-S3")
        XCTAssertEqual(model.secretKey, "s3-secret")
        XCTAssertEqual(model.urlPrefix, "https://s3.example.com")
        XCTAssertEqual(model.pathPrefix, "s3-shots")

        // Switch back to COS — exact COS draft restored
        model.provider = .tencentCOS
        await model.waitForStoredCredentialsRefresh()
        XCTAssertEqual(model.region, "ap-guangzhou")
        XCTAssertEqual(model.bucket, "cos-bucket")
        XCTAssertEqual(model.urlPrefix, "https://cos.example.com")
    }

    // MARK: - 2. Off-@MainActor Keychain & Rapid Provider Switch Generation Cancellation

    func testKeychainOperationsRunOffMainThreadAndDropStaleReadsOnRapidProviderSwitch() async throws {
        let (viewModel, suite) = try makeViewModel("rapidSwitchGen")
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        let (firstReadEntered, firstReadContinuation) = AsyncStream<Void>.makeStream()
        let releaseFirstRead = DispatchSemaphore(value: 0)
        let ranOnMainThread = Mutex<[Bool]>([])
        let readProviders = Mutex<[ShareProvider]>([])

        let store = CloudShareCredentialStore(
            hasCredentials: { provider in
                ranOnMainThread.withLock { $0.append(Thread.isMainThread) }
                let callIndex = readProviders.withLock { list -> Int in
                    list.append(provider)
                    return list.count
                }
                if callIndex == 1 {
                    // Simulate a slow Keychain IPC for the first provider (.s3 -> true)
                    firstReadContinuation.yield()
                    firstReadContinuation.finish()
                    releaseFirstRead.wait()
                    return true
                }
                // Second provider (.tencentCOS) has NO credentials, third (.r2) has NO credentials
                return provider == .s3
            },
            load: { _ in
                ranOnMainThread.withLock { $0.append(Thread.isMainThread) }
                return nil
            },
            save: { _, _, _ in
                ranOnMainThread.withLock { $0.append(Thread.isMainThread) }
            }
        )

        let model = CloudShareWizardModel(prefilling: viewModel, credentialStore: store)
        defer { releaseFirstRead.signal() }

        // Start slow read for .s3 (which would return `true`)
        model.provider = .s3
        let firstTask = try XCTUnwrap(model.credentialRefreshTask)

        var iterator = firstReadEntered.makeAsyncIterator()
        _ = await iterator.next()

        // Rapidly switch away to .tencentCOS and then .aliyunOSS while .s3 read is blocked
        model.provider = .tencentCOS
        model.provider = .aliyunOSS
        XCTAssertFalse(model.hasStoredCredentials)

        // Release the stale .s3 read; its `true` result must be dropped by generation cancellation
        releaseFirstRead.signal()
        await firstTask.value
        await model.waitForStoredCredentialsRefresh()

        XCTAssertEqual(model.provider, .aliyunOSS)
        XCTAssertFalse(model.hasStoredCredentials, "Stale .s3 read must never overwrite .aliyunOSS state")
        XCTAssertTrue(
            ranOnMainThread.withLock { !$0.isEmpty && $0.allSatisfy { !$0 } },
            "All Keychain store calls must run off @MainActor"
        )
    }

    func testRapidRoundTripSwitchToSameProviderDropsOlderGenerationRead() async throws {
        let (viewModel, suite) = try makeViewModel("roundTripStaleGen")
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        let (firstReadEntered, firstReadContinuation) = AsyncStream<Void>.makeStream()
        let releaseFirstRead = DispatchSemaphore(value: 0)
        let s3CallCount = Mutex(0)

        let store = CloudShareCredentialStore(
            hasCredentials: { provider in
                guard provider == .s3 else { return false }
                let count = s3CallCount.withLock { c -> Int in
                    c += 1
                    return c
                }
                if count == 1 {
                    // Older generation returns `true`, simulating stale cache before deletion
                    firstReadContinuation.yield()
                    firstReadContinuation.finish()
                    releaseFirstRead.wait()
                    return true
                }
                // Newer generation reflects current Keychain truth (`false`)
                return false
            },
            load: { _ in nil },
            save: { _, _, _ in }
        )

        let model = CloudShareWizardModel(prefilling: viewModel, credentialStore: store)
        defer { releaseFirstRead.signal() }

        // Generation 1: switch to .s3 (blocks in Keychain)
        model.provider = .s3
        let staleTask = try XCTUnwrap(model.credentialRefreshTask)
        var iterator = firstReadEntered.makeAsyncIterator()
        _ = await iterator.next()

        // Switch away to .r2 (gen 2) and immediately back to .s3 (gen 3)
        model.provider = .r2
        model.provider = .s3

        releaseFirstRead.signal()
        await staleTask.value
        await model.waitForStoredCredentialsRefresh()

        XCTAssertEqual(model.provider, .s3)
        XCTAssertFalse(
            model.hasStoredCredentials,
            "Older generation result for the same provider must not win over newer generation"
        )
    }

    // MARK: - 3. Freeze Snapshot & Lock `isSaving` During Async Commit

    func testSaveFreezesSnapshotLocksProviderSwitchAndPublishesCommittedValuesOnly() async throws {
        let (viewModel, suite) = try makeViewModel("freezeAndLockSave")
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        let (saveStarted, saveStartedContinuation) = AsyncStream<Void>.makeStream()
        let releaseSave = DispatchSemaphore(value: 0)
        let savedOnMainThread = Mutex<Bool?>(nil)
        let savedPair = Mutex<(ShareProvider, String, String)?>(nil)

        let store = CloudShareCredentialStore(
            hasCredentials: { _ in false },
            load: { _ in nil },
            save: { provider, accessKey, secretKey in
                savedOnMainThread.withLock { $0 = Thread.isMainThread }
                savedPair.withLock { $0 = (provider, accessKey, secretKey) }
                saveStartedContinuation.yield()
                saveStartedContinuation.finish()
                releaseSave.wait()
            }
        )

        let model = CloudShareWizardModel(
            prefilling: viewModel,
            credentialStore: store,
            connectionTester: { _, _, _, _, _, _, _ in .success(0.11) }
        )
        model.goNext()
        model.provider = .s3
        await model.waitForStoredCredentialsRefresh()
        model.region = "us-east-1"
        model.endpoint = "https://s3.committed.example"
        model.bucket = "committed-bucket"
        model.accessKey = "AKIA-COMMITTED"
        model.secretKey = "secret-committed"
        model.urlPrefix = "https://committed.example.com/"
        model.pathPrefix = "committed-path"

        await model.runConnectionTest()
        XCTAssertTrue(model.canSave)

        defer { releaseSave.signal() }
        let saveTask = Task { @MainActor in
            await model.save(to: viewModel, refreshCoordinator: {})
        }

        var iterator = saveStarted.makeAsyncIterator()
        _ = await iterator.next()

        // While saving: `isSaving` is locked, concurrent Save / Back / Provider switch are blocked
        XCTAssertTrue(model.isSaving)
        XCTAssertFalse(model.canSave)
        XCTAssertFalse(model.canTest)
        XCTAssertEqual(model.credentialsReturnAction, .none)

        let concurrentSave = await model.save(to: viewModel, refreshCoordinator: {})
        XCTAssertFalse(concurrentSave)

        model.provider = .r2
        XCTAssertEqual(model.provider, .s3, "Provider switching must be locked during in-flight save")

        model.goBack()
        XCTAssertEqual(model.step, .credentials, "Step navigation must be locked during in-flight save")

        // Even if draft properties are mutated programmatically while Keychain awaits,
        // published settings must come strictly from the frozen pre-await snapshot.
        model.bucket = "mutated-mid-save"
        model.region = "eu-central-1"
        model.urlPrefix = "https://mutated.example.com"
        model.pathPrefix = "mutated-path"

        releaseSave.signal()
        let didSave = await saveTask.value

        XCTAssertTrue(didSave)
        XCTAssertFalse(model.isSaving)
        XCTAssertEqual(savedOnMainThread.withLock { $0 }, false)
        let written = savedPair.withLock { $0 }
        XCTAssertEqual(written?.0, .s3)
        XCTAssertEqual(written?.1, "AKIA-COMMITTED")
        XCTAssertEqual(written?.2, "secret-committed")

        // Published settings match the frozen committed snapshot, NOT mid-save mutations
        XCTAssertEqual(viewModel.cloudShareProvider, ShareProvider.s3.rawValue)
        XCTAssertEqual(viewModel.cloudShareRegion, "us-east-1")
        XCTAssertEqual(viewModel.cloudShareEndpoint, "https://s3.committed.example")
        XCTAssertEqual(viewModel.cloudShareBucket, "committed-bucket")
        XCTAssertEqual(viewModel.cloudShareURLPrefix, "https://committed.example.com")
        XCTAssertEqual(viewModel.cloudSharePathPrefix, "committed-path")
        XCTAssertEqual(model.bucket, "committed-bucket")
        XCTAssertEqual(model.step, .done)
    }

    // MARK: - 4. Atomic Credential Pair Rollback Safety

    func testAtomicRollbackPreservesPreExistingAccessKeyWithoutDeletingWhenSecretWriteFails() async throws {
        let (viewModel, suite) = try makeViewModel("rollbackPreserve")
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        final class FakeKeychainState: @unchecked Sendable {
            let lock = NSLock()
            var storage: [String: String] = [
                "accessKey": "AKIA-OLD-EXISTING",
                "secretKey": "secret-old-existing",
            ]
            var deleteCalls: [String] = []
            var failSecretWrite = true
        }
        let state = FakeKeychainState()

        let store = CloudShareCredentialStore.atomicPairStore(
            get: { _, account in
                state.lock.withLock { state.storage[account] }
            },
            set: { _, value, account in
                try state.lock.withLock {
                    if account == "secretKey" && state.failSecretWrite {
                        throw KeychainError.unexpectedStatus(errSecIO)
                    }
                    state.storage[account] = value
                }
            },
            delete: { _, account in
                state.lock.withLock {
                    state.deleteCalls.append(account)
                    state.storage.removeValue(forKey: account)
                }
            }
        )

        let model = CloudShareWizardModel(
            prefilling: viewModel,
            credentialStore: store,
            connectionTester: { _, _, _, _, _, _, _ in .success(0.12) }
        )
        model.goNext()
        model.provider = .s3
        await model.waitForStoredCredentialsRefresh()
        model.region = "us-west-2"
        model.bucket = "prod-bucket"
        model.accessKey = "AKIA-NEW-REPLACEMENT"
        model.secretKey = "secret-new-replacement"
        model.urlPrefix = "https://cdn.example.com"

        await model.runConnectionTest()
        let saved = await model.save(to: viewModel, refreshCoordinator: {})

        XCTAssertFalse(saved)
        XCTAssertNotNil(model.saveError)
        XCTAssertEqual(model.testState, .success(roundTripSeconds: 0.12))
        XCTAssertEqual(model.step, .credentials)

        // Pre-existing accessKey & secretKey MUST remain intact and delete must NEVER be called
        state.lock.withLock {
            XCTAssertEqual(state.storage["accessKey"], "AKIA-OLD-EXISTING")
            XCTAssertEqual(state.storage["secretKey"], "secret-old-existing")
            XCTAssertTrue(state.deleteCalls.isEmpty, "Rollback must restore prior accessKey, never delete it")
        }
    }

    func testAtomicRollbackDeletesAccessKeyOnlyWhenPriorLookupDefinitivelyReturnedNil() async throws {
        let (viewModel, suite) = try makeViewModel("rollbackFreshDelete")
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        final class FreshKeychainState: @unchecked Sendable {
            let lock = NSLock()
            var storage: [String: String] = [:]
            var deleteCalls: [String] = []
        }
        let state = FreshKeychainState()

        let store = CloudShareCredentialStore.atomicPairStore(
            get: { _, account in
                state.lock.withLock { state.storage[account] } // returns nil -> errSecItemNotFound
            },
            set: { _, value, account in
                try state.lock.withLock {
                    if account == "secretKey" {
                        throw KeychainError.unexpectedStatus(errSecDiskFull)
                    }
                    state.storage[account] = value
                }
            },
            delete: { _, account in
                state.lock.withLock {
                    state.deleteCalls.append(account)
                    state.storage.removeValue(forKey: account)
                }
            }
        )

        let model = CloudShareWizardModel(
            prefilling: viewModel,
            credentialStore: store,
            connectionTester: { _, _, _, _, _, _, _ in .success(0.14) }
        )
        model.goNext()
        model.provider = .s3
        await model.waitForStoredCredentialsRefresh()
        model.region = "us-east-1"
        model.bucket = "fresh-bucket"
        model.accessKey = "AKIA-FRESH"
        model.secretKey = "secret-fresh"
        model.urlPrefix = "https://cdn.example.com"

        await model.runConnectionTest()
        let saved = await model.save(to: viewModel, refreshCoordinator: {})

        XCTAssertFalse(saved)
        XCTAssertNotNil(model.saveError)
        state.lock.withLock {
            XCTAssertNil(state.storage["accessKey"], "Orphaned fresh accessKey must be deleted on rollback")
            XCTAssertNil(state.storage["secretKey"])
            XCTAssertEqual(state.deleteCalls, ["accessKey"])
        }
    }

    func testAtomicSaveAbortsBeforeMutationWhenPriorKeychainLookupThrowsRealError() async throws {
        let (viewModel, suite) = try makeViewModel("priorLookupThrows")
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        final class LockedKeychainState: @unchecked Sendable {
            let lock = NSLock()
            var setCalls: [String] = []
            var deleteCalls: [String] = []
        }
        let state = LockedKeychainState()

        let store = CloudShareCredentialStore.atomicPairStore(
            get: { _, _ in
                throw KeychainError.interactionNotAllowed
            },
            set: { _, _, account in
                state.lock.withLock { state.setCalls.append(account) }
            },
            delete: { _, account in
                state.lock.withLock { state.deleteCalls.append(account) }
            }
        )

        let model = CloudShareWizardModel(
            prefilling: viewModel,
            credentialStore: store,
            connectionTester: { _, _, _, _, _, _, _ in .success(0.10) }
        )
        model.goNext()
        model.provider = .s3
        await model.waitForStoredCredentialsRefresh()
        model.region = "us-east-1"
        model.bucket = "locked-bucket"
        model.accessKey = "AKIA-LOCKED"
        model.secretKey = "secret-locked"
        model.urlPrefix = "https://cdn.example.com"

        await model.runConnectionTest()
        let saved = await model.save(to: viewModel, refreshCoordinator: {})

        XCTAssertFalse(saved)
        XCTAssertNotNil(model.saveError)
        state.lock.withLock {
            XCTAssertTrue(state.setCalls.isEmpty, "Real Keychain error on prior lookup must abort before set")
            XCTAssertTrue(state.deleteCalls.isEmpty, "Real Keychain error on prior lookup must never trigger delete")
        }
    }

    func testAtomicRollbackFailureSurfacesExplicitRollbackFailureError() async throws {
        let (viewModel, suite) = try makeViewModel("rollbackFailureSurfaced")
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        final class FailingRollbackState: @unchecked Sendable {
            let lock = NSLock()
            var storage: [String: String] = ["accessKey": "AKIA-PRIOR"]
            var accessKeyWriteCount = 0
        }
        let state = FailingRollbackState()

        let store = CloudShareCredentialStore.atomicPairStore(
            get: { _, account in
                state.lock.withLock { state.storage[account] }
            },
            set: { _, value, account in
                try state.lock.withLock {
                    if account == "accessKey" {
                        state.accessKeyWriteCount += 1
                        if state.accessKeyWriteCount == 2 {
                            // Fail the rollback restoration write!
                            throw KeychainError.interactionNotAllowed
                        }
                        state.storage[account] = value
                        return
                    }
                    throw KeychainError.unexpectedStatus(errSecIO)
                }
            },
            delete: { _, _ in }
        )

        let model = CloudShareWizardModel(
            prefilling: viewModel,
            credentialStore: store,
            connectionTester: { _, _, _, _, _, _, _ in .success(0.20) }
        )
        model.goNext()
        model.provider = .s3
        await model.waitForStoredCredentialsRefresh()
        model.region = "us-east-1"
        model.bucket = "rollback-fail-bucket"
        model.accessKey = "AKIA-NEW"
        model.secretKey = "secret-new"
        model.urlPrefix = "https://cdn.example.com"

        await model.runConnectionTest()
        let saved = await model.save(to: viewModel, refreshCoordinator: {})

        XCTAssertFalse(saved)
        let errorMessage = try XCTUnwrap(model.saveError)
        let writeDescription = KeychainError.unexpectedStatus(errSecIO).localizedDescription
        let rollbackDescription = KeychainError.interactionNotAllowed.localizedDescription
        XCTAssertTrue(
            errorMessage.contains(writeDescription) && errorMessage.contains(rollbackDescription),
            "Expected explicit rollback-failure message containing both write and rollback errors, got: \(errorMessage)"
        )
        XCTAssertEqual(model.testState, .success(roundTripSeconds: 0.20))
        XCTAssertEqual(model.step, .credentials)
        XCTAssertTrue(model.canSave)
    }

    // MARK: - 5. SecretField Placeholder Gating, 32pt Re-test & Step 3 Actions

    func testSecretFieldPlaceholderGatesStoredInKeychainOnHasStoredCredentials() async throws {
        let (viewModel, suite) = try makeViewModel("secretPlaceholder")
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        let store = CloudShareCredentialStore(
            hasCredentials: { $0 == .s3 },
            load: { _ in nil },
            save: { _, _, _ in }
        )

        let model = CloudShareWizardModel(prefilling: viewModel, credentialStore: store)
        // Fresh unconfigured R2 provider: must NOT claim "Stored in Keychain"
        XCTAssertFalse(model.hasStoredCredentials)
        XCTAssertNotEqual(model.secretKeyPlaceholder, String(localized: "Stored in Keychain"))
        XCTAssertEqual(model.secretKeyPlaceholder, String(localized: "Secret Access Key"))

        // Switch to Aliyun OSS (no stored credentials): uses OSS-specific label
        model.provider = .aliyunOSS
        await model.waitForStoredCredentialsRefresh()
        XCTAssertFalse(model.hasStoredCredentials)
        XCTAssertEqual(model.secretKeyPlaceholder, String(localized: "AccessKey Secret"))

        // Switch to S3 (has stored credentials): placeholder updates to "Stored in Keychain"
        model.provider = .s3
        await model.waitForStoredCredentialsRefresh()
        XCTAssertTrue(model.hasStoredCredentials)
        XCTAssertEqual(model.secretKeyPlaceholder, String(localized: "Stored in Keychain"))
        XCTAssertEqual(model.accessKeyPlaceholder, String(localized: "Stored in Keychain"))

        // Switch back to R2 (no stored credentials): immediately clears placeholder
        model.provider = .r2
        XCTAssertFalse(model.hasStoredCredentials)
        XCTAssertNotEqual(model.secretKeyPlaceholder, String(localized: "Stored in Keychain"))
        await model.waitForStoredCredentialsRefresh()
        XCTAssertFalse(model.hasStoredCredentials)
        XCTAssertEqual(model.secretKeyPlaceholder, String(localized: "Secret Access Key"))
    }

    func testRetestButtonGeometryMatches32ptContractAcrossFailureAndSuccessStates() {
        XCTAssertEqual(CloudShareWizardLayout.retestButtonHeight, 32)
        XCTAssertEqual(CloudShareWizardLayout.retestButtonCornerRadius, 7)
        XCTAssertEqual(CloudShareWizardLayout.retestButtonVerticalPadding, 8)
        XCTAssertEqual(CloudShareWizardLayout.retestButtonHorizontalPadding, 14)
        XCTAssertEqual(CloudShareWizardLayout.retestButtonIconSpacing, 6)

        for prominent in [true, false] {
            let host = NSHostingView(
                rootView: Button(action: {}) {
                    HStack(spacing: CloudShareWizardLayout.retestButtonIconSpacing) {
                        Image(systemName: "arrow.clockwise")
                        Text("Re-test")
                    }
                }
                .buttonStyle(CloudShareRetestButtonStyle(prominent: prominent))
            )
            host.layoutSubtreeIfNeeded()
            XCTAssertGreaterThanOrEqual(host.fittingSize.height, 32)
            XCTAssertLessThanOrEqual(host.fittingSize.height, 34)
        }
    }

    func testStep3CopySampleLinkCopiesPreviewLinkWithAdaptiveToastAndAllowsRetest() async throws {
        let (viewModel, suite) = try makeViewModel("step3Actions")
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        var testCalls = 0
        let store = CloudShareCredentialStore(
            hasCredentials: { _ in false },
            load: { _ in nil },
            save: { _, _, _ in }
        )
        let model = CloudShareWizardModel(
            prefilling: viewModel,
            credentialStore: store,
            connectionTester: { _, _, _, _, _, _, _ in
                testCalls += 1
                return .success(0.16)
            }
        )
        model.goNext()
        model.provider = .s3
        await model.waitForStoredCredentialsRefresh()
        model.region = "us-west-2"
        model.bucket = "done-bucket"
        model.accessKey = "AKIADONE"
        model.secretKey = "secret-done"
        model.urlPrefix = "https://cdn.example.com/"
        model.pathPrefix = "caps"

        await model.runConnectionTest()
        let saved = await model.save(to: viewModel, refreshCoordinator: {})
        XCTAssertTrue(saved)
        XCTAssertEqual(model.step, .done)

        // Copy Sample Link writes exact previewLink and requests `.adaptive` toast surface
        let pasteboard = NSPasteboard.withUniqueName()
        var presentedToast: (message: String, surface: ToastSurface)?
        model.copySampleLink(to: pasteboard) { message, surface in
            presentedToast = (message, surface)
        }
        XCTAssertEqual(pasteboard.string(forType: .string), "https://cdn.example.com/caps/2026-04-25-screenshot.png")
        XCTAssertEqual(pasteboard.string(forType: .string), model.previewLink)
        XCTAssertEqual(presentedToast?.surface, .adaptive)
        XCTAssertEqual(presentedToast?.message, String(localized: "Link copied to clipboard."))

        // Step 3 Re-test remains enabled on `.done` and runs connection test cleanly
        XCTAssertTrue(model.canTest)
        await model.runConnectionTest()
        XCTAssertEqual(testCalls, 2)
        XCTAssertEqual(model.testState, .success(roundTripSeconds: 0.16))
    }
}
