import Combine
import CoreGraphics
import Foundation
import SwiftUI

/// Owns the running park and is the only thing the UI talks to.
///
/// SwiftUI observes cheap snapshot structs published from here rather than the
/// simulation itself, so a 40-tick-per-second simulation does not force the
/// view tree to re-evaluate 40 times a second.
@MainActor
final class GameController: ObservableObject {

    // MARK: - Published UI state

    @Published private(set) var hud = HUDSnapshot()
    @Published private(set) var selection: SelectionDetail?
    /// Where the current drag last laid a tile, so the next one can be joined
    /// to it.
    private var lastPaintedTile: GridCoord?
    /// The employee the player is choosing a destination for, and where they
    /// have tapped so far, waiting to be confirmed.
    @Published private(set) var movingStaffID: UUID?
    @Published private(set) var pendingStaffMove: GridCoord?
    /// The last place the player asked the map to show them. Read by the scene
    /// every frame and never published: nothing in the interface depends on it.
    private(set) var cameraRequest: CameraRequest?
    @Published private(set) var alerts: [ParkAlert] = []
    @Published var build = BuildState()
    @Published var pendingDemolition: PendingDemolition?
    @Published private(set) var saveMessage: String?
    /// A short message to the player that is not about saving: a turn that
    /// was refused, for one. Shown in the same place and cleared the same way.
    @Published private(set) var notice: String?
    /// The award currently being celebrated on screen, if any. Awards queue in
    /// the park and are shown one at a time, because two party poppers at once
    /// is not twice as good.
    @Published private(set) var celebration: AchievementAward?
    /// The piece of advice currently on screen, if any.
    @Published private(set) var currentTip: TutorialTip?
    /// The rare event currently on screen, if any. One at a time: two cards
    /// dimming the park at once reads as a bug rather than a busy day.
    @Published private(set) var event: ParkEvent?
    /// How much of that card's time on screen is left, 1 down to 0.
    ///
    /// Timed here rather than inside the card. A view that times itself with
    /// `Task.sleep` loses its timer every time SwiftUI rebuilds it, and while
    /// the park is running that happens several times a second.
    @Published private(set) var eventRemaining: Double = 1
    /// Likewise for the achievement card.
    @Published private(set) var celebrationRemaining: Double = 1
    /// The end of a trial, on screen until the player chooses what next.
    @Published private(set) var trialResult: TrialResultReport?

    // MARK: - Simulation

    /// Real seconds a card stays up unless it is tapped away. Long enough to
    /// read a headline, a line of detail and a row of figures without hurry.
    private static let eventDwell: Double = 14
    private static let celebrationDwell: Double = 9

    private var eventShownAt: Date?
    private var celebrationShownAt: Date?

    private(set) var state: GameState
    private let engine = SimulationEngine()
    private let tutorial = TutorialDirector()
    private let boosts = BoostCenter.shared
    private let perkStore = PerkStore()
    private let holidayStore = HolidayStore()
    private let saveService: SaveGameService
    /// Where this park is saved: one of the player's slots, or its trial's
    /// own file.
    private(set) var location: SaveLocation
    /// A demo controller drives the park behind the main menu. It simulates
    /// normally but never writes a save, and nothing routes input to it.
    let isDemo: Bool

    private var uiRefreshAccumulator: Double = 0
    private var autosaveAccumulator: Double = 0
    private static let uiRefreshInterval: Double = 0.2

    // MARK: - Init

    init(state: GameState,
         location: SaveLocation,
         saveService: SaveGameService = SaveGameService(),
         isDemo: Bool = false) {
        self.state = state
        self.location = location
        self.saveService = saveService
        self.isDemo = isDemo
        refreshUI()
    }

    /// The park that runs behind the main menu.
    static func demo(state: GameState) -> GameController {
        GameController(state: state, location: .slot(-1), isDemo: true)
    }

    convenience init(newParkNamed name: String,
                     mode: GameMode,
                     layout: MapLayout? = nil,
                     startingCash: Double = Balance.startingCash,
                     trialID: String? = nil,
                     location: SaveLocation,
                     saveService: SaveGameService = SaveGameService()) {
        self.init(state: GameState(parkName: name,
                                   mode: mode,
                                   layout: layout,
                                   startingCash: startingCash,
                                   trialID: trialID),
                  location: location,
                  saveService: saveService)
    }

    // MARK: - Frame driving

    /// Called once per rendered frame by `ParkScene`.
    func advance(realDelta: Double) {
        let ticks = engine.advance(state: state, realDelta: realDelta)

        uiRefreshAccumulator += realDelta
        if uiRefreshAccumulator >= Self.uiRefreshInterval {
            uiRefreshAccumulator = 0
            refreshUI()
        }

        guard ticks > 0, !isDemo else { return }
        autosaveAccumulator += Double(ticks) * Balance.tickDuration
        if autosaveAccumulator >= Balance.autosaveInterval {
            autosaveAccumulator = 0
            autosave()
        }
    }

    // MARK: - Speed

    /// Whether the fifth notch is unlocked just now.
    var isTurboUnlocked: Bool { boosts.isActive(.turboSpeed) }

    func setSpeed(_ speed: GameSpeed) {
        // A notch that needs a boost is refused rather than silently ignored,
        // so a lapsed boost cannot be walked back into by tapping.
        guard !speed.needsBoost || isTurboUnlocked else { return }
        state.clock.speed = speed
        engine.resetTiming()
        refreshUI()
    }

    func togglePause() {
        setSpeed(state.clock.speed == .paused ? .normal : .paused)
    }

    // MARK: - Park settings

    func setAdmissionPrice(_ price: Double) {
        state.admissionPrice = SimMath.clamp(price, 0, admissionPriceLimit)
        refreshUI()
    }

    /// The most the gate may charge: the game's ceiling, or a trial's cap
    /// when it sets a lower one.
    var admissionPriceLimit: Double {
        min(Balance.admissionPriceMax, state.trial?.maxAdmission ?? Balance.admissionPriceMax)
    }

    /// Colours every employee in the park. Cheap and instant: it changes how
    /// staff are drawn and nothing else.
    func setUniformColour(_ colour: ParkColour) {
        state.uniformColour = colour
        refreshUI()
    }

