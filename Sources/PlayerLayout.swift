import SwiftUI
import MediaPlayer
import AVFoundation
import Combine

/// Each control has one stable identity; required controls survive every saved-layout edit.
enum PlayerControl: String, Codable, CaseIterable, Identifiable {
    case artwork, title, seek, playPause, previous, next, repeatMode, shuffle, skipBackward, skipForward, favorite, queue, lyrics, lyricsPreview, shortLyrics, volume, vocals, instruments
    var id: String { rawValue }
    var required: Bool { self == .seek || self == .playPause }
    var name: String { switch self {
    case .artwork: "Cover Art"
    case .title: "Song & Artist"
    case .seek: "Playback Position"
    case .playPause: "Play / Pause"
    case .previous: "Previous Song"
    case .next: "Next Song"
    case .repeatMode: "Repeat"
    case .shuffle: "Shuffle"
    case .skipBackward: "Skip Backward a Few Seconds"
    case .skipForward: "Skip Forward a Few Seconds"
    case .favorite: "Favorites"
    case .queue: "Queue"
    case .lyrics: "Lyrics"
    case .lyricsPreview: String(localized: "Live Lyrics")
    case .shortLyrics: String(localized: "Short Lyrics")
    case .volume: "Volume"
    case .vocals: "Vocals"
    case .instruments: "Background Music"
    } }
    var symbol: String { switch self {
    case .artwork: "square"
    case .title: "textformat"
    case .seek: "slider.horizontal.below.rectangle"
    case .playPause: "playpause.fill"
    case .previous: "backward.end.fill"
    case .next: "forward.end.fill"
    case .repeatMode: "repeat"
    case .shuffle: "shuffle"
    case .skipBackward: "gobackward.15"
    case .skipForward: "goforward.15"
    case .favorite: FavoriteSymbolStyle.current.symbol()
    case .queue: "list.bullet"
    case .lyrics, .lyricsPreview: "quote.bubble"
    case .shortLyrics: "text.line.first.and.arrowtriangle.forward"
    case .volume: "speaker.wave.2.fill"
    case .vocals: "mic.fill"
    case .instruments: "music.note"
    } }
    var defaultWidth: Int { self == .title ? 3 : ([.artwork, .lyricsPreview, .shortLyrics, .seek, .volume, .vocals, .instruments].contains(self) ? 4 : (self == .playPause ? 2 : 1)) }
    var defaultHeight: Int { self == .artwork ? 4 : (self == .lyricsPreview ? 2 : 1) }
}
struct PlayerTile: Codable, Equatable, Identifiable {
    let control: PlayerControl
    var width: Int
    var height: Int
    var column: Int?
    var row: Int?
    var id: String { control.rawValue }
    init(_ control: PlayerControl) { self.control = control; width = control.defaultWidth; height = control.defaultHeight }
}
struct PlayerTilePlacement: Identifiable {
    let tile: PlayerTile
    let column: Int
    let row: Int
    var id: String { tile.id }
}
@MainActor
final class PlayerLayoutStore: ObservableObject {
    static let shared = PlayerLayoutStore()
    static let defaults: [PlayerTile] = {
        let cells: [(PlayerControl, Int, Int)] = [(.artwork, 0, 0), (.shortLyrics, 0, 4), (.title, 0, 5), (.lyrics, 3, 5), (.seek, 0, 6), (.previous, 0, 7), (.playPause, 1, 7), (.next, 3, 7), (.shuffle, 0, 8), (.repeatMode, 1, 8), (.favorite, 2, 8), (.queue, 3, 8), (.lyricsPreview, 0, 9), (.volume, 0, 11)]
        return cells.map { control, column, row in
            var tile = PlayerTile(control); tile.column = column; tile.row = row; return tile
        }
    }()
    @Published private(set) var tiles: [PlayerTile]
    private let preferences: UserDefaults
    init(preferences: UserDefaults = .standard) {
        self.preferences = preferences
        let saved = preferences.data(forKey: "medio.player.layout.v1").flatMap { try? JSONDecoder().decode([PlayerTile].self, from: $0) }
        var initial = saved ?? Self.defaults
        let legacy: [(PlayerControl, Int, Int)] = [(.artwork, 0, 0), (.title, 0, 4), (.lyricsPreview, 0, 5), (.seek, 0, 7), (.previous, 0, 8), (.playPause, 1, 8), (.next, 3, 8), (.shuffle, 0, 9), (.repeatMode, 1, 9), (.favorite, 2, 9), (.queue, 3, 9), (.volume, 0, 10), (.lyrics, 0, 11)]
        if let saved, saved.count == legacy.count, legacy.allSatisfy({ control, column, row in
            saved.contains { $0.control == control && $0.column == column && $0.row == row && $0.width == control.defaultWidth && $0.height == control.defaultHeight }
        }) { initial = Self.defaults }
        if saved == nil && preferences.bool(forKey: "medio.playback.showSkipButtons") { initial += [.skipBackward, .skipForward].map(PlayerTile.init) }
        if saved != nil, initial.allSatisfy({ $0.column == nil && $0.row == nil && (1...4).contains($0.width) && (1...4).contains($0.height) }) {
            let oldPositions = Self.placements(initial)
            for index in initial.indices {
                if let position = oldPositions.first(where: { $0.id == initial[index].id }) { initial[index].column = position.column; initial[index].row = position.row }
            }
        }
        tiles = Self.normalized(initial)
        pinPositions()
    }
    static func normalized(_ tiles: [PlayerTile]) -> [PlayerTile] {
        var seen = Set<PlayerControl>()
        var result = tiles.filter { seen.insert($0.control).inserted }.map { original in
            var tile = original
            if original.control == .title { tile.width = 3; tile.height = 1 }
            else if [.seek, .volume, .vocals, .instruments].contains(tile.control) {
                if tile.control != .seek && tile.width == 1 && tile.height == 2 { }
                else { tile.width = min(4, max(2, tile.width)); tile.height = 1 }
            } else { tile.width = tile.control.defaultWidth; tile.height = tile.control.defaultHeight }
            if let column = tile.column, let row = tile.row, column >= 0, column + tile.width <= 4, (0..<80).contains(row) { }
            else { tile.column = nil; tile.row = nil }
            return tile
        }
        for required in [PlayerControl.seek, .playPause] where !seen.contains(required) { result.append(PlayerTile(required)) }
        return result
    }
    /// Presentation changes never rewrite the user's saved grid. Existing layouts gain a
    /// thin line below the cover. The independent 4 × 2 lyrics control remains available.
    static func presentationTiles(_ tiles: [PlayerTile], lyricsPreviewEnabled: Bool, editing: Bool) -> [PlayerTile] {
        guard !editing else { return tiles }
        var displayed = placements(tiles).map { placement in
            var tile = placement.tile
            tile.column = placement.column; tile.row = placement.row
            return tile
        }
        if !lyricsPreviewEnabled {
            if let preview = displayed.first(where: { $0.control == .shortLyrics }), preview.width == 4, let row = preview.row {
                displayed = displayed.map { original in
                    var tile = original
                    if let tileRow = tile.row, tileRow >= row + preview.height { tile.row = tileRow - preview.height }
                    return tile
                }
            }
            return displayed.filter { $0.control != .shortLyrics }
        }
        guard !displayed.contains(where: { $0.control == .shortLyrics }) else { return displayed }
        let coverEnd = displayed.first(where: { $0.control == .artwork }).map { ($0.row ?? 0) + $0.height } ?? 0
        let titleEnd = displayed.first(where: { $0.control == .title }).map { ($0.row ?? 0) + $0.height } ?? 0
        // A full-width insertion must not split a customized vertical control.
        var insertionRow = coverEnd > 0 ? coverEnd : titleEnd
        while let crossing = displayed.first(where: { ($0.row ?? 0) < insertionRow && ($0.row ?? 0) + $0.height > insertionRow }) {
            insertionRow = (crossing.row ?? 0) + crossing.height
        }
        displayed = displayed.map { original in
            var tile = original
            if let row = tile.row, row >= insertionRow { tile.row = row + PlayerControl.shortLyrics.defaultHeight }
            return tile
        }
        var preview = PlayerTile(.shortLyrics); preview.column = 0; preview.row = insertionRow
        displayed.append(preview)
        return displayed
    }
    /// Landscape places artwork beside the grid. Close only the rows occupied by
    /// excluded full-width tiles, including artwork that a user moved into the middle.
    static func presentationTilesExcluding(_ controls: Set<PlayerControl>, from tiles: [PlayerTile]) -> [PlayerTile] {
        guard !controls.isEmpty else { return tiles }
        let positions = placements(tiles)
        let removedRows = Set(positions.filter { controls.contains($0.tile.control) && $0.tile.width == 4 }
            .flatMap { $0.row..<($0.row + $0.tile.height) })
        var displayed = positions.filter { !controls.contains($0.tile.control) }.map { placement in
            var tile = placement.tile
            tile.column = placement.column
            tile.row = placement.row - removedRows.filter { $0 < placement.row }.count
            return tile
        }
        if let firstRow = displayed.compactMap(\.row).min(), firstRow > 0 {
            displayed = displayed.map { original in var tile = original; tile.row = (tile.row ?? firstRow) - firstRow; return tile }
        }
        return displayed
    }
    private func pinPositions() {
        let positions = Self.placements(tiles)
        for index in tiles.indices {
            if let position = positions.first(where: { $0.id == tiles[index].id }) { tiles[index].column = position.column; tiles[index].row = position.row }
        }
    }
    func add(_ control: PlayerControl) { guard !tiles.contains(where: { $0.control == control }) else { return }; pinPositions(); tiles.append(PlayerTile(control)); pinPositions(); save() }
    func remove(_ control: PlayerControl) { guard !control.required else { return }; MedioHaptics.selection(); pinPositions(); tiles.removeAll { $0.control == control }; save() }
    func move(_ source: String, before target: String) { swap(source, with: target) }
    func swap(_ source: String, with target: String) {
        guard source != target, let from = tiles.firstIndex(where: { $0.id == source }), let to = tiles.firstIndex(where: { $0.id == target }) else { return }
        pinPositions()
        let sourcePosition = (tiles[from].column, tiles[from].row)
        tiles[from].column = tiles[to].column; tiles[from].row = tiles[to].row
        tiles[to].column = sourcePosition.0; tiles[to].row = sourcePosition.1
        tiles.swapAt(from, to)
        pinPositions(); save()
    }
    @discardableResult func place(_ source: String, column: Int, row: Int) -> Bool {
        guard let index = tiles.firstIndex(where: { $0.id == source }), row >= 0, row < 80,
              column >= 0, column + tiles[index].width <= 4 else { return false }
        pinPositions()
        let area = Self.cells(column: column, row: row, tile: tiles[index])
        let collisions = tiles.indices.filter { $0 != index && !Self.cells(column: tiles[$0].column!, row: tiles[$0].row!, tile: tiles[$0]).isDisjoint(with: area) }
        if collisions.count == 1 {
            let other = collisions[0]
            var candidate = tiles
            let old = (candidate[index].column!, candidate[index].row!)
            candidate[index].column = column; candidate[index].row = row
            candidate[other].column = old.0; candidate[other].row = old.1
            guard Self.validPositions(candidate) else { return false }
            tiles = candidate
        } else if collisions.isEmpty { tiles[index].column = column; tiles[index].row = row }
        else { return false }
        save(); return true
    }
    @discardableResult func resize(_ control: PlayerControl, width: Int, height: Int) -> Bool {
        guard let index = tiles.firstIndex(where: { $0.control == control }), [.seek, .volume, .vocals, .instruments].contains(control),
              (height == 1 && (2...4).contains(width)) || (control != .seek && width == 1 && height == 2) else { return false }
        pinPositions()
        var candidate = tiles; candidate[index].width = width; candidate[index].height = height
        if !Self.validPositions(candidate) {
            candidate[index].column = nil; candidate[index].row = nil
            let positions = Self.placements(candidate)
            guard let position = positions.first(where: { $0.id == candidate[index].id }) else { return false }
            candidate[index].column = position.column; candidate[index].row = position.row
        }
        tiles = candidate; save(); MedioHaptics.selection(); return true
    }
    func reset() { tiles = Self.defaults; pinPositions(); save() }
    func finishEditing() { pinPositions(); save() }
    private func save() { if let data = try? JSONEncoder().encode(tiles) { preferences.set(data, forKey: "medio.player.layout.v1") } }
    private static func cells(column: Int, row: Int, tile: PlayerTile) -> Set<Int> {
        Set((row..<row + tile.height).flatMap { r in (column..<column + tile.width).map { r * 4 + $0 } })
    }
    private static func validPositions(_ tiles: [PlayerTile]) -> Bool {
        var occupied = Set<Int>()
        for tile in tiles {
            guard let column = tile.column, let row = tile.row, column >= 0, column + tile.width <= 4 else { return false }
            let area = cells(column: column, row: row, tile: tile)
            guard occupied.isDisjoint(with: area) else { return false }; occupied.formUnion(area)
        }
        return true
    }
    static func placements(_ tiles: [PlayerTile]) -> [PlayerTilePlacement] {
        var occupied = Set<Int>(), positions: [String: PlayerTilePlacement] = [:]
        for tile in tiles {
            if let column = tile.column, let row = tile.row, column >= 0, column + tile.width <= 4, (0..<80).contains(row) {
                let area = cells(column: column, row: row, tile: tile)
                if occupied.isDisjoint(with: area) { occupied.formUnion(area); positions[tile.id] = PlayerTilePlacement(tile: tile, column: column, row: row) }
            }
        }
        for tile in tiles where positions[tile.id] == nil {
            var cell = 0
            while true {
                let column = cell % 4, row = cell / 4
                if column + tile.width <= 4 {
                    let area = cells(column: column, row: row, tile: tile)
                    if occupied.isDisjoint(with: area) { occupied.formUnion(area); positions[tile.id] = PlayerTilePlacement(tile: tile, column: column, row: row); break }
                }
                cell += 1
            }
        }
        return tiles.compactMap { positions[$0.id] }
    }

}

