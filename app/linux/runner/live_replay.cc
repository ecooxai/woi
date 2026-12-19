// The flutter_webrtc headers rely on these being included first.
#include <cstdint>
#include <map>

#include "live_replay.h"

#include "flutter_webrtc.h"
#include "flutter_webrtc/flutter_web_r_t_c_plugin.h"
#include "replay_line.h"

namespace {

// Hook behind WebRTC's capture processing (echo cancellation, gain). By then
// the frequency bands are merged: `buffer` is one full-band 10 ms channel of
// num_frames samples whatever num_bands says.
class ReplayProcessing : public libwebrtc::RTCAudioProcessing::CustomProcessing {
 public:
  void Initialize(int sample_rate_hz, int num_channels) override {}
  void Process(int num_bands, int num_frames, int buffer_size,
               float* buffer) override {
    if (num_frames > 0) line.Process(buffer, static_cast<size_t>(num_frames));
  }
  void Reset(int new_rate) override {}
  void Release() override {}

  woi::ReplayLine line;
};

// Never freed: WebRTC keeps the raw pointer and its audio thread may still use
// it while the process exits.
ReplayProcessing* processing() {
  static auto* instance = new ReplayProcessing();
  return instance;
}

bool install() {
  static bool installed = false;
  if (installed) return true;
  auto* webrtc = flutter_webrtc_plugin_get_shared_instance();
  if (webrtc == nullptr) return false;
  auto apm = webrtc->audio_processing();
  if (apm.get() == nullptr) return false;
  apm->SetCapturePostProcessing(processing());
  installed = true;
  return true;
}

void live_audio_method(FlMethodChannel*, FlMethodCall* call, gpointer) {
  const gchar* name = fl_method_call_get_name(call);
  FlValue* args = fl_method_call_get_args(call);
  woi::ReplayLine& line = processing()->line;
  g_autoptr(FlValue) result = nullptr;
  if (g_strcmp0(name, "liveReplayBegin") == 0) {
    const bool ok = install();
    if (ok) line.Begin();
    result = fl_value_new_bool(ok);
  } else if (g_strcmp0(name, "liveReplayPush") == 0) {
    const bool bytes = args != nullptr &&
                       fl_value_get_type(args) == FL_VALUE_TYPE_UINT8_LIST;
    result = fl_value_new_int(
        line.Push(bytes ? fl_value_get_uint8_list(args) : nullptr,
                  bytes ? fl_value_get_length(args) : 0));
  } else if (g_strcmp0(name, "liveReplayHandover") == 0) {
    FlValue* keep = args != nullptr &&
                            fl_value_get_type(args) == FL_VALUE_TYPE_MAP
                        ? fl_value_lookup_string(args, "keepMs")
                        : nullptr;
    line.Handover(keep != nullptr &&
                          fl_value_get_type(keep) == FL_VALUE_TYPE_INT
                      ? fl_value_get_int(keep)
                      : -1);
  } else if (g_strcmp0(name, "liveReplayPlay") == 0) {
    line.Play();
  } else if (g_strcmp0(name, "liveReplayEnd") == 0) {
    line.End();
  } else {
    g_autoptr(FlMethodResponse) missing =
        FL_METHOD_RESPONSE(fl_method_not_implemented_response_new());
    fl_method_call_respond(call, missing, nullptr);
    return;
  }
  g_autoptr(FlMethodResponse) response =
      FL_METHOD_RESPONSE(fl_method_success_response_new(result));
  fl_method_call_respond(call, response, nullptr);
}

}  // namespace

void woi_register_live_replay(FlPluginRegistrar* registrar, GtkWidget* view) {
  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  FlMethodChannel* channel = fl_method_channel_new(
      fl_plugin_registrar_get_messenger(registrar), "woi/live_audio",
      FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(channel, live_audio_method, nullptr,
                                            nullptr);
  g_object_set_data_full(G_OBJECT(view), "woi/live_audio", channel,
                         g_object_unref);
}
