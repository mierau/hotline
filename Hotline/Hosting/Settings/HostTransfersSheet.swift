#if os(macOS)
import SwiftUI

/// What's being downloaded and uploaded now: what, by whom, how far along, and how fast, each with a
/// way to end it.
struct HostTransfersSheet: View {
  let host: ServerHost

  @Environment(\.dismiss) private var dismiss
  /// How fast each is going, in bytes a second, from how much more had gone each time they were
  /// looked at.
  @State private var speeds: [Int: Double] = [:]
  @State private var lastLooked: [Int: (done: Int64, at: ContinuousClock.Instant)] = [:]

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HostSheetHeader(title: "Transfers", explanation: "Downloads and uploads going now. An upload that's ended can be picked up again.")
      Group {
        if self.host.transfers.isEmpty {
          Text(self.host.isRunning ? "Nothing's being downloaded or uploaded." : "Your server is off.")
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
          List(self.host.transfers) { transfer in
            HostTransferRow(transfer: transfer, speed: self.speeds[transfer.id]) {
              Task {
                await self.host.cancel(transfer)
              }
            }
          }
          .listStyle(.inset)
        }
      }
      .frame(height: 240)
    }
    .padding(20)
    .frame(width: 460)
    .toolbar {
      ToolbarItem(placement: .confirmationAction) {
        Button("Done") {
          self.dismiss()
        }
      }
    }
    .task {
      while !Task.isCancelled {
        await self.host.refreshTransfers()
        self.measure()
        try? await Task.sleep(for: .milliseconds(500))
      }
    }
  }

  /// How fast each is going since it was last looked at, smoothed, so it doesn't jump about.
  private func measure() {
    let now = ContinuousClock.now
    var speeds: [Int: Double] = [:]
    var looked: [Int: (done: Int64, at: ContinuousClock.Instant)] = [:]
    for transfer in self.host.transfers {
      looked[transfer.id] = (transfer.done, now)
      guard let last = self.lastLooked[transfer.id] else {
        continue
      }
      let elapsed = now - last.at
      let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
      guard seconds > 0 else {
        continue
      }
      let speed = Double(max(0, transfer.done - last.done)) / seconds
      speeds[transfer.id] = self.speeds[transfer.id].map { $0 * 0.6 + speed * 0.4 } ?? speed
    }
    self.speeds = speeds
    self.lastLooked = looked
  }
}

/// One download or upload: its name and who it's for, how far along it is, and how fast it's going.
private struct HostTransferRow: View {
  let transfer: HotlineServerTransfer
  let speed: Double?
  let cancel: () -> Void

  var body: some View {
    HStack(spacing: 10) {
      Image(systemName: self.transfer.direction == .download ? "arrow.down.circle.fill" : "arrow.up.circle.fill")
        .font(.title2)
        .foregroundStyle(self.transfer.direction == .download ? AnyShapeStyle(.blue) : AnyShapeStyle(.green))
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 3) {
        HStack(spacing: 4) {
          if self.transfer.isFolder {
            Image(systemName: "folder.fill")
              .foregroundStyle(.secondary)
              .accessibilityHidden(true)
          }
          Text(self.name)
            .lineLimit(1)
            .truncationMode(.middle)
        }
        ProgressView(value: self.fraction)
          .progressViewStyle(.linear)
        Text(self.details)
          .font(.caption)
          .foregroundStyle(.secondary)
          .lineLimit(1)
      }
      Button("Cancel", systemImage: "xmark.circle.fill", action: self.cancel)
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .foregroundStyle(.secondary)
        .help("Stop This Transfer")
    }
    .padding(.vertical, 4)
    .accessibilityElement(children: .combine)
  }

  /// The last part of its path, as it's named in the shared folder.
  private var name: String {
    self.transfer.path.split(separator: "/").last.map(String.init) ?? self.transfer.path
  }

  private var fraction: Double {
    guard self.transfer.size > 0 else {
      return 0
    }
    return min(1, Double(self.transfer.done) / Double(self.transfer.size))
  }

  /// Who it's for, how much of it's gone, and how fast: "Ada · 2 MB of 10 MB · 1.2 MB/s".
  private var details: String {
    var parts = [self.transfer.personName.isEmpty ? "Someone" : self.transfer.personName]
    let done = self.transfer.done.formatted(.byteCount(style: .file))
    parts.append(self.transfer.size > 0 ? "\(done) of \(self.transfer.size.formatted(.byteCount(style: .file)))" : done)
    if let speed = self.speed, speed > 0 {
      parts.append(Int64(speed).formatted(.byteCount(style: .file)) + "/s")
    }
    return parts.joined(separator: " · ")
  }
}
#endif
