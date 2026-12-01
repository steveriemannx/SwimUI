/* shim.cpp -- the native implementation of the flat C ABI of `swimdui.h`.
 *
 * The library owns one dui application, one window and the control tree the
 * Swim program builds.  The layout of the file is the layout of the ABI:
 * application, window, tree, attributes, reads, events, and the parts that only
 * tests and the documentation use.
 *
 * Handle lifetime: dui owns every window and control it creates -- a Box
 * deletes its children, and a Window deletes its root box.  A handle table that
 * remembered only pointers would therefore be able to hand out a dangling
 * pointer after the program removed a subtree.  Every handle is registered
 * together with dui's own liveness token (`SupportWeakCallback::GetWeakFlag`),
 * and every lookup checks the token first: reading an expired weak_ptr touches
 * only the control block, never the object, so a stale handle is reported as an
 * error instead of being dereferenced.
 */
#include "internal.h"

#include "dui/Core/Callback.h"
#include "dui/Core/FrameworkThread.h"
#include "dui/Core/TimerManager.h"
#include "dui/Render/IRender.h"
#include "dui/Utils/FilePath.h"
#include "dui/Utils/FilePathUtil.h"

#include <algorithm>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <map>
#include <string>
#include <vector>

namespace swimdui
{

namespace
{

constexpr int64_t kWindowHandle = 1;
constexpr int64_t kFirstControlHandle = 16;

struct Entry
{
    ui::Control *control = nullptr;
    std::weak_ptr<ui::WeakFlag> lifetime;
};

std::string g_error;
int64_t g_next_handle = kFirstControlHandle;
std::map<int64_t, Entry> g_controls;

ui::WindowImplBase *g_window = nullptr;
std::weak_ptr<ui::WeakFlag> g_window_lifetime;
int32_t g_window_width = 390;
int32_t g_window_height = 844;
uint32_t g_window_background = 0xFF0B0C10u;
int32_t g_decorations = SWIMDUI_DECORATIONS_FULL;
swimdui_cb g_ready_build = nullptr;
int64_t g_ready_user = 0;
swimdui_cb g_on_ready = nullptr;
int64_t g_on_ready_user = 0;

std::shared_ptr<ui::WeakFlag> g_timer_flag;
std::map<std::string, int64_t> g_colors;
std::map<std::string, bool> g_fonts;

/* The subscriptions are never released: the application lives until its
 * window closes and the callbacks live just as long. */
struct CallbackCell
{
    swimdui_cb cb = nullptr;
    int64_t user = 0;
};

bool alive(const std::weak_ptr<ui::WeakFlag> &flag)
{
    return !flag.expired();
}

bool window_alive()
{
    return (g_window != nullptr) && alive(g_window_lifetime);
}

/* The resource directory: SWIMDUI_RESOURCE_DIR, then "resources" next to the
 * executable, then the directory the library was built against.
 *
 * The executable's directory comes from dui (FilePathUtil: GetModuleFileName on
 * Windows, _NSGetExecutablePath on macOS, /proc/self/exe or sysctl on
 * Linux/FreeBSD), so this has no platform-specific code of its own.  Paths are
 * UTF-8 std::string on every platform, as the rest of the ABI and dui are. */
std::string resource_directory()
{
    const char *env = std::getenv("SWIMDUI_RESOURCE_DIR");
    if ((env != nullptr) && (env[0] != '\0'))
    {
        return std::string(env);
    }
    ui::FilePath module = ui::FilePathUtil::GetCurrentModuleDirectory();
    ui::FilePath next = module;
    next += ui::FilePath("resources");
    if (next.IsExistsDirectory())
    {
        return next.ToString();
    }
#if defined(SWIMDUI_DEFAULT_RESOURCE_DIR)
    {
        ui::FilePath built(SWIMDUI_DEFAULT_RESOURCE_DIR);
        if (built.IsExistsDirectory())
        {
            return built.ToString();
        }
    }
#endif
    return next.ToString();
}

const char *keep_string(const std::string &value)
{
    static std::string buffer;
    buffer = value;
    return buffer.c_str();
}

int32_t event_type(int32_t event)
{
    switch (event)
    {
    case SWIMDUI_EVENT_CLICK:
        return static_cast<int32_t>(ui::kEventClick);
    case SWIMDUI_EVENT_SELECT:
        return static_cast<int32_t>(ui::kEventSelect);
    case SWIMDUI_EVENT_TEXT_CHANGED:
        return static_cast<int32_t>(ui::kEventTextChanged);
    case SWIMDUI_EVENT_VALUE_CHANGED:
        return static_cast<int32_t>(ui::kEventValueChanged);
    default:
        return -1;
    }
}

void invoke(swimdui_cb cb, int64_t user)
{
    if (cb != nullptr)
    {
        cb(user);
    }
}

/* -- the application ----------------------------------------------------- */

class SwimApp : public ui::FrameworkThread
{
public:
    SwimApp() : ui::FrameworkThread("SwimUI", ui::kThreadUI) {}

