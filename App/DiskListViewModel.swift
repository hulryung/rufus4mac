import Foundation
import Combine
import DiskDiscovery

@MainActor
final class DiskListViewModel: ObservableObject {
    @Published var disks: [DiskInfo] = []
    @Published var selected: DiskInfo?

    func refresh() {
        let found = DiskDiscovery.removableDisks()
        disks = found
        // Keep the selection, but use the new value because volume names can change.
        if let sel = selected { selected = found.first { $0 == sel } }
    }
}