    /// The park's own colours, which every piece of park furniture is painted
    /// in. Changing one repaints the lot.
    func setSchemePrimary(_ colour: ParkColour) {
        state.scheme.primary = colour
        refreshUI()
    }

    func setSchemeTrim(_ colour: ParkColour) {
        state.scheme.trim = colour
        refreshUI()
    }

    /// Repaints every piece of coaster track in the park, and the loops and
    /// corkscrews bolted to it.
    func setCoasterTrackColour(_ colour: ParkColour) {
        state.coasterTrackColour = colour
        refreshUI()
    }

    // MARK: - Building

    var selectedDefinition: BuildableDefinition? {
        guard let id = build.selectedID else { return nil }
        return GameContent.allBuildables.first { $0.id == id }
    }

    func enterBuildMode(category: BuildCategory) {
        build.isActive = true
        build.isDemolishing = false
        build.pending = nil
        if build.category != category { build.rideGroup = nil }
        build.category = category
        if selectedDefinition?.category != category {
            build.selectedID = GameContent.buildables(in: category, unlockLevel: state.unlockLevel).first?.id
        }
        build.isDrawing = false
    }

    func exitBuildMode() {
        build = BuildState()
    }

    /// The rides on show, once the chosen shelf is taken into account.
    ///
    /// Filed here rather than in the view because picking a shelf can empty
    /// the list, and the view should not be the thing that decides what to do
    /// about that.
    /// Whether the holiday event is on for this park.
    var isHolidaySeason: Bool { HolidaySeason.isActive(for: state) }

    func buildables(in category: BuildCategory) -> [BuildableDefinition] {
        let season = isHolidaySeason
        let all = GameContent.buildables(in: category, unlockLevel: state.unlockLevel)
            .filter { HolidayContent.canBuild($0, season: season, store: holidayStore) }
        guard category == .attraction, let group = build.rideGroup else { return all }
        return all.filter { ($0 as? AttractionDefinition)?.group == group }
    }

    func showRideGroup(_ group: RideGroup?) {
        build.rideGroup = group
    }

    /// How many ways the selected thing can be drawn, or 1 when there is only
    /// the one.
    var styleCount: Int {
        selectedDefinition?.previewAppearance?.motif.variantCount ?? 1
    }

    /// Colours on offer for the selected thing: flowers, so far.
    var colourChoices: [ParkColour] {
        selectedDefinition?.previewAppearance?.motif.colourChoices ?? []
    }

    /// Nil leaves it in the colours it was designed in.
    func chooseColour(_ colour: ParkColour?) {
        build.colour = colour
    }

    /// Nil means mixed: every one placed picks its own style, which is what
    /// makes a hedge row look grown rather than extruded.
    func chooseStyle(_ variant: Int?) {
        build.variant = variant
    }

    /// Whether turning would change anything. Only ever offered on a
    /// placement that is waiting to be confirmed, because that is the only
    /// point at which the player can see what they are turning.
    var canRotate: Bool {
        guard build.isActive, !build.isDemolishing, build.pending != nil else { return false }
        return pendingDefinition?.canRotate ?? false
    }

    /// Whether the thing chosen in the menu can be turned before it is put
    /// down. Separate from `canRotate`, which is about a placement that is
    /// already waiting: a one-tile piece goes down on a tap and never waits,
    /// so its direction has to be chosen beforehand.
    var canTurnSelection: Bool {
        guard build.isActive, !build.isDemolishing, build.pending == nil else { return false }
        return selectedDefinition?.canRotate ?? false
    }

    /// What the next thing placed will face, for the label on the turn button.
    var facingName: String {
        ["Up", "Right", "Down", "Left"][((build.rotation % 4) + 4) % 4]
    }

    func turnSelection() {
        guard canTurnSelection else { return }
        build.rotation = selectedDefinition?.nextTurn(after: build.rotation) ?? 0
        updateGhost(at: build.ghost)
    }

    /// The ground the current selection would take up, turned. The preview and
    /// the placement rules both read this so they can never disagree.
    var ghostFootprint: GridSize {
        guard let definition = selectedDefinition else { return .single }
        return definition.footprint(rotatedBy: build.rotation)
    }

    func select(definitionID: String) {
        build.selectedID = definitionID
        build.isDemolishing = false
        build.pending = nil
        build.variant = nil
        build.colour = nil
        // Carried over from the last thing chosen, which may have been
        // turned somewhere this one is not allowed to go.
        if let chosen = selectedDefinition { build.rotation = chosen.settledTurn(build.rotation) }
        if !canDraw { build.isDrawing = false }
    }

    /// Only terrain is worth dragging out in a run: a walkway or the edge of
    /// a pond. Everything else is placed one tap at a time.
    var canDraw: Bool {
        build.isActive && !build.isDemolishing && selectedDefinition is TerrainDefinition
    }

    func toggleDrawing() {
        guard canDraw else { return }
        build.isDrawing.toggle()
    }

    func enterDemolishMode() {
        build.isActive = true
        build.isDemolishing = true
        build.pending = nil
        build.isDrawing = false
        build.selectedID = nil
    }

    /// Updates the placement preview as the player's finger moves.
    func updateGhost(at coord: GridCoord?) {
        build.ghost = coord
        guard let coord else {
            build.ghostValid = false
            build.ghostReason = nil
            return
        }

        if build.isDemolishing {
            let refund = state.demolitionRefund(at: coord)
            build.ghostValid = refund > 0 || state.map.tile(at: coord)?.terrain == .path
            build.ghostReason = build.ghostValid ? nil : "Nothing to remove"
            return
        }

        guard let definition = selectedDefinition else {
            build.ghostValid = false
            build.ghostReason = nil
            return
        }

        let check = state.placementCheck(for: definition, at: coord, rotation: build.rotation)
        build.ghostValid = check.isValid
        build.ghostReason = check.reason
    }

    // MARK: - Placement, in two steps