/// Editing keeps square cells; playback uses content-sized rows on the same sheet.
@MainActor
struct PlayerPlaybackMetrics {
    let placements: [PlayerTilePlacement]
    let width: CGFloat
    let gap: CGFloat = 6
    private let rowHeights: [CGFloat]
    let height: CGFloat
    init(tiles: [PlayerTile], width: CGFloat, artworkHeight: CGFloat? = nil, titleHeight: CGFloat = 64, lyricsHeight: CGFloat = 112) {
        self.width = width
        placements = PlayerLayoutStore.placements(tiles)
        let rows = placements.map { $0.row + $0.tile.height }.max() ?? 0
        var heights = Array(repeating: CGFloat(0), count: rows)
        for placement in placements {
            let desired: CGFloat
            switch placement.tile.control {
            // Extra controls can scroll; they must not squeeze the cover into an icon.
            case .artwork: desired = min(width, artworkHeight ?? width)
            case .title: desired = titleHeight
            case .shortLyrics: desired = 28
            case .seek: desired = 52
            case .lyricsPreview: desired = lyricsHeight
            case .volume, .vocals, .instruments: desired = placement.tile.height == 2 ? 100 : 44
            case .playPause: desired = 56
            default: desired = 46
            }
            let each = max(1, (desired - 6 * CGFloat(placement.tile.height - 1)) / CGFloat(placement.tile.height))
            for row in placement.row..<(placement.row + placement.tile.height) { heights[row] = max(heights[row], each) }
        }
        rowHeights = heights
        height = heights.reduce(0, +) + CGFloat(max(0, heights.filter { $0 > 0 }.count - 1)) * 6
    }
    func frame(for placement: PlayerTilePlacement) -> CGRect {
        let unit = max(1, (width - gap * 3) / 4)
        let preceding = rowHeights.prefix(placement.row).filter { $0 > 0 }
        let own = rowHeights[placement.row..<(placement.row + placement.tile.height)].filter { $0 > 0 }
        return CGRect(x: CGFloat(placement.column) * (unit + gap), y: preceding.reduce(0, +) + CGFloat(preceding.count) * gap,
            width: CGFloat(placement.tile.width) * (unit + gap) - gap,
            height: own.reduce(0, +) + CGFloat(max(0, own.count - 1)) * gap)
    }
}

