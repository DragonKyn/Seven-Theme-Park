import SpriteKit
import SwiftUI

/// The title screen, over a live park running the real simulation.
///
/// The park behind it is the best thing on the screen, so the menu keeps out
/// of its way: a masthead at the top, the controls in a single column low
/// enough to leave the middle of the park visible, and scrims only where text
/// actually sits.
struct MainMenuView: View {
    @EnvironmentObject private var router: AppRouter
    @State private var showingNewGame = false
    @State private var showingTrials = false
    @State private var showingAbout = false
    @State private var showingDisplay = false
    @State private var showingAnnouncement = false
    @State private var showingGift = false
    @State private var ladderOnHoliday = false
    @State private var demo: DemoParkBackdrop?
    /// The slot the player has asked to delete, held until they confirm.
    @State private var slotToDelete: Int?

    var body: some View {
        ZStack {
            backdrop
                .ignoresSafeArea()

            if HolidaySeason.isActive() && demo == nil {
                SnowOverlayView(flakes: 80).ignoresSafeArea()
            }

            LinearGradient(stops: [
                .init(color: .black.opacity(0.70), location: 0.00),
                .init(color: .black.opacity(0.20), location: 0.30),
                .init(color: .black.opacity(0.12), location: 0.46),
                .init(color: .black.opacity(0.78), location: 1.00)
            ], startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()

            VStack(spacing: 0) {
                masthead
                    .padding(.top, 22)

                Spacer(minLength: 12)

                VStack(spacing: 14) {
                    primaryActions
                    savedParks
                    footerLinks
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 22)
            }
        }
        .sheet(isPresented: $showingNewGame) {
            NewParkSheet(summaries: router.slotSummaries,
                         suggestedSlot: firstEmptySlot()) { name, mode, map, slot in
                router.startNewGame(named: name, mode: mode, map: map, in: slot)
                showingNewGame = false
            }
        }
        .confirmationDialog("Delete this park?",
                            isPresented: Binding(get: { slotToDelete != nil },
                                                 set: { if !$0 { slotToDelete = nil } }),
                            titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                if let slot = slotToDelete { router.deleteSave(in: slot) }
                slotToDelete = nil
            }
            Button("Keep it", role: .cancel) { slotToDelete = nil }
        } message: {
            if let slot = slotToDelete, let summary = router.slotSummaries[slot] {
                Text("\(summary.parkName) is on day \(summary.day). This cannot be undone.")
            } else {
                Text("This cannot be undone.")
            }
        }
        .fullScreenCover(isPresented: $showingTrials) {
            TrialLadderView(startOnHoliday: ladderOnHoliday)
        }
        .sheet(isPresented: $showingAbout) {
            AboutView()
        }
        .sheet(isPresented: $showingDisplay) {
            DisplaySettingsView(settings: DisplaySettings.shared)
        }
        // Built off the main thread: the live park behind the menu takes a
        // while to set up, and the menu should not wait for it.
        .task {
            guard demo == nil, GraphicsBudget.animatesMenuBackdrop else { return }
            let park = await DemoParkBackdrop.buildPark()
            guard !Task.isCancelled else { return }
            demo = DemoParkBackdrop(state: park)
        }
        .onAppear {
            router.refreshSlots()
            router.refreshTrials()
            if router.opensLadderOnMenu {
                router.opensLadderOnMenu = false
                ladderOnHoliday = router.opensHolidayTab
                router.opensHolidayTab = false
                showingTrials = true
            }
            // The holiday announcement, a moment after the menu is up, until it has been put away for the year.
            if HolidayStore().shouldAnnounce() {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { showingAnnouncement = true }
            } else if HolidayGifts.isAvailable() {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { showingGift = true }
            }
        }
        .overlay {
            if showingAnnouncement {
                HolidayAnnouncementView(onSeeTrials: { ladderOnHoliday = true; showingTrials = true },
                                        onDismiss: {
                                            showingAnnouncement = false
                                            // Today's gift is next, once the announcement is out of the way.
                                            if HolidayGifts.isAvailable() { showingGift = true }
                                        })
                    .ignoresSafeArea()
            }
            if showingGift {
                HolidayGiftView(onDismiss: { showingGift = false })
                    .ignoresSafeArea()
            }
        }
    }

    // MARK: - Masthead