    /// Whether this is something worth looking at before paying for it.
    ///
    /// A tree or a bin is one tile, cheap, and has no orientation to get
    /// wrong, so those still go down on a tap. Anything bigger or anything
    /// that can be turned is worth seeing in place first: getting a ride the
    /// wrong way round and paying for the privilege is not a decision anybody
    /// meant to make.
    private func needsConfirmation(_ definition: BuildableDefinition) -> Bool {
        guard !(definition is TerrainDefinition) else { return false }
        return definition.footprint.tileCount > 1
    }

    var pendingDefinition: BuildableDefinition? {
        guard let pending = build.pending else { return nil }
        return GameContent.allBuildables.first { $0.id == pending.definitionID }
    }

    /// Whether the pending placement would be allowed, and why not if it
    /// would not. Checked continuously, because the park can change under it.
    var pendingCheck: PlacementCheck? {
        guard let pending = build.pending, let definition = pendingDefinition else { return nil }
        return state.placementCheck(for: definition,
                                    at: pending.origin,
                                    rotation: pending.rotation)
    }

    /// Ground the pending placement would take up.
    var pendingFootprint: GridSize {
        guard let pending = build.pending, let definition = pendingDefinition else { return .single }
        return definition.footprint(rotatedBy: pending.rotation)
    }

    /// Slides the waiting placement one tile.
    ///
    /// A building is lined up by its bottom-left corner, so a tap that lands a
    /// tile out is awkward to correct by tapping again. This is the fix: shunt
    /// it, look at it, shunt it again.
    func nudgePending(dx: Int, dy: Int) {
        guard var pending = build.pending else { return }
        let moved = GridCoord(pending.origin.x + dx, pending.origin.y + dy)
        guard state.map.isInside(moved) else { return }
        pending.origin = moved
        build.pending = pending
        updateGhost(at: moved)
    }

    /// Puts the waiting placement somewhere else outright, for dragging it
    /// around the map with a finger.
    func movePending(to origin: GridCoord) {
        guard var pending = build.pending, pending.origin != origin else { return }
        guard state.map.isInside(origin) else { return }
        pending.origin = origin
        build.pending = pending
        updateGhost(at: origin)
    }

    /// Whether `definition` could stand at `origin` turned this way, leaving
    /// the player's cash out of it: a turn is not refused for being unaffordable.
    private func fits(_ definition: BuildableDefinition, at origin: GridCoord, rotation: Int) -> Bool {
        PlacementValidator.check(definition: definition,
                                 origin: origin,
                                 rotation: rotation,
                                 map: state.map,
                                 cash: .infinity,
                                 price: 0).isValid
    }

    func rotatePending() {
        guard var pending = build.pending,
              let definition = pendingDefinition,
              definition.canRotate else { return }

        // A turn that changes the ground a building covers can sweep it across
        // something. Where it fits as it stands, a turn that would not fit is
        // refused, rather than leaving the building overlapping its
        // neighbours. A square footprint covers the same ground whichever way
        // it faces, so nothing is ever refused for it, and a placement that is
        // already in the way can still be turned while it is being moved.
        let fitsNow = fits(definition, at: pending.origin, rotation: pending.rotation)
        let next = definition.nextTurn(after: pending.rotation)
        if fitsNow && !fits(definition, at: pending.origin, rotation: next) {
            notice = "No room to turn it here."
            return
        }
        pending.rotation = next
        // Carried into the next placement, so a row of benches all face the
        // same way without being turned one at a time.
        build.rotation = pending.rotation
        build.pending = pending
    }

    /// Places something, giving a ride the holiday makeover from the start
    /// when the player has earned it for that kind of ride. The makeover is
    /// the default look, so there is nothing to switch on.
    private func place(_ definition: BuildableDefinition, at origin: GridCoord, rotation: Int) -> Bool {
        var makeover = false
        if let ride = definition as? AttractionDefinition { makeover = makeoverAvailable(for: ride) }
        return state.place(definition,
                           at: origin,
                           rotation: rotation,
                           variant: build.variant,
                           colour: build.colour,
                           makeover: makeover)
    }

    /// Whether the holiday makeover is on offer for this kind of ride right
    /// now: in season, earned, and not a holiday ride already.
    func makeoverAvailable(for definition: AttractionDefinition) -> Bool {
        guard !definition.seasonal, isHolidaySeason,
              let reward = HolidayMakeovers.rewardFor(rideID: definition.id) else { return false }
        return holidayStore.isUnlocked(reward)
    }

    @discardableResult
    func confirmPending() -> Bool {
        guard let pending = build.pending, let definition = pendingDefinition else { return false }
        guard place(definition, at: pending.origin, rotation: pending.rotation) else {
            return false
        }
        build.pending = nil
        refreshUI()
        return true
    }

    func cancelPending() {
        build.pending = nil
    }

    /// A tap on the map. In build mode it places or removes; otherwise it
    /// inspects whatever is under the finger.
    func handleTap(at coord: GridCoord, guestID: UUID?, staffID: UUID? = nil) {
        // Choosing where to send somebody: every tap is an answer to that, not
        // a tap on whatever happens to be under it.
        if movingStaffID != nil {
            stageStaffMove(at: coord)
            return
        }

        if build.isActive {
            if build.isDemolishing {
                requestDemolition(at: coord)
            } else if let definition = selectedDefinition {
                if needsConfirmation(definition) {
                    // Lines up the placement and waits. Nothing is charged
                    // until the player has seen it standing there.
                    build.pending = PendingPlacement(definitionID: definition.id,
                                                     origin: coord,
                                                     rotation: build.rotation)
                } else {
                    _ = place(definition, at: coord, rotation: build.rotation)
                    refreshUI()
                }
            }
            updateGhost(at: coord)
            return
        }

        if let guestID {
            selection = makeSelection(.guest(guestID))
            return
        }
        if let staffID {
            selection = makeSelection(.staff(staffID))
            return
        }
        if let target = state.target(at: coord) {
            switch target {
            case .attraction(let id): selection = makeSelection(.attraction(id))
            case .facility(let id): selection = makeSelection(.facility(id))
            default: selection = nil
            }
            return
        }
        // Decoration is not a destination, but it can be edited, so a tap on
        // it opens its own small panel.
        if let item = state.sceneryItem(at: coord) {
            selection = makeSelection(.scenery(item.id))
            return
        }
        selection = nil
    }

