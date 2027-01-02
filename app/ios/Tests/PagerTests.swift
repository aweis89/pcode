import SwiftUI
import Testing
import UIKit

@testable import PcodeMobile

@MainActor struct PagerTests {
    private struct Item: Identifiable { let id: Int }

    /// Pushed in a sheet, as a diff is.
    private struct Host: View {
        @State private var current = 0
        @State private var path: [Int] = []
        private let items = (0..<3).map { Item(id: $0) }

        var body: some View {
            Color.clear.sheet(isPresented: .constant(true)) {
                NavigationStack(path: $path) {
                    Button("Open") { path = [1] }
                        .navigationDestination(for: Int.self) { _ in
                            Pager(items: items, current: $current) { _, _ in
                                ScrollView { Text("Top").frame(maxWidth: .infinity, minHeight: 2000, alignment: .top) }
                            }
                            .navigationTitle("Pages")
                            .navigationBarTitleDisplayMode(.inline)
                            .toolbar { PagerControls(items: items, current: $current) }
                        }
                }
                .task {
                    try? await Task.sleep(for: .milliseconds(800))
                    path = [1]
                }
            }
        }
    }

    private func views<Kind: UIView>(_ kind: Kind.Type, in view: UIView) -> [Kind] {
        ((view as? Kind).map { [$0] } ?? []) + view.subviews.flatMap { views(kind, in: $0) }
    }

    /// A pushed scroll view kept the insets it had on the way in, and the top of a diff was
    /// under the title bar.
    @Test func aPageStartsBelowTheBar() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: Host())
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        var pages: [UIScrollView] = []
        for _ in 0..<500 where pages.isEmpty {
            try await Task.sleep(for: .milliseconds(20))
            pages = views(UIScrollView.self, in: window).filter { $0.contentSize.height >= 2000 }
        }
        try await Task.sleep(for: .seconds(1))
        // The one showing, and the next one ready beside it.
        #expect(pages.count == 2)
        let bar = try #require(views(UINavigationBar.self, in: window).last)
        for page in pages {
            let top = page.convert(CGPoint.zero, to: window).y
            #expect(top >= bar.convert(bar.bounds, to: window).maxY - 1, "starts at \(top)")
        }
    }

    private struct Row: View {
        @State private var current = 2
        var body: some View {
            Pager(items: (0..<5).map { Item(id: $0) }, current: $current) { item, _ in Text("\(item.id)") }
        }
    }

    @Test func aNewWidthKeepsThePage() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: Row().ignoresSafeArea())
        window.rootViewController = UIViewController()
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        window.rootViewController?.view.addSubview(host.view)
        for width in [300.0, 600, 350] {
            host.view.frame = CGRect(x: 0, y: 0, width: width, height: 400)
            try await Task.sleep(for: .milliseconds(700))
            let pages = try #require(views(UIScrollView.self, in: host.view).first)
            #expect(abs(pages.contentOffset.x - 2 * width) < 1, "at \(pages.contentOffset.x) of \(width)")
        }
    }

    @Observable @MainActor final class List {
        var ids = [1, 2, 3, 4]
        var current = 3
    }

    private struct Listed: View {
        @Bindable var list: List
        var body: some View {
            Pager(items: list.ids.map { Item(id: $0) }, current: $list.current) { item, _ in Text("\(item.id)") }
        }
    }

    @Test func pagesThatComeAndGoBeforeItKeepThePage() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        let list = List()
        window.rootViewController = UIHostingController(rootView: Listed(list: list).ignoresSafeArea())
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        for ids in [[1, 2, 3, 4], [0, 1, 2, 3, 4], [2, 3, 4], [3, 4]] {
            list.ids = ids
            try await Task.sleep(for: .milliseconds(700))
            let pages = try #require(views(UIScrollView.self, in: window).first)
            let place = try #require(ids.firstIndex(of: 3))
            #expect(list.current == 3)
            #expect(abs(pages.contentOffset.x - CGFloat(place) * window.bounds.width) < 1, "\(ids) at \(pages.contentOffset.x)")
        }
    }
}
