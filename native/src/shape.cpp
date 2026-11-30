/* shape.cpp -- the `Shape` control of the binding.
 *
 * dui has no shape control: its rectangles are borders and its circles are
 * images.  The SwiftUI layer needs `Rectangle`, `RoundedRectangle`, `Circle`
 * and `Divider` as first-class views, so this control paints them with dui's
 * own render interface (the same one the rest of dui draws with, so scaling,
 * clipping and the render backend all come for free).
 */
#include "internal.h"

#include "dui/Core/UiRectF.h"

#include <algorithm>
#include <cstdlib>

namespace swimdui
{

ShapeControl::ShapeControl(ui::Window *w) : ui::Control(w)
{
    // A shape takes its size from the layout (frame/expand), not from text.
    SetMouseEnabled(false);
}

std::string ShapeControl::GetType() const
{
    return "Shape";
}

void ShapeControl::Configure(int32_t shape, uint32_t fill, uint32_t stroke,
                             int32_t stroke_width, int32_t corner_radius)
{
    m_shape = shape;
    m_fill = fill;
    m_stroke = stroke;
    m_stroke_width = stroke_width;
    m_corner_radius = corner_radius;
    Invalidate();
}

void ShapeControl::SetAttribute(const std::string &name,
                                const std::string &value)
{
    if (name == "shape")
    {
        if (value == "rect")
        {
            m_shape = SWIMDUI_SHAPE_RECT;
        }
        else if (value == "rounded_rect")
        {
            m_shape = SWIMDUI_SHAPE_ROUNDED_RECT;
        }
        else if (value == "circle")
        {
            m_shape = SWIMDUI_SHAPE_CIRCLE;
        }
        else if (value == "line")
        {
            m_shape = SWIMDUI_SHAPE_LINE;
        }
        return;
    }
    if (name == "fill")
    {
        m_fill = value.empty() ? 0u : static_cast<uint32_t>(std::strtoul(value.c_str(), nullptr, 16));
        return;
    }
    if ((name == "border_round") || (name == "borderround"))
    {
        m_corner_radius = std::atoi(value.c_str());
        return;
    }
    if ((name == "border_size") || (name == "bordersize"))
    {
        m_stroke_width = std::atoi(value.c_str());
        return;
    }
    ui::Control::SetAttribute(name, value);
}

void ShapeControl::Paint(ui::IRender *render, const ui::UiRect &rcPaint)
{
    if ((render == nullptr) || GetRect().IsEmpty())
    {
        return;
    }
    const ui::UiRect rc = GetRect();
    ui::UiRect dirty;
    if (!ui::UiRect::Intersect(dirty, rcPaint, rc))
    {
        return;
    }

    int32_t clipState = 0;
    render->SaveClip(clipState);
    render->SetClip(rcPaint, true);

    const ui::UiRectF rect = ui::UiRectF::MakeFromRect(rc);
    const float radius = static_cast<float>(m_corner_radius);

    if (m_fill != 0u)
    {
        const ui::UiColor color(static_cast<ui::UiColor::ARGB>(m_fill));
        switch (m_shape)
        {
        case SWIMDUI_SHAPE_CIRCLE:
        {
            const float half =
                (std::min)(rect.Width(), rect.Height()) / 2.0f;
            render->FillCircle(ui::UiPointF(rect.CenterX(), rect.CenterY()),
                               half, color);
            break;
        }
        case SWIMDUI_SHAPE_ROUNDED_RECT:
            render->FillRoundRect(rect, radius, radius, color);
            break;
        case SWIMDUI_SHAPE_LINE:
        {
            ui::UiRectF line = rect;
            if (m_stroke_width > 0)
            {
                line.bottom = (std::min)(
                    line.bottom, line.top + static_cast<float>(m_stroke_width));
            }
            render->FillRect(line, color);
            break;
        }
        default:
            render->FillRect(rect, color);
            break;
        }
    }

    if ((m_stroke != 0u) && (m_stroke_width > 0))
    {
        const ui::UiColor color(static_cast<ui::UiColor::ARGB>(m_stroke));
        const float width = static_cast<float>(m_stroke_width);
        if (m_shape == SWIMDUI_SHAPE_CIRCLE)
        {
            const float half =
                ((std::min)(rect.Width(), rect.Height()) - width) / 2.0f;
            render->DrawCircle(ui::UiPointF(rect.CenterX(), rect.CenterY()),
                               half, color, width);
        }
        else
        {
            render->DrawRoundRect(rect, radius, radius, color, width);
        }
    }

    render->RestoreClip(clipState);
}

} // namespace swimdui
