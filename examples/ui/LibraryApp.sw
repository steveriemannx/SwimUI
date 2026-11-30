// LibraryApp.sw -- the SwimUI demo: a phone-sized photo library written in Swim
// with the SwiftUI-shaped layer over the Dui module.
//
//   import SwimUI    declarative views, State, stacks, lists, controls
//   canvas            390 x 844 points, a borderless window
//   run               SWIM_PATH=examples/ui ./bin/Swim run examples/ui/LibraryApp.sw
//
// The app is interactive: the segmented row swaps the hero file, the slider
// moves the upload percent, the switch toggles the backup mode, tapping a photo
// row selects it, the "+" button creates a new album, the bottom tabs switch and
// a toast reports what happened.

import SwimUI

// ---------------------------------------------------------------------------
// The model: observable state, owned by the app and read by the views
// ---------------------------------------------------------------------------
final class PhotoRow {
    let title: String
    let details: String
    let color: Color
    let selected = State(false)

    init(_ title: String, _ details: String, _ color: Color) {
        self.title = title
        self.details = details
        self.color = color
    }
}

final class LibraryModel {
    let segment = State(0)
    let albums = State(12)
    let photos = State(384)
    let autoBackup = State(true)
    let upload = State(68.0)
    let query = State("")
    let tab = State(0)
    let toastText = State("")
    let toastVisible = State(false)

    let rows = [
        PhotoRow("IMG_0032.HEIC", "Today - 2.8 MB", Color.orange),
        PhotoRow("mountain_vlog.mov", "Yesterday - 48.2 MB", Color.green),
        PhotoRow("portrait_light.jpg", "Yesterday - 4.1 MB", Color.accent),
        PhotoRow("screenshot.png", "Monday - 0.9 MB", Color.secondary)
    ]
}

let library = LibraryModel()

// ---------------------------------------------------------------------------
// Small helpers
// ---------------------------------------------------------------------------
func segmentName(_ index: Int) -> String {
    if index == 0 {
        return "sunset_beach.heic"
    }
    if index == 1 {
        return "mountain_vlog.mov"
    }
    return "portrait_light.jpg"
}

func segmentMeta(_ index: Int) -> String {
    if index == 0 {
        return "4032 x 3024 - 12.4 MB"
    }
    if index == 1 {
        return "1920 x 1080 - 48.2 MB"
    }
    return "3024 x 4032 - 4.1 MB"
}

func segmentUpload(_ index: Int) -> Double {
    if index == 0 {
        return 68.0
    }
    if index == 1 {
        return 92.0
    }
    return 34.0
}

func selectedPhotos(_ model: LibraryModel) -> Int {
    var count = 0
    for row in model.rows {
        if row.selected.value {
            count += 1
        }
    }
    return count
}

/// A toast at the bottom of the screen, hidden after a moment.
func showToast(_ model: LibraryModel, _ message: String) {
    model.toastText.value = message
    model.toastVisible.value = true
    after(1800) {
        model.toastVisible.value = false
    }
}

// ---------------------------------------------------------------------------
// The views
// ---------------------------------------------------------------------------
func StatusBar() -> View {
    HStack(spacing: 0) {
        Text("9:41").font(.caption).bold()
        Spacer()
        Text("5G   100%").font(.caption).foregroundColor(Color.secondary)
    }
    .expand()
}

func Header(_ model: LibraryModel) -> View {
    HStack(alignment: .center, spacing: 12) {
        VStack(alignment: .leading, spacing: 3) {
            Text("Library").font(.largeTitle).foregroundColor(Color.primary)
            Text("\(model.photos.value) photos - \(model.albums.value) albums")
                .font(.caption)
                .foregroundColor(Color.secondary)
        }
        Spacer()
        HStack(spacing: 0) {
            Text("+")
                .font(.title2)
                .bold()
                .foregroundColor(Color.white)
        }
        .padding(8)
        .frame(width: 44, height: 44)
        .background(Color.accent)
        .cornerRadius(22)
        .onTapGesture {
            model.albums.value = model.albums.value + 1
            showToast(model, "Album \(model.albums.value) created")
        }
    }
    .expand()
}

