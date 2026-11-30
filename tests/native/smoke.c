/* smoke.c -- the native-level test of the Dui binding: no Swim involved.
 *
 * Builds a window with a label and a button through the flat ABI, raises the
 * button's click, reads the label's text back, snapshots the window and quits.
 * This is what proves the dui side of SwimUI before the language is involved.
 */
#include "swimdui.h"

#include <stdio.h>
#include <stdlib.h>

static int64_t g_window = 0;
static int64_t g_label = 0;
static int64_t g_button = 0;
static int g_clicks = 0;

static void on_click(int64_t user)
{
    (void)user;
    g_clicks += 1;
    swimdui_set_str(g_label, "text", "clicked");
}

static void on_quit(int64_t user)
{
    (void)user;
    swimdui_quit();
}

static void verify(int64_t user)
{
    (void)user;
    printf("client=%dx%d\n", swimdui_client_width(), swimdui_client_height());
    printf("label=%s\n", swimdui_get_text(g_label));
    printf("type=%s\n", swimdui_get_type(g_label));
    printf("button=%s\n", swimdui_get_text(g_button));
    swimdui_raise(g_button, SWIMDUI_EVENT_CLICK);
    printf("after-click=%s clicks=%d\n", swimdui_get_text(g_label), g_clicks);
    swimdui_snapshot(120, "/tmp/swimdui-smoke.png");
    swimdui_after(500, on_quit, 0);
}

static void build(int64_t user)
{
    (void)user;
    g_window = swimdui_window("SwimUI native smoke", 420, 300, 0xFF101318u,
                              SWIMDUI_DECORATIONS_FULL, NULL, 0);
    if (g_window == 0)
    {
        printf("window failed: %s\n", swimdui_last_error());
        swimdui_quit();
        return;
    }
    int64_t root = swimdui_create(g_window, "VBox");
    swimdui_set_color(root, "bkcolor", 0xFF101318);
    swimdui_set_str(root, "padding", "24");
    swimdui_set_int(root, "child_margin_y", 16);
    swimdui_set_str(root, "width", "stretch");
    swimdui_set_str(root, "height", "stretch");

    g_label = swimdui_create(root, "Label");
    swimdui_set_str(g_label, "text", "Hello, dui!");
    swimdui_set_color(g_label, "normal_text_color", 0xFFF2F3F7);
    swimdui_set_font(g_label, 26, 1);

    g_button = swimdui_create(root, "Button");
    swimdui_set_str(g_button, "text", "Click Me");
    swimdui_set_str(g_button, "width", "140");
    swimdui_set_str(g_button, "height", "36");
    swimdui_set_color(g_button, "normal_color", 0xFF2F6BFF);
    swimdui_set_color(g_button, "hot_color", 0xFF5B8CFF);
    swimdui_set_color(g_button, "normal_text_color", 0xFFFFFFFF);
    swimdui_set_int(g_button, "border_round", 10);
    swimdui_on(g_button, SWIMDUI_EVENT_CLICK, on_click, 0);

    swimdui_after(250, verify, 0);
}

int main(void)
{
    printf("abi=%d version=%s\n", swimdui_abi_version(), swimdui_version());
    swimdui_run(build, 0);
    printf("done clicks=%d error=%s\n", g_clicks, swimdui_last_error());
    return g_clicks == 1 ? 0 : 1;
}
