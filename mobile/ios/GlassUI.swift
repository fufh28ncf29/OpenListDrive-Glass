import SwiftUI
import UIKit
import QuickLook

// MARK: - Apple Liquid Glass Design System (iOS 26/27 native `.glassEffect()` + iOS 17–18 translucent fallback)

struct LiquidGlassCardModifier: ViewModifier {
    var cornerRadius: CGFloat = 20

    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            content
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        } else {
            fallback(content)
        }
        #else
        fallback(content)
        #endif
    }

    private func fallback(_ content: Content) -> some View {
        content
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(
                        LinearGradient(
                            colors: [Color.white.opacity(0.45), Color.white.opacity(0.10)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 0.75
                    )
            )
            .shadow(color: Color.black.opacity(0.10), radius: 14, x: 0, y: 6)
    }
}

struct LiquidGlassCapsuleModifier: ViewModifier {
    var interactive: Bool = true

    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            if interactive {
                content.glassEffect(.regular.interactive(), in: Capsule())
            } else {
                content.glassEffect(.regular, in: Capsule())
            }
        } else {
            fallback(content)
        }
        #else
        fallback(content)
        #endif
    }

    private func fallback(_ content: Content) -> some View {
        content
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(Color.white.opacity(0.35), lineWidth: 0.75)
            )
            .shadow(color: Color.black.opacity(0.14), radius: 10, x: 0, y: 4)
    }
}

struct LiquidGlassCircleModifier: ViewModifier {
    var interactive: Bool = true

    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            if interactive {
                content.glassEffect(.regular.interactive(), in: Circle())
            } else {
                content.glassEffect(.regular, in: Circle())
            }
        } else {
            fallback(content)
        }
        #else
        fallback(content)
        #endif
    }

    private func fallback(_ content: Content) -> some View {
        content
            .background(.ultraThinMaterial, in: Circle())
            .overlay(Circle().strokeBorder(Color.white.opacity(0.35), lineWidth: 0.75))
            .shadow(color: Color.black.opacity(0.14), radius: 8, x: 0, y: 3)
    }
}

extension View {
    func liquidGlassCard(cornerRadius: CGFloat = 20) -> some View {
        modifier(LiquidGlassCardModifier(cornerRadius: cornerRadius))
    }

    func liquidGlassCapsule(interactive: Bool = true) -> some View {
        modifier(LiquidGlassCapsuleModifier(interactive: interactive))
    }

    func liquidGlassCircle(interactive: Bool = true) -> some View {
        modifier(LiquidGlassCircleModifier(interactive: interactive))
    }
}

/// Subtle luminous ambient canvas inspired by Apple iOS 26/27 Liquid Glass surfaces.
struct AmbientGlassBackdrop: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ZStack {
            Color(uiColor: .systemGroupedBackground)
            RadialGradient(
                colors: [
                    Color.blue.opacity(colorScheme == .dark ? 0.16 : 0.08),
                    Color.clear
                ],
                center: .topLeading,
                startRadius: 20,
                endRadius: 420
            )
            RadialGradient(
                colors: [
                    Color.cyan.opacity(colorScheme == .dark ? 0.12 : 0.06),
                    Color.clear
                ],
                center: .bottomTrailing,
                startRadius: 10,
                endRadius: 380
            )
        }
        .ignoresSafeArea()
    }
}

// MARK: - Native UIKit Share Sheet & Quick Look Wrappers

struct ShareItem: Identifiable {
    let id = UUID()
    let url: URL
}

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let vc = UIActivityViewController(activityItems: items, applicationActivities: nil)
        if let pop = vc.popoverPresentationController,
           let windowScene = UIApplication.shared.connectedScenes.first as? UIWindowScene,
           let rootView = windowScene.windows.first?.rootViewController?.view {
            pop.sourceView = rootView
            pop.sourceRect = CGRect(x: rootView.bounds.midX, y: rootView.bounds.maxY - 60, width: 1, height: 1)
            pop.permittedArrowDirections = []
        }
        return vc
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