    void Run()
    {
        RunMessageLoop();
    }

protected:
    void OnInit() override
    {
        const std::string resources = resource_directory();
        ui::LocalFilesResParam param{ui::FilePath(resources)};
        if (!ui::GlobalManager::Instance().Startup(param))
        {
            set_error("dui could not load its resources from \"" + resources +
                      "\" (set SWIMDUI_RESOURCE_DIR to dui's resources "
                      "directory)");
            std::exit(1);
        }
        g_timer_flag = std::make_shared<ui::WeakFlag>();

        /* The program builds the window and the control tree here. */
        invoke(g_ready_build, g_ready_user);

        if (!window_alive())
        {
            set_error("the program did not create a window; swimdui_run cannot "
                      "enter its message loop");
            ui::GlobalManager::Instance().Shutdown();
            std::exit(1);
        }

        g_window->PostQuitMsgWhenClosed(true);
        g_window->InvalidateAll();
        g_window->UpdateWindow();
        g_window->ShowWindow(ui::kSW_SHOW_NORMAL);

        invoke(g_on_ready, g_on_ready_user);

        /* Ask for one more frame shortly after the window is mapped.  The
         * Wayland backend can paint the first frame before the compositor's
         * configure arrives, and a UI with no timers of its own would then be
         * left showing that first, unswapped buffer (a black window).  The
         * timer also gives the message loop a wake-up to swap it. */
        swimdui_after(250, [](int64_t)
        {
            if (window_alive())
            {
                g_window->InvalidateAll();
                g_window->UpdateWindow();
            }
        }, 0);

        const int64_t quit_after = swimdui_auto_quit_ms();
        if (quit_after > 0)
        {
            swimdui_after(quit_after, [](int64_t) { swimdui_quit(); }, 0);
        }
        const char *image = swimdui_image_path();
        if ((image != nullptr) && (image[0] != '\0'))
        {
            swimdui_snapshot(900, image);
        }
    }

    void OnCleanup() override
    {
        g_window = nullptr;
        g_controls.clear();
        g_colors.clear();
        g_fonts.clear();
        g_timer_flag.reset();
        ui::GlobalManager::Instance().Shutdown();
    }
};

} // namespace

/* ======================================================================= */
/* versions and errors                                                     */
/* ======================================================================= */

void set_error(const std::string &message)
{
    g_error = message;
}

void clear_error()
{
    g_error.clear();
}

ui::WindowImplBase *window()
{
    return window_alive() ? g_window : nullptr;
}

int64_t register_control(ui::Control *c)
{
    if (c == nullptr)
    {
        return 0;
    }
    const int64_t handle = g_next_handle++;
    Entry entry;
    entry.control = c;
    entry.lifetime = c->GetWeakFlag();
    g_controls[handle] = entry;
    return handle;
}

ui::Control *control(int64_t handle)
{
    if (handle <= 0)
    {
        return nullptr;
    }
    auto it = g_controls.find(handle);
    if (it == g_controls.end())
    {
        set_error("unknown control handle " + std::to_string(handle));
        return nullptr;
    }
    if (!alive(it->second.lifetime))
    {
        set_error("control handle " + std::to_string(handle) +
                  " points at a control that has been destroyed");
        return nullptr;
    }
    return it->second.control;
}

void forget_subtree(ui::Control *c)
{
    if (c == nullptr)
    {
        return;
    }
    for (auto it = g_controls.begin(); it != g_controls.end();)
    {
        if (it->second.control == c)
        {
            it = g_controls.erase(it);
        }
        else
        {
            ++it;
        }
    }
    ui::Box *box = dynamic_cast<ui::Box *>(c);
    if (box == nullptr)
    {
        return;
    }
    const size_t count = box->GetItemCount();
    for (size_t i = 0; i < count; ++i)
    {
        forget_subtree(box->GetItemAt(i));
    }
}

ui::WindowImplBase *window_for(ui::Control *c)
{
    (void)c;
    return window();
}

std::string color_name(uint32_t argb)
{
    /* dui parses "#AARRGGBB" directly (Control::GetUiColorByName); the alpha
     * byte matters, so a translucent colour still works as an attribute. */
    char name[16];
    std::snprintf(name, sizeof(name), "#%08X", argb);
    return std::string(name);
}

void ensure_font(std::string &id, int32_t size, bool bold)
{
    if (size <= 0)
    {
        size = 14;
    }
    char name[48];
    std::snprintf(name, sizeof(name), "swimui_font_%d%s", size,
                  bold ? "_bold" : "");
    id = name;
    if (g_fonts.find(id) != g_fonts.end())
    {
        return;
    }
    ui::UiFont font;
    font.m_fontSize = size;
    font.m_bBold = bold;
    ui::GlobalManager::Instance().Font().AddFont(id, font, false);
    g_fonts[id] = true;
}

} // namespace swimdui

