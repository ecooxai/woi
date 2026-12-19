#ifndef WOI_LIVE_REPLAY_H_
#define WOI_LIVE_REPLAY_H_
#include <flutter_linux/flutter_linux.h>
// Registers "woi/live_audio": replays recorded speech into the outgoing WebRTC
// microphone audio (see replay_line.h). Main window only.
void woi_register_live_replay(FlPluginRegistrar* registrar, GtkWidget* view);
#endif