/// Native iOS document picker for selecting local files to upload directly to any OpenList cloud drive.
struct DocumentUploadPicker: UIViewControllerRepresentable {
    var allowsMultiple: Bool = true
    let onPick: ([URL]) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onPick: onPick) }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
        picker.allowsMultipleSelection = allowsMultiple
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: ([URL]) -> Void
        init(onPick: @escaping ([URL]) -> Void) { self.onPick = onPick }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            onPick(urls)
        }
    }
}

struct QuickLookSheet: UIViewControllerRepresentable {
    let url: URL

    func makeCoordinator() -> Coordinator { Coordinator(url: url) }

    func makeUIViewController(context: Context) -> UINavigationController {
        let ql = QLPreviewController()
        ql.dataSource = context.coordinator
        let nav = UINavigationController(rootViewController: ql)
        return nav
    }

    func updateUIViewController(_ uiViewController: UINavigationController, context: Context) {}

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        let url: URL
        init(url: URL) { self.url = url }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
            url as NSURL
        }
    }
}

/// Reusable floating Liquid Glass download progress pill.
struct DownloadProgressBanner: View {
    let fileName: String
    let progress: Double
    let onCancel: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            ProgressView(value: progress)
                .progressViewStyle(.circular)
                .tint(.accentColor)
            VStack(alignment: .leading, spacing: 2) {
                Text("正在下载 \(fileName)")
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                Text("\(Int((progress * 100).rounded()))%")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Button(action: onCancel) {
                Image(systemName: "xmark.circle.fill")
                    .font(.title3)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .liquidGlassCapsule(interactive: false)
        .padding(.horizontal, 20)
    }
}

/// Reusable async thumbnail tile with smooth fade-in and graceful file-type fallback.
struct RemoteThumbImage: View {
    let item: Entry
    let drive: Drive
    var allowFull: Bool = true
    var budgetMB: Int = 256
    var contentMode: ContentMode = .fill
    var onRatio: ((CGFloat) -> Void)? = nil

    @State private var image: UIImage?
    @State private var failed = false

    var body: some View {
        ZStack {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: contentMode)
                    .transition(.opacity.animation(.easeOut(duration: 0.18)))
            } else {
                Rectangle()
                    .fill(Color(uiColor: .secondarySystemFill))
                if failed {
                    Image(systemName: item.video ? "film" : "photo")
                        .font(.title3)
                        .foregroundStyle(.secondary.opacity(0.6))
                } else {
                    ProgressView().controlSize(.mini).tint(.secondary)
                }
            }
        }
        .task(id: "\(drive.siteID)|\(item.key)|\(allowFull)") {
            failed = false
            do {
                let result = try await Images.shared.loadThumb(item, drive: drive, allowFull: allowFull, budgetMB: budgetMB)
                try Task.checkCancellation()
                image = result
                if result.size.height > 0 { onRatio?(result.size.width / result.size.height) }
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
    }
}

// Keep search inside the detail column. A navigation-bar search item may move
// between the tab bar and sidebar as iPad windows change size.
struct DriveSearchField: View {
    @Binding var text: String
    let prompt: String
    var submit: () -> Void = {}
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .onTapGesture { focused = true }
            TextField(prompt, text: $text)
                .textFieldStyle(.plain)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused($focused)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
                .simultaneousGesture(TapGesture().onEnded { focused = true })
                .accessibilityLabel(prompt)
                .submitLabel(.search)
                .onSubmit { focused = false; submit() }
            if !text.isEmpty {
                Button { text = ""; focused = true } label: {
                    Image(systemName: "xmark.circle.fill").frame(width: 44, height: 44)
                }
                .accessibilityLabel("清空搜索")
                .buttonStyle(.plain)
            }
        }
        .padding(.leading, 12)
        .background(Color(uiColor: .secondarySystemFill), in: RoundedRectangle(cornerRadius: 13))
        .padding(.horizontal, 14)
        .padding(.vertical, 4)
        .background(.regularMaterial)
    }
}