struct PlayerControlFramesKey: PreferenceKey {
    static let defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

struct ModularPlayerCanvas<Content: View>: View {
    @ObservedObject var layout: PlayerLayoutStore
    let editing: Bool
    let width: CGFloat
    var lyricsPreviewEnabled = true
    var excludedControls: Set<PlayerControl> = []
    var artworkHeight: CGFloat?
    var titleHeight: CGFloat = 64
    var lyricsHeight: CGFloat = 112
    let finishEditing: () -> Void
    let content: (PlayerTile) -> Content
    @State private var dragging: String?
    @State private var dragTranslation = CGSize.zero
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var presentedTiles: [PlayerTile] {
        let tiles = PlayerLayoutStore.presentationTiles(layout.tiles, lyricsPreviewEnabled: lyricsPreviewEnabled, editing: editing)
        return PlayerLayoutStore.presentationTilesExcluding(excludedControls, from: tiles)
    }
    @ViewBuilder var body: some View {
        if dynamicTypeSize >= .xxxLarge && !editing {
            // Read controls in their customized visual order, without imposing grid heights
            // on multiline accessibility text. The saved grid remains intact for editing.
            VStack(spacing: 20) {
                ForEach(PlayerLayoutStore.placements(presentedTiles).sorted {
                    $0.row == $1.row ? $0.column < $1.column : $0.row < $1.row
                }) { placement in
                    content(placement.tile)
                        .frame(maxWidth: .infinity)
                        .frame(minHeight: 64)
                        .fixedSize(horizontal: false, vertical: true)
                        .background(GeometryReader { proxy in
                            Color.clear.preference(key: PlayerControlFramesKey.self,
                                value: [placement.id: proxy.frame(in: .named("now-playing-scroll"))])
                        })
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("now_playing_accessible_layout")
        } else if !editing {
            playbackGrid
        } else {
            grid
        }
    }

    private var playbackGrid: some View {
        let metrics = PlayerPlaybackMetrics(tiles: presentedTiles, width: width, artworkHeight: artworkHeight,
                                           titleHeight: titleHeight, lyricsHeight: lyricsHeight)
        return ZStack(alignment: .topLeading) {
            ForEach(metrics.placements) { placement in
                let frame = metrics.frame(for: placement)
                content(placement.tile).frame(width: frame.width, height: frame.height)
                    .background(GeometryReader { proxy in
                        Color.clear.preference(key: PlayerControlFramesKey.self,
                            value: [placement.id: proxy.frame(in: .named("now-playing-scroll"))])
                    })
                    .offset(x: frame.minX, y: frame.minY)
            }
        }.frame(width: width, height: metrics.height, alignment: .topLeading)
    }

    private var grid: some View {
        let placements = PlayerLayoutStore.placements(presentedTiles)
        let rows = (placements.map { $0.row + $0.tile.height }.max() ?? 1) + (editing ? 2 : 0)
        let gap: CGFloat = 12, unit = max(1, (width - gap * 3) / 4)
        return Group {
            ZStack(alignment: .topLeading) {
                if editing {
                    Color.clear.contentShape(Rectangle()).onTapGesture { finishEditing() }
                        .accessibilityIdentifier("player_grid_background")
                    ForEach((0..<rows * 4).filter { cell in !placements.contains { ( $0.column..<$0.column + $0.tile.width ).contains(cell % 4) && ( $0.row..<$0.row + $0.tile.height ).contains(cell / 4) } }, id: \.self) { cell in
                        Circle().fill(.white.opacity(0.3)).frame(width: 4, height: 4)
                            .offset(x: CGFloat(cell % 4) * (unit + gap) + unit / 2 - 2,
                                    y: CGFloat(cell / 4) * (unit + gap) + unit / 2 - 2).allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
                ForEach(placements) { placement in
                    let tile = placement.tile
                    content(tile)
                        .frame(width: unit * CGFloat(tile.width) + gap * CGFloat(tile.width - 1), height: unit * CGFloat(tile.height) + gap * CGFloat(tile.height - 1))
                        .modifier(PlayerControlGlass(enabled: editing, circular: tile.width == 1 && tile.height == 1))
                        .overlay {
                            if editing {
                                Color.clear.contentShape(Rectangle())
                                    .highPriorityGesture(DragGesture(minimumDistance: 6, coordinateSpace: .named("player-layout"))
                                        .onChanged { value in dragging = tile.id; dragTranslation = value.translation }
                                        .onEnded { value in
                                            let column = min(4 - tile.width, max(0, Int((CGFloat(placement.column) * (unit + gap) + value.translation.width) / (unit + gap) + 0.5)))
                                            let row = max(0, Int((CGFloat(placement.row) * (unit + gap) + value.translation.height) / (unit + gap) + 0.5))
                                            withAnimation(reduceMotion ? nil : .spring(response: 0.25, dampingFraction: 0.85)) {
                                                layout.place(tile.id, column: column, row: row)
                                                dragging = nil; dragTranslation = .zero
                                            }
                                        })
                            }
                        }
                        .contentShape(Rectangle())
                        .background(GeometryReader { proxy in
                            Color.clear.preference(key: PlayerControlFramesKey.self,
                                                   value: [tile.id: proxy.frame(in: .named("now-playing-scroll"))])
                        })
                        .offset(x: CGFloat(placement.column) * (unit + gap) + (dragging == tile.id ? dragTranslation.width : 0),
                                y: CGFloat(placement.row) * (unit + gap) + (dragging == tile.id ? dragTranslation.height : 0))
                        .zIndex(dragging == tile.id ? 1 : 0)
                        .accessibilityAction(named: "Move Up") {
                            guard let index = layout.tiles.firstIndex(where: { $0.id == tile.id }), index > 0 else { return }
                            layout.swap(tile.id, with: layout.tiles[index - 1].id)
                        }
                }
            }.frame(width: width, height: CGFloat(rows) * (unit + gap) - gap, alignment: .topLeading).coordinateSpace(name: "player-layout")
        }.modifier(PlayerGlassGroup()).frame(height: CGFloat(rows) * (unit + gap) - gap)
        .overlay(alignment: .topLeading) {
            ZStack(alignment: .topLeading) {
                if editing {
                    ForEach(placements.filter { !$0.tile.control.required }) { placement in
                        Button { layout.remove(placement.tile.control) } label: {
                            Image(systemName: "minus").font(.caption.bold()).foregroundStyle(.white).frame(width: 28, height: 28)
                                .background(.regularMaterial, in: Circle())
                                .frame(width: 44, height: 44).contentShape(Rectangle())
                        }.buttonStyle(.plain).accessibilityLabel("Remove \(placement.tile.control.name)")
                            .offset(x: CGFloat(placement.column) * (unit + gap) - 6 + (dragging == placement.id ? dragTranslation.width : 0),
                                    y: CGFloat(placement.row) * (unit + gap) - 6 + (dragging == placement.id ? dragTranslation.height : 0))
                            .zIndex(100)
                    }
                    ForEach(placements.filter { [.seek, .volume, .vocals, .instruments].contains($0.tile.control) }) { placement in
                        Menu {
                            ForEach(2...4, id: \.self) { width in
                                Button("\(width) Wide") { layout.resize(placement.tile.control, width: width, height: 1) }
                            }
                            if placement.tile.control != .seek {
                                Button("Vertical (1 × 2)") { layout.resize(placement.tile.control, width: 1, height: 2) }
                            }
                        } label: {
                            Color.clear
                                .frame(width: 44, height: 44)
                                .overlay {
                                    PlayerResizeHandle()
                                        .stroke(.regularMaterial, style: StrokeStyle(lineWidth: 12, lineCap: .round))
                                        .overlay {
                                            PlayerResizeHandle().stroke(.white.opacity(0.55), style: StrokeStyle(lineWidth: 1, lineCap: .round))
                                        }
                                        .allowsHitTesting(false)
                                }
                                .contentShape(Rectangle())
                        }.accessibilityLabel("Resize \(placement.tile.control.name)")
                            .accessibilityIdentifier("player_resize_" + placement.tile.control.rawValue)
                            .offset(x: CGFloat(placement.column + placement.tile.width) * (unit + gap) - gap - 38,
                                    y: CGFloat(placement.row + placement.tile.height) * (unit + gap) - gap - 38)
                    }
                }
            }.frame(width: width, height: CGFloat(rows) * (unit + gap) - gap, alignment: .topLeading)
        }
        .onChange(of: editing) { _ in dragging = nil; dragTranslation = .zero }
    }
}
/// The curved corner grip used by iPhone's editable Control Centre controls.
private struct PlayerResizeHandle: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX + 9, y: rect.maxY - 8))
        path.addCurve(to: CGPoint(x: rect.maxX - 8, y: rect.minY + 9),
                      control1: CGPoint(x: rect.maxX - 14, y: rect.maxY - 8),
                      control2: CGPoint(x: rect.maxX - 8, y: rect.maxY - 14))
        return path
    }
}

struct PlayerEditingGesture: ViewModifier {
    @Binding var editing: Bool
    var enabled = true
    @ViewBuilder func body(content: Content) -> some View {
        if editing || !enabled { content } else {
            content.simultaneousGesture(LongPressGesture().onEnded { _ in
                MedioHaptics.impact()
                editing = true
            })
        }
    }
}
/// Public SwiftUI Liquid Glass; Control Centre's system gallery cannot be embedded in an app.
struct PlayerControlGlass: ViewModifier {
    var enabled = true
    var circular = false
    @ViewBuilder func body(content: Content) -> some View {
        if !enabled { content }
        else if #available(iOS 26, *) {
            if circular { content.glassEffect(.regular, in: Circle()) }
            else { content.glassEffect(.regular, in: RoundedRectangle(cornerRadius: 30)) }
        } else {
            if circular { content.background(.regularMaterial, in: Circle()) }
            else { content.background(.regularMaterial, in: RoundedRectangle(cornerRadius: 30)) }
        }
    }
}
struct PlayerControlGallery: View {
    @ObservedObject var layout: PlayerLayoutStore
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    private var controls: [PlayerControl] { [.playPause, .previous, .vocals, .next, .shuffle, .repeatMode, .queue, .title, .lyrics, .lyricsPreview, .shortLyrics, .favorite, .artwork, .skipBackward, .skipForward, .volume, .instruments, .seek].filter { query.isEmpty || $0.name.localizedStandardContains(query) } }
    var body: some View {
        CompatibleNavigationStack {
            VStack(spacing: 0) {
                PlayerGallerySearch(text: $query).frame(height: 56).modifier(PlayerControlGlass()).padding(.horizontal, 24).padding(.top, 12).padding(.bottom, 18)
                GeometryReader { geometry in
                    ScrollView {
                        gallery(width: min(600, max(1, geometry.size.width - 48)))
                            .frame(maxWidth: .infinity).padding(.horizontal, 24).padding(.bottom, 24)
                    }
                }
            }
            .background(.regularMaterial)
            .navigationTitle("Add a Control").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }.modifier(PlayerGalleryPresentation())
    }
    private func galleryName(_ control: PlayerControl) -> String {
        switch control {
        case .skipBackward: String(localized: "Skip Backward")
        case .skipForward: String(localized: "Skip Forward")
        case .previous: String(localized: "Previous")
        case .next: String(localized: "Next")
        default: control.name
        }
    }
    private func gallery(width: CGFloat) -> some View {
        let tiles = controls.map { control in
            var tile = PlayerTile(control)
            tile.width = [.artwork, .lyricsPreview, .shortLyrics, .title, .seek, .volume, .vocals, .instruments].contains(control) ? 2 : 1
            tile.height = [.artwork, .lyricsPreview].contains(control) ? 2 : 1
            return tile
        }
        let placements = PlayerLayoutStore.placements(tiles)
        let gap: CGFloat = 18, labelHeight: CGFloat = 36
        let unit = max(1, (width - gap * 3) / 4), pitch = unit + gap + labelHeight
        let rows = placements.map { $0.row + $0.tile.height }.max() ?? 1
        return ZStack(alignment: .topLeading) {
            ForEach(placements) { placement in
                let control = placement.tile.control
                let included = layout.tiles.contains { $0.control == control }
                let tileWidth = CGFloat(placement.tile.width) * (unit + gap) - gap
                let tileHeight = CGFloat(placement.tile.height) * pitch - gap - labelHeight
                Button { layout.add(control); dismiss() } label: {
                    VStack(spacing: 8) {
                        PlayerGalleryPreview(control: control, circular: placement.tile.width == 1 && placement.tile.height == 1)
                            .frame(width: tileWidth, height: tileHeight)
                            .overlay(alignment: .topTrailing) {
                                if included { Image(systemName: "checkmark.circle.fill").font(.caption).foregroundStyle(.secondary).padding(5) }
                            }
                        Text(galleryName(control)).font(.caption).foregroundStyle(included ? .secondary : .primary)
                            .multilineTextAlignment(.center).lineLimit(2).frame(width: tileWidth, height: labelHeight, alignment: .top)
                    }.frame(width: tileWidth)
                }.buttonStyle(.plain).disabled(included).accessibilityLabel(control.name)
                    .accessibilityIdentifier("add_player_" + control.rawValue)
                    .offset(x: CGFloat(placement.column) * (unit + gap), y: CGFloat(placement.row) * pitch)
            }
        }.frame(width: width, height: CGFloat(rows) * pitch, alignment: .topLeading).modifier(PlayerGlassGroup())
    }
}
private struct PlayerGalleryPreview: View {
    let control: PlayerControl
    let circular: Bool
    @ViewBuilder var body: some View {
        if [.volume, .vocals, .instruments].contains(control) {
            HStack(spacing: 10) {
                Image(systemName: control.symbol).font(.body)
                Slider(value: .constant(0.45)).tint(.white).allowsHitTesting(false)
            }.padding(16).frame(maxWidth: .infinity, maxHeight: .infinity)
                .modifier(PlayerControlGlass())
        } else {
            Group {
                if control == .artwork {
                    VStack(alignment: .leading) {
                        Image(systemName: "photo.on.rectangle").font(.title)
                        Spacer()
                        Text(control.name).font(.subheadline.weight(.semibold)).lineLimit(2)
                    }.padding(16).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                } else if control == .lyricsPreview {
                    VStack(alignment: .leading, spacing: 8) {
                        Image(systemName: control.symbol).font(.title2)
                        Text("Live Lyrics").font(.headline)
                        Text("Currently sung lyrics").font(.caption).foregroundStyle(.secondary)
                    }.padding(16).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                } else if control == .shortLyrics {
                    Text("Currently sung lyrics").font(.system(size: 14, weight: .light)).lineLimit(1)
                        .padding(12).frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if control == .title {
                    HStack(spacing: 8) {
                        Image(systemName: control.symbol).font(.title2)
                        Text(control.name).font(.caption.weight(.semibold)).lineLimit(2)
                    }.padding(12).frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if control == .seek {
                    Slider(value: .constant(0.45)).tint(.primary).padding(12).allowsHitTesting(false)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    Image(systemName: control.symbol).font(.system(size: 26, weight: .medium))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }.modifier(PlayerGalleryGlass(circular: circular))
        }
    }
}
private struct PlayerGalleryGlass: ViewModifier {
    let circular: Bool
    @ViewBuilder func body(content: Content) -> some View {
        if #available(iOS 26, *) {
            if circular { content.glassEffect(.regular, in: Circle()) }
            else { content.glassEffect(.regular, in: RoundedRectangle(cornerRadius: 30)) }
        } else {
            if circular { content.background(.regularMaterial, in: Circle()) }
            else { content.background(.regularMaterial, in: RoundedRectangle(cornerRadius: 30)) }
        }
    }
}
private struct PlayerGalleryPresentation: ViewModifier {
    @ViewBuilder func body(content: Content) -> some View {
        if #available(iOS 16, *) { content.presentationDragIndicator(.visible).presentationDetents([.large]) }
        else { content }
    }
}
/// UISearchBar keeps keyboard, clear button, VoiceOver, and text input behavior native.
private struct PlayerGallerySearch: UIViewRepresentable {
    @Binding var text: String
    final class Coordinator: NSObject, UISearchBarDelegate {
        var parent: PlayerGallerySearch
        init(_ parent: PlayerGallerySearch) { self.parent = parent }
        func searchBar(_ searchBar: UISearchBar, textDidChange searchText: String) { parent.text = searchText }
        func searchBarSearchButtonClicked(_ searchBar: UISearchBar) { searchBar.resignFirstResponder() }
    }
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIView(context: Context) -> UISearchBar {
        let bar = UISearchBar()
        bar.searchBarStyle = .minimal
        bar.searchTextField.backgroundColor = .clear
        bar.searchTextField.borderStyle = .none
        bar.searchTextField.accessibilityIdentifier = "player_controls_search"
        bar.placeholder = String(localized: "Search Controls")
        bar.delegate = context.coordinator
        return bar
    }
    func updateUIView(_ bar: UISearchBar, context: Context) {
        context.coordinator.parent = self
        if bar.text != text { bar.text = text }
    }
}
/// Uses the actual system output volume, including headphones and AirPlay.
struct PlayerVolumeSlider: UIViewRepresentable {
    var clearAppearance = false
    func makeUIView(context: Context) -> MPVolumeView {
        let view = MPVolumeView(); view.showsRouteButton = false; view.tintColor = .white
        if clearAppearance {
            let clear = UIGraphicsImageRenderer(size: CGSize(width: 1, height: 1)).image { _ in }
            view.setVolumeThumbImage(clear, for: .normal)
            view.setMinimumVolumeSliderImage(clear, for: .normal)
            view.setMaximumVolumeSliderImage(clear, for: .normal)
        }
        return view
    }
    func updateUIView(_ view: MPVolumeView, context: Context) { }
}

struct PlayerOutputVolumeControl: View {
    let vertical: Bool
    @State private var level = Double(AVAudioSession.sharedInstance().outputVolume)
    #if targetEnvironment(simulator)
    @EnvironmentObject private var container: AppContainer
    private var simulatorPlayer: AudioPlaybackService? { container.playbackService as? AudioPlaybackService }
    #endif
    var body: some View {
        Group {
            if vertical {
                GeometryReader { geometry in
                    ZStack(alignment: .bottom) {
                        Capsule().fill(.white.opacity(0.16))
                        Rectangle().fill(.white.opacity(0.9)).frame(height: geometry.size.height * level)
                        Image(systemName: "speaker.wave.2.fill").foregroundStyle(level > 0.3 ? .black : .white).padding(.bottom, 18)
                        volumeSlider(clearAppearance: true)
                            .frame(width: geometry.size.height - 30, height: geometry.size.width)
                            .rotationEffect(.degrees(-90)).position(x: geometry.size.width / 2, y: geometry.size.height / 2)
                    }.clipShape(Capsule())
                }
            } else {
                HStack(spacing: 10) {
                    Image(systemName: "speaker.fill")
                    volumeSlider().frame(height: 30)
                    Image(systemName: "speaker.wave.3.fill")
                }.foregroundStyle(.white.opacity(0.8)).padding(12)
            }
        }.onReceive(volumeLevels) { level = $0 }
    }

    private var volumeLevels: AnyPublisher<Double, Never> {
        #if targetEnvironment(simulator)
        if let simulatorPlayer { return simulatorPlayer.$simulatorVolume.eraseToAnyPublisher() }
        #endif
        return AVAudioSession.sharedInstance().publisher(for: \.outputVolume)
            .receive(on: DispatchQueue.main)
            .map { Double($0) }
            .eraseToAnyPublisher()
    }

    @ViewBuilder private func volumeSlider(clearAppearance: Bool = false) -> some View {
        #if targetEnvironment(simulator)
        // Simulator cannot adjust system output volume through MPVolumeView.
        if let simulatorPlayer {
            Slider(value: Binding(get: { level }, set: { simulatorPlayer.simulatorVolume = $0 })) {
                Text("Volume")
            }
            .tint(.white)
            .opacity(clearAppearance ? 0.02 : 1)
            .accessibilityIdentifier("now_playing_volume")
        } else {
            PlayerVolumeSlider(clearAppearance: clearAppearance)
        }
        #else
        PlayerVolumeSlider(clearAppearance: clearAppearance)
        #endif
    }
}

/// Compact horizontal levels share the prepared vocal/music mix.
struct PlayerStemSlider: View {
    let vocals: Bool
    let vertical: Bool
    let path: String?
    let player: AudioPlaybackService?
    let prepare: () -> Void
    let interactionBegan: () -> Void
    @ObservedObject private var mix = VocalMixController.shared
    @ObservedObject private var background = VocalPreparationStatus.shared
    private var ready: Bool { guard let path, let player else { return false }; return player.hasVocalMix(path: path) }
    private var level: Double { vocals ? mix.vocalLevel : mix.musicLevel }
    private var title: String { vocals ? "Vocals" : "Background Music" }
    private var working: Bool { (mix.preparing && mix.preparingPath == path) || background.path == path }
    private var isNative: Bool {
        guard let path else { return false }
        return StemsFile.isCandidate(URL(fileURLWithPath: path)) || RemoteMediaIdentity(path)?.isStems == true
    }
    @ViewBuilder var body: some View {
        if isNative {
            Button { interactionBegan(); prepare() } label: {
                Label("Stems", systemImage: "slider.horizontal.3")
                    .font(.subheadline.weight(.semibold)).foregroundStyle(.white)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }.buttonStyle(.plain).accessibilityIdentifier("player_native_stems")
        } else { separatedControl }
    }
    private var separatedControl: some View {
        Group {
            if vertical {
                GeometryReader { geometry in
                    ZStack(alignment: .bottom) {
                        Capsule().fill(.white.opacity(0.16))
                        if ready { Rectangle().fill(.white.opacity(0.9)).frame(height: geometry.size.height * level) }
                        VStack(spacing: 8) {
                            if working && !ready { ProgressView().tint(.white) }
                            Image(systemName: vocals ? "mic.fill" : "music.note")
                            Text(ready ? "\(Int(level * 100))%" : progressText).font(.caption)
                        }.foregroundStyle(ready && level > 0.3 ? .black : .white).padding(.bottom, 18)
                    }.clipShape(Capsule()).contentShape(Rectangle())
                        .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                            interactionBegan(); if ready { setLevel(1 - value.location.y / max(1, geometry.size.height)) }
                        }.onEnded { _ in if !ready { prepare() } })
                }
            } else {
                HStack(spacing: 10) {
                    Image(systemName: vocals ? "mic.fill" : "music.note").frame(width: 18)
                    Slider(value: Binding(get: { level }, set: { setLevel($0) }), in: 0...1).tint(.white).disabled(!ready)
                    if ready { Text("\(Int(level * 100))%").font(.caption.monospacedDigit()).frame(width: 32) }
                    else { Button { prepare() } label: {
                        if working { VStack(spacing: 2) { ProgressView().tint(.white); Text(progressText).font(.caption2) } }
                        else { Image(systemName: background.errors[path ?? ""] == nil ? "waveform" : "exclamationmark.triangle") }
                    }.accessibilityLabel("Prepare This Song") }
                }.foregroundStyle(.white).padding(.horizontal, 10)
                    .simultaneousGesture(DragGesture(minimumDistance: 0).onChanged { _ in interactionBegan() })
            }
        }.accessibilityElement(children: .contain).accessibilityLabel(title)
    }
    private var progressText: String {
        if background.path == path, let progress = background.progress { return "\(Int(progress * 100))%" }
        if mix.preparing, let progress = mix.progress { return "\(Int(progress * 100))%" }
        return working ? String(localized: "Preparing…") : String(localized: "Prepare")
    }
    private func setLevel(_ value: Double) {
        guard let player, let path else { return }
        let value = min(1, max(0, value))
        if vocals { mix.vocalLevel = value } else { mix.musicLevel = value }
        mix.update(player: player, path: path)
    }
}

private struct PlayerGlassGroup: ViewModifier {
    @ViewBuilder func body(content: Content) -> some View {
        if #available(iOS 26, *) { GlassEffectContainer(spacing: 12) { content } }
        else { content }
    }
}
