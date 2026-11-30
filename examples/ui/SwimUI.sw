import Dui

// SwimUI.sw -- a declarative, SwiftUI-shaped view layer over the `Dui` module
// of SwimUI.
//
// A program writes views the SwiftUI way -- containers with trailing-closure
// content, chained modifiers and observable state:
//
//     @main
//     struct LibraryApp {
//         var body: Scene {
//             WindowGroup("Library", width: 390, height: 844) {
//                 LibraryView(model)
//             }
//         }
//         static func main() {
//             launch(LibraryApp().body)
//         }
//     }
//
//     final class LibraryModel {
//         let albums = State(0)
//     }
//
//     func LibraryView(_ model: LibraryModel) -> View {
//         VStack(alignment: .leading, spacing: 16) {
//             Text("Library").font(.largeTitle)
//             HStack(spacing: 8) {
//                 Text("Albums: \(model.albums.value)")
//                 Spacer()
//                 Button("Add") { model.albums.value = model.albums.value + 1 }
//                     .buttonStyle(.borderedProminent)
//             }
//         }
//         .padding(24)
//     }
//
// How it works, in three stages:
//
//   1. *build*: a view expression constructs `View` nodes.  A container pushes
//      a builder, runs its content closure (every view constructed there
//      appends itself to the builder) and keeps the collected children.
//      `Group`/`ForEach` splice their children into the enclosing builder.
//   2. *style*: a pass over the fresh tree resolves what is inherited
//      (foreground colour, font) and what the layout context means (which axis
//      `.expand()` and `.layoutGrow()` act on, which alignment the parent gives
//      a child).  Doing that before mounting keeps the mount/patch code small.
//   3. *mount/patch*: a node tree becomes dui controls and, when a `State`
//      changes, the body is built again and walked against the mounted tree in
//      lockstep.  One view is one dui control (the layer adds no wrapper
//      border): a `Label` for `Text`, a `VBox` for `VStack`, and so on.  The
//      same kind at the same position reuses the control -- identity, focus and
//      caret survive -- and a different kind replaces that subtree.
//
// Swim has no property wrappers, so state lives in `State` objects owned by a
// model and views are plain functions of it; a write to `State.value` schedules
// one re-render.  Swim has no result builders, so the builder stack supplies
// what `@ViewBuilder` does in SwiftUI.
//
// The dui attributes and classes used here are documented in
// `docs/swiftui.md`; the flat module below this layer is `Dui`
// (`native/include/swimdui.h`).

// ---------------------------------------------------------------------------
// Constants of the Dui ABI (native/include/swimdui.h)
// ---------------------------------------------------------------------------
// Events a control can report (`duiOn(handle:event:action:)`).
let eventClick = 1
let eventSelect = 2
let eventTextChanged = 3
let eventValueChanged = 4

// Shapes of the binding's `Shape` control (`duiSetShape`).
let shapeRect = 1
let shapeRoundedRect = 2
let shapeCircle = 3
let shapeLine = 4

// Window decorations (`duiWindow(decorations:)`).
let decorationsNone = 0
let decorationsFull = 2

// ---------------------------------------------------------------------------
// The value types of the API
// ---------------------------------------------------------------------------
/// Whether the palette is the dark one; `setThemeVariant` sets it.
var usesDarkPalette = false

/// A colour: `Color(0xRRGGBB)` or `Color(0xAARRGGBB)`.  A negative value means
/// "no colour" and clears the attribute it is applied to (`Color.clear`).
struct Color {
    let value: Int

    init(_ hex: Int) {
        self.value = hex
    }

    static let clear = Color(-1)
    static let white = Color(0xFFFFFF)
    static let black = Color(0x000000)
    static let red = Color(0xFF3B30)
    static let orange = Color(0xFF9500)
    static let green = Color(0x34C759)

    // The palette follows the theme variant: light is the default, "dark"
    // switches to the dark values.  dui's own theme resources are light
    // themed, so the dark palette is for custom-drawn views only -- see
    // docs/swiftui.md ("The theme").
    static var primary: Color { get { return themeColor(0x10131A, 0xF2F3F7) } }
    static var secondary: Color { get { return themeColor(0x6B7280, 0x8A90A2) } }
    static var accent: Color { get { return themeColor(0x2F6BFF, 0x5B8CFF) } }
    static var background: Color { get { return themeColor(0xF2F3F7, 0x0B0C10) } }
    static var surface: Color { get { return themeColor(0xFFFFFF, 0x151824) } }
    static var surface2: Color { get { return themeColor(0xE4E8F0, 0x232838) } }
}

/// The light or the dark value of a palette colour.
func themeColor(_ light: Int, _ dark: Int) -> Color {
    if usesDarkPalette {
        return Color(dark)
    }
    return Color(light)
}

/// A text style; `font(.title)` picks the size and the weight.
enum Font {
    case largeTitle
    case title
    case title2
    case title3
    case headline
    case body
    case callout
    case subheadline
    case footnote
    case caption
    case caption2
}

enum HorizontalAlignment {
    case leading
    case center
    case trailing
}

enum VerticalAlignment {
    case top
    case center
    case bottom
}

enum Alignment {
    case center
    case topLeading
    case top
    case topTrailing
    case leading
    case trailing
    case bottomLeading
    case bottom
    case bottomTrailing
}

enum TextAlignment {
    case leading
    case center
    case trailing
}

enum Axis {
    case vertical
    case horizontal
}

enum ButtonStyle {
    case plain
    case bordered
    case borderedProminent
}

enum Edge {
    case top
    case bottom
    case leading
    case trailing
    case horizontal
    case vertical
    case all
}

func fontSizeOf(_ font: Font) -> Int {
    switch font {
    case .largeTitle: return 34
    case .title: return 28
    case .title2: return 22
    case .title3: return 20
    case .headline: return 17
    case .body: return 17
    case .callout: return 16
    case .subheadline: return 15
    case .footnote: return 13
    case .caption: return 12
    case .caption2: return 11
    }
}

func isBoldFont(_ font: Font) -> Bool {
    switch font {
    case .largeTitle: return true
    case .title: return true
    case .title2: return true
    case .title3: return true
    case .headline: return true
    default: return false
    }
}

// ---------------------------------------------------------------------------
// The render state (one window per program)
// ---------------------------------------------------------------------------
var rootContent: (() -> Void)? = nil
var rootItems: [View] = []
var builderStack: [Builder] = []
var mountedRoot: Mounted? = nil
var appWindow = 0
var rootHost = 0
var isRendering = false
var renderScheduled = false
var renderPending = false
var themeVariantName = "system"

/// A piece of application state.  Writing `value` invalidates the window: the
/// body is built again and the mounted controls are patched.
class State<T> {
    var value: T {
        didSet {
            invalidate()
        }
    }

    init(_ initial: T) {
        self.value = initial
    }
}

/// Ask for a re-render after the current pass (coalesced into one pass).
func invalidate() {
    if appWindow == 0 {
        return
    }
    if isRendering {
        renderPending = true
        return
    }
    if renderScheduled {
        return
    }
    renderScheduled = true
    duiAfter(ms: 1) {
        renderScheduled = false
        renderNow()
    }
}

