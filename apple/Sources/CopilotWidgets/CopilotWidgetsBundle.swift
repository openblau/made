import WidgetKit
import SwiftUI

@main
struct CopilotWidgetsBundle: WidgetBundle {
    var body: some Widget {
        CopilotSnapshotWidget()
        ActionsDashboardWidget(appGroup: CopilotSnapshotStore.appGroupID, urlScheme: CopilotDashboardRoute.urlScheme)
        UsageDashboardWidget(appGroup: CopilotSnapshotStore.appGroupID, urlScheme: CopilotDashboardRoute.urlScheme)
        RunnersDashboardWidget(appGroup: CopilotSnapshotStore.appGroupID, urlScheme: CopilotDashboardRoute.urlScheme)
        DronesDashboardWidget(appGroup: CopilotSnapshotStore.appGroupID, urlScheme: CopilotDashboardRoute.urlScheme)
        CopilotLiveActivity()
        ActionsDashboardLiveActivity()
        UsageDashboardLiveActivity()
        RunnersDashboardLiveActivity()
        DronesDashboardLiveActivity()
    }
}
