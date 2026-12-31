import Foundation

/// User-facing activity. Running and walking share the foot profile.
public enum RoutingActivity: String, CaseIterable, Sendable {
    case running
    case walking
    case cycling

    public var profile: RoutingProfile {
        switch self {
        case .running, .walking: return .foot
        case .cycling: return .bicycle
        }
    }
}

/// Cost model for one travel mode. Every multiplier and penalty used by the
/// router is defined here; see `docs/ROUTING.md`.
///
/// Edge cost (metres-equivalent):
///
///     cost = lengthMeters × highwayMultiplier[class] × surfaceMultiplier[surface]
///            + turnPenalty(angle at the joining node)
///
/// A multiplier of `.infinity` forbids the class/surface. Multipliers are
/// relative preferences: below 1 is favoured, above 1 is avoided.
public struct RoutingProfile: Sendable, Equatable {
    public enum Kind: String, Sendable {
        case foot
        case bicycle
    }

    public let kind: Kind
    /// Indexed by `OGPXFormat.HighwayClass.rawValue` (19 entries).
    public let highwayMultipliers: [Double]
    /// Indexed by `OGPXFormat.SurfaceClass.rawValue` (29 entries).
    public let surfaceMultipliers: [Double]
    /// Bicycles obey `oneway` (unless `onewayBicycleException`); foot ignores it.
    public let respectsOneway: Bool
    /// `highway=steps` / steps flag allowed.
    public let allowsSteps: Bool
    /// Turns up to this angle (degrees from straight) are free.
    public let straightAngleDegrees: Double
    /// Turns at or above this angle count as a U-turn.
    public let uTurnAngleDegrees: Double
    /// Penalty just below `uTurnAngleDegrees` (quadratic ramp from 0).
    public let maxTurnPenaltyMeters: Double
    /// Penalty for a U-turn (including reversing on the same edge).
    public let uTurnPenaltyMeters: Double

    /// `min(highway multipliers) × min(surface multipliers)` over allowed
    /// values. Straight-line distance × this value never exceeds the true cost
    /// of any path, so the A* heuristic is admissible (and consistent).
    public let minimumCostMultiplier: Double

    /// `turnPenaltyTable[d]` = penalty for a turn of `d` whole degrees (0...180).
    private let turnPenaltyTable: [Double]

    public init(
        kind: Kind,
        highwayMultipliers: [Double],
        surfaceMultipliers: [Double],
        respectsOneway: Bool,
        allowsSteps: Bool,
        straightAngleDegrees: Double,
        uTurnAngleDegrees: Double,
        maxTurnPenaltyMeters: Double,
        uTurnPenaltyMeters: Double
    ) {
        precondition(highwayMultipliers.count == OGPXFormat.HighwayClass.allCases.count,
                     "one multiplier per highway class")
        precondition(surfaceMultipliers.count == OGPXFormat.SurfaceClass.allCases.count,
                     "one multiplier per surface class")
        precondition(highwayMultipliers.allSatisfy { $0 > 0 } && surfaceMultipliers.allSatisfy { $0 > 0 },
                     "multipliers must be positive")
        precondition(straightAngleDegrees >= 0 && straightAngleDegrees < uTurnAngleDegrees && uTurnAngleDegrees <= 180)
        precondition(maxTurnPenaltyMeters >= 0 && uTurnPenaltyMeters >= 0)
        self.kind = kind
        self.highwayMultipliers = highwayMultipliers
        self.surfaceMultipliers = surfaceMultipliers
        self.respectsOneway = respectsOneway
        self.allowsSteps = allowsSteps
        self.straightAngleDegrees = straightAngleDegrees
        self.uTurnAngleDegrees = uTurnAngleDegrees
        self.maxTurnPenaltyMeters = maxTurnPenaltyMeters
        self.uTurnPenaltyMeters = uTurnPenaltyMeters

        var stepsExcluded = highwayMultipliers
        if !allowsSteps { stepsExcluded[Int(OGPXFormat.HighwayClass.steps.rawValue)] = .infinity }
        let minHighway = stepsExcluded.filter(\.isFinite).min() ?? 1
        let minSurface = surfaceMultipliers.filter(\.isFinite).min() ?? 1
        self.minimumCostMultiplier = minHighway * minSurface

        self.turnPenaltyTable = (0...180).map { degrees in
            Self.penalty(Double(degrees), straight: straightAngleDegrees, uTurn: uTurnAngleDegrees,
                         maxTurn: maxTurnPenaltyMeters, uTurnPenalty: uTurnPenaltyMeters)
        }
    }