    /// Paint a run of path tiles as the finger drags.
    ///
    /// A finger moves faster than the touch events arrive, so two events can
    /// land several tiles apart. Painting only where each one lands left gaps
    /// in the middle of the run, and a gap in coaster track is a circuit that
    /// does not close and a train that never runs. Every tile between the last
    /// one painted and this one is laid too, always stepping to an orthogonal
    /// neighbour, so the run is joined up whatever the finger did.
    func paint(at coord: GridCoord) {
        guard build.isActive, build.isDrawing, !build.isDemolishing,
              let definition = selectedDefinition,
              definition is TerrainDefinition else { return }

        for tile in tilesToPaint(to: coord) {
            _ = state.place(definition, at: tile)
        }
        lastPaintedTile = coord
        refreshUI()
    }

    /// Called when a drag begins or ends, so the next run starts afresh and is
    /// not joined to wherever the previous one stopped.
    func endPaint() {
        lastPaintedTile = nil
    }

    private func tilesToPaint(to coord: GridCoord) -> [GridCoord] {
        guard let from = lastPaintedTile, from != coord,
              from.manhattanDistance(to: coord) <= Balance.maxPaintGap else { return [coord] }

        var run: [GridCoord] = []
        var current = from
        while current != coord {
            let dx = coord.x - current.x
            let dy = coord.y - current.y
            if abs(dx) >= abs(dy) {
                current.x += dx > 0 ? 1 : -1
            } else {
                current.y += dy > 0 ? 1 : -1
            }
            run.append(current)
        }
        return run
    }

    private func requestDemolition(at coord: GridCoord) {
        let refund = state.demolitionRefund(at: coord)

        let name: String
        if let target = state.target(at: coord) {
            name = state.displayName(of: target)
        } else if let item = state.sceneryItem(at: coord) {
            name = item.definition?.displayName ?? "this decoration"
        } else {
            // Paths are cheap; remove without ceremony.
            if state.demolish(at: coord) { refreshUI() }
            return
        }

        if refund >= 500 {
            pendingDemolition = PendingDemolition(coord: coord, name: name, refund: refund)
        } else {
            _ = state.demolish(at: coord)
            refreshUI()
        }
    }

    func confirmPendingDemolition() {
        guard let pending = pendingDemolition else { return }
        _ = state.demolish(at: pending.coord)
        pendingDemolition = nil
        selection = nil
        refreshUI()
    }

    func cancelPendingDemolition() {
        pendingDemolition = nil
    }

    // MARK: - Inspection commands

    func clearSelection() {
        selection = nil
    }

    func focus(on target: ParkTarget) {
        switch target {
        case .attraction(let id):
            selection = makeSelection(.attraction(id))
            if let attraction = state.attraction(id: id) {
                lookAt(tile: centre(of: attraction.rect))
            }
        case .facility(let id):
            selection = makeSelection(.facility(id))
            if let facility = state.facility(id: id) {
                lookAt(tile: centre(of: facility.rect))
            }
        default: break
        }
    }

    /// Takes the player to an employee in the park and selects them, so they
    /// can be looked at and improved without being hunted for on the map.
    func focusStaff(id: UUID) {
        guard let member = state.staffMember(id: id) else { return }
        selection = makeSelection(.staff(id))
        lookAt(tile: member.position)
    }

    /// Asks the map to bring a place into view. The scene picks the request up
    /// on its next frame; a request is a new value each time, so asking for
    /// the same place twice still moves the camera back to it.
    private func centre(of rect: GridRect) -> CGPoint {
        CGPoint(x: CGFloat(rect.origin.x) + CGFloat(rect.size.width) / 2,
                y: CGFloat(rect.origin.y) + CGFloat(rect.size.height) / 2)
    }

    private func lookAt(tile: CGPoint) {
        cameraRequest = CameraRequest(point: tile)
    }

    /// Removes whatever is selected, if it is something that can be removed.
    ///
    /// Always asks first for a ride or a facility: the button sits in the panel
    /// the player is reading, a long way from the remove tool they chose on
    /// purpose, and a ride is not something to lose to a stray tap.
    func removeSelected() {
        guard let identity = selection?.identity else { return }

        let coord: GridCoord
        let name: String
        let alwaysAsk: Bool
        switch identity {
        case .attraction(let id):
            guard let attraction = state.attraction(id: id) else { return }
            coord = attraction.origin
            name = attraction.name
            alwaysAsk = true
        case .facility(let id):
            guard let facility = state.facility(id: id) else { return }
            coord = facility.origin
            name = facility.name
            alwaysAsk = true
        case .scenery(let id):
            guard let item = state.scenery.first(where: { $0.id == id }) else { return }
            coord = item.origin
            name = item.definition?.displayName ?? "this decoration"
            alwaysAsk = false
        case .guest, .staff:
            return
        }

        let refund = state.demolitionRefund(at: coord)
        if alwaysAsk || refund >= 500 {
            pendingDemolition = PendingDemolition(coord: coord, name: name, refund: refund)
        } else {
            _ = state.demolish(at: coord)
            selection = nil
            refreshUI()
        }
    }

    /// Whether the selection is something the Remove button applies to.
    var canRemoveSelected: Bool {
        switch selection?.identity {
        case .attraction, .facility, .scenery: return true
        default: return false
        }
    }

    /// Turns whatever is selected a quarter, if there is room for it.
    func turnSelected() {
        guard let identity = selection?.identity else { return }
        let turned: Bool
        switch identity {
        case .scenery(let id): turned = state.turnScenery(id: id)
        case .facility(let id): turned = state.turnFacility(id: id)
        case .attraction(let id): turned = state.turnAttraction(id: id)
        case .guest, .staff: return
        }
        if !turned {
            notice = "No room to turn that here."
        }
        refreshUI()
    }

    func setSceneryStyle(_ variant: Int) {
        guard case .scenery(let id) = selection?.identity else { return }
        state.setSceneryStyle(variant, id: id)
        refreshUI()
    }

