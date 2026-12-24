import Foundation

/// A screen that finishes a sign-in and hands control back when the process
/// completes (the sync following a fresh sign-in has ended).
protocol SyncSigninDelegate: AnyObject {
    func signingProcessCompleted()
}