func SearchField(_ model: LibraryModel) -> View {
    HStack(spacing: 8) {
        TextField("Search photos, people, places", text: model.query)
    }
    .padding(12, 6)
    .background(Color.surface)
    .cornerRadius(12)
    .expand()
}

func Chip(_ title: String, _ active: Bool, _ action: () -> Void) -> View {
    var node = HStack(spacing: 0) {
        Text(title)
            .font(.footnote)
            .bold()
            .layoutGrow(1.0)
            .multilineTextAlignment(.center)
    }
    .padding(9, 8)
    .cornerRadius(14)
    .layoutGrow(1.0)
    if active {
        node = node.foregroundColor(Color.white)
        node = node.background(Color.accent)
    } else {
        node = node.foregroundColor(Color.secondary)
        node = node.background(Color.clear)
    }
    return node.onTapGesture(action)
}

func SegmentRow(_ model: LibraryModel) -> View {
    HStack(spacing: 4) {
        Chip("All", model.segment.value == 0) {
            model.segment.value = 0
            model.upload.value = segmentUpload(0)
            showToast(model, "Segment: All photos")
        }
        Chip("Favourites", model.segment.value == 1) {
            model.segment.value = 1
            model.upload.value = segmentUpload(1)
            showToast(model, "Segment: Favourites")
        }
        Chip("Recent", model.segment.value == 2) {
            model.segment.value = 2
            model.upload.value = segmentUpload(2)
            showToast(model, "Segment: Recent")
        }
    }
    .padding(4)
    .background(Color.surface)
    .cornerRadius(18)
    .expand()
}

func ProgressLine(_ model: LibraryModel) -> View {
    let percent = Int(model.upload.value)
    return HStack(spacing: 8) {
        Text("Uploading to iCloud")
            .font(.caption)
            .foregroundColor(Color.secondary)
        Spacer()
        Text("\(percent)%")
            .font(.caption)
            .bold()
            .foregroundColor(Color.accent)
    }
    .expand()
}

func HeroCard(_ model: LibraryModel) -> View {
    return VStack(alignment: .leading, spacing: 12) {
        HStack(alignment: .center, spacing: 12) {
            RoundedRectangle(cornerRadius: 16)
                .fill(rowColor(model.segment.value))
                .frame(width: 64, height: 64)
            VStack(alignment: .leading, spacing: 3) {
                Text(segmentName(model.segment.value))
                    .font(.headline)
                    .foregroundColor(Color.primary)
                Text(segmentMeta(model.segment.value))
                    .font(.caption)
                    .foregroundColor(Color.secondary)
            }
            Spacer()
            HStack(spacing: 0) {
                Text("PHOTO")
                    .font(.caption2)
                    .foregroundColor(Color.accent)
            }
            .padding(9, 4)
            .background(Color.surface2)
            .cornerRadius(11)
        }
        .expand()
        ProgressLine(model)
        ProgressView(value: model.upload.value).frame(height: 6).expand()
        HStack(alignment: .center, spacing: 12) {
            Slider(value: model.upload, minimum: 0.0, maximum: 100.0)
                .frame(height: 24)
                .layoutGrow(1.0)
            Toggle("Auto-backup", isOn: model.autoBackup)
                .font(.caption)
                .frame(width: 170, height: 32)
        }
        .expand()
    }
    .padding(16)
    .background(Color.surface)
    .cornerRadius(20)
    .expand()
}

func rowColor(_ index: Int) -> Color {
    if index == 0 {
        return Color.orange
    }
    if index == 1 {
        return Color.green
    }
    return Color.accent
}

