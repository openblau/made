import SwiftUI
import WidgetKit

@main
struct PilotWidgetsBundle: WidgetBundle {
    var body: some Widget {
        ActionsDashboardWidget(appGroup: DashboardSnapshotStore.pilotAppGroup, urlScheme: "cockpit")
        UsageDashboardWidget(appGroup: DashboardSnapshotStore.pilotAppGroup, urlScheme: "cockpit")
        RunnersDashboardWidget(appGroup: DashboardSnapshotStore.pilotAppGroup, urlScheme: "cockpit")
        DronesDashboardWidget(appGroup: DashboardSnapshotStore.pilotAppGroup, urlScheme: "cockpit")
    }
}