// ---------------------------------------------------------------------------
// Building a view tree
// ---------------------------------------------------------------------------
/// The children collected while the content closure of a container runs.
class Builder {
    var items: [View] = []
}

func pushBuilder() -> Builder {
    let builder = Builder()
    builderStack.append(builder)
    return builder
}

func popBuilder() -> Builder {
    return builderStack.removeLast()
}

/// Appends a constructed view to the enclosing builder (or to the root when
/// there is none).  Every view constructor ends with this call: that is what
/// makes `VStack { Text("a"); Text("b") }` collect its children without a
/// result builder in the language.
func emit(_ view: View) -> View {
    if builderStack.count > 0 {
        let builder = builderStack[builderStack.count - 1]
        builder.items.append(view)
    } else {
        rootItems.append(view)
    }
    return view
}

// ---------------------------------------------------------------------------
// The view node
// ---------------------------------------------------------------------------
let viewText = 1
let viewButton = 2
let viewTextField = 3
let viewToggle = 4
let viewSlider = 5
let viewProgress = 6
let viewVStack = 7
let viewHStack = 8
let viewZStack = 9
let viewSpacer = 10
let viewDivider = 11
let viewShape = 12
let viewList = 13
let viewScroll = 14

/// A view of the declarative tree: kind, properties and children.  The dui
/// controls are created from it by `mount` and updated by `applyView`/`sync`.
class View {
    let kind: Int
    var children: [View] = []

    // text
    var text = ""
    var font = Font.body
    var hasFont = false
    var fontSize = -1
    var isBold = false
    var foreground = -1
    var textAlignment = TextAlignment.leading
    var lineLimit = 0

    // appearance
    var paddingTop = 0
    var paddingBottom = 0
    var paddingLeading = 0
    var paddingTrailing = 0
    var hasPadding = false
    var background = -1
    var radius = 0
    var borderColor = -1
    var borderWidth = 0
    var width = -1
    var height = -1
    var minWidth = -1
    var minHeight = -1
    var maxWidth = -1
    var maxHeight = -1
    var opacityValue = 1.0
    var isHidden = false
    var isEnabled = true
    var clips = false
    var grow = 0.0
    var expanded = false

    // containers
    var spacing = 8
    var horizontalAlignment = HorizontalAlignment.center
    var verticalAlignment = VerticalAlignment.center
    var alignment = Alignment.center
    var axis = Axis.vertical

    // controls
    var placeholder = ""
    var textState: State<String>? = nil
    var boolState: State<Bool>? = nil
    var doubleState: State<Double>? = nil
    var sliderMinimum = 0.0
    var sliderMaximum = 1.0
    var progressValue = -1.0
    var progressTotal = 100.0
    var style = ButtonStyle.plain

    // shapes
    var shapeKind = shapeRect
    var fillColor = -1

    // Resolved by the style pass before mounting (never touched by callers).
    var effectiveColor = -1
    var effectiveSize = 17
    var effectiveBold = false
    var expandX = false
    var expandY = false
    var growX = false
    var growY = false
    var mainVertical = true
    var parentVertical = true
    var isRoot = false
    var halign = ""
    var valign = ""

    // actions
    var tapAction: (() -> Void)? = nil

    init(_ kind: Int) {
        self.kind = kind
    }

    // ------------------------------------------------------------- modifiers
    /// Space around the content.
    func padding(_ value: Int = 16) -> View {
        self.paddingTop = value
        self.paddingBottom = value
        self.paddingLeading = value
        self.paddingTrailing = value
        self.hasPadding = true
        return self
    }

    /// Horizontal and vertical space around the content.
    func padding(_ horizontal: Int, _ vertical: Int) -> View {
        self.paddingTop = vertical
        self.paddingBottom = vertical
        self.paddingLeading = horizontal
        self.paddingTrailing = horizontal
        self.hasPadding = true
        return self
    }

    /// Space on one edge (or on the pairs and all edges) of the content.
    func padding(_ edge: Edge, _ value: Int) -> View {
        switch edge {
        case .top:
            self.paddingTop = value
        case .bottom:
            self.paddingBottom = value
        case .leading:
            self.paddingLeading = value
        case .trailing:
            self.paddingTrailing = value
        case .horizontal:
            self.paddingLeading = value
            self.paddingTrailing = value
        case .vertical:
            self.paddingTop = value
            self.paddingBottom = value
        case .all:
            self.paddingTop = value
            self.paddingBottom = value
            self.paddingLeading = value
            self.paddingTrailing = value
        }
        self.hasPadding = true
        return self
    }

    /// A fill colour behind the content.
    func background(_ color: Color) -> View {
        self.background = color.value
        return self
    }

    /// The colour of the text (and, on a shape, its fill); inherited by the
    /// children of a container.
    func foregroundColor(_ color: Color) -> View {
        self.foreground = color.value
        if self.kind == viewShape {
            self.fillColor = color.value
        }
        return self
    }

    /// The fill of a shape.
    func fill(_ color: Color) -> View {
        self.fillColor = color.value
        return self
    }

    /// Rounded corners of the background.
    func cornerRadius(_ value: Int) -> View {
        self.radius = value
        return self
    }

    /// A border around the view.
    func border(_ color: Color, width: Int = 1) -> View {
        self.borderColor = color.value
        self.borderWidth = width
        return self
    }

    /// The size of the view (`frame(width:)`, `frame(height:)`,
    /// `frame(width:height:)`, `frame(minWidth:...)`, `frame(maxWidth:...)`).
    /// One method with defaults rather than overloads: the runtime picks the
    /// first method of a name whose labels it can bind, so two `frame`
    /// overloads would make `.frame(height:)` bind the wrong one.
    func frame(width: Int = -1, height: Int = -1, minWidth: Int = -1,
               minHeight: Int = -1, maxWidth: Int = -1,
               maxHeight: Int = -1) -> View {
        self.width = width
        self.height = height
        self.minWidth = minWidth
        self.minHeight = minHeight
        self.maxWidth = maxWidth
        self.maxHeight = maxHeight
        return self
    }

    /// A text style.
    func font(_ font: Font) -> View {
        self.font = font
        self.hasFont = true
        return self
    }

    /// A font size in points.
    func font(size: Int) -> View {
        self.fontSize = size
        return self
    }

    /// A bold weight.
    func bold() -> View {
        self.isBold = true
        return self
    }

    /// The opacity of the view, from 0 to 1.
    func opacity(_ value: Double) -> View {
        self.opacityValue = value
        return self
    }

    /// Hide the view; it takes no room.
    func hidden() -> View {
        self.isHidden = true
        return self
    }

    /// Disable the control of the view (buttons, text fields, switches,
    /// sliders).
    func disabled(_ flag: Bool = true) -> View {
        self.isEnabled = !flag
        return self
    }

