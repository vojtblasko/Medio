import Foundation

enum AppTab: Hashable {
    case home
    case library
    case playground
    case search
}

enum SheetRoute: Hashable, Identifiable {
    case saved
    case createPlaylist
    case nowPlaying
    case nowPlayingLyrics
    case autoMix(collectionID: String, title: String, paths: [String])
    case queue
    case settings
    case externalServerSettings
    case deviceHome
    case deviceMusicLibrary
    case deviceSearch
    case externalServer(id: UUID)
    case externalSearch(serverID: UUID)
    case externalDirectory(serverID: UUID, location: RemoteDirectoryLocation, title: String)
    case externalAlbum(serverID: UUID, albumID: String, title: String, coverID: String? = nil, artist: String? = nil)
    case externalArtist(serverID: UUID, artistID: String, title: String, coverID: String? = nil)
    case settingsCategory(SettingsCategory)
    case sharingEncryptionSetup
    case lyricsSettings
    case movieSubtitles(path: String)
    case lrclibSearch(path: String)
    case crashReportManager
    case favorites
    case favoritesAbout
    case radio(path: String)
    case fileAbout(path: String)
    case priorityFolderAbout(path: String)
    case prioritySlotAbout(slot: Int)
    case folder(path: String)
    case folderBrowser(path: String)
    case priorityFolderPicker(slot: Int)
    case moveItem(path: String)
    case moveItems
    case createFolder(parentPath: String?)
    case album(name: String)
    case artistAlbum(artistName: String, albumName: String)
    case albumAbout(name: String)
    case artistAlbumAbout(artistName: String, albumName: String)
    case artist(name: String)
    case artistAbout(name: String)

    var isBrowsingPage: Bool {
        switch self {
        case .saved, .folder, .folderBrowser, .favorites, .album, .artistAlbum, .artist,
             .deviceHome, .deviceMusicLibrary, .deviceSearch, .externalServer, .externalSearch, .externalDirectory, .externalAlbum, .externalArtist: return true
        default: return false
        }
    }

    var id: String {
        switch self {
        case .saved: return "saved"
        case .createPlaylist: return "createPlaylist"
        case .nowPlaying: return "nowPlaying"
        case .nowPlayingLyrics: return "nowPlayingLyrics"
        case .autoMix(let collectionID, _, _): return "autoMix:\(collectionID)"
        case .queue: return "queue"
        case .settings: return "settings"
        case .externalServerSettings: return "externalServerSettings"
        case .deviceHome: return "deviceHome"
        case .deviceMusicLibrary: return "deviceMusicLibrary"
        case .deviceSearch: return "deviceSearch"
        case .externalServer(let id): return "externalServer:\(id)"
        case .externalSearch(let serverID): return "externalSearch:\(serverID)"
        case .externalDirectory(let serverID, let location, _): return "externalDirectory:\(serverID):\(location)"
        case .externalAlbum(let serverID, let albumID, _, _, _): return "externalAlbum:\(serverID):\(albumID)"
        case .externalArtist(let serverID, let artistID, _, _): return "externalArtist:\(serverID):\(artistID)"
        case .settingsCategory(let category): return "settings:\(category.rawValue)"
        case .sharingEncryptionSetup: return "sharingEncryptionSetup"
        case .lyricsSettings: return "lyricsSettings"
        case .movieSubtitles(let path): return "movieSubtitles:\(path)"
        case .lrclibSearch(let path): return "lrclibSearch:\(path)"
        case .crashReportManager: return "crashReportManager"
        case .favorites: return "favorites"
        case .favoritesAbout: return "favoritesAbout"
        case .radio(let path): return "radio:\(path)"
        case .fileAbout(let path): return "fileAbout:\(path)"
        case .priorityFolderAbout(let path): return "priorityFolderAbout:\(path)"
        case .prioritySlotAbout(let slot): return "prioritySlotAbout:\(slot)"
        case .folder(let path): return "folder:\(path)"
        case .folderBrowser(let path): return "folderBrowser:\(path)"
        case .priorityFolderPicker(let slot): return "priorityFolderPicker:\(slot)"
        case .moveItem(let path): return "moveItem:\(path)"
        case .moveItems: return "moveItems"
        case .createFolder(let parentPath): return "createFolder:\(parentPath ?? "")"
        case .album(let name): return "album:\(name)"
        case .artistAlbum(let artistName, let albumName): return "artistAlbum:\(artistName):\(albumName)"
        case .albumAbout(let name): return "albumAbout:\(name)"
        case .artistAlbumAbout(let artistName, let albumName): return "artistAlbumAbout:\(artistName):\(albumName)"
        case .artist(let name): return "artist:\(name)"
        case .artistAbout(let name): return "artistAbout:\(name)"
        }
    }
}