    func setSceneryColour(_ colour: ParkColour?) {
        guard case .scenery(let id) = selection?.identity else { return }
        state.setSceneryColour(colour, id: id)
        refreshUI()
    }

    func setRideOpen(_ isOpen: Bool, attractionID: UUID) {
        guard let index = state.attractionIndex(id: attractionID) else { return }
        state.attractions[index].isOpen = isOpen
        if !isOpen {
            releaseQueue(attractionIndex: index)
        }
        refreshUI()
    }

    /// Repaints one ride. Nil puts it back to the colours it was designed in.
    func setRideTint(_ colour: ParkColour?, attractionID: UUID) {
        guard let index = state.attractionIndex(id: attractionID) else { return }
        state.attractions[index].tint = colour
        refreshUI()
    }

    func setCoasterLivery(_ colour: ParkColour, attractionID: UUID) {
        guard let index = state.attractionIndex(id: attractionID) else { return }
        state.attractions[index].livery = colour
        // No map nudge here on purpose. The scene repaints the cars that are
        // already running, so the train changes colour mid-circuit instead of
        // being rebuilt back at the station.
        refreshUI()
    }

    func setCoasterCarStyle(_ style: CoasterCarStyle, attractionID: UUID) {
        guard let index = state.attractionIndex(id: attractionID) else { return }
        state.attractions[index].carStyle = style
        refreshUI()
    }

    func rename(attractionID: UUID, to name: String) {
        guard let index = state.attractionIndex(id: attractionID) else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        state.attractions[index].name = trimmed
        refreshUI()
    }

    /// Why guests are, or are not, coming to a facility.
    ///
    /// Judged against the guest currently closest to it, using the same rules
    /// the guests themselves follow, so a shop nobody visits can say what is
    /// wrong with it instead of leaving the player to guess.
    func guestInterest(in facilityID: UUID) -> String? {
        guard let facility = state.facility(id: facilityID) else { return nil }
        guard let definition = facility.definition else {
            return "This build no longer has this kind of building"
        }

        let access = state.map.accessTiles(for: facility.rect)
        guard !access.isEmpty else { return FacilityAppeal.Verdict.noWalkway.summary }

        let candidates = state.guests.filter { $0.isActive }
        guard !candidates.isEmpty else { return "No guests in the park yet" }

        // The nearest guest as the crow flies, then the real walking distance
        // for that one: a route query per guest in the park would be far too
        // much work for a panel that is redrawn as the park runs.
        let centre = CGPoint(x: Double(facility.origin.x) + Double(facility.size.width) / 2,
                             y: Double(facility.origin.y) + Double(facility.size.height) / 2)
        guard let nearest = candidates.min(by: {
            SimMath.distance($0.position, centre) < SimMath.distance($1.position, centre)
        }) else { return nil }

        let distance = engine.pathfinder.distance(from: nearest.tile, to: access, in: state.map)
        return FacilityAppeal.evaluate(facility: facility,
                                       definition: definition,
                                       guest: nearest,
                                       hasAccess: true,
                                       distance: distance,
                                       spendBoost: state.adBoosts.spendFactor).summary
    }

    func setFacilityOpen(_ isOpen: Bool, facilityID: UUID) {
        guard let index = state.facilityIndex(id: facilityID) else { return }
        state.facilities[index].isOpen = isOpen
        refreshUI()
    }

    func setPrice(_ price: Double, facilityID: UUID) {
        guard let index = state.facilityIndex(id: facilityID) else { return }
        state.facilities[index].price = max(0, price)
        // Sentiment is a rolling average; reset it so the readout reflects the
        // new price rather than the old one.
        state.facilities[index].sentimentSum = 0
        state.facilities[index].sentimentCount = 0
        refreshUI()
    }

    private func releaseQueue(attractionIndex: Int) {
        let queued = state.attractions[attractionIndex].queue
        state.attractions[attractionIndex].queue = []
        for guestID in queued {
            guard let guestIndex = state.guestIndex(id: guestID) else { continue }
            state.guests[guestIndex].activity = .exploring
            state.guests[guestIndex].nextDecisionAt = state.clock.simTime
            state.guests[guestIndex].adjustHappiness(-Balance.happinessQueueAbandonPenalty)
            state.guests[guestIndex].think("They closed the ride while I was waiting.",
                                           mood: .negative,
                                           at: state.clock.simTime)
        }
    }

    // MARK: - Staff

    /// The acts on offer for an entertainer: the everyday ones, plus Santa and
    /// Mrs. Claus while the event is on.
    var availableActs: [EntertainerAct] {
        let season = isHolidaySeason
        return EntertainerAct.allCases.filter { HolidayContent.canHire($0, season: season, store: holidayStore) }
    }

    func canHire(role: StaffRole) -> Bool {
        guard let definition = StaffContent.definition(for: role) else { return false }
        return state.ledger.canAfford(definition.hiringCost) && state.staff.count < Balance.maxStaff
    }

    @discardableResult
    func hireStaff(role: StaffRole, style: StaffStyle = .standard) -> Bool {
        guard let definition = StaffContent.definition(for: role), canHire(role: role) else { return false }
        if role == .entertainer, let act = style.act, !availableActs.contains(act) { return false }

        state.ledger.spend(definition.hiringCost, on: .wages)

        let entrance = state.map.entranceCoord
        var member = Staff(id: UUID(),
                           name: GuestNames.random(using: &state.rng),
                           role: role,
                           position: entrance.centre,
                           tile: entrance)

        switch role {
        case .entertainer:
            member.act = style.act
            member.primaryColour = style.primary
            // The two holiday acts are characters, so they are named like them.
            if style.act == .santa { member.name = "Santa" }
            if style.act == .missus { member.name = "Mrs. Claus" }
        case .mascot:
            // A mascot is a character, so it is named like one.
            let costume = style.costume ?? .bear
            member.costume = costume
            member.name = costume.name(using: &state.rng)
            member.primaryColour = style.primary
            member.secondaryColour = style.secondary
            member.trimColour = style.trim
        case .janitor, .mechanic, .security:
            break
        }

        state.staff.append(member)
        refreshUI()
        return true
    }

    // MARK: - Moving staff