    private var masthead: some View {
        VStack(spacing: 7) {
            // Lights across the top of the screen while the event is on.
            if HolidaySeason.isActive() {
                FestiveLights().padding(.horizontal, 12)
            }

            Text(AppInfo.gameName)
                .font(.system(size: 46, weight: .heavy, design: .rounded))
                .foregroundStyle(
                    LinearGradient(colors: [Theme.money, Theme.moneyDeep],
                                   startPoint: .top,
                                   endPoint: .bottom)
                )
                .shadow(color: .black.opacity(0.55), radius: 10, y: 3)

            TaglineView(taglines: AppInfo.activeTaglines)

            if HolidaySeason.isActive() {
                HolidayRibbon()
            }

            // A hairline under the title, brightest in the middle, which is
            // enough to make the masthead read as a unit.
            LinearGradient(colors: [.clear, .white.opacity(0.55), .clear],
                           startPoint: .leading,
                           endPoint: .trailing)
                .frame(width: 190, height: 1)
                .padding(.top, 3)
        }
    }

    // MARK: - Actions

    @ViewBuilder
    private var primaryActions: some View {
        if let slot = router.mostRecentSlot, let summary = router.slotSummaries[slot] {
            Button {
                router.loadGame(from: slot)
            } label: {
                MenuButtonLabel(title: "Continue",
                                subtitle: "\(summary.parkName), day \(summary.day)",
                                symbol: "play.fill",
                                prominent: true)
            }
        }

        Button {
            ladderOnHoliday = false
            showingTrials = true
        } label: {
            MenuButtonLabel(title: "Park Trials",
                            subtitle: HolidaySeason.isActive()
                                ? "\(router.completedTrials.count) of \(TrialContent.all.count) medals · plus the 12 Days of Holiday Wonder"
                                : "\(router.completedTrials.count) of \(TrialContent.all.count) medals · parks on a deadline",
                            symbol: "flag.checkered",
                            prominent: false)
        }

        Button {
            showingNewGame = true
        } label: {
            MenuButtonLabel(title: "New Park",
                            subtitle: "Pick a map, normal or free build",
                            symbol: "plus",
                            prominent: router.slotSummaries.isEmpty)
        }
    }

    /// Small and at the foot of the menu: both matter, but nobody opens the
    /// game to read them.
    private var footerLinks: some View {
        HStack(spacing: 8) {
            aboutLink
            displayLink
        }
    }

    private var displayLink: some View {
        Button {
            showingDisplay = true
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(Theme.accent)
                Text("Graphics")
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white.opacity(0.75))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(Capsule().fill(Color.black.opacity(0.30)))
        }
        .buttonStyle(.plain)
    }

    private var aboutLink: some View {
        Button {
            showingAbout = true
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "heart.fill")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(Theme.danger)
                Text("About \(AppInfo.gameName)")
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white.opacity(0.75))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(Capsule().fill(Color.black.opacity(0.30)))
        }
        .buttonStyle(.plain)
    }

    private var savedParks: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("SAVED PARKS")
                .font(.system(size: 10, weight: .bold, design: .rounded))
                .tracking(1.6)
                .foregroundStyle(.white.opacity(0.62))
                .padding(.leading, 4)

            ForEach(0..<SaveGameService.slotCount, id: \.self) { slot in
                SaveSlotRow(slot: slot,
                            summary: router.slotSummaries[slot],
                            onLoad: { router.loadGame(from: slot) },
                            onDelete: { slotToDelete = slot })
            }
        }
    }

    @ViewBuilder
    private var backdrop: some View {
        if let demo {
            SpriteView(scene: demo.scene,
                       preferredFramesPerSecond: GraphicsBudget.framesPerSecond,
                       options: [.ignoresSiblingOrder])
                .allowsHitTesting(false)
        } else {
            LinearGradient(colors: [Color(red: 0.20, green: 0.44, blue: 0.62),
                                    Color(red: 0.36, green: 0.66, blue: 0.45)],
                           startPoint: .top,
                           endPoint: .bottom)
        }
    }

    /// The first slot with nothing in it, or nil when every slot holds a park.
    ///
    /// Nil, not slot zero: falling back to a slot that is in use is how a
    /// player's park gets overwritten by a button they thought was safe.
    private func firstEmptySlot() -> Int? {
        for slot in 0..<SaveGameService.slotCount where router.slotSummaries[slot] == nil {
            return slot
        }
        return nil
    }
}

// MARK: - Buttons