    private static func penalty(_ angle: Double, straight: Double, uTurn: Double,
                                maxTurn: Double, uTurnPenalty: Double) -> Double {
        if angle <= straight { return 0 }
        if angle >= uTurn { return uTurnPenalty }
        let t = (angle - straight) / (uTurn - straight)
        return maxTurn * t * t
    }

    // MARK: - Rules (single source of truth)

    /// Access + direction rule for an edge given its flags.
    /// `forward` means travelling `nodeA -> nodeB`.
    @inline(__always)
    public func canTraverse(flags: UInt8, forward: Bool) -> Bool {
        switch kind {
        case .foot:
            // Pedestrians ignore oneway restrictions.
            return flags & OGPXFormat.EdgeFlag.foot != 0
        case .bicycle:
            guard flags & OGPXFormat.EdgeFlag.bicycle != 0 else { return false }
            if !allowsSteps && flags & OGPXFormat.EdgeFlag.steps != 0 { return false }
            if respectsOneway, !forward, flags & OGPXFormat.EdgeFlag.oneway != 0 {
                return flags & OGPXFormat.EdgeFlag.onewayBicycleException != 0
            }
            return true
        }
    }

    /// Combined class × surface multiplier; `.infinity` when forbidden.
    @inline(__always)
    public func costMultiplier(highwayRaw: UInt8, surfaceRaw: UInt8) -> Double {
        let highway = Int(highwayRaw) < highwayMultipliers.count
            ? highwayMultipliers[Int(highwayRaw)] : highwayMultipliers[0]
        let surface = Int(surfaceRaw) < surfaceMultipliers.count
            ? surfaceMultipliers[Int(surfaceRaw)] : surfaceMultipliers[0]
        if highwayRaw == OGPXFormat.HighwayClass.steps.rawValue && !allowsSteps { return .infinity }
        return highway * surface
    }

    public func costMultiplier(highway: OGPXFormat.HighwayClass, surface: OGPXFormat.SurfaceClass) -> Double {
        costMultiplier(highwayRaw: highway.rawValue, surfaceRaw: surface.rawValue)
    }

    /// Turn angle in degrees from straight (0 = straight on, 180 = reversal)
    /// between an arrival heading and a departure heading. `nan` when either
    /// heading is undefined (zero-length segment).
    @inline(__always)
    public static func turnAngle(arrivalBearing: Double, departureBearing: Double) -> Double {
        var delta = (departureBearing - arrivalBearing).truncatingRemainder(dividingBy: 360.0)
        if delta < 0 { delta += 360.0 }
        return delta > 180.0 ? 360.0 - delta : delta
    }

    /// Penalty for a turn of `angleDegrees` (0...180). Undefined angles are free.
    @inline(__always)
    public func turnPenalty(angleDegrees: Double) -> Double {
        guard angleDegrees.isFinite else { return 0 }
        let index = Int(min(max(angleDegrees, 0), 180).rounded())
        return turnPenaltyTable[index]
    }

    @inline(__always)
    public func turnPenalty(arrivalBearing: Double, departureBearing: Double) -> Double {
        turnPenalty(angleDegrees: Self.turnAngle(arrivalBearing: arrivalBearing, departureBearing: departureBearing))
    }

    // MARK: - Built-in profiles

    private typealias H = OGPXFormat.HighwayClass
    private typealias S = OGPXFormat.SurfaceClass

    private static func highwayTable(_ values: [H: Double], default fallback: Double) -> [Double] {
        H.allCases.map { values[$0] ?? fallback }
    }

