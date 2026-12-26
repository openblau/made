# Drone network access and device policy

Drone pairs Pilot directly with a worker. The worker keeps its identity, grants, logs, and jobs on the host. The Drone transport has no telemetry upload endpoint.

| Component | Destination or listener | Control |
| --- | --- | --- |
| droned | TCP listener on its configured port, or a system-assigned port | Set `allow_lan_listener` or `allow_remote_access` to false. |
| Drone service advertisement and Pilot discovery | Local Bonjour multicast DNS for `_blau-drone._tcp` | Set `allow_bonjour` to false in the worker and Pilot domains. |
| Pilot Drone client | A paired worker's TCP endpoint, discovered locally or configured by the owner | Set `allow_remote_access` to false on either side. Set `require_tailnet_only` for tailnet connections. |
| Tailnet diagnostics | Local Tailscale CLI and daemon for peer and path information | Tailscale manages its own coordination and relay connections. Disabling Drone remote access stops Drone sessions. |
| Pilot software updates | GitHub Releases appcast and release downloads, including GitHub's redirected asset hosts | Set `allow_auto_update` to false for Pilot to disable Sparkle. |
| Drone CLI and menu | Same-user Unix domain control socket on the worker | The socket remains available to inspect a locked-down host. |
| Child jobs and interactive terminals | Destinations selected by the commands, tools, and harnesses the owner authorizes | Restrict job grants and harnesses. Apply host firewall rules for destination-specific restrictions. |

## Deploy the policy

Install a root-owned `device-policy.jsonc` under `/Library/Application Support/app.blau.drone/` for the worker or `/Library/Application Support/app.blau.pilot/` for the controller. The containing directory and file must be readable by the service account, owned by root, and writable only by root. Symlinks are rejected. Example worker file:

```jsonc
{
  "version": 1,
  "managed_by": "Build Engineering",
  "allow_bonjour": false,
  "allow_auto_enroll": false,
  "allow_secrets_injection": false,
  "allowed_permissions": ["terminal", "jobs", "files"],
  "allowed_workspace_roots": ["/Users/build/Workspaces/CI"],
  "max_tool_lease_seconds": 120,
}
```

For MDM, deploy a macOS Managed Preferences payload with the application domain and one forced string. The following fragment belongs in the `PayloadContent` dictionary of a `com.apple.ManagedClient.preferences` payload:

```xml
<key>app.blau.pilot</key>
<dict>
  <key>Forced</key>
  <array><dict><key>mcx_preference_settings</key><dict>
    <key>PilotDevicePolicy</key>
    <string>{"version":1,"managed_by":"Build Engineering","allow_remote_clipboard":false,"allow_auto_update":false}</string>
  </dict></dict></array>
</dict>
```

Use `app.blau.drone` and `DroneDevicePolicy` for the worker. Both stores apply. A denial in either store wins, allowlists intersect, and the lowest lease cap wins. Use absolute workspace paths and the exact controller key (64 hex digits or canonical base64). An invalid store locks remote access. A minimum version also locks unversioned builds.

Run `drone policy check --json` on the managed account to inspect effective controls, source paths, and store health without starting the worker. An untrusted store produces exit status 1. Use `drone doctor` on a running worker to compare the reported digest with the local policy.