using namespace swimdui;

/* ======================================================================= */
/* the application                                                         */
/* ======================================================================= */

SWIMDUI_API int32_t swimdui_abi_version(void)
{
    return SWIMDUI_ABI_VERSION;
}

SWIMDUI_API const char *swimdui_version(void)
{
    static const char *version = "SwimUI Dui binding 1.0 (dui + Skia)";
    return version;
}

SWIMDUI_API const char *swimdui_last_error(void)
{
    return g_error.c_str();
}

SWIMDUI_API void swimdui_run(swimdui_cb ready, int64_t user)
{
    clear_error();
    if (g_ready_build != nullptr)
    {
        set_error("swimdui_run was called twice");
        return;
    }
    g_ready_build = ready;
    g_ready_user = user;
    SwimApp app;
    app.Run();
    g_ready_build = nullptr;
}

SWIMDUI_API void swimdui_quit(void)
{
    if (window_alive())
    {
        g_window->CloseWnd();
        return;
    }
    ui::WindowBase::PostQuitMsg(0);
}

SWIMDUI_API void swimdui_after(int64_t delay_ms, swimdui_cb cb, int64_t user)
{
    if (cb == nullptr)
    {
        return;
    }
    if (delay_ms < 1)
    {
        delay_ms = 1;
    }
    if (g_timer_flag == nullptr)
    {
        /* Before the application started there is no timer thread to post to;
         * running the callback now is the useful approximation. */
        invoke(cb, user);
        return;
    }
    CallbackCell *cell = new CallbackCell{cb, user};
    ui::GlobalManager::Instance().Timer().AddTimer(
        g_timer_flag,
        [cell]()
        {
            if (cell->cb != nullptr)
            {
                cell->cb(cell->user);
            }
        },
        static_cast<uint32_t>(delay_ms), 1);
}

SWIMDUI_API void swimdui_log(const char *message)
{
    if (message != nullptr)
    {
        std::fprintf(stderr, "%s\n", message);
        std::fflush(stderr);
    }
}

/* ======================================================================= */
/* tests and documentation                                                 */
/* ======================================================================= */

SWIMDUI_API const char *swimdui_image_path(void)
{
    const char *value = std::getenv("SWIMDUI_IMAGE");
    if (value == nullptr)
    {
        value = std::getenv("SWIMUI_IMAGE");
    }
    return value != nullptr ? value : "";
}

SWIMDUI_API int64_t swimdui_auto_quit_ms(void)
{
    const char *value = std::getenv("SWIMDUI_QUIT_MS");
    if (value == nullptr)
    {
        value = std::getenv("SWIMUI_QUIT_MS");
    }
    return (value != nullptr) ? std::atoll(value) : 0;
}

