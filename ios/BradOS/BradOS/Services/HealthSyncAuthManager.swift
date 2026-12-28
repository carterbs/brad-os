import Foundation
import FirebaseAuth
import FirebaseCore

/// Owner sign-in for Apple Health history. Accounts are provisioned externally;
/// there is deliberately no signup flow and no credential storage in BradOS.
@MainActor
final class HealthSyncAuthManager: ObservableObject {
    @Published private(set) var isSignedIn = false
    @Published private(set) var email: String?
    @Published private(set) var uid: String?
    @Published private(set) var isWorking = false
    @Published var error: String?

    init() {
        if SyntheticQAConfiguration.isEnabled {
            isSignedIn = true
            email = "synthetic@qa.invalid"
            uid = "synthetic-owner"
            return
        }
        refresh()
    }

    private var canUseFirebaseAuth: Bool {
        !SyntheticQAConfiguration.isEnabled && FirebaseApp.app() != nil
    }

    func refresh() {
        guard canUseFirebaseAuth else {
            isSignedIn = false
            email = nil
            uid = nil
            return
        }
        let user = Auth.auth().currentUser
        isSignedIn = user != nil
        email = user?.email
        uid = user?.uid
    }

    func signIn(email: String, password: String) async {
        guard canUseFirebaseAuth else {
            error = "Account sign-in is unavailable in this build"
            return
        }
        let trimmedEmail = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedEmail.isEmpty, !password.isEmpty else {
            error = "Enter the provisioned account email and password"
            return
        }
        isWorking = true
        error = nil
        defer { isWorking = false }
        do {
            let result = try await Auth.auth().signIn(withEmail: trimmedEmail, password: password)
            isSignedIn = true
            self.email = result.user.email
            self.uid = result.user.uid
        } catch {
            self.error = "Sign-in failed. Check the provisioned account credentials."
        }
    }

    func signOut() {
        guard canUseFirebaseAuth else {
            isSignedIn = false
            email = nil
            uid = nil
            return
        }
        do {
            try Auth.auth().signOut()
        } catch {
            self.error = "Sign-out failed"
        }
        refresh()
    }
}