    /// Starts choosing where to move the selected employee to.
    func beginMovingStaff() {
        guard case .staff(let id) = selection?.identity else { return }
        build = BuildState()
        movingStaffID = id
        pendingStaffMove = nil
    }

    func cancelStaffMove() {
        movingStaffID = nil
        pendingStaffMove = nil
    }

    /// Marks a spot, for the player to confirm or change their mind about.
    private func stageStaffMove(at coord: GridCoord) {
        guard state.map.isWalkable(coord) else {
            notice = "Staff can only stand on a walkway."
            return
        }
        pendingStaffMove = coord
    }

    func confirmStaffMove() {
        guard let id = movingStaffID,
              let coord = pendingStaffMove,
              let index = state.staff.firstIndex(where: { $0.id == id }) else {
            cancelStaffMove()
            return
        }

        // Whatever they were doing is dropped, and the order is what they
        // pick up next. They hold the spot for a while, then go back to
        // choosing their own work.
        state.staff[index].activity = .idle
        state.staff[index].route = []
        state.staff[index].transfer = nil
        state.staff[index].orders = .goTo(coord)
        state.staff[index].nextJobSearchAt = state.clock.simTime

        cancelStaffMove()
        refreshUI()
    }

    /// Sends somebody who was told to hold a spot back to their usual work.
    func releaseStaff(id: UUID) {
        guard let index = state.staff.firstIndex(where: { $0.id == id }) else { return }
        state.staff[index].activity = .idle
        state.staff[index].route = []
        state.staff[index].transfer = nil
        state.staff[index].orders = nil
        state.staff[index].nextJobSearchAt = state.clock.simTime
        refreshUI()
    }

    var movingStaffName: String? {
        movingStaffID.flatMap { state.staffMember(id: $0)?.name }
    }

    /// Changes how an entertainer or a mascot looks.
    func setStaffStyle(id: UUID, style: StaffStyle) {
        guard let index = state.staff.firstIndex(where: { $0.id == id }) else { return }
        // A holiday act can be taken off but not put on once the event is
        // over, or before it has been earned.
        if state.staff[index].role == .entertainer, let act = style.act,
           act != state.staff[index].act, !availableActs.contains(act) { return }
        switch state.staff[index].role {
        case .entertainer:
            state.staff[index].act = style.act
            state.staff[index].primaryColour = style.primary
        case .mascot:
            state.staff[index].costume = style.costume
            state.staff[index].primaryColour = style.primary
            state.staff[index].secondaryColour = style.secondary
            state.staff[index].trimColour = style.trim
        case .janitor, .mechanic, .security:
            return
        }
        refreshUI()
    }

    func fireStaff(id: UUID) {
        if movingStaffID == id { cancelStaffMove() }
        state.staff.removeAll { $0.id == id }
        if case .staff(let selectedID) = selection?.identity, selectedID == id {
            selection = nil
        }
        refreshUI()
    }

    // MARK: - Upgrades

    /// What the next level of an upgrade costs on a ride, or nil when it is
    /// already at its maximum.
    func upgradeCost(_ kind: RideUpgradeKind, attractionID: UUID) -> Double? {
        guard let attraction = state.attraction(id: attractionID),
              let definition = UpgradeContent.rideUpgrade(kind),
              let base = attraction.baseDefinition else { return nil }
        if kind == .holiday && !makeoverAvailable(for: base) { return nil }
        let next = attraction.upgradeLevel(kind) + 1
        guard next <= definition.maxLevel else { return nil }
        return definition.cost(forLevel: next, ridePrice: base.purchasePrice)
    }

    func canAffordUpgrade(_ kind: RideUpgradeKind, attractionID: UUID) -> Bool {
        guard let cost = upgradeCost(kind, attractionID: attractionID) else { return false }
        return state.ledger.canAfford(cost)
    }

    @discardableResult
    func buyUpgrade(_ kind: RideUpgradeKind, attractionID: UUID) -> Bool {
        guard let cost = upgradeCost(kind, attractionID: attractionID),
              state.ledger.canAfford(cost),
              let index = state.attractionIndex(id: attractionID) else { return false }

        state.ledger.spend(cost, on: .construction)
        let next = state.attractions[index].upgradeLevel(kind) + 1
        state.attractions[index].upgrades[kind.rawValue] = next
        state.statistics.upgradesBoughtTotal += 1

        // Theming decorates the ground around the ride, so the beauty field
        // has to be rebuilt the same way placing scenery rebuilds it.
        if kind == .theming || kind == .holiday { state.refreshBeauty() }

        refreshUI()
        return true
    }

    // MARK: - Shop upgrades

    func shopUpgradeCost(_ kind: ShopUpgradeKind, facilityID: UUID) -> Double? {
        guard let facility = state.facility(id: facilityID),
              let base = facility.baseDefinition,
              base.acceptsUpgrades,
              kind.isOffered(for: base.kind) else { return nil }
        let next = facility.upgradeLevel(kind) + 1
        guard next <= kind.maxLevel else { return nil }
        return kind.cost(forLevel: next, shopPrice: base.purchasePrice)
    }

    @discardableResult
    func buyShopUpgrade(_ kind: ShopUpgradeKind, facilityID: UUID) -> Bool {
        guard let cost = shopUpgradeCost(kind, facilityID: facilityID),
              state.ledger.canAfford(cost),
              let index = state.facilityIndex(id: facilityID) else { return false }

        state.ledger.spend(cost, on: .construction)
        let next = state.facilities[index].upgradeLevel(kind) + 1
        state.facilities[index].upgrades[kind.rawValue] = next
        state.statistics.upgradesBoughtTotal += 1

        refreshUI()
        return true
    }

    /// What paving the next stretch of car park costs, or nil once it is
    /// finished.
    func carParkUpgradeCost() -> Double? {
        CarParkContent.cost(forLevel: state.carParkLevel + 1)
    }

    @discardableResult
    func upgradeCarPark() -> Bool {
        guard let cost = carParkUpgradeCost(), state.ledger.canAfford(cost) else { return false }
        state.ledger.spend(cost, on: .construction)
        state.carParkLevel += 1
        refreshUI()
        return true
    }