namespace
{

void write_snapshot(const char *path)
{
    if (!window_alive() || (path == nullptr) || (path[0] == '\0'))
    {
        return;
    }
    g_window->InvalidateAll();
    g_window->UpdateWindow();
    ui::IRender *render = g_window->GetRender();
    if (render == nullptr)
    {
        set_error("the window has no render target to snapshot");
        return;
    }
    ui::IBitmap *bitmap = render->MakeImageSnapshot();
    if (bitmap == nullptr)
    {
        set_error("dui could not snapshot the window");
        return;
    }
    const int32_t width = static_cast<int32_t>(bitmap->GetWidth());
    const int32_t height = static_cast<int32_t>(bitmap->GetHeight());
    void *pixels = bitmap->LockPixelBits();
    if ((pixels != nullptr) && (width > 0) && (height > 0))
    {
        bool bgra = false;
#if defined(DUI_BUILD_FOR_WIN) || defined(DUI_BUILD_FOR_WAYLAND)
        /* dui draws into a BGRA surface where the window system's order is
         * BGRA (Windows) or where dui asks Skia for kBGRA_8888 explicitly (its
         * Wayland context); the X11 and macOS contexts are RGBA.  The macro
         * comes from dui_config.h, so it always matches the dui in use. */
        bgra = true;
#endif
        /* SWIMDUI_PIXEL_ORDER overrides the guess in either direction; it is a
         * debugging aid for a backend whose order surprises us. */
        const char *order = std::getenv("SWIMDUI_PIXEL_ORDER");
        if (order != nullptr)
        {
            if (std::strcmp(order, "bgra") == 0)
            {
                bgra = true;
            }
            else if (std::strcmp(order, "rgba") == 0)
            {
                bgra = false;
            }
        }
        const bool ok = write_png(path, pixels, width, height, width * 4, bgra);
        if (!ok)
        {
            set_error(std::string("could not write the snapshot to ") + path);
        }
    }
    bitmap->UnLockPixelBits();
    delete bitmap;
}

struct SnapshotRequest
{
    std::string path;
};

} // namespace

SWIMDUI_API void swimdui_snapshot(int64_t delay_ms, const char *path)
{
    if ((path == nullptr) || (path[0] == '\0'))
    {
        return;
    }
    if (delay_ms < 1)
    {
        delay_ms = 1;
    }
    SnapshotRequest *request = new SnapshotRequest{std::string(path)};
    swimdui_after(delay_ms, [](int64_t user)
                  {
                      SnapshotRequest *request =
                          reinterpret_cast<SnapshotRequest *>(user);
                      write_snapshot(request->path.c_str());
                      delete request;
                  },
                  reinterpret_cast<int64_t>(request));
}

/* ======================================================================= */
/* the window                                                              */
/* ======================================================================= */

SWIMDUI_API int64_t swimdui_window(const char *title, int32_t width,
                                   int32_t height, uint32_t background,
                                   int32_t decorations, swimdui_cb on_closed,
                                   int64_t user)
{
    clear_error();
    if (g_ready_build == nullptr)
    {
        set_error("swimdui_window must be called from the callback of "
                  "swimdui_run");
        return 0;
    }
    if (window_alive())
    {
        set_error("the application already has a window");
        return kWindowHandle;
    }

    g_window_width = width > 0 ? width : 390;
    g_window_height = height > 0 ? height : 844;
    g_window_background = background;
    g_decorations = decorations;

    ui::WindowImplBase *w = new ui::WindowImplBase();
    /* The CPU backend keeps the window's pixels readable: that is what
     * swimdui_snapshot (docs, tests) needs, and it is what every platform has
     * without extra set-up. */
    w->SetRenderBackendType(ui::RenderBackendType::kRaster_BackendType);
    g_window = w;
    g_window_lifetime = w->GetWeakFlag();
    if (on_closed != nullptr)
    {
        CallbackCell *cell = new CallbackCell{on_closed, user};
        w->AttachWindowCloseMsg(
            [cell](const ui::EventArgs &)
            {
                if (cell->cb != nullptr)
                {
                    cell->cb(cell->user);
                }
                return true;
            });
    }
    /* Hand the requested size to CreateWnd as well as to SetWindowSize: the
     * Wayland backend sizes the window from the create parameters, and a
     * post-create resize is only a hint there (a code-built window would
     * otherwise come up at the backend's 800x600 default). */
    ui::WindowCreateParam create_param(title != nullptr ? title : "", true);
    create_param.m_nWidth = g_window_width;
    create_param.m_nHeight = g_window_height;
    if (!w->CreateWnd(nullptr, create_param))
    {
        set_error("dui could not create the window");
        g_window = nullptr;
        g_window_lifetime.reset();
        delete w;
        return 0;
    }
    w->SetWindowSize(g_window_width, g_window_height);
    if (g_decorations == SWIMDUI_DECORATIONS_NONE)
    {
        w->SetUseSystemCaption(false);
        w->SetShadowAttached(false);
    }
    w->CenterWindow();
    return kWindowHandle;
}

namespace
{

/* The client rect is in device pixels; a program lays out in points. */
int32_t client_extent(int32_t pixels, int32_t fallback)
{
    if (!window_alive())
    {
        return fallback;
    }
    const uint32_t scale = g_window->Dpi().GetDisplayScaleFactor();
    if (scale == 0)
    {
        return pixels;
    }
    return static_cast<int32_t>((static_cast<int64_t>(pixels) * 100 +
                                 scale / 2) /
                                scale);
}

} // namespace