    /// Cut the content at the bounds of the view.  dui has no clip attribute on
    /// a plain control, so this is recorded but has no effect (see the
    /// limitations table).
    func clipped() -> View {
        self.clips = true
        return self
    }

    /// At most `count` lines of text (0: as many as fit).  dui's `Label` can
    /// only switch wrapping on and off, so 1 means "single line" and anything
    /// else means "wrap"; a hard cap above 1 is not expressible.
    func lineLimit(_ count: Int) -> View {
        self.lineLimit = count
        return self
    }

    /// The alignment of the lines of text.
    func multilineTextAlignment(_ alignment: TextAlignment) -> View {
        self.textAlignment = alignment
        return self
    }

    /// Run `action` when the view is tapped.  The view must map to a container
    /// (`VStack`/`HStack`/`ZStack`); a `Text` or a shape takes its tap through
    /// its enclosing container in dui, so a tap gesture on a leaf view is
    /// ignored.
    func onTapGesture(_ action: () -> Void) -> View {
        self.tapAction = action
        return self
    }

    /// The look of a button.
    func buttonStyle(_ style: ButtonStyle) -> View {
        self.style = style
        return self
    }

    /// The factor by which a flexible view grows in the main axis of its
    /// container (dui's percentage stretch: 1.0 fills what is left, several
    /// grown children split it in proportion).
    func layoutGrow(_ factor: Double) -> View {
        self.grow = factor
        return self
    }

    /// Fill the room the container gives the view on its cross axis (SwiftUI
    /// writes `.frame(maxWidth: .infinity)` for this).  In a `VStack` it fills
    /// the width, in an `HStack` the height; in a `ZStack` and at the root it
    /// fills both.
    func expand() -> View {
        self.expanded = true
        return self
    }
}

// ---------------------------------------------------------------------------
// Constructors
// ---------------------------------------------------------------------------
/// A line of text.
func Text(_ content: String) -> View {
    let node = View(viewText)
    node.text = content
    return emit(node)
}

/// A themed button.
func Button(_ title: String, _ action: () -> Void) -> View {
    let node = View(viewButton)
    node.text = title
    node.tapAction = action
    return emit(node)
}

/// An editable field bound to `text`.
func TextField(_ placeholder: String, text: State<String>) -> View {
    let node = View(viewTextField)
    node.placeholder = placeholder
    node.textState = text
    return emit(node)
}

/// A switch with a title, bound to `isOn`.
func Toggle(_ title: String, isOn: State<Bool>) -> View {
    let node = View(viewToggle)
    node.text = title
    node.boolState = isOn
    return emit(node)
}

/// A slider bound to `value`, between `minimum` and `maximum` (`in` is a
/// keyword of the language, so the bounds are named rather than carried by a
/// range).
func Slider(value: State<Double>, minimum: Double = 0.0,
            maximum: Double = 1.0) -> View {
    let node = View(viewSlider)
    node.doubleState = value
    node.sliderMinimum = minimum
    node.sliderMaximum = maximum
    return emit(node)
}

/// A progress bar: `value` of `total`.  A negative `value` asks for the
/// indeterminate bar of SwiftUI; dui has no indeterminate mode, so the layer
/// draws an empty (0) bar and the API stays honest (one function with defaults
/// rather than two overloads, for the same dispatch reason as `frame`).
func ProgressView(value: Double = -1.0, total: Double = 100.0) -> View {
    let node = View(viewProgress)
    node.progressValue = value
    node.progressTotal = total
    return emit(node)
}

/// A vertical stack of views.
func VStack(alignment: HorizontalAlignment = .center, spacing: Int = 8,
            _ content: () -> Void) -> View {
    let node = View(viewVStack)
    node.horizontalAlignment = alignment
    node.spacing = spacing
    let _ = pushBuilder()
    content()
    node.children = popBuilder().items
    return emit(node)
}

/// A horizontal stack of views.
func HStack(alignment: VerticalAlignment = .center, spacing: Int = 8,
            _ content: () -> Void) -> View {
    let node = View(viewHStack)
    node.verticalAlignment = alignment
    node.spacing = spacing
    let _ = pushBuilder()
    content()
    node.children = popBuilder().items
    return emit(node)
}

/// Views stacked on top of each other (dui's floating layout: every child keeps
/// its own size and is placed by its own alignment).
func ZStack(alignment: Alignment = .center, _ content: () -> Void) -> View {
    let node = View(viewZStack)
    node.alignment = alignment
    let _ = pushBuilder()
    content()
    node.children = popBuilder().items
    return emit(node)
}

/// A scrollable column of rows.
func List(_ content: () -> Void) -> View {
    let node = View(viewList)
    node.spacing = 0
    let _ = pushBuilder()
    content()
    node.children = popBuilder().items
    return emit(node)
}

/// A scrollable area along `axis`.
func ScrollView(_ axis: Axis = .vertical, _ content: () -> Void) -> View {
    let node = View(viewScroll)
    node.axis = axis
    let _ = pushBuilder()
    content()
    node.children = popBuilder().items
    return emit(node)
}

/// A flexible space that pushes the views of a stack apart.
func Spacer(minLength: Int = 0) -> View {
    let node = View(viewSpacer)
    node.grow = 1.0
    node.minHeight = minLength
    return emit(node)
}

/// A one-point separator line.
func Divider() -> View {
    let node = View(viewDivider)
    return emit(node)
}

/// A rounded rectangle shape; give it a frame and a fill.
func RoundedRectangle(cornerRadius: Int = 8) -> View {
    let node = View(viewShape)
    node.shapeKind = shapeRoundedRect
    node.radius = cornerRadius
    return emit(node)
}

/// A rectangle shape; give it a frame and a fill.
func Rectangle() -> View {
    let node = View(viewShape)
    node.shapeKind = shapeRect
    return emit(node)
}

/// A circle shape; give it a frame and a fill.
func Circle() -> View {
    let node = View(viewShape)
    node.shapeKind = shapeCircle
    return emit(node)
}

/// The children of the closure, without a view of their own.
func Group(_ content: () -> Void) {
    let _ = pushBuilder()
    content()
    let items = popBuilder().items
    var index = 0
    while index < items.count {
        let _ = emit(items[index])
        index += 1
    }
}

/// One view per element of `items`, without a view of their own.
func ForEach<T>(_ items: [T], _ content: (T) -> Void) {
    for item in items {
        content(item)
    }
}

// ---------------------------------------------------------------------------
// The style pass: inheritance and layout context
// ---------------------------------------------------------------------------
func horizontalName(_ alignment: HorizontalAlignment) -> String {
    switch alignment {
    case .leading: return "left"
    case .center: return "center"
    case .trailing: return "right"
    }
}

func verticalName(_ alignment: VerticalAlignment) -> String {
    switch alignment {
    case .top: return "top"
    case .center: return "center"
    case .bottom: return "bottom"
    }
}

func alignmentHorizontalName(_ alignment: Alignment) -> String {
    switch alignment {
    case .center: return "center"
    case .topLeading: return "left"
    case .top: return "center"
    case .topTrailing: return "right"
    case .leading: return "left"
    case .trailing: return "right"
    case .bottomLeading: return "left"
    case .bottom: return "center"
    case .bottomTrailing: return "right"
    }
}