    /// What the next level of training costs for one employee, or nil when
    /// they have had all of it.
    func trainingCost(staffID: UUID) -> Double? {
        guard let member = state.staffMember(id: staffID),
              let definition = member.definition else { return nil }
        let next = member.trainingLevel + 1
        guard next <= UpgradeContent.staffTraining.maxLevel else { return nil }
        return UpgradeContent.staffTraining.cost(forLevel: next,
                                                 hiringCost: definition.hiringCost)
    }

    @discardableResult
    func trainStaff(id: UUID) -> Bool {
        guard let cost = trainingCost(staffID: id),
              state.ledger.canAfford(cost),
              let index = state.staffIndex(id: id) else { return false }

        state.ledger.spend(cost, on: .wages)
        state.staff[index].trainingLevel += 1
        refreshUI()
        return true
    }

    // MARK: - Dashboards

    func makeFinanceSnapshot() -> FinanceSnapshot {
        FinanceSnapshot(ledger: state.ledger)
    }

    /// The columns behind the finance chart.
    func makeFinanceSeries(range: FinanceRange) -> [FinancePoint] {
        FinanceSeriesBuilder.points(from: state.ledger.history, range: range)
    }

    func makeDashboardSnapshot() -> DashboardSnapshot {
        DashboardSnapshot(state: state, ratingComponents: engine.ratingBreakdown(state: state))
    }

    // MARK: - Saving

    func save() {
        do {
            try saveService.save(state, to: location)
            saveMessage = "Park saved."
        } catch {
            saveMessage = "Could not save: \(error.localizedDescription)"
        }
    }

    private func autosave() {
        try? saveService.save(state, to: location)
    }

    func saveOnBackground() {
        autosave()
    }

    func clearSaveMessage() {
        saveMessage = nil
        notice = nil
    }

    // MARK: - UI snapshots

    /// Dismissed by the celebration view once its animation has run.
    func dismissCelebration() {
        celebration = nil
        celebrationShownAt = nil
    }

    func makeAchievementProgress() -> [AchievementProgress] {
        AchievementSystem.progress(state: state)
    }

    private func refreshUI() {
        applyBoosts()
        hud = HUDSnapshot(state: state)

        if celebration == nil, !state.pendingAwards.isEmpty {
            celebration = state.pendingAwards.removeFirst()
            celebrationShownAt = Date()
            celebrationRemaining = 1
        }
        expireCards()
        drainTrialResult()
        drainEvents()
        alerts = Array(state.alerts.suffix(12).reversed())

        if let current = selection?.identity {
            selection = makeSelection(current)
        }

        refreshTutorial()
    }

    // MARK: - Tips

    /// Offers the player a piece of advice when the park is in a state one
    /// applies to. The park behind the main menu never teaches anybody
    /// anything, so it is left out of this entirely.
    private func refreshTutorial() {
        guard !isDemo else { return }
        if tutorial.evaluate(tutorialSignals()) {
            currentTip = tutorial.current
        }
    }

    private func tutorialSignals() -> TutorialSignals {
        var signals = TutorialSignals()
        signals.day = state.clock.day
        signals.minutesPlayed = state.clock.simTime / 60
        signals.guestCount = state.guestCount
        signals.cash = state.ledger.cash
        signals.averageHappiness = state.averageHappiness
        signals.rideCount = state.attractions.count
        signals.staffCount = state.staff.count
        signals.mechanicCount = state.staffCount(role: .mechanic)
        signals.janitorCount = state.staffCount(role: .janitor)
        signals.litteredTiles = state.map.litteredTiles.count
        signals.brokenRides = state.attractions.filter(\.isBroken).count
        signals.longestQueue = state.attractions.map(\.queue.count).max() ?? 0
        signals.isBuilding = build.isActive
        signals.isPlacing = build.pending != nil
        signals.isFreeBuild = state.mode.hasUnlimitedMoney
        signals.isTrial = state.mode == .trial
        signals.securityCount = state.staffCount(role: .security)
        signals.sceneryCount = state.scenery.count
        signals.impoundedRides = state.attractions.filter(\.isImpounded).count

        for facility in state.facilities {
            guard let definition = facility.definition else { continue }
            if definition.acceptsUpgrades && facility.upgrades.isEmpty {
                signals.unimprovedShops += 1
            }
            switch definition.kind {
            case .food, .drink: signals.shopCount += 1
            case .game: signals.boothCount += 1
            case .bench: signals.benchCount += 1
            case .bathroom: signals.hasRestroom = true
            case .bin: signals.hasBin = true
            case .atm: break
            case .souvenir: break
            }
        }

        return signals
    }

    /// Takes the next rare event off whichever queue has one waiting.
    ///
    /// Order is a priority, not a coincidence: something that shut a ride
    /// matters more than something that filled the gate.
    /// Shows a trial's end, and records a win on the ladder.
    ///
    /// Recorded here rather than in the simulation: the ladder belongs to the
    /// player, not to the park, and the simulation never touches anything
    /// outside the park it is running.
    private func drainTrialResult() {
        guard trialResult == nil, !isDemo, let result = state.pendingTrialResult else { return }
        state.pendingTrialResult = nil

        var isFirstWin = false
        var rewards: [HolidayReward] = []
        if result.won, let trial = result.trial {
            if trial.isHoliday {
                isFirstWin = !holidayStore.isCompleted(trial)
                rewards = holidayStore.recordWin(trial)
            } else {
                isFirstWin = TrialProgressStore().recordWin(trial, day: result.day)
            }
        }
        let ladder = result.trial?.isHoliday == true ? TrialContent.holiday : TrialContent.all
        let next = result.trial.flatMap { trial in
            ladder.first { $0.number == trial.number + 1 }
        }
        trialResult = TrialResultReport(result: result, isFirstWin: isFirstWin, nextTrial: next, rewards: rewards)
        // Saved at once, so a win is never lost to the app closing on the
        // card that announced it.
        autosave()
    }

    func dismissTrialResult() {
        trialResult = nil
    }