SWIMDUI_API int32_t swimdui_client_width(void)
{
    if (!window_alive())
    {
        return 0;
    }
    ui::UiRect rc;
    g_window->GetClientRect(rc);
    return client_extent(rc.Width(), 0);
}

SWIMDUI_API int32_t swimdui_client_height(void)
{
    if (!window_alive())
    {
        return 0;
    }
    ui::UiRect rc;
    g_window->GetClientRect(rc);
    return client_extent(rc.Height(), 0);
}

SWIMDUI_API void swimdui_on_ready(swimdui_cb action, int64_t user)
{
    g_on_ready = action;
    g_on_ready_user = user;
}

SWIMDUI_API void swimdui_close(void)
{
    swimdui_quit();
}

/* ======================================================================= */
/* the control tree                                                        */
/* ======================================================================= */

namespace
{


/* Containers that report a tap.  dui's plain Box has no Activate, so a click on
 * it raises nothing; the SwiftUI layer's `.onTapGesture` on a stack needs a
 * control that turns a completed press into kEventClick. */
template <typename Base>
class TapBox : public Base
{
public:
    explicit TapBox(ui::Window *w) : Base(w)
    {
        this->SetMouseEnabled(true);
    }
    std::string GetType() const override { return "TapBox"; }
    void Activate(const ui::EventArgs * /*args*/) override
    {
        this->SendEvent(ui::kEventClick);
    }
};

typedef TapBox<ui::Box> SwimTapBox;
typedef TapBox<ui::VBox> SwimTapVBox;
typedef TapBox<ui::HBox> SwimTapHBox;

ui::Control *create_control(ui::WindowImplBase *w, const std::string &name)
{
    if (name == "Shape")
    {
        return new ShapeControl(w);
    }
    if (name == "Control")
    {
        return new ui::Control(w);
    }
    if (name == "Box")
    {
        return new ui::Box(w);
    }
    if (name == "TapBox")
    {
        return new SwimTapBox(w);
    }
    if (name == "TapVBox")
    {
        return new SwimTapVBox(w);
    }
    if (name == "TapHBox")
    {
        return new SwimTapHBox(w);
    }
    if (name == "VBox")
    {
        return new ui::VBox(w);
    }
    if (name == "HBox")
    {
        return new ui::HBox(w);
    }
    if (name == "HFlowBox")
    {
        return new ui::HFlowBox(w);
    }
    if (name == "VFlowBox")
    {
        return new ui::VFlowBox(w);
    }
    if (name == "ScrollBox")
    {
        return new ui::ScrollBox(w);
    }
    if (name == "VScrollBox")
    {
        return new ui::VScrollBox(w);
    }
    if (name == "HScrollBox")
    {
        return new ui::HScrollBox(w);
    }
    if (name == "ListBox")
    {
        return new ui::ListBox(w);
    }
    if (name == "VListBox")
    {
        return new ui::VListBox(w);
    }
    if (name == "HListBox")
    {
        return new ui::HListBox(w);
    }
    if (name == "ListBoxItem")
    {
        return new ui::ListBoxItem(w);
    }
    if (name == "GridBox")
    {
        return new ui::GridBox(w);
    }
    if (name == "Label")
    {
        return new ui::Label(w);
    }
    if (name == "Button")
    {
        return new ui::Button(w);
    }
    if (name == "CheckBox")
    {
        return new ui::CheckBox(w);
    }
    if (name == "Option")
    {
        return new ui::Option(w);
    }
    if (name == "Switch")
    {
        return new ui::Switch(w);
    }
    if (name == "Progress")
    {
        return new ui::Progress(w);
    }
    if (name == "CircleProgress")
    {
        return new ui::CircleProgress(w);
    }
    if (name == "Slider")
    {
        return new ui::Slider(w);
    }
    if (name == "RangeSlider")
    {
        return new ui::RangeSlider(w);
    }
    if (name == "RichEdit")
    {
        return new ui::RichEdit(w);
    }
    if (name == "RichText")
    {
        return new ui::RichText(w);
    }
    if (name == "Combo")
    {
        return new ui::Combo(w);
    }
    if (name == "SpinBox")
    {
        return new ui::SpinBox(w);
    }
    if (name == "TabBox")
    {
        return new ui::TabBox(w);
    }
    if (name == "TreeView")
    {
        return new ui::TreeView(w);
    }
    set_error("unknown dui control class \"" + name + "\"");
    return nullptr;
}

} // namespace

