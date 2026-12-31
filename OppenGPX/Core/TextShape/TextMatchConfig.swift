import Foundation

extension ShapeMatchConfig {
    /// Waypoint spacing of text searches (drawings: `ShapeRoutingConfig`'s 250 m).
    public static let textWaypointSpacingMeters = 160.0
    /// Most waypoints of a text search (drawings: 48).
    public static let textMaximumWaypoints = 96
    /// A connector leg between two letters is rejected when it is routed more than 3 times its straight distance and
    /// more than 1.5 km longer. On ten words in three provinces (60 searches) each of the five caps tried (2x / 1 km, 3x / 1 km, 3x / 1.5 km, 4x / 2 km, 3x / 3 km) removed the
    /// same two absurd legs of the best routes; 3x / 1.5 km is in the middle of that range, neither the strictest nor the most lenient.
    public static let textConnectorDetourCap = ConnectorDetourCap(straightFactor: 3, excessMeters: 1_500)
    /// Score points per unit of the worst letter's badness in the final order of a text search (`TextLegibility.rankingPenalty`).
    public static let textRankingWeight = 8.0

    /// The settings of a text search: these settings with denser routing waypoints, so the route stays closer to the
    /// letters (160 m spacing and up to 96 waypoints instead of 250 m and 48: on 30 text searches the letters without a
    /// legibility flag rose from 80 % to 91 % at the same search time), and the connector detour cap. Everything else is unchanged, and drawings never use
    /// this. The legibility-aware final order is not a setting but a function of the text:
    /// `TextLegibility.defaultRankingPenalty(for:letterHeightMeters:)`.
    public var forText: ShapeMatchConfig {
        // A text is sized by its letter height: the length correction and the distance-field retry of drawings never apply.
        var config = uncorrected
        config.routing.waypointSpacingMeters = Self.textWaypointSpacingMeters
        config.routing.maximumWaypoints = Self.textMaximumWaypoints
        config.routing.connectorDetourCap = Self.textConnectorDetourCap
        return config
    }
}