func alignmentVerticalName(_ alignment: Alignment) -> String {
    switch alignment {
    case .center: return "center"
    case .topLeading: return "top"
    case .top: return "top"
    case .topTrailing: return "top"
    case .leading: return "center"
    case .trailing: return "center"
    case .bottomLeading: return "bottom"
    case .bottom: return "bottom"
    case .bottomTrailing: return "bottom"
    }
}

/// Whether a parent arranges its children vertically (so `.expand()` means
/// "full width" and `.layoutGrow()` means "take the rest of the height").
func stackIsVertical(_ parent: View) -> Bool {
    if parent.kind == viewVStack || parent.kind == viewList {
        return true
    }
    if parent.kind == viewScroll {
        switch parent.axis {
        case .vertical: return true
        case .horizontal: return false
        }
    }
    return false
}

/// Resolve inheritance and the meaning of `.expand()`/`.layoutGrow()` for
/// every node, before anything is mounted.  `parent` is nil at the root.
func resolveStyles(_ view: View, _ parent: View?, _ inheritedColor: Int,
                   _ inheritedSize: Int, _ inheritedBold: Bool) {
    if view.foreground >= 0 {
        view.effectiveColor = view.foreground
    } else {
        view.effectiveColor = inheritedColor
    }
    if view.fontSize > 0 {
        view.effectiveSize = view.fontSize
    } else if view.hasFont {
        view.effectiveSize = fontSizeOf(view.font)
    } else {
        view.effectiveSize = inheritedSize
    }
    view.effectiveBold = inheritedBold || view.isBold ||
        (view.hasFont && isBoldFont(view.font))

    if parent == nil {
        view.isRoot = true
        view.expandX = true
        view.expandY = true
        view.mainVertical = true
        view.halign = "left"
        view.valign = "top"
    } else {
        let p = parent!
        view.mainVertical = stackIsVertical(p)
        view.parentVertical = view.mainVertical
        if p.kind == viewZStack {
            view.expandX = true
            view.expandY = true
            view.halign = alignmentHorizontalName(p.alignment)
            view.valign = alignmentVerticalName(p.alignment)
        } else if view.mainVertical {
            view.expandX = true
            view.growY = true
            view.halign = "left"
            if p.kind == viewVStack {
                view.halign = horizontalName(p.horizontalAlignment)
            }
            view.valign = "top"
        } else {
            view.expandY = true
            view.growX = true
            view.halign = "left"
            view.valign = "top"
            if p.kind == viewHStack {
                view.valign = verticalName(p.verticalAlignment)
            }
        }
    }

    var index = 0
    while index < view.children.count {
        resolveStyles(view.children[index], view, view.effectiveColor,
                      view.effectiveSize, view.effectiveBold)
        index += 1
    }
}

// ---------------------------------------------------------------------------
// The mounted tree
// ---------------------------------------------------------------------------
/// One mounted view.  `host` is the view's own dui control, `control` the
/// interactive control that reports its events (`Toggle` is a row holding a
/// `Label` and a `Switch`, so its events come from the switch), `aux` a second
/// generated control (`Toggle`'s title label) and `childTarget` the container
/// the children are added to (`ScrollBox` scrolls an inner `VBox`/`HBox`).
class Mounted {
    var kind = 0
    var host = 0
    var control = 0
    var aux = 0
    var childTarget = 0
    var children: [Mounted] = []
    var view: View? = nil
    var pushedText = ""
}

/// Create a dui control that is not attached yet.
func newControl(_ className: String) -> Int {
    return duiCreate(parent: 0, className: className)
}

// ---------------------------------------------------------------------------
// Mounting: view tree -> dui controls
// ---------------------------------------------------------------------------
/// The dui class a view kind maps to.
func hostClassOf(_ view: View) -> String {
    if view.kind == viewText {
        return "Label"
    }
    if view.kind == viewButton {
        return "Button"
    }
    if view.kind == viewTextField {
        return "RichEdit"
    }
    if view.kind == viewSlider {
        return "Slider"
    }
    if view.kind == viewProgress {
        return "Progress"
    }
    if view.kind == viewVStack {
        return "TapVBox"
    }
    if view.kind == viewHStack {
        return "TapHBox"
    }
    if view.kind == viewZStack {
        return "TapBox"
    }
    if view.kind == viewList || view.kind == viewScroll {
        return "ScrollBox"
    }
    if view.kind == viewShape {
        return "Shape"
    }
    return "Control"
}

func mount(_ view: View) -> Mounted {
    let node = Mounted()
    node.kind = view.kind
    node.view = view
    if view.kind == viewToggle {
        mountToggle(view, node)
        return node
    }
    node.host = newControl(hostClassOf(view))
    node.control = node.host
    if view.kind == viewList || view.kind == viewScroll {
        var vertical = view.kind == viewList
        switch view.axis {
        case .vertical: vertical = true
        case .horizontal: vertical = false
        }
        let innerClass = vertical ? "VBox" : "HBox"
        node.childTarget = duiCreate(parent: node.host, className: innerClass)
    } else if view.kind == viewVStack || view.kind == viewHStack ||
            view.kind == viewZStack {
        node.childTarget = node.host
    }
    applyView(view, node)
    wireEvents(view, node)
    mountChildren(view, node)
    return node
}

/// A `Toggle` is a row: dui's `Switch` draws its own `text` on top of the
/// track, so the title lives in a `Label` next to it instead.
func mountToggle(_ view: View, _ node: Mounted) {
    let row = newControl("HBox")
    duiSetInt(handle: row, name: "child_margin_x", value: 10)
    node.host = row
    let title = duiCreate(parent: row, className: "Label")
    duiSetBool(handle: title, name: "mouse_enabled", value: false)
    duiSet(handle: title, name: "valign", value: "center")
    let spacer = duiCreate(parent: row, className: "Control")
    duiSet(handle: spacer, name: "width", value: "stretch")
    duiSetBool(handle: spacer, name: "mouse_enabled", value: false)
    let toggle = duiCreate(parent: row, className: "Switch")
    duiSet(handle: toggle, name: "class", value: "switch")
    duiSet(handle: toggle, name: "valign", value: "center")
    node.aux = title
    node.control = toggle
    applyView(view, node)
    wireEvents(view, node)
}

func mountChildren(_ view: View, _ mounted: Mounted) {
    let target = mounted.childTarget
    if target == 0 {
        return
    }
    var index = 0
    while index < view.children.count {
        let child = view.children[index]
        let childMounted = mount(child)
        duiAddChild(parent: target, child: childMounted.host)
        mounted.children.append(childMounted)
        index += 1
    }
}

func paddingString(_ view: View, _ top: Int, _ leading: Int, _ trailing: Int,
                   _ bottom: Int) -> String {
    return "\(leading),\(top),\(trailing),\(bottom)"
}

