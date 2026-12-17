#ifndef RUNNER_SHECHAT_LINUX_PLUGIN_H_
#define RUNNER_SHECHAT_LINUX_PLUGIN_H_

#include <flutter_linux/flutter_linux.h>
#include <gtk/gtk.h>

void shechat_register_linux_channels(FlView* view, GtkWindow* window,
                                     GApplication* app);
void shechat_dispose_linux_channels();

#endif  // RUNNER_SHECHAT_LINUX_PLUGIN_H_