SWIMDUI_API int64_t swimdui_create(int64_t parent, const char *class_name)
{
    clear_error();
    if (!window_alive())
    {
        set_error("swimdui_create needs a window");
        return 0;
    }
    if ((class_name == nullptr) || (class_name[0] == '\0'))
    {
        set_error("swimdui_create needs a control class name");
        return 0;
    }
    ui::Control *c = create_control(g_window, class_name);
    if (c == nullptr)
    {
        return 0;
    }
    const int64_t handle = register_control(c);
    if (parent > 0)
    {
        swimdui_add_child(parent, handle);
    }
    return handle;
}

SWIMDUI_API void swimdui_add_child(int64_t parent, int64_t child)
{
    clear_error();
    ui::Control *c = control(child);
    if (c == nullptr)
    {
        return;
    }
    if (parent == kWindowHandle)
    {
        ui::Box *box = dynamic_cast<ui::Box *>(c);
        if (box == nullptr)
        {
            set_error("the root control of a window must be a Box");
            return;
        }
        if (!window_alive())
        {
            set_error("swimdui_add_child: the window is gone");
            return;
        }
        g_window->AttachBox(box);
        return;
    }
    ui::Control *p = control(parent);
    if (p == nullptr)
    {
        return;
    }
    ui::Box *box = dynamic_cast<ui::Box *>(p);
    if (box == nullptr)
    {
        set_error("the parent control holds no children");
        return;
    }
    if (c->GetParent() != nullptr)
    {
        c->GetParent()->ReleaseItem(c);
    }
    box->AddItem(c);
}

SWIMDUI_API void swimdui_insert_child(int64_t parent, int32_t index,
                                      int64_t child)
{
    clear_error();
    ui::Control *c = control(child);
    ui::Control *p = control(parent);
    if ((c == nullptr) || (p == nullptr))
    {
        return;
    }
    ui::Box *box = dynamic_cast<ui::Box *>(p);
    if (box == nullptr)
    {
        set_error("the parent control holds no children");
        return;
    }
    if (c->GetParent() != nullptr)
    {
        c->GetParent()->ReleaseItem(c);
    }
    if (index < 0)
    {
        index = 0;
    }
    if (static_cast<size_t>(index) > box->GetItemCount())
    {
        index = static_cast<int32_t>(box->GetItemCount());
    }
    box->AddItemAt(c, static_cast<size_t>(index));
}

SWIMDUI_API void swimdui_remove_child(int64_t parent, int64_t child)
{
    clear_error();
    ui::Control *c = control(child);
    if (c == nullptr)
    {
        return;
    }
    if (parent == kWindowHandle)
    {
        if (!window_alive())
        {
            return;
        }
        ui::Box *box = dynamic_cast<ui::Box *>(c);
        if (box == nullptr)
        {
            return;
        }
        forget_subtree(c);
        g_window->AttachBox(nullptr);
        return;
    }
    ui::Control *p = control(parent);
    if (p == nullptr)
    {
        return;
    }
    ui::Box *box = dynamic_cast<ui::Box *>(p);
    if (box == nullptr)
    {
        return;
    }
    forget_subtree(c);
    box->RemoveItem(c);
}

SWIMDUI_API void swimdui_clear_children(int64_t parent)
{
    clear_error();
    if (parent == kWindowHandle)
    {
        if (!window_alive())
        {
            return;
        }
        ui::Box *root = g_window->GetRoot();
        if (root != nullptr)
        {
            const size_t count = root->GetItemCount();
            for (size_t i = 0; i < count; ++i)
            {
                forget_subtree(root->GetItemAt(i));
            }
            root->RemoveAllItems();
        }
        return;
    }
    ui::Control *p = control(parent);
    if (p == nullptr)
    {
        return;
    }
    ui::Box *box = dynamic_cast<ui::Box *>(p);
    if (box == nullptr)
    {
        return;
    }
    const size_t count = box->GetItemCount();
    for (size_t i = 0; i < count; ++i)
    {
        forget_subtree(box->GetItemAt(i));
    }
    box->RemoveAllItems();
}

SWIMDUI_API void swimdui_destroy(int64_t handle)
{
    clear_error();
    ui::Control *c = control(handle);
    if (c == nullptr)
    {
        return;
    }
    if (handle == kWindowHandle)
    {
        return;
    }
    ui::Box *parent = c->GetParent();
    forget_subtree(c);
    if (parent != nullptr)
    {
        parent->RemoveItem(c);
        return;
    }
    delete c;
}

