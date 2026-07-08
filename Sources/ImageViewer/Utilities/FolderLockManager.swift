import Foundation
import LocalAuthentication

final class FolderLockManager {
	static let shared = FolderLockManager()
	private init() {}

	private let udKey = "lockedFolderPaths"

	var lockedPaths: Set<String> {
		Set(UserDefaults.standard.stringArray(forKey: udKey) ?? [])
	}

	func isLocked(_ url: URL) -> Bool {
		lockedPaths.contains(url.path)
	}

	func lock(_ url: URL) {
		var paths = lockedPaths
		paths.insert(url.path)
		UserDefaults.standard.set(Array(paths), forKey: udKey)
	}

	func unlock(_ url: URL) {
		var paths = lockedPaths
		paths.remove(url.path)
		UserDefaults.standard.set(Array(paths), forKey: udKey)
	}

	var biometricsAvailable: Bool {
		let ctx = LAContext()
		var error: NSError?
		return ctx.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error)
	}

	// NOTE (security triage, CWE-287): The stronger remediation is to bind this check
	// to a Secure Enclave / biometric-protected Keychain item so a successful auth releases
	// a cryptographic secret rather than trusting a boolean. That requires a
	// `keychain-access-groups` entitlement backed by a real signing identity. This app ships
	// as an unsigned local SwiftPM build, where creating a user-presence-protected Keychain
	// item fails with errSecMissingEntitlement (verified). The folder lock is a convenience
	// privacy gate over locally-readable image folders, not a cryptographic data boundary,
	// so `deviceOwnerAuthentication` (with system passcode fallback) is the appropriate and
	// only viable user-presence API here. Hardened below with a fresh, non-reusable context.
	func authenticate(for url: URL, reason: String) async -> Bool {
		let context = LAContext()
		// Force a live prompt every time; never reuse a recent unlock's grace period.
		context.touchIDAuthenticationAllowableReuseDuration = 0
		var nsError: NSError?
		let policy = LAPolicy.deviceOwnerAuthentication
		guard context.canEvaluatePolicy(policy, error: &nsError) else { return false }
		let success = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
			context.evaluatePolicy(policy, localizedReason: reason) { success, _ in
				continuation.resume(returning: success)
			}
		}
		context.invalidate()
		return success
	}
}
