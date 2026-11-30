/* internal.h -- shared declarations of the native Dui module of SwimUI.
 *
 * Not part of the ABI: swimdui.h is the contract, this header is only what the
 * .cpp files of the library share.
 */
#ifndef SWIMDUI_INTERNAL_H
#define SWIMDUI_INTERNAL_H

#include "swimdui.h"

#include "dui/dui.h"
#include "dui/Core/GlobalManager.h"
#include "dui/Core/WindowCreateParam.h"
#include "dui/Utils/WinImplBase.h"

#include <cstdint>
#include <memory>
#include <string>

namespace swimdui
{

/** The last error of this thread; `set_error` replaces it. */
void set_error(const std::string &message);
void clear_error();

/** The window, or nullptr when it is gone. */
ui::WindowImplBase *window();

/** The control of `handle`, or nullptr when the handle is unknown or its
 * control has been destroyed.  Reports the failure through set_error. */
ui::Control *control(int64_t handle);

/** Records `c` under a new handle and returns it. */
int64_t register_control(ui::Control *c);

/** Marks every control below (and including) `c` as gone.  Call it before
 * handing the subtree to dui, which destroys it. */
void forget_subtree(ui::Control *c);

/** The window pointer a control was created for, or the main window. */
ui::WindowImplBase *window_for(ui::Control *c);

/** Registers `argb` (0xAARRGGBB) in dui's colour manager and returns the name
 * to use as an attribute value. */
std::string color_name(uint32_t argb);

/** true when the font `id` exists, otherwise registers a font of `size` and
 * returns the id in `id`. */
void ensure_font(std::string &id, int32_t size, bool bold);

/** Writes `bitmap` to `path` as PNG; returns false when it cannot. */
bool write_png(const std::string &path, const void *pixels, int32_t width,
               int32_t height, int32_t row_bytes, bool bgra);

/** A control of our own that draws a rectangle, a rounded rectangle, a circle
 * or a line -- the shapes of the SwiftUI layer.  dui has no shape control. */
class ShapeControl : public ui::Control
{
public:
    explicit ShapeControl(ui::Window *w);

    std::string GetType() const override;
    void SetAttribute(const std::string &name, const std::string &value) override;
    void Paint(ui::IRender *render, const ui::UiRect &rcPaint) override;

    void Configure(int32_t shape, uint32_t fill, uint32_t stroke,
                   int32_t stroke_width, int32_t corner_radius);

private:
    int32_t m_shape = SWIMDUI_SHAPE_RECT;
    uint32_t m_fill = 0;
    uint32_t m_stroke = 0;
    int32_t m_stroke_width = 0;
    int32_t m_corner_radius = 0;
};

} // namespace swimdui

#endif /* SWIMDUI_INTERNAL_H */