func RecentHeader(_ model: LibraryModel) -> View {
    let selected = selectedPhotos(model)
    var summary = "\(model.photos.value) photos"
    if selected > 0 {
        summary = "\(selected) selected"
    }
    return HStack(spacing: 0) {
        Text("RECENT").font(.caption2).foregroundColor(Color.secondary)
        Spacer()
        Text(summary).font(.caption2).foregroundColor(Color.secondary)
    }
    .expand()
}

func PhotoRowView(_ model: LibraryModel, _ row: PhotoRow) -> View {
    HStack(alignment: .center, spacing: 12) {
        RoundedRectangle(cornerRadius: 12)
            .fill(row.color)
            .frame(width: 40, height: 40)
        VStack(alignment: .leading, spacing: 2) {
            Text(row.title).font(.subheadline).foregroundColor(Color.primary)
            Text(row.details).font(.caption).foregroundColor(Color.secondary)
        }
        Spacer()
        Circle()
            .fill(row.selected.value ? Color.accent : Color.surface2)
            .frame(width: 26, height: 26)
    }
    .padding(12)
    .background(Color.surface)
    .cornerRadius(16)
    .expand()
    .onTapGesture {
        row.selected.value = !row.selected.value
        if row.selected.value {
            showToast(model, "Selected \(row.title)")
        } else {
            showToast(model, "Deselected \(row.title)")
        }
    }
}

func TabButton(_ model: LibraryModel, _ index: Int, _ title: String) -> View {
    let active = model.tab.value == index
    var node = HStack(spacing: 0) {
        Text(title)
            .font(.footnote)
            .bold()
            .layoutGrow(1.0)
            .multilineTextAlignment(.center)
    }
    .padding(11, 10)
    .cornerRadius(16)
    .layoutGrow(1.0)
    if active {
        node = node.foregroundColor(Color.accent)
        node = node.background(Color.surface2)
    } else {
        node = node.foregroundColor(Color.secondary)
        node = node.background(Color.clear)
    }
    return node.onTapGesture {
        model.tab.value = index
        showToast(model, "Tab: \(title)")
    }
}

func TabBar(_ model: LibraryModel) -> View {
    return HStack(spacing: 4) {
        TabButton(model, 0, "Home")
        TabButton(model, 1, "Search")
        TabButton(model, 2, "Profile")
    }
    .padding(6)
    .background(Color.surface)
    .cornerRadius(24)
    .expand()
}

func ToastView(_ model: LibraryModel) -> View {
    var node = HStack(spacing: 0) {
        Text(model.toastText.value)
            .font(.footnote)
            .foregroundColor(Color.primary)
    }
    .padding(16, 9)
    .background(Color.surface2)
    .cornerRadius(18)
    if !model.toastVisible.value {
        node = node.hidden()
    }
    return node
}

func ToastOverlay(_ model: LibraryModel) -> View {
    return VStack(spacing: 0) {
        Spacer()
        ToastView(model)
        HStack(spacing: 0) {
            Text("")
        }
        .frame(height: 92)
    }
    .expand()
}

func LibraryView(_ model: LibraryModel) -> View {
    return ZStack(alignment: .bottom) {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    StatusBar()
                    Header(model)
                    SearchField(model)
                    SegmentRow(model)
                    HeroCard(model)
                    RecentHeader(model)
                    ForEach(model.rows) { row in
                        PhotoRowView(model, row)
                    }
                    Spacer(minLength: 8)
                }
                .padding(20, 12)
                .expand()
            }
            .layoutGrow(1.0)
            .expand()
            VStack(spacing: 0) {
                TabBar(model)
            }
            .padding(14, 8)
            .expand()
        }
        .expand()
        .background(Color.background)
        ToastOverlay(model)
    }
    .expand()
    .background(Color.background)
}

// ---------------------------------------------------------------------------
// The application
// ---------------------------------------------------------------------------
@main
struct LibraryApp {
    var body: Scene {
        WindowGroup("SwimUI - Library", width: 390, height: 844,
                    background: Color.background) {
            LibraryView(library)
        }
    }

    static func main() {
        setThemeVariant("light")
        launch(LibraryApp().body)
    }
}