namespace
{

ui::Control *find_named(ui::Control *c, const std::string &name)
{
    if (c == nullptr)
    {
        return nullptr;
    }
    if (c->GetName() == name)
    {
        return c;
    }
    ui::Box *box = dynamic_cast<ui::Box *>(c);
    if (box == nullptr)
    {
        return nullptr;
    }
    const size_t count = box->GetItemCount();
    for (size_t i = 0; i < count; ++i)
    {
        ui::Control *found = find_named(box->GetItemAt(i), name);
        if (found != nullptr)
        {
            return found;
        }
    }
    return nullptr;
}

} // namespace

SWIMDUI_API int64_t swimdui_find(int64_t root, const char *name)
{
    clear_error();
    if ((name == nullptr) || (name[0] == '\0'))
    {
        return 0;
    }
    ui::Control *start = nullptr;
    if (root == kWindowHandle)
    {
        if (!window_alive())
        {
            return 0;
        }
        start = g_window->GetRoot();
    }
    else
    {
        start = control(root);
    }
    ui::Control *found = find_named(start, name);
    if (found == nullptr)
    {
        return 0;
    }
    for (const auto &pair : g_controls)
    {
        if (pair.second.control == found)
        {
            return pair.first;
        }
    }
    return register_control(found);
}

/* ======================================================================= */
/* attributes                                                              */
/* ======================================================================= */

SWIMDUI_API void swimdui_set_str(int64_t handle, const char *name,
                                 const char *value)
{
    clear_error();
    ui::Control *c = control(handle);
    if ((c == nullptr) || (name == nullptr))
    {
        return;
    }
    c->SetAttribute(name, value != nullptr ? value : "");
}

SWIMDUI_API void swimdui_set_int(int64_t handle, const char *name,
                                 int64_t value)
{
    char buffer[32];
    std::snprintf(buffer, sizeof(buffer), "%lld", static_cast<long long>(value));
    swimdui_set_str(handle, name, buffer);
}

SWIMDUI_API void swimdui_set_double(int64_t handle, const char *name,
                                    double value)
{
    char buffer[64];
    std::snprintf(buffer, sizeof(buffer), "%.4f", value);
    swimdui_set_str(handle, name, buffer);
}

SWIMDUI_API void swimdui_set_bool(int64_t handle, const char *name,
                                  int32_t value)
{
    swimdui_set_str(handle, name, value != 0 ? "true" : "false");
}

SWIMDUI_API void swimdui_set_color(int64_t handle, const char *name,
                                   uint32_t argb)
{
    clear_error();
    ui::Control *c = control(handle);
    if ((c == nullptr) || (name == nullptr))
    {
        return;
    }
    if (argb == 0)
    {
        c->SetAttribute(name, "");
        return;
    }
    if ((argb & 0xFF000000u) == 0)
    {
        argb |= 0xFF000000u;
    }
    c->SetAttribute(name, color_name(argb));
}

SWIMDUI_API void swimdui_set_font(int64_t handle, int32_t size, int32_t bold)
{
    clear_error();
    ui::Control *c = control(handle);
    if (c == nullptr)
    {
        return;
    }
    ui::Label *label = dynamic_cast<ui::Label *>(c);
    if (label == nullptr)
    {
        set_error("swimdui_set_font: the control does not render text");
        return;
    }
    std::string id;
    ensure_font(id, size, bold != 0);
    label->SetFontId(id);
}

SWIMDUI_API void swimdui_set_shape(int64_t handle, int32_t shape,
                                   uint32_t fill, uint32_t stroke,
                                   int32_t stroke_width,
                                   int32_t corner_radius)
{
    clear_error();
    ui::Control *c = control(handle);
    if (c == nullptr)
    {
        return;
    }
    ShapeControl *figure = dynamic_cast<ShapeControl *>(c);
    if (figure == nullptr)
    {
        set_error("swimdui_set_shape: the control is not a Shape");
        return;
    }
    figure->Configure(shape, fill, stroke, stroke_width, corner_radius);
}

/* ======================================================================= */
/* reading values back                                                     */
/* ======================================================================= */