/// dui's `border_round` is a size ("x,y"): a single number leaves the vertical
/// radius 0, which makes dui ignore the attribute and paint square corners.
func roundString(_ radius: Int) -> String {
    return "\(radius),\(radius)"
}

func stretchPercent(_ factor: Double) -> String {
    var percent = Int(factor * 100.0)
    if percent < 1 {
        percent = 1
    }
    if percent > 100 {
        percent = 100
    }
    return "\(percent)%"
}

// ---------------------------------------------------------------------------
// Applying a view to its control (also the patch: it runs on every render)
// ---------------------------------------------------------------------------
func applyView(_ view: View, _ mounted: Mounted) {
    let host = mounted.host

    // The host control is the view's whole box: padding, background, corners
    // and border all go on it (the layer adds no wrapper control).
    duiSet(handle: host, name: "padding",
           value: paddingString(view, view.paddingTop, view.paddingLeading,
                                view.paddingTrailing, view.paddingBottom))
    applySize(view, host)
    // A button and a shape paint their own box: the state colours of a button
    // and the fill/stroke of a shape are set by applyButton/applyShape.
    if view.kind != viewButton && view.kind != viewShape {
        duiSetColor(handle: host, name: "bkcolor", argb: view.background)
        duiSet(handle: host, name: "border_round",
               value: roundString(view.radius))
        if view.borderColor >= 0 && view.borderWidth > 0 {
            duiSetInt(handle: host, name: "border_size", value: view.borderWidth)
            duiSetColor(handle: host, name: "border_color",
                        argb: view.borderColor)
        } else {
            duiSetInt(handle: host, name: "border_size", value: 0)
            duiSetColor(handle: host, name: "border_color", argb: -1)
        }
    }
    if !view.halign.isEmpty {
        duiSet(handle: host, name: "halign", value: view.halign)
    }
    if !view.valign.isEmpty {
        duiSet(handle: host, name: "valign", value: view.valign)
    }
    duiSetBool(handle: host, name: "visible", value: !view.isHidden)
    duiSetInt(handle: host, name: "alpha", value: alphaValue(view))
    if view.kind == viewButton || view.kind == viewTextField ||
            view.kind == viewToggle || view.kind == viewSlider {
        duiSetBool(handle: mounted.control, name: "enabled", value: view.isEnabled)
    }

    if view.kind == viewText {
        applyText(view, mounted)
        duiSetBool(handle: host, name: "mouse_enabled", value: false)
    } else if view.kind == viewButton {
        applyButton(view, mounted)
    } else if view.kind == viewTextField {
        applyTextField(view, mounted)
    } else if view.kind == viewToggle {
        applyToggle(view, mounted)
    } else if view.kind == viewSlider {
        applySlider(view, mounted)
    } else if view.kind == viewProgress {
        applyProgress(view, mounted)
        duiSetBool(handle: host, name: "mouse_enabled", value: false)
    } else if view.kind == viewVStack || view.kind == viewHStack ||
            view.kind == viewZStack {
        // A stack runs without a skin: the only layout attributes are the
        // spacing (per axis) of the container's own layout.
        if view.kind == viewVStack {
            duiSetInt(handle: host, name: "child_margin_y", value: view.spacing)
        } else if view.kind == viewHStack {
            duiSetInt(handle: host, name: "child_margin_x", value: view.spacing)
        }
        // A tap only reaches the container when the container itself is
        // mouse-enabled; otherwise it falls through to an outer tap target.
        duiSetBool(handle: host, name: "mouse_enabled",
                   value: view.tapAction != nil)
    } else if view.kind == viewList || view.kind == viewScroll {
        applyScroll(view, mounted)
    } else if view.kind == viewSpacer {
        duiSetBool(handle: host, name: "mouse_enabled", value: false)
    } else if view.kind == viewDivider {
        applyDivider(view, mounted)
    } else if view.kind == viewShape {
        applyShape(view, mounted)
    }
}

func alphaValue(_ view: View) -> Int {
    var alpha = Int(view.opacityValue * 255.0)
    if alpha < 0 {
        alpha = 0
    }
    if alpha > 255 {
        alpha = 255
    }
    return alpha
}

/// Width and height of the control, respecting `frame`, `.expand()` and
/// `.layoutGrow()` in the context the style pass resolved.
func applySize(_ view: View, _ host: Int) {
    if view.kind == viewSpacer {
        if view.mainVertical {
            duiSet(handle: host, name: "height", value: "stretch")
            duiSet(handle: host, name: "width", value: "auto")
        } else {
            duiSet(handle: host, name: "width", value: "stretch")
            duiSet(handle: host, name: "height", value: "auto")
        }
    } else if view.width >= 0 {
        duiSetInt(handle: host, name: "width", value: view.width)
    } else if view.expanded && view.expandX {
        duiSet(handle: host, name: "width", value: "stretch")
    } else if view.grow > 0.0 && view.growX {
        duiSet(handle: host, name: "width", value: stretchPercent(view.grow))
    } else if view.isRoot || view.kind == viewTextField ||
            view.kind == viewSlider || view.kind == viewProgress ||
            view.kind == viewList || view.kind == viewScroll ||
            (view.kind == viewToggle && view.parentVertical) ||
            (view.kind == viewText && view.lineLimit > 1) {
        duiSet(handle: host, name: "width", value: "stretch")
    } else {
        duiSet(handle: host, name: "width", value: "auto")
    }

    if view.kind == viewSpacer {
        // the main axis was handled above
    } else if view.height >= 0 {
        duiSetInt(handle: host, name: "height", value: view.height)
    } else if view.expanded && view.expandY {
        duiSet(handle: host, name: "height", value: "stretch")
    } else if view.grow > 0.0 && view.growY {
        duiSet(handle: host, name: "height", value: stretchPercent(view.grow))
    } else if view.isRoot {
        duiSet(handle: host, name: "height", value: "stretch")
    } else if view.kind == viewTextField {
        // A RichEdit has no intrinsic height; a collapsed field is invisible.
        duiSetInt(handle: host, name: "height", value: 30)
    } else if view.kind == viewList || view.kind == viewScroll {
        duiSet(handle: host, name: "height", value: "stretch")
    } else {
        duiSet(handle: host, name: "height", value: "auto")
    }

    if view.minWidth >= 0 {
        duiSetInt(handle: host, name: "min_width", value: view.minWidth)
    }
    if view.minHeight >= 0 {
        duiSetInt(handle: host, name: "min_height", value: view.minHeight)
    }
    if view.maxWidth >= 0 {
        duiSetInt(handle: host, name: "max_width", value: view.maxWidth)
    }
    if view.maxHeight >= 0 {
        duiSetInt(handle: host, name: "max_height", value: view.maxHeight)
    }
}

func applyFont(_ view: View, _ host: Int) {
    duiSetFont(handle: host, size: view.effectiveSize, bold: view.effectiveBold)
}

func applyTextColor(_ view: View, _ host: Int) {
    duiSetColor(handle: host, name: "normal_text_color",
                argb: view.effectiveColor)
}

