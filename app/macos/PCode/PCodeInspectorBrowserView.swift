import AppKit
import SwiftUI
import WebKit

/// Side-pane embedded browser tab for the Session Inspector.
struct PCodeInspectorBrowserView: View {
    @ObservedObject var store: PCodeInspectorBrowserStore

    var body: some View {
        VStack(spacing: 0) {
            toolbar

            Divider()

            if store.isWaitingForHuman || store.isPausedByUser {
                humanHandoffBanner
                Divider()
            }

            ZStack {
                PCodeBrowserWebViewContainer(webView: store.webView)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                if store.currentURLString.isEmpty && !store.isLoading {
                    emptyStateOverlay
                }
            }
            .overlay(
                RoundedRectangle(cornerRadius: 0)
                    .stroke(borderColor, lineWidth: borderWidth)
                    .allowsHitTesting(false)
            )

            if store.errorCount > 0 {
                Divider()
                consoleFooter
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var borderColor: Color {
        if store.isWaitingForHuman || store.isPausedByUser {
            return .orange.opacity(0.85)
        }
        if store.isAgentDriving {
            return .accentColor.opacity(0.8)
        }
        return .clear
    }

    private var borderWidth: CGFloat {
        (store.isWaitingForHuman || store.isPausedByUser || store.isAgentDriving) ? 2 : 0
    }

    private var toolbar: some View {
        HStack(spacing: 6) {
            Button(action: store.goBack) {
                Image(systemName: "chevron.left")
                    .font(.system(size: 11, weight: .medium))
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.plain)
            .disabled(!store.canGoBack)
            .help("Back")

            Button(action: store.goForward) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .medium))
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.plain)
            .disabled(!store.canGoForward)
            .help("Forward")

            Button(action: store.reloadOrStop) {
                Image(systemName: store.isLoading ? "xmark" : "arrow.clockwise")
                    .font(.system(size: 11, weight: .medium))
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.plain)
            .help(store.isLoading ? "Stop loading" : "Reload")

            ZStack(alignment: .leading) {
                if store.addressBarText.isEmpty {
                    Text("Enter URL (e.g. localhost:3000)")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .allowsHitTesting(false)
                }
                TextField("", text: $store.addressBarText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 11.5))
                    .lineLimit(1)
                    .onSubmit {
                        store.loadAddressBar()
                    }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(Color.primary.opacity(0.06))
            )

            if !store.credentialProviders.isEmpty {
                fillButton
            }

            if store.isWaitingForHuman || store.isPausedByUser {
                Button("Resume Agent") {
                    store.resumeAgent()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .tint(.orange)
            } else {
                Button {
                    store.takeControl()
                } label: {
                    HStack(spacing: 4) {
                        if store.isAgentDriving {
                            Circle()
                                .fill(Color.accentColor)
                                .frame(width: 6, height: 6)
                        }
                        Text(store.isAgentDriving ? "Pause" : "Take Control")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(Color.primary.opacity(0.08))
                    )
                }
                .buttonStyle(.plain)
                .help("Pause agent browser actions while you interact with the page")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
    }

    private var humanHandoffBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "hand.raised.fill")
                .font(.system(size: 12))
                .foregroundStyle(.orange)

            VStack(alignment: .leading, spacing: 2) {
                Text(store.humanHandoffReason ?? "Agent paused. Interact with the page, then click Resume Agent.")
                    .font(.system(size: 11.5))
                    .lineLimit(2)
                if let status = store.fillStatus {
                    Text(status)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if store.pageHasLoginForm && !store.credentialProviders.isEmpty {
                Button {
                    store.beginFill()
                } label: {
                    Label(fillLabel, systemImage: "key.fill")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(store.isFetchingCredentials)
            }

            Button("Resume Agent") {
                store.resumeAgent()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .tint(.orange)

            Button("Cancel") {
                store.cancelHumanHandoff()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Color.orange.opacity(0.12))
    }

    private var fillLabel: String {
        store.credentialProviders.count == 1
            ? "Fill from \(store.credentialProviders[0].displayName)"
            : "Fill"
    }

    private var fillButton: some View {
        Button {
            store.beginFill()
        } label: {
            Group {
                if store.isFetchingCredentials {
                    ProgressView()
                        .controlSize(.mini)
                } else {
                    Image(systemName: "key.fill")
                        .font(.system(size: 11, weight: .medium))
                }
            }
            .frame(width: 22, height: 22)
        }
        .buttonStyle(.plain)
        .disabled(!store.canFill)
        .contextMenu {
            if store.credentialProviders.contains(.bitwarden) {
                Button("Forget Bitwarden Touch ID Unlock") {
                    store.forgetBitwardenTouchID()
                }
            }
        }
        .help(fillLabel + " (pauses the agent; it never sees the filled values)")
        .popover(
            isPresented: Binding(
                get: { !store.credentialChoices.isEmpty },
                set: { if !$0 { store.dismissCredentialChoices() } }
            ),
            arrowEdge: .bottom
        ) {
            credentialPicker
        }
    }

    private var credentialPicker: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Choose a login")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
                .padding(.bottom, 2)
            ForEach(store.credentialChoices) { item in
                Button {
                    store.chooseCredential(item)
                } label: {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(item.title)
                            .font(.system(size: 12, weight: .medium))
                            .lineLimit(1)
                        Text(item.username.isEmpty
                            ? item.provider.displayName
                            : "\(item.username) · \(item.provider.displayName)")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(8)
        .frame(width: 260)
    }

    private var emptyStateOverlay: some View {
        VStack(spacing: 8) {
            Image(systemName: "globe")
                .font(.system(size: 26, weight: .light))
                .foregroundStyle(.secondary)
            Text("Embedded Browser")
                .font(.system(size: 13, weight: .semibold))
            Text("Enter a URL above or run `/browser pane` so the agent can drive this pane.")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 260)
        }
        .padding(20)
        .allowsHitTesting(false)
    }

    private var consoleFooter: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 10.5))
                .foregroundStyle(.red)
            Text("\(store.errorCount) console / network \(store.errorCount == 1 ? "error" : "errors")")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Spacer()
            Button("Clear") {
                store.clearConsole()
            }
            .buttonStyle(.plain)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
    }
}

/// Hosts the pane's persistent `WKWebView` without recreating it on SwiftUI view updates.
private struct PCodeBrowserWebViewContainer: NSViewRepresentable {
    let webView: WKWebView

    func makeNSView(context: Context) -> NSView {
        let container = NSView(frame: .zero)
        attach(webView, to: container)
        return container
    }

    func updateNSView(_ container: NSView, context: Context) {
        if webView.superview !== container {
            attach(webView, to: container)
        }
    }

    private func attach(_ webView: WKWebView, to container: NSView) {
        webView.removeFromSuperview()
        webView.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(webView)
        NSLayoutConstraint.activate([
            webView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            webView.topAnchor.constraint(equalTo: container.topAnchor),
            webView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
    }
}