private struct MenuButtonLabel: View {
    let title: String
    let subtitle: String
    let symbol: String
    let prominent: Bool

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .heavy))
                .frame(width: 34, height: 34)
                .background(
                    Circle().fill(prominent ? Color.black.opacity(0.14) : Color.white.opacity(0.14))
                )

            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(.headline, design: .rounded).weight(.heavy))
                Text(subtitle)
                    .font(.system(size: 11, weight: .medium, design: .rounded))
                    .opacity(0.72)
                    .lineLimit(1)
            }

            Spacer(minLength: 0)

            Image(systemName: "chevron.right")
                .font(.system(size: 12, weight: .bold))
                .opacity(0.45)
        }
        .foregroundStyle(prominent ? Color.black.opacity(0.88) : .white)
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(background)
        .shadow(color: .black.opacity(prominent ? 0.35 : 0.25), radius: 8, y: 3)
    }

    @ViewBuilder
    private var background: some View {
        if prominent {
            RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous)
                .fill(Theme.moneyGradient)
                .overlay(
                    RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous)
                        .strokeBorder(.white.opacity(0.45), lineWidth: 1)
                )
        } else {
            RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous)
                .fill(LinearGradient(colors: [Theme.panelTop.opacity(0.92),
                                              Theme.panelBottom.opacity(0.92)],
                                     startPoint: .top,
                                     endPoint: .bottom))
                .overlay(
                    RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous)
                        .strokeBorder(.white.opacity(0.18), lineWidth: 1)
                )
        }
    }
}

// MARK: - Save slots

private struct SaveSlotRow: View {
    let slot: Int
    let summary: SaveSlotSummary?
    let onLoad: () -> Void
    let onDelete: () -> Void

    var body: some View {
        if let summary {
            filled(summary)
        } else {
            empty
        }
    }

    private func filled(_ summary: SaveSlotSummary) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(summary.parkName)
                        .font(.system(size: 14, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                        .lineLimit(1)

                    if summary.mode != .normal {
                        Label(summary.mode.displayName, systemImage: summary.mode.symbolName)
                            .labelStyle(.iconOnly)
                            .font(.system(size: 10, weight: .bold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(Theme.accent.opacity(0.35)))
                            .foregroundStyle(.white)
                    }
                }

                HStack(spacing: 6) {
                    StarRatingView(stars: stars(for: summary.parkRating))
                    Text("Day \(summary.day)")
                        .font(.system(size: 10, weight: .medium, design: .rounded))
                        .foregroundStyle(.white.opacity(0.70))
                    Text("\(summary.guestCount) guests")
                        .font(.system(size: 10, weight: .medium, design: .rounded))
                        .foregroundStyle(.white.opacity(0.70))
                }
                .lineLimit(1)

                // The balance gets its own chip on its own line. A park doing
                // well can carry a lot of digits, and sharing a row with the
                // rest of the numbers pushed it onto a second line.
                Text(summary.mode == .freeBuild
                     ? "Unlimited"
                     : CurrencyFormatter.compact(summary.cash))
                    .font(.system(size: 12, weight: .heavy, design: .rounded))
                    .foregroundStyle(.black.opacity(0.85))
                    .lineLimit(1)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Theme.moneyGradient))
            }

            Spacer(minLength: 0)

            Button(action: onLoad) {
                Text("Load")
                    .font(.system(size: 12, weight: .bold, design: .rounded))
                    .padding(.horizontal, 12)
                    .frame(height: 30)
                    .background(Capsule().fill(.white.opacity(0.92)))
                    .foregroundStyle(.black)
            }

            Button(role: .destructive, action: onDelete) {
                Image(systemName: "trash")
                    .font(.system(size: 12, weight: .semibold))
                    .frame(width: 30, height: 30)
                    .background(Circle().fill(.white.opacity(0.12)))
                    .foregroundStyle(.white.opacity(0.85))
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.black.opacity(0.34))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(.white.opacity(0.12), lineWidth: 1)
                )
        )
    }

    private var empty: some View {
        HStack {
            Text("Slot \(slot + 1)")
                .font(.system(size: 12, weight: .semibold, design: .rounded))
                .foregroundStyle(.white.opacity(0.45))
            Spacer()
            Text("Empty")
                .font(.system(size: 11, weight: .medium, design: .rounded))
                .foregroundStyle(.white.opacity(0.35))
        }
        .padding(.horizontal, 10)
        .frame(height: 40)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(.white.opacity(0.16), style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
        )
    }

    /// Mirrors `GameState.starRating`. The summary stores the raw rating so
    /// the menu never has to open a save to draw a row.
    private func stars(for rating: Double) -> Int {
        switch rating {
        case ..<20: return 1
        case ..<40: return 2
        case ..<60: return 3
        case ..<80: return 4
        default: return 5
        }
    }
}

// MARK: - New park

private struct NewParkSheet: View {
    @EnvironmentObject private var router: AppRouter
    let summaries: [Int: SaveSlotSummary]
    let suggestedSlot: Int?
    let onStart: (String, GameMode, MapBlueprint, Int) -> Void

    @State private var parkName = ""
    @State private var mode: GameMode = .normal
    /// Nil until a slot is chosen. With every slot full there is nothing to
    /// suggest, and the player has to say which park to give up.
    @State private var slot: Int?
    /// Set when Start was pressed on a slot that holds a park, until the
    /// player confirms they mean to replace it.
    @State private var confirmingReplace = false
    @State private var mapID = MapCatalogue.openMeadowID
    /// The map being drawn or edited, if the editor is open. A new map is a
    /// fresh value rather than nil, so one presentation covers both.
    @State private var editing: MapEditorRequest?
    @State private var mapToDelete: MapBlueprint?
    @Environment(\.dismiss) private var dismiss

