#if os(macOS)
import Dispatch
import Foundation
import Synchronization

/// Where a server's work runs: on queues of its own, at a lower priority than the app around it, so
/// nothing it does, however busy it gets or however hard it's pushed, takes time from the app.
///
/// Swift's tasks otherwise share one pool of threads with everything else in the app. The server
/// actor runs on its own queue, as its executor; its tasks prefer `executor`, which the sockets
/// they read and write then run on too; and anything that takes real time, like a password's
/// hash, which is slow on purpose, runs on a queue that only takes a couple at once.
///
/// A task made with `Task { }` inside one of the server's doesn't keep its preference, so every
/// task in the server is made with `HotlineServerWork.task`.
public enum HotlineServerWork {
  /// For the server's tasks, and what they call that doesn't have a queue of its own.
  static let executor = HotlineServerExecutor(label: "Hotline Server Work")

  /// Starts a task on the server's own threads.
  @discardableResult
  public static func task<T: Sendable>(_ operation: sending @escaping () async -> T) -> Task<T, Never> {
    Task(executorPreference: self.executor, operation: operation)
  }

  /// Runs blocking work, like reading or writing files, on the server's threads, and gives back
  /// what it made.
  public static func run<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
      self.executor.queue.async {
        continuation.resume(with: Result { try work() })
      }
    }
  }

  /// Runs work in a shared folder that someone asked for, a few at a time, so however much is
  /// asked of it, as listings of huge folders, it can't take every thread the server has.
  public static func inFolder<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
    try await self.folders.run(work)
  }

  private static let folders = HotlineServerFolderWork()

  /// Works out a password's hash, or checks one, two at a time at most, whoever's asking.
  /// Nil when too many are already waiting, as in a flood of logins, which are then turned away
  /// rather than queued without end.
  static func hash<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T? {
    await self.hashing.run(work)
  }

  private static let hashing = HotlineServerHashing()
}

/// Work on an actor that has to happen one piece at a time, though it waits partway through, as
/// changes to accounts do, or starting and stopping, so each sees all of what the one before it
/// did, and none can slip in between another's check and its change.
final class HotlineServerTurns {
  private var busy = false
  private var waiting: [CheckedContinuation<Void, Never>] = []

  /// Runs `work` once everything that asked before it is done.
  func take<T>(isolation: isolated any Actor, _ work: () async throws -> T) async rethrows -> T {
    if self.busy {
      await withCheckedContinuation { self.waiting.append($0) }
    } else {
      self.busy = true
    }
    defer {
      if self.waiting.isEmpty {
        self.busy = false
      } else {
        // Its turn passes straight to the next.
        self.waiting.removeFirst().resume()
      }
    }
    return try await work()
  }
}

/// A task executor backed by a concurrent queue of its own, at utility priority.
final class HotlineServerExecutor: TaskExecutor, @unchecked Sendable {
  let queue: DispatchQueue

  init(label: String) {
    self.queue = DispatchQueue(label: label, qos: .utility, attributes: .concurrent)
  }

  func enqueue(_ job: consuming ExecutorJob) {
    let job = UnownedJob(job)
    let executor = self.asUnownedTaskExecutor()
    self.queue.async {
      job.runSynchronously(on: executor)
    }
  }
}

/// Work in a shared folder, a few at a time.
final class HotlineServerFolderWork: @unchecked Sendable {
  private let queue = OperationQueue()

  init(atOnce: Int = 4) {
    self.queue.name = "Hotline Server Folders"
    self.queue.maxConcurrentOperationCount = atOnce
    self.queue.qualityOfService = .utility
  }

  func run<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
      self.queue.addOperation {
        continuation.resume(with: Result { try work() })
      }
    }
  }
}

/// Password hashes, a couple at a time, with only so many waiting.
final class HotlineServerHashing: @unchecked Sendable {
  private let queue = OperationQueue()
  /// How many can be at it or waiting for their turn before more are turned away.
  private let maxWaiting: Int
  /// How many are at it or waiting, counted as each is let in, so a burst can't all be let in
  /// before any is counted, as it could by the queue's own count.
  private let admitted = Mutex(0)

  init(atOnce: Int = 2, maxWaiting: Int = 32) {
    self.queue.name = "Hotline Server Passwords"
    self.queue.maxConcurrentOperationCount = atOnce
    self.queue.qualityOfService = .utility
    self.maxWaiting = maxWaiting
  }

  func run<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T? {
    let isAdmitted = self.admitted.withLock { admitted in
      guard admitted < self.maxWaiting else {
        return false
      }
      admitted += 1
      return true
    }
    guard isAdmitted else {
      return nil
    }
    return await withCheckedContinuation { continuation in
      self.queue.addOperation {
        let result = work()
        self.admitted.withLock { $0 -= 1 }
        continuation.resume(returning: result)
      }
    }
  }
}
#endif