func applyText(_ view: View, _ mounted: Mounted) {
    let host = mounted.host
    if mounted.pushedText != view.text {
        duiSet(handle: host, name: "text", value: view.text)
        mounted.pushedText = view.text
    }
    applyFont(view, host)
    applyTextColor(view, host)
    duiSet(handle: host, name: "text_align",
           value: textAlignName(view.textAlignment))
    // dui's Label replaces the literal "\n" only when asked to, and it wraps
    // long lines by character (there is no word wrapping -- see the
    // limitations table).
    duiSetBool(handle: host, name: "replace_newline", value: true)
    // dui's Label is single-line by default; a wrapping label needs
    // multi_line, and lineLimit(1) keeps it single-line on purpose.
    if view.lineLimit == 1 {
        duiSetBool(handle: host, name: "multi_line", value: false)
    } else {
        duiSetBool(handle: host, name: "multi_line", value: true)
    }
}

func textAlignName(_ alignment: TextAlignment) -> String {
    switch alignment {
    case .leading: return "left"
    case .center: return "hcenter"
    case .trailing: return "right"
    }
}

/// A darker or lighter variant of an 0xAARRGGBB colour (buttons need a hot and
/// a pushed state).
func shadeColor(_ value: Int, _ delta: Int) -> Int {
    let alpha = (value >> 24) & 0xFF
    var red = ((value >> 16) & 0xFF) + delta
    var green = ((value >> 8) & 0xFF) + delta
    var blue = (value & 0xFF) + delta
    if red < 0 { red = 0 }
    if red > 255 { red = 255 }
    if green < 0 { green = 0 }
    if green > 255 { green = 255 }
    if blue < 0 { blue = 0 }
    if blue > 255 { blue = 255 }
    return (alpha << 24) | (red << 16) | (green << 8) | blue
}

func applyButton(_ view: View, _ mounted: Mounted) {
    let host = mounted.host
    if mounted.pushedText != view.text {
        duiSet(handle: host, name: "text", value: view.text)
        mounted.pushedText = view.text
    }
    applyFont(view, host)
    duiSet(handle: host, name: "border_round",
           value: roundString(buttonRadius(view)))
    duiSetColor(handle: host, name: "border_color", argb: -1)
    duiSetInt(handle: host, name: "border_size", value: 0)
    duiSetColor(handle: host, name: "bkcolor", argb: -1)
    switch view.style {
    case .borderedProminent:
        let fill = Color.accent.value
        duiSetColor(handle: host, name: "normal_color", argb: fill)
        duiSetColor(handle: host, name: "hot_color", argb: shadeColor(fill, 14))
        duiSetColor(handle: host, name: "pushed_color",
                    argb: shadeColor(fill, -22))
        if view.foreground >= 0 {
            applyTextColor(view, host)
        } else {
            duiSetColor(handle: host, name: "normal_text_color",
                        argb: Color.white.value)
        }
    case .bordered:
        duiSetColor(handle: host, name: "normal_color", argb: -1)
        duiSetColor(handle: host, name: "hot_color",
                    argb: Color.surface2.value)
        duiSetColor(handle: host, name: "pushed_color",
                    argb: Color.surface2.value)
        duiSetInt(handle: host, name: "border_size", value: 1)
        duiSetColor(handle: host, name: "border_color",
                    argb: Color.accent.value)
        if view.foreground >= 0 {
            applyTextColor(view, host)
        } else {
            duiSetColor(handle: host, name: "normal_text_color",
                        argb: Color.accent.value)
        }
    case .plain:
        duiSetColor(handle: host, name: "normal_color", argb: -1)
        duiSetColor(handle: host, name: "hot_color", argb: Color.surface2.value)
        duiSetColor(handle: host, name: "pushed_color",
                    argb: Color.surface2.value)
        if view.foreground >= 0 {
            applyTextColor(view, host)
        } else {
            duiSetColor(handle: host, name: "normal_text_color",
                        argb: Color.accent.value)
        }
    }
    // A themed button supplies its own inner padding; give it the SwiftUI
    // look unless the caller asked for a specific padding.
    if !view.hasPadding {
        switch view.style {
        case .plain:
            break
        case .bordered:
            duiSet(handle: host, name: "padding", value: "14,7,14,7")
        case .borderedProminent:
            duiSet(handle: host, name: "padding", value: "14,7,14,7")
        }
    }
}

func buttonRadius(_ view: View) -> Int {
    if view.radius > 0 {
        return view.radius
    }
    switch view.style {
    case .plain: return 0
    case .bordered: return 10
    case .borderedProminent: return 10
    }
}

/// A text field keeps its dui control across patches, so the caret and the
/// focus survive a re-render; the text is only pushed into the control when the
/// state changed from outside (typing already updated it).
func applyTextField(_ view: View, _ mounted: Mounted) {
    let host = mounted.host
    duiSet(handle: host, name: "prompt_text", value: view.placeholder)
    duiSetBool(handle: host, name: "prompt_mode", value: true)
    duiSetBool(handle: host, name: "single_line", value: true)
    duiSetColor(handle: host, name: "prompt_color", argb: Color.secondary.value)
    applyTextColor(view, host)
    if view.textState != nil {
        let state = view.textState!
        if state.value != mounted.pushedText {
            duiSet(handle: host, name: "text", value: state.value)
            mounted.pushedText = state.value
        }
    }
    // No duiSetFont on a RichEdit: it has no font-id support (the native
    // binding reports an error for it), so fields use dui's default font.
}

func applyToggle(_ view: View, _ mounted: Mounted) {
    let title = mounted.aux
    let toggle = mounted.control
    if mounted.pushedText != view.text {
        duiSet(handle: title, name: "text", value: view.text)
        mounted.pushedText = view.text
    }
    applyFont(view, title)
    applyTextColor(view, title)
    if view.boolState != nil {
        let state = view.boolState!
        duiSetBool(handle: toggle, name: "selected", value: state.value)
    }
    duiSetBool(handle: toggle, name: "enabled", value: view.isEnabled)
}

func applySlider(_ view: View, _ mounted: Mounted) {
    let host = mounted.host
    duiSet(handle: host, name: "class", value: "slider_horizontal_green")
    duiSetInt(handle: host, name: "min", value: Int(view.sliderMinimum))
    duiSetInt(handle: host, name: "max", value: Int(view.sliderMaximum))
    if view.doubleState != nil {
        let state = view.doubleState!
        duiSetDouble(handle: host, name: "value", value: state.value)
    }
}

func applyProgress(_ view: View, _ mounted: Mounted) {
    let host = mounted.host
    duiSet(handle: host, name: "class", value: "progress_horizontal_blue")
    duiSetInt(handle: host, name: "min", value: 0)
    duiSetInt(handle: host, name: "max", value: Int(view.progressTotal))
    // dui's Progress has no indeterminate mode: a negative value (SwiftUI's
    // indeterminate bar) becomes an empty bar.
    if view.progressValue < 0.0 {
        duiSetDouble(handle: host, name: "value", value: 0.0)
    } else {
        duiSetDouble(handle: host, name: "value", value: view.progressValue)
    }
}