SWIMDUI_API const char *swimdui_get_text(int64_t handle)
{
    clear_error();
    ui::Control *c = control(handle);
    if (c == nullptr)
    {
        return "";
    }
    if (ui::LabelOwner *label = dynamic_cast<ui::LabelOwner *>(c))
    {
        return keep_string(label->GetText());
    }
    if (ui::RichEdit *edit = dynamic_cast<ui::RichEdit *>(c))
    {
        return keep_string(edit->GetText());
    }
    return "";
}

SWIMDUI_API double swimdui_get_value(int64_t handle)
{
    clear_error();
    ui::Control *c = control(handle);
    if (c == nullptr)
    {
        return 0.0;
    }
    if (ui::Progress *progress = dynamic_cast<ui::Progress *>(c))
    {
        return progress->GetValue();
    }
    return 0.0;
}

SWIMDUI_API int32_t swimdui_get_checked(int64_t handle)
{
    clear_error();
    ui::Control *c = control(handle);
    if (c == nullptr)
    {
        return 0;
    }
    if (ui::CheckBox *check = dynamic_cast<ui::CheckBox *>(c))
    {
        return check->IsSelected() ? 1 : 0;
    }
    return 0;
}

SWIMDUI_API int32_t swimdui_get_visible(int64_t handle)
{
    clear_error();
    ui::Control *c = control(handle);
    if (c == nullptr)
    {
        return 0;
    }
    return c->IsVisible() ? 1 : 0;
}

SWIMDUI_API const char *swimdui_get_type(int64_t handle)
{
    clear_error();
    if (handle == kWindowHandle)
    {
        return "Window";
    }
    ui::Control *c = control(handle);
    if (c == nullptr)
    {
        return "";
    }
    return keep_string(c->GetType());
}

SWIMDUI_API int32_t swimdui_get_x(int64_t handle)
{
    ui::Control *c = control(handle);
    return (c != nullptr) ? c->GetPos().left : 0;
}

SWIMDUI_API int32_t swimdui_get_y(int64_t handle)
{
    ui::Control *c = control(handle);
    return (c != nullptr) ? c->GetPos().top : 0;
}

SWIMDUI_API int32_t swimdui_get_width(int64_t handle)
{
    ui::Control *c = control(handle);
    return (c != nullptr) ? c->GetPos().Width() : 0;
}

SWIMDUI_API int32_t swimdui_get_height(int64_t handle)
{
    ui::Control *c = control(handle);
    return (c != nullptr) ? c->GetPos().Height() : 0;
}

/* ======================================================================= */
/* events                                                                  */
/* ======================================================================= */

SWIMDUI_API void swimdui_on(int64_t handle, int32_t event, swimdui_cb cb,
                            int64_t user)
{
    clear_error();
    if (cb == nullptr)
    {
        return;
    }
    const int32_t type = event_type(event);
    if (type < 0)
    {
        set_error("unknown event " + std::to_string(event));
        return;
    }
    if (handle == kWindowHandle)
    {
        if (!window_alive())
        {
            set_error("swimdui_on: the window is gone");
            return;
        }
        CallbackCell *cell = new CallbackCell{cb, user};
        if (event == SWIMDUI_EVENT_CLICK)
        {
            g_window->AttachWindowCloseMsg(
                [cell](const ui::EventArgs &)
                {
                    cell->cb(cell->user);
                    return true;
                });
        }
        else
        {
            set_error("a window only reports the close event");
        }
        return;
    }
    ui::Control *c = control(handle);
    if (c == nullptr)
    {
        return;
    }
    CallbackCell *cell = new CallbackCell{cb, user};
    const auto callback = [cell](const ui::EventArgs &)
    {
        cell->cb(cell->user);
        return true;
    };
    c->AttachEvent(static_cast<ui::EventType>(type), callback, 0);
    if (event == SWIMDUI_EVENT_SELECT)
    {
        /* A check box reports "selected" and "unselected" separately; the
         * binding calls both of them SELECT (the checked state changed). */
        c->AttachEvent(ui::kEventUnSelect, callback, 0);
    }
}

SWIMDUI_API void swimdui_raise(int64_t handle, int32_t event)
{
    clear_error();
    ui::Control *c = control(handle);
    if (c == nullptr)
    {
        return;
    }
    if (event == SWIMDUI_EVENT_SELECT)
    {
        if (ui::CheckBox *check = dynamic_cast<ui::CheckBox *>(c))
        {
            check->Activate(nullptr);
            return;
        }
    }
    const int32_t type = event_type(event);
    if (type < 0)
    {
        set_error("unknown event " + std::to_string(event));
        return;
    }
    c->SendEvent(static_cast<ui::EventType>(type));
}