    private static func surfaceTable(_ values: [S: Double], default fallback: Double) -> [Double] {
        S.allCases.map { values[$0] ?? fallback }
    }

    /// Running / walking. Paths and footways are favoured, big roads avoided,
    /// oneway ignored. Edges without the `foot` flag are never used.
    public static let foot = RoutingProfile(
        kind: .foot,
        highwayMultipliers: highwayTable([
            .footway: 0.85, .path: 0.85, .pedestrian: 0.85,
            .track: 0.90, .livingStreet: 0.95, .bridleway: 0.95,
            .cycleway: 1.00, .corridor: 1.00, .residential: 1.00,
            .service: 1.05, .unclassified: 1.05, .road: 1.10,
            .tertiary: 1.15, .steps: 1.20, .secondary: 1.30,
            .primary: 1.50, .trunk: 2.00, .motorway: 3.00,
            .unknown: 1.20,
        ], default: 1.20),
        surfaceMultipliers: surfaceTable([
            .unknown: 1.00, .paved: 1.00, .asphalt: 1.00, .chipseal: 1.00,
            .concrete: 1.00, .concreteLanes: 1.00, .concretePlates: 1.00,
            .pavingStones: 1.00, .compacted: 1.00, .fineGravel: 1.00, .wood: 1.00,
            .sett: 1.05, .gravel: 1.05, .unpaved: 1.05, .dirt: 1.05, .earth: 1.05,
            .ground: 1.05, .grassPaver: 1.05, .metal: 1.05, .woodchips: 1.05,
            .cobblestone: 1.10, .clay: 1.10, .pebblestone: 1.15, .grass: 1.15,
            .unhewnCobblestone: 1.20, .steppingStones: 1.30, .rock: 1.30,
            .sand: 1.40, .mud: 1.60,
        ], default: 1.00),
        respectsOneway: false,
        allowsSteps: true,
        straightAngleDegrees: 30,
        uTurnAngleDegrees: 165,
        maxTurnPenaltyMeters: 10,
        uTurnPenaltyMeters: 100
    )

    /// Cycling. Cycleways favoured, oneway obeyed (unless the bicycle
    /// exception is set), steps forbidden, rough surfaces penalised.
    public static let bicycle = RoutingProfile(
        kind: .bicycle,
        highwayMultipliers: highwayTable([
            .cycleway: 0.80, .livingStreet: 0.95,
            .residential: 1.00, .unclassified: 1.00,
            .tertiary: 1.05, .service: 1.10, .road: 1.10, .path: 1.10,
            .track: 1.15, .secondary: 1.20, .pedestrian: 1.40,
            .primary: 1.50, .bridleway: 1.50, .footway: 1.60,
            .corridor: 2.00, .trunk: 2.50, .motorway: 4.00,
            .steps: .infinity, .unknown: 1.30,
        ], default: 1.30),
        surfaceMultipliers: surfaceTable([
            .asphalt: 1.00, .paved: 1.00, .concrete: 1.00,
            .unknown: 1.05, .chipseal: 1.05, .concreteLanes: 1.05, .concretePlates: 1.05,
            .pavingStones: 1.15, .compacted: 1.15, .fineGravel: 1.20, .wood: 1.20, .metal: 1.20,
            .sett: 1.30, .gravel: 1.40, .unpaved: 1.40, .dirt: 1.40, .earth: 1.40,
            .ground: 1.40, .grassPaver: 1.40, .cobblestone: 1.50,
            .pebblestone: 1.60, .clay: 1.60, .grass: 1.80, .woodchips: 1.80,
            .unhewnCobblestone: 2.00, .sand: 2.50, .rock: 2.50,
            .mud: 3.00, .steppingStones: 3.00,
        ], default: 1.05),
        respectsOneway: true,
        allowsSteps: false,
        straightAngleDegrees: 30,
        uTurnAngleDegrees: 165,
        maxTurnPenaltyMeters: 25,
        uTurnPenaltyMeters: 200
    )
}
