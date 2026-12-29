import Combine
import Foundation

enum WatchAppDestination: Hashable, Sendable {
    case overview
    case day(localDate: String)
    case lift(source: String, activityID: String, localDate: String)
    case ride(source: String, activityID: String, localDate: String)
    case scheduleStatus
    case activeWorkout
}

struct WatchRouteResolution: Equatable, Sendable {
    let destination: WatchAppDestination
    let notice: String?

    init(destination: WatchAppDestination, notice: String? = nil) {
        self.destination = destination
        self.notice = notice
    }
}

@MainActor
final class WatchNavigationModel: ObservableObject {
    @Published var path: [WatchAppDestination] = []
    @Published private(set) var routeNotice: String?
    @Published private(set) var isRestored = false

    private var pendingURL: URL?
    private var routeResolver: (@MainActor (URL) -> WatchRouteResolution?)?

    var destination: WatchAppDestination {
        path.last ?? .overview
    }

    func configure(routeResolver: @escaping @MainActor (URL) -> WatchRouteResolution?) {
        self.routeResolver = routeResolver
        applyPendingRouteIfReady()
    }

    func restore() {
        isRestored = true
        applyPendingRouteIfReady()
    }

    func open(_ url: URL?) {
        guard let url else { return }
        pendingURL = url
        applyPendingRouteIfReady()
    }

    func push(_ destination: WatchAppDestination) {
        guard destination != .overview, destination != .activeWorkout else { return }
        guard path.last != destination else { return }
        path.append(destination)
    }

    func showOverview() {
        if !path.isEmpty {
            path = []
        }
        clearRouteNotice()
    }

    func clearRouteNotice() {
        if routeNotice != nil {
            routeNotice = nil
        }
    }

    private func applyPendingRouteIfReady() {
        guard isRestored, let routeResolver, let url = pendingURL else { return }
        pendingURL = nil
        guard let resolution = routeResolver(url) else { return }
        apply(resolution)
    }

    private func apply(_ resolution: WatchRouteResolution) {
        if destination != resolution.destination {
            switch resolution.destination {
            case .overview, .activeWorkout:
                if !path.isEmpty {
                    path = []
                }
            default:
                path = [resolution.destination]
            }
        }
        if routeNotice != resolution.notice {
            routeNotice = resolution.notice
        }
    }
}