func applyScroll(_ view: View, _ mounted: Mounted) {
    let host = mounted.host
    let inner = mounted.childTarget
    var vertical = view.kind == viewList
    if view.kind == viewScroll {
        switch view.axis {
        case .vertical: vertical = true
        case .horizontal: vertical = false
        }
    }
    if vertical {
        duiSetBool(handle: host, name: "vscrollbar", value: true)
        duiSetInt(handle: inner, name: "child_margin_y", value: view.spacing)
        duiSet(handle: inner, name: "width", value: "stretch")
        duiSet(handle: inner, name: "height", value: "auto")
    } else {
        duiSetBool(handle: host, name: "hscrollbar", value: true)
        duiSetInt(handle: inner, name: "child_margin_x", value: view.spacing)
        duiSet(handle: inner, name: "height", value: "auto")
        duiSet(handle: inner, name: "width", value: "auto")
    }
    duiSetBool(handle: host, name: "mouse_enabled", value: true)
}

func applyDivider(_ view: View, _ mounted: Mounted) {
    let host = mounted.host
    if view.mainVertical {
        duiSet(handle: host, name: "width", value: "stretch")
        duiSetInt(handle: host, name: "height", value: 1)
    } else {
        duiSetInt(handle: host, name: "width", value: 1)
        duiSet(handle: host, name: "height", value: "stretch")
    }
    duiSetColor(handle: host, name: "bkcolor", argb: Color.surface2.value)
    duiSetBool(handle: host, name: "mouse_enabled", value: false)
}

func applyShape(_ view: View, _ mounted: Mounted) {
    let host = mounted.host
    var fill = view.fillColor
    if fill < 0 {
        fill = view.background
    }
    var stroke = 0
    var strokeWidth = 0
    if view.borderColor >= 0 && view.borderWidth > 0 {
        stroke = view.borderColor
        strokeWidth = view.borderWidth
    }
    var radius = view.radius
    if view.shapeKind != shapeRoundedRect {
        radius = 0
    }
    duiSetShape(handle: host, shape: view.shapeKind, fill: fill, stroke: stroke,
                strokeWidth: strokeWidth, cornerRadius: radius)
    duiSetBool(handle: host, name: "mouse_enabled", value: false)
    if view.expanded && view.expandX {
        duiSet(handle: host, name: "width", value: "stretch")
    }
    if view.expanded && view.expandY {
        duiSet(handle: host, name: "height", value: "stretch")
    }
}

// ---------------------------------------------------------------------------
// Patching: build again, walk the mounted tree in lockstep
// ---------------------------------------------------------------------------
func sync(_ mounted: Mounted?, _ view: View) -> Mounted {
    if mounted == nil {
        return mount(view)
    }
    let existing = mounted!
    if existing.kind != view.kind {
        return mount(view)
    }
    existing.view = view
    applyView(view, existing)
    syncChildren(view, existing)
    return existing
}

func syncChildren(_ view: View, _ mounted: Mounted) {
    let target = mounted.childTarget
    if target == 0 {
        return
    }
    let previous = mounted.children
    var children: [Mounted] = []
    var index = 0
    let shared = min(previous.count, view.children.count)
    while index < shared {
        let child = view.children[index]
        let old = previous[index]
        let updated = sync(old, child)
        if updated.host != old.host {
            // A different kind at this position: dui owns the old subtree, so
            // removing it destroys it; the new one is inserted at the index.
            duiRemoveChild(parent: target, child: old.host)
            duiInsertChild(parent: target, index: index, child: updated.host)
        }
        children.append(updated)
        index += 1
    }
    while index < view.children.count {
        let childMounted = mount(view.children[index])
        duiAddChild(parent: target, child: childMounted.host)
        children.append(childMounted)
        index += 1
    }
    var removeIndex = children.count
    while removeIndex < previous.count {
        duiRemoveChild(parent: target, child: previous[removeIndex].host)
        removeIndex += 1
    }
    mounted.children = children
}

// ---------------------------------------------------------------------------
// Event wiring (one subscription per mounted control; the handler reads the
// current view through the mounted node, so a patch never re-subscribes)
// ---------------------------------------------------------------------------
func wireEvents(_ view: View, _ mounted: Mounted) {
    if view.kind == viewButton {
        let target = mounted
        duiOn(handle: mounted.host, event: eventClick) {
            if target.view != nil {
                let current = target.view!
                if current.tapAction != nil {
                    let action = current.tapAction!
                    action()
                }
            }
        }
    }
    if view.kind == viewTextField {
        let target = mounted
        let host = mounted.host
        duiOn(handle: host, event: eventTextChanged) {
            if target.view != nil {
                let current = target.view!
                if current.textState != nil {
                    let typed = duiGetText(handle: host)
                    target.pushedText = typed
                    let state = current.textState!
                    state.value = typed
                }
            }
        }
    }
    if view.kind == viewToggle {
        let target = mounted
        let toggle = mounted.control
        duiOn(handle: toggle, event: eventSelect) {
            if target.view != nil {
                let current = target.view!
                if current.boolState != nil {
                    let state = current.boolState!
                    state.value = duiGetChecked(handle: toggle)
                }
            }
        }
    }
    if view.kind == viewSlider {
        let target = mounted
        let host = mounted.host
        duiOn(handle: host, event: eventValueChanged) {
            if target.view != nil {
                let current = target.view!
                if current.doubleState != nil {
                    let state = current.doubleState!
                    state.value = duiGetValue(handle: host)
                }
            }
        }
    }
    if view.kind == viewVStack || view.kind == viewHStack ||
            view.kind == viewZStack {
        let target = mounted
        duiOn(handle: mounted.host, event: eventClick) {
            if target.view != nil {
                let current = target.view!
                if current.tapAction != nil {
                    let action = current.tapAction!
                    action()
                }
            }
        }
    }
}

// ---------------------------------------------------------------------------
// The application
// ---------------------------------------------------------------------------
/// The scene of an application: the window it opens and its content.  It is
/// what `WindowGroup { ... }` returns, so an app body reads
/// `var body: Scene { WindowGroup(...) { ContentView() } }` like SwiftUI.
class Scene {
    let title: String
    let width: Int
    let height: Int
    let background: Color
    let borderless: Bool
    let content: () -> Void

    init(_ title: String = "", width: Int = 390, height: Int = 844,
         background: Color = Color(0xF2F3F7), borderless: Bool = true,
         _ content: () -> Void) {
        self.title = title
        self.width = width
        self.height = height
        self.background = background
        self.borderless = borderless
        self.content = content
    }
}

/// The window of an application (a scene in the SwiftUI vocabulary).
func WindowGroup(_ title: String = "", width: Int = 390, height: Int = 844,
                 background: Color = Color(0xF2F3F7),
                 borderless: Bool = true, _ content: () -> Void) -> Scene {
    return Scene(title, width: width, height: height, background: background,
                 borderless: borderless) {
        content()
    }
}

