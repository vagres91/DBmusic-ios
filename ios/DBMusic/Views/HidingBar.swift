import SwiftUI
import UIKit

// MARK: Top bar that hides while scrolling (like DotBase for iPhone 4.3)

/// The top bar slides away while you scroll a page down and comes back as soon as you scroll
/// up (or reach the top). Pages with a navigation bar use `.hidesNavBarOnScroll()`; Home pins its
/// logo row and reads the same scroll through `ScrollWatcher`.
extension View {
    func hidesNavBarOnScroll() -> some View { modifier(HidesNavBarOnScroll()) }
}

private struct HidesNavBarOnScroll: ViewModifier {
    /// Read here, under the page's .searchable: while you search, the bar (and the search field) stays.
    @Environment(\.isSearching) private var searching
    @State private var hidden = false

    func body(content: Content) -> some View {
        content
            .background(ScrollWatcher { s in
                if s.hidden != hidden { withAnimation(.easeOut(duration: 0.26)) { hidden = s.hidden } }
            })
            .toolbar(hidden && !searching ? .hidden : .automatic, for: .navigationBar)
            // A tab or page you come back to starts with the bar showing.
            .onAppear { hidden = false }
    }
}

/// What the page's scroll says about the bar.
struct BarScroll: Equatable {
    var hidden = false
    /// Close to the top: Home's bar has no background there, like the navigation bars.
    var atTop = true
}

/// Finds the scroll view (ScrollView or List) this is the background of and watches it.
/// Same rules as DotBase's topbar.js: small pages and the top always show the bar, moving more
/// than 6 points down hides it, more than 6 up brings it back, and for a moment after the bar
/// changes the jump of the page under it is not read as a scroll.
struct ScrollWatcher: UIViewRepresentable {
    var onChange: (BarScroll) -> Void

    func makeUIView(context: Context) -> FinderView {
        let v = FinderView()
        v.coordinator = context.coordinator
        v.isUserInteractionEnabled = false
        return v
    }

    func updateUIView(_ v: FinderView, context: Context) {
        context.coordinator.onChange = onChange
        v.lookSoon()
    }

    func makeCoordinator() -> Coordinator { Coordinator(onChange: onChange) }

    static func dismantleUIView(_ v: FinderView, coordinator: Coordinator) { coordinator.stop() }

    final class FinderView: UIView {
        weak var coordinator: Coordinator?
        private var tries = 0

        override func didMoveToWindow() {
            super.didMoveToWindow()
            tries = 0
            lookSoon()
        }

        func lookSoon() {
            guard window != nil, coordinator?.watching == nil else { return }
            DispatchQueue.main.async { [weak self] in self?.look() }
        }

        private func look() {
            guard let window, let coordinator, coordinator.watching == nil else { return }
            let mine = convert(bounds, to: window)
            var best: UIScrollView?
            var bestArea: CGFloat = 0
            var node: UIView? = superview
            var level = 0
            // The page's scroll view is next to this view in the hierarchy, not above it.
            while let n = node, level < 8, best == nil {
                for s in Self.scrollViews(in: n) {
                    let f = s.convert(s.bounds, to: window)
                    // Skip the sideways rows (Home's cards, Albums row) and anything far smaller than the page.
                    guard f.width >= mine.width * 0.9, f.height >= mine.height * 0.5 else { continue }
                    let i = f.intersection(mine)
                    let area = i.isNull ? 0 : i.width * i.height
                    if area > bestArea { bestArea = area; best = s }
                }
                node = n.superview
                level += 1
            }
            if let best {
                coordinator.watch(best)
            } else if tries < 10 {
                tries += 1
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.look() }
            }
        }

        private static func scrollViews(in v: UIView) -> [UIScrollView] {
            var out: [UIScrollView] = []
            for sub in v.subviews {
                if let s = sub as? UIScrollView { out.append(s) } else { out += scrollViews(in: sub) }
            }
            return out
        }
    }

    final class Coordinator {
        var onChange: (BarScroll) -> Void
        private(set) weak var watching: UIScrollView?
        private var token: NSKeyValueObservation?
        private var last: CGFloat?
        private var state = BarScroll()
        private var quietUntil: CFTimeInterval = 0

        init(onChange: @escaping (BarScroll) -> Void) { self.onChange = onChange }

        func watch(_ s: UIScrollView) {
            stop()
            watching = s
            token = s.observe(\.contentOffset, options: [.new]) { [weak self] s, _ in
                // KVO can call from inside UIKit's layout; tell SwiftUI on the next turn.
                DispatchQueue.main.async { self?.scrolled(s) }
            }
        }

        func stop() { token?.invalidate(); token = nil; watching = nil; last = nil }

        private func scrolled(_ s: UIScrollView) {
            let inset = s.adjustedContentInset
            let y = s.contentOffset.y + inset.top
            let room = s.contentSize.height + inset.top + inset.bottom - s.bounds.height
            let prev = last ?? y
            last = y
            var next = state
            next.atTop = y < 30
            if room < 140 || y < 30 {
                next.hidden = false
            } else if CACurrentMediaTime() >= quietUntil {
                if y - prev > 6 { next.hidden = true } else if y - prev < -6 { next.hidden = false }
            }
            guard next != state else { return }
            // The page grows or shrinks with the bar; don't read that as a scroll.
            if next.hidden != state.hidden { quietUntil = CACurrentMediaTime() + 0.34 }
            state = next
            onChange(next)
        }
    }
}

// MARK: Swipe back

/// SwiftUI turns off the swipe-from-the-edge back gesture while a page's navigation bar is hidden.
/// The bar now hides while scrolling, so keep the gesture on for pages pushed on a stack.
extension UINavigationController: UIGestureRecognizerDelegate {
    override open func viewDidLoad() {
        super.viewDidLoad()
        interactivePopGestureRecognizer?.delegate = self
    }

    public func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        g == interactivePopGestureRecognizer ? viewControllers.count > 1 : true
    }
}
