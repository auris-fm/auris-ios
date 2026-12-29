/// The client-side expression of the routing marks in `voice-intents.md`
/// ("LFM training and output include only `lfm + cloud` actions,
/// `cloud_route.route` and `no_match"").
///
/// Derived from the spec's action tables: an app action marked `lfm + cloud`
/// may execute locally when the model selects it; everything else (a
/// `cloud`-marked action, a label the tables don't list, or the internal
/// `dialog_control`) is a cloud route. The spec — not any installed artifact —
/// is the source of this set: a stale or mis-trained model can emit any label
/// it was ever taught, and this policy is what keeps a cloud-only action from
/// executing locally just because the model said so. Widening it therefore
/// requires a spec change, not a model update. (Today it coincides with
/// Android's `LfmRoutingPolicy`; parity is a consequence, not the source.)
///
/// `no_match` is handled before this policy (it is a decision, not an
/// escalation). `cloud_route` labels are the model's own route request and
/// bypass this policy in the router (the set lists `cloud_route.route` for
/// documentation of the spec marks; the router exempts the whole tool).
///
/// `cloud_route` carries the one exception: its existing extraction/mapper
/// path stays, so a bare `cloud_route:` keeps its routing-failure escalation
/// instead of dispatching as a model call.
enum LfmRoutingPolicy {
    /// Exactly the spec's `lfm + cloud` actions plus `cloud_route.route`.
    static let locallySelectable: Set<ToolAction> = [
        ToolAction(tool: "playback", action: "pause"),
        ToolAction(tool: "playback", action: "resume"),
        ToolAction(tool: "playback", action: "seek_relative"),
        ToolAction(tool: "playback", action: "seek_to"),
        ToolAction(tool: "playback", action: "next_episode"),
        ToolAction(tool: "effects", action: "set_speed"),
        ToolAction(tool: "effects", action: "adjust_speed"),
        ToolAction(tool: "volume", action: "set_volume"),
        ToolAction(tool: "volume", action: "adjust_volume"),
        ToolAction(tool: "sleep", action: "set"),
        ToolAction(tool: "sleep", action: "cancel"),
        ToolAction(tool: "bookmark", action: "add"),
        ToolAction(tool: "cloud_route", action: "route"),
    ]

    static func isLocallySelectable(tool: String, action: String) -> Bool {
        locallySelectable.contains(ToolAction(tool: tool, action: action))
    }
}

extension LfmRoutingPolicy {
    struct ToolAction: Hashable {
        let tool: String
        let action: String
    }
}