    private var selectedMap: MapBlueprint {
        router.availableMaps.first { $0.id == mapID } ?? MapCatalogue.openMeadow
    }

    var body: some View {
        NavigationContainer {
            Form {
                Section("Park name") {
                    TextField("New Park", text: $parkName)
                }

                Section {
                    MapPickerView(maps: router.availableMaps,
                                  selectedID: $mapID,
                                  onCreate: { editing = MapEditorRequest(map: nil) },
                                  onEdit: { blueprint in
                                      editing = MapEditorRequest(map: router.customMap(forBlueprintID: blueprint.id))
                                  },
                                  onDelete: { mapToDelete = $0 })
                        .listRowInsets(EdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12))
                } header: {
                    Text("Map")
                } footer: {
                    Text("Hold a map you drew to edit or delete it.")
                }

                Section("Mode") {
                    ForEach(GameMode.sandboxModes) { option in
                        Button {
                            mode = option
                        } label: {
                            HStack(alignment: .top, spacing: 11) {
                                Image(systemName: option.symbolName)
                                    .font(.system(size: 15, weight: .semibold))
                                    .frame(width: 24)
                                    .foregroundStyle(mode == option ? Color.accentColor : .secondary)

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(option.displayName)
                                        .font(.system(.subheadline, design: .rounded).weight(.semibold))
                                    Text(option.summary)
                                        .font(.footnote)
                                        .foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }

                                Spacer(minLength: 0)

                                if mode == option {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundStyle(Color.accentColor)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }

                Section {
                    Picker("Slot", selection: $slot) {
                        ForEach(0..<SaveGameService.slotCount, id: \.self) { index in
                            Text(slotLabel(index)).tag(Optional(index))
                        }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                } header: {
                    Text("Save slot")
                } footer: {
                    if suggestedSlot == nil {
                        Text("All three slots are full. Pick the park to replace; you will be asked to confirm before anything is deleted.")
                    }
                }

                Section {
                    Text(footnote)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("New Park")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Start") { start() }
                        .font(.body.weight(.semibold))
                        .disabled(slot == nil)
                }
            }
            .onAppear { slot = suggestedSlot }
            .alert("Replace this park?",
                   isPresented: $confirmingReplace) {
                Button("Replace it", role: .destructive) {
                    if let slot { onStart(parkName, mode, selectedMap, slot) }
                }
                Button("Keep it", role: .cancel) {}
            } message: {
                if let slot, let existing = summaries[slot] {
                    Text("\(existing.parkName) in slot \(slot + 1) will be deleted for good to make room. This cannot be undone.")
                }
            }
            .fullScreenCover(item: $editing) { request in
                MapEditorView(editing: request.map) { saved in
                    router.saveCustomMap(saved)
                    mapID = saved.blueprint.id
                }
            }
            .confirmationDialog("Delete this map?",
                                isPresented: Binding(get: { mapToDelete != nil },
                                                     set: { if !$0 { mapToDelete = nil } }),
                                titleVisibility: .visible) {
                Button("Delete", role: .destructive) {
                    if let blueprint = mapToDelete,
                       let map = router.customMap(forBlueprintID: blueprint.id) {
                        router.deleteCustomMap(id: map.id)
                        if mapID == blueprint.id { mapID = MapCatalogue.openMeadowID }
                    }
                    mapToDelete = nil
                }
                Button("Keep it", role: .cancel) { mapToDelete = nil }
            } message: {
                Text("Parks already built on it are not affected.")
            }
        }
    }

    private var footnote: String {
        switch mode {
        case .normal:
            return "You start with \(CurrencyFormatter.short(Balance.startingCash)), a park entrance and a short walkway. Everything else is up to you."
        case .trial:
            return "Trials are started from the Park Trials ladder."
        case .freeBuild:
            return "Build without paying for any of it. The books still record what everything would have cost, so the finance screen still tells you whether the park could support itself."
        }
    }

    private func start() {
        guard let slot else { return }
        if summaries[slot] != nil {
            confirmingReplace = true
        } else {
            onStart(parkName, mode, selectedMap, slot)
        }
    }

    private func slotLabel(_ index: Int) -> String {
        if let summary = summaries[index] {
            return "Slot \(index + 1), overwrite \(summary.parkName)"
        }
        return "Slot \(index + 1), empty"
    }
}

/// Asks for the map editor to open, on a new map or an existing one.
private struct MapEditorRequest: Identifiable {
    let id = UUID()
    let map: CustomMap?
}
