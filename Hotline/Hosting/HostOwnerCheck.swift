#if os(macOS)
import Foundation
import LocalAuthentication

/// Proving it's this Mac's owner at it, before something that takes your server's secrets off
/// it, or puts another in its place: Touch ID, an Apple Watch, or the Mac's login password, as
/// macOS asks for it, which Hotline never sees.
enum HostOwnerCheck {
  /// Asks, saying what for as macOS finishes "“Hotline” is trying to …", and gives back whether
  /// they proved it. A Mac with no login password has nothing to ask for, so it goes ahead, as it
  /// did before there was asking.
  @MainActor
  static func ask(_ reason: String) async -> Bool {
    let context = LAContext()
    var error: NSError?
    guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
      return error?.domain == LAErrorDomain && error?.code == LAError.Code.passcodeNotSet.rawValue
    }
    return (try? await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)) ?? false
  }
}
#endif