/// Pick the palette: `"light"` (the default of the examples), `"dark"` or
/// `"system"`.  dui's theme resources are light themed, so this only changes
/// the colours the layer paints itself (backgrounds and text it colours
/// explicitly); the themed controls (switch, slider, progress) keep their
/// light-theme assets.  Call it before `launch`.
func setThemeVariant(_ name: String) {
    themeVariantName = name
    usesDarkPalette = name == "dark"
}

/// The size the layout has to fit in: the client area of the window, in points.
func clientWidth() -> Int {
    return duiClientWidth()
}

func clientHeight() -> Int {
    return duiClientHeight()
}

/// A PNG of the window, `milliseconds` from now (docs and tests).
func snapshot(after milliseconds: Int, path: String) {
    duiSnapshot(after: milliseconds, path: path)
}

/// Run `action` once, `milliseconds` from now, on the UI thread.
func after(_ milliseconds: Int, _ action: () -> Void) {
    duiAfter(ms: milliseconds) {
        action()
    }
}

/// End the application.
func quitApp() {
    duiQuit()
}

/// Print a line to the console.
func printLog(_ message: String) {
    duiLog(message)
}

/// The version of the Dui binding.
func swimUIVersion() -> String {
    return "SwimUI " + duiVersion()
}

/// The PNG a test run asked for (`SWIMDUI_IMAGE`), or "".
func imagePath() -> String {
    return duiImagePath()
}

/// The time a test run keeps the window open (`SWIMDUI_QUIT_MS`), or 0.
func autoQuitMs() -> Int {
    return duiAutoQuitMs()
}

/// Start the application of a scene (the second half of a SwiftUI `@main`).
func launch(_ scene: Scene) {
    let window = scene
    rootContent = window.content
    duiRun {
        let handle = duiWindow(title: window.title, width: window.width,
                               height: window.height,
                               background: window.background.value,
                               decorations: window.borderless
                                   ? decorationsNone : decorationsFull,
                               onClosed: {})
        duiOnReady {
            appWindow = handle
            buildRoot(window)
            renderNow()
            let image = imagePath()
            if !image.isEmpty {
                snapshot(after: 1200, path: image)
            }
        }
    }
}

/// The root container of the window.  The window's root must be a dui Box, so
/// the layer attaches one `VBox` and mounts the top view of the body into it.
/// Every body view therefore gets a parent that gives it the whole client area.
func buildRoot(_ window: Scene) {
    let root = duiCreate(parent: appWindow, className: "VBox")
    duiSet(handle: root, name: "width", value: "stretch")
    duiSet(handle: root, name: "height", value: "stretch")
    duiSet(handle: root, name: "padding", value: "0,0,0,0")
    duiSetInt(handle: root, name: "child_margin_y", value: 0)
    duiSetColor(handle: root, name: "bkcolor", argb: window.background.value)
    rootHost = root
}

/// Run an application with a window built from a closure (a shortcut for small
/// programs; `launch(WindowGroup(...))` is the SwiftUI shape).
func runApp(_ title: String = "SwimUI", width: Int = 390, height: Int = 844,
            _ content: () -> Void) {
    launch(WindowGroup(title, width: width, height: height) {
        content()
    })
}

/// Build the view tree of the window again and patch the mounted controls.
func renderNow() {
    if isRendering || appWindow == 0 {
        return
    }
    isRendering = true
    rootItems = []
    if let build = rootContent {
        build()
    }
    if rootItems.count > 0 {
        let node = rootItems[0]
        resolveStyles(node, nil, -1, 17, false)
        let previous = mountedRoot
        let next = sync(previous, node)
        if previous == nil {
            duiAddChild(parent: rootHost, child: next.host)
        } else if previous!.host != next.host {
            // A new root (the kind at the root changed): attach it and drop the
            // old tree.  Handles are compared rather than the objects: an
            // `Optional` compared with a value makes a new box, which is never
            // the same object as the one it holds.
            duiRemoveChild(parent: rootHost, child: previous!.host)
            duiAddChild(parent: rootHost, child: next.host)
        }
        mountedRoot = next
    }
    rootItems = []
    isRendering = false
    if renderPending {
        renderPending = false
        renderNow()
    }
}

// ---------------------------------------------------------------------------
// Test helpers (a machine drives the UI without a pointer)
// ---------------------------------------------------------------------------
/// The text of every label, field, button and toggle title of the mounted tree,
/// separated by `|`: what the last render left on the screen.
func renderedTexts() -> String {
    return collectTexts(mountedRoot, "")
}

func collectTexts(_ mounted: Mounted?, _ collected: String) -> String {
    if mounted == nil {
        return collected
    }
    let node = mounted!
    var text = collected
    if node.kind == viewText || node.kind == viewButton ||
            node.kind == viewTextField {
        text = text + duiGetText(handle: node.host) + "|"
    }
    if node.kind == viewToggle {
        text = text + duiGetText(handle: node.aux) + "|"
    }
    var index = 0
    while index < node.children.count {
        text = collectTexts(node.children[index], text)
        index += 1
    }
    return text
}

/// Raise the click event of the first button whose title is `title`, as a
/// pointer would; returns whether such a button is on the screen.
func tapButton(_ title: String) -> Bool {
    return tapButtonIn(mountedRoot, title)
}

func tapButtonIn(_ mounted: Mounted?, _ title: String) -> Bool {
    if mounted == nil {
        return false
    }
    let node = mounted!
    if node.kind == viewButton && duiGetText(handle: node.host) == title {
        duiRaise(handle: node.host, event: eventClick)
        return true
    }
    var index = 0
    while index < node.children.count {
        if tapButtonIn(node.children[index], title) {
            return true
        }
        index += 1
    }
    return false
}

/// Raise the tap gesture of the first view of `kind` (the tests use it for the
/// rows of a list, which are containers, not buttons).
func tapKind(_ kind: Int) -> Bool {
    return tapKindIn(mountedRoot, kind)
}

func tapKindIn(_ mounted: Mounted?, _ kind: Int) -> Bool {
    if mounted == nil {
        return false
    }
    let node = mounted!
    if node.kind == kind {
        duiRaise(handle: node.host, event: eventClick)
        return true
    }
    var index = 0
    while index < node.children.count {
        if tapKindIn(node.children[index], kind) {
            return true
        }
        index += 1
    }
    return false
}

/// Read the value of the first control of `kind` back (a slider or a progress
/// bar; the constants are `viewSlider` and `viewProgress`).
func controlValue(_ kind: Int) -> Double {
    return controlValueIn(mountedRoot, kind)
}

func controlValueIn(_ mounted: Mounted?, _ kind: Int) -> Double {
    if mounted == nil {
        return -1.0
    }
    let node = mounted!
    if node.kind == kind {
        return duiGetValue(handle: node.host)
    }
    var index = 0
    while index < node.children.count {
        let value = controlValueIn(node.children[index], kind)
        if value >= 0.0 {
            return value
        }
        index += 1
    }
    return -1.0
}