    /// Carries the player's boosts into the park, and takes them away again
    /// when they lapse.
    ///
    /// Done on the UI refresh rather than on a timer of its own: it is five
    /// times a second, it costs two date comparisons, and it means a boost
    /// running out is noticed without anything else having to be scheduled.
    private func applyBoosts() {
        // Re-read every refresh rather than once at launch, so a point moved
        // in the perk tree is felt in the park behind it straight away.
        let perks = perkStore.bonuses
        if state.perks != perks { state.perks = perks }

        let effects = AdBoostEffects { boosts.isActive($0) }
        if state.adBoosts != effects { state.adBoosts = effects }
        if state.clock.speed.needsBoost, !isTurboUnlocked {
            state.clock.speed = .veryFast
            engine.resetTiming()
            boosts.refresh()
        }
    }

    /// Retires a card once it has had its time. Driven from the same UI
    /// refresh as everything else, so it keeps running while the park is
    /// paused and cannot be lost to a view being rebuilt.
    private func expireCards() {
        if let shownAt = celebrationShownAt {
            let elapsed = Date().timeIntervalSince(shownAt)
            celebrationRemaining = max(0, 1 - elapsed / Self.celebrationDwell)
            if celebrationRemaining <= 0 { dismissCelebration() }
        }
        if let shownAt = eventShownAt {
            let elapsed = Date().timeIntervalSince(shownAt)
            eventRemaining = max(0, 1 - elapsed / Self.eventDwell)
            if eventRemaining <= 0 { dismissEvent() }
        }
    }

    private func drainEvents() {
        guard event == nil else { return }
        if !state.pendingEjections.isEmpty {
            event = .ejection(state.pendingEjections.removeFirst())
        } else if !state.pendingReviews.isEmpty {
            event = .review(state.pendingReviews.removeFirst())
        } else if !state.pendingInspections.isEmpty {
            event = .inspection(state.pendingInspections.removeFirst())
        } else if !state.pendingPromotions.isEmpty {
            event = .promotion(state.pendingPromotions.removeFirst())
        } else if !state.pendingTourBuses.isEmpty {
            event = .tourBus(state.pendingTourBuses.removeFirst())
        }
        if event != nil {
            eventShownAt = Date()
            eventRemaining = 1
        }
    }

    /// Dismissed by the event's card once it has been read, or by its own
    /// time running out.
    func dismissEvent() {
        event = nil
        eventShownAt = nil
    }

    /// The player has read the tip on screen.
    func dismissTip() {
        tutorial.dismissCurrent()
        currentTip = nil
    }

    var tipsEnabled: Bool { tutorial.isEnabled }

    func setTipsEnabled(_ enabled: Bool) {
        tutorial.setEnabled(enabled)
        currentTip = tutorial.current
        refreshUI()
    }

    /// Offers every tip again, for a player handing the game to somebody else.
    func resetTips() {
        tutorial.reset()
        currentTip = nil
        refreshUI()
    }

    var tipsReadText: String {
        "\(tutorial.tipsRead) of \(tutorial.tipsTotal) read"
    }

    private func makeSelection(_ identity: SelectionIdentity) -> SelectionDetail? {
        switch identity {
        case .guest(let id):
            guard let guest = state.guest(id: id) else { return nil }
            return .guest(GuestDetail(guest: guest, state: state))
        case .attraction(let id):
            guard let attraction = state.attraction(id: id) else { return nil }
            let offered = attraction.baseDefinition.map { makeoverAvailable(for: $0) } ?? false
            return .attraction(AttractionDetail(attraction: attraction, makeoverOffered: offered))
        case .facility(let id):
            guard let facility = state.facility(id: id) else { return nil }
            return .facility(FacilityDetail(facility: facility))
        case .staff(let id):
            guard let member = state.staffMember(id: id) else { return nil }
            return .staff(StaffDetail(staff: member, state: state))
        case .scenery(let id):
            guard let item = state.scenery.first(where: { $0.id == id }) else { return nil }
            return .scenery(SceneryDetail(item: item, scheme: state.scheme))
        }
    }
}

// MARK: - Supporting types

struct BuildState {
    var isActive = false
    var isDemolishing = false
    /// While drawing, a one-finger drag paints walkway instead of moving the
    /// camera. Off by default so dragging the map is never destructive.
    var isDrawing = false
    var category: BuildCategory = .path
    /// Quarter turns clockwise applied to whatever is about to be placed.
    /// Kept across placements, so a row of benches all face the same way.
    var rotation = 0
    /// Which cut of the selected thing to build, or nil to let each one pick
    /// its own.
    var variant: Int?
    /// A colour for the thing about to be built, where it comes in several.
    var colour: ParkColour?
    /// A placement lined up and waiting to be confirmed. Nothing has been
    /// built or charged while this is set.
    var pending: PendingPlacement?
    /// Which shelf of the ride list is on show, or nil for all of them.
    var rideGroup: RideGroup?
    var selectedID: String?
    var ghost: GridCoord?
    var ghostValid = false
    var ghostReason: String?
}

/// Somewhere a building is about to go, once the player says so.
struct PendingPlacement: Equatable {
    let definitionID: String
    var origin: GridCoord
    var rotation: Int
}

/// Somewhere the camera has been asked to go, in tile coordinates.
struct CameraRequest: Equatable {
    let id = UUID()
    let point: CGPoint
}

struct PendingDemolition: Identifiable {
    let id = UUID()
    let coord: GridCoord
    let name: String
    let refund: Double
}

enum SelectionIdentity: Equatable {
    case guest(UUID)
    case attraction(UUID)
    case facility(UUID)
    case staff(UUID)
    case scenery(UUID)
}

enum SelectionDetail {
    case guest(GuestDetail)
    case attraction(AttractionDetail)
    case facility(FacilityDetail)
    case staff(StaffDetail)
    case scenery(SceneryDetail)

    var identity: SelectionIdentity {
        switch self {
        case .guest(let detail): return .guest(detail.id)
        case .attraction(let detail): return .attraction(detail.id)
        case .facility(let detail): return .facility(detail.id)
        case .staff(let detail): return .staff(detail.id)
        case .scenery(let detail): return .scenery(detail.id)
        }
    }
}
