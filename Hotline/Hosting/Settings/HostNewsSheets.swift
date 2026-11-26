#if os(macOS)
import SwiftUI

// MARK: - Articles

/// An article, as the News page shows it, as a post on the board is: who posted it, and when,
/// across its top, then its title and what it says, drawn as the server window draws articles,
/// words that are hidden from everyone shown to you, with the way to delete it, with its replies.
struct HostNewsArticleSheet: View {
  let host: ServerHost
  let topic: HotlineServerNewsItem
  let article: HotlineServerNewsArticle
  let delete: () -> Void

  @Environment(\.dismiss) private var dismiss
  /// What it says, once it's read.
  @State private var text: String?
  @State private var confirmingDelete = false

  /// How far in its words are from its edges, as a post's are.
  private static let inset = NSSize(width: 20, height: 16)

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      HStack(spacing: 8) {
        Text(self.article.poster)
          .fontWeight(.semibold)
          .lineLimit(1)
          .truncationMode(.tail)
        Spacer(minLength: 8)
        Text(self.article.posted.formatted(date: .abbreviated, time: .shortened))
          .foregroundStyle(.secondary)
          .lineLimit(1)
      }
      .padding(.vertical, 12)
      .padding(.horizontal, Self.inset.width)
      .serverBackground(.postHeader)

      ScrollView(.vertical) {
        VStack(alignment: .leading, spacing: 8) {
          Text(self.article.titleText)
            .font(.title3.weight(.semibold))
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
          if let text = self.text {
            MarkdownText(text: text, hidesWords: false)
              .frame(maxWidth: .infinity, alignment: .leading)
          } else {
            ProgressView()
              .controlSize(.small)
          }
        }
        .padding(.horizontal, Self.inset.width)
        .padding(.vertical, Self.inset.height)
        .frame(maxWidth: .infinity, alignment: .leading)
      }
    }
    .serverBackground(.post)
    .frame(width: 480, height: 380)
    .task {
      self.text = await self.host.newsArticle(in: self.topic.id, number: self.article.number)?.text ?? ""
    }
    .toolbar {
      ToolbarItem(placement: .destructiveAction) {
        Button("Delete…", role: .destructive) {
          self.confirmingDelete = true
        }
      }
      ToolbarItem(placement: .confirmationAction) {
        Button("Done") {
          self.dismiss()
        }
      }
    }
    .alert("Delete “\(self.article.titleText)”?", isPresented: self.$confirmingDelete) {
      Button("Delete", role: .destructive) {
        self.delete()
        self.dismiss()
      }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text("Its replies are deleted too. This can't be undone.")
    }
  }
}

#endif
