#ifndef RUNNER_XTEST_KEYS_H_
#define RUNNER_XTEST_KEYS_H_

// Keys that are down on the X server's synthetic (XTEST) keyboard: the keys
// Woi, xdotool or another automation client pressed. A user's physical
// keyboard is a different device, so their typing is never reported.

#include <X11/XKBlib.h>
#include <X11/Xlib.h>
#include <X11/extensions/XInput.h>
#include <X11/extensions/XInput2.h>

#include <cstring>
#include <string>
#include <vector>

namespace xtest_keys {

// Opens the "Virtual core XTEST keyboard" for state queries; null if absent.
inline XDevice* open_keyboard(Display* display) {
  int count = 0;
  XIDeviceInfo* devices = XIQueryDevice(display, XIAllDevices, &count);
  int id = -1;
  for (int i = 0; devices != nullptr && i < count; i++) {
    if (devices[i].use == XISlaveKeyboard && devices[i].name != nullptr &&
        strstr(devices[i].name, "XTEST") != nullptr) {
      id = devices[i].deviceid;
      break;
    }
  }
  if (devices != nullptr) XIFreeDeviceInfo(devices);
  return id < 0 ? nullptr : XOpenDevice(display, static_cast<XID>(id));
}

inline std::vector<int> down(Display* display, XDevice* device) {
  std::vector<int> codes;
  if (display == nullptr || device == nullptr) return codes;
  XDeviceState* state = XQueryDeviceState(display, device);
  if (state == nullptr) return codes;
  auto* item = state->data;
  for (int i = 0; i < state->num_classes; i++) {
    if (item->c_class == KeyClass) {
      auto* keys = reinterpret_cast<XKeyState*>(item);
      for (int code = 0; code < keys->num_keys && code < 256; code++) {
        if (keys->keys[code / 8] & (1 << (code % 8))) codes.push_back(code);
      }
    }
    item = reinterpret_cast<XInputClass*>(reinterpret_cast<char*>(item) + item->length);
  }
  XFreeDeviceState(state);
  return codes;
}

// Short names that match the keyboard tool's own vocabulary.
inline std::string name(Display* display, int code) {
  const KeySym sym = XkbKeycodeToKeysym(display, static_cast<KeyCode>(code), 0, 0);
  const char* raw = sym == NoSymbol ? nullptr : XKeysymToString(sym);
  if (raw == nullptr) return "key " + std::to_string(code);
  std::string s = raw;
  if (s == "Control_L" || s == "Control_R") return "ctrl";
  if (s == "Shift_L" || s == "Shift_R") return "shift";
  if (s == "Alt_L" || s == "Alt_R" || s == "Meta_L" || s == "Meta_R") return "alt";
  if (s == "Super_L" || s == "Super_R" || s == "Hyper_L" || s == "Hyper_R") return "super";
  if (s == "ISO_Level3_Shift") return "altgr";
  if (s == "Return") return "enter";
  if (s == "Escape") return "esc";
  for (auto& c : s) c = static_cast<char>(tolower(static_cast<unsigned char>(c)));
  return s;
}

}  // namespace xtest_keys

#endif  // RUNNER_XTEST_KEYS_H_
