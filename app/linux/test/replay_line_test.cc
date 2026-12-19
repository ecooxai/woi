// Standalone test of linux/runner/replay_line.h. From app/:
//   g++ -std=c++14 -O1 -g -Wall -Wextra -Werror -pthread -fsanitize=address,undefined linux/test/replay_line_test.cc -o /tmp/replay_line_test && /tmp/replay_line_test
// For data races, build once more with -fsanitize=thread instead.
#include "../runner/replay_line.h"

#include <atomic>
#include <cstdio>
#include <cstdlib>
#include <thread>

using Samples = std::vector<float>;

#define CHECK(x)                                              \
  do {                                                        \
    if (!(x)) {                                               \
      std::printf("FAILED %s:%d: %s\n", __FILE__, __LINE__, #x); \
      std::exit(1);                                           \
    }                                                         \
  } while (0)

static int Push(woi::ReplayLine* line, const Samples& s) {
  std::vector<uint8_t> bytes;
  for (float v : s) {
    const auto u = static_cast<uint16_t>(static_cast<int16_t>(v));
    bytes.push_back(static_cast<uint8_t>(u & 0xff));
    bytes.push_back(static_cast<uint8_t>(u >> 8));
  }
  return line->Push(bytes.data(), bytes.size());
}

// Loud ramp: every sample is unique and at least 1000.
static Samples Ramp(int from, int n) {
  Samples s;
  for (int i = 0; i < n; ++i) s.push_back(static_cast<float>(from + i));
  return s;
}

static Samples Tone(int rate, double seconds, double amp, double hz = 200) {
  Samples s;
  for (int i = 0; i < static_cast<int>(rate * seconds); ++i) {
    s.push_back(static_cast<float>(
        std::lround(amp * std::sin(2 * M_PI * hz * i / rate))));
  }
  return s;
}

static void Add(Samples* to, const Samples& s) {
  to->insert(to->end(), s.begin(), s.end());
}

// Feeds `live` in 10 ms frames; returns what is sent.
static Samples Run(woi::ReplayLine* line, Samples live, int rate) {
  const size_t n = static_cast<size_t>(rate / 100);
  for (size_t i = 0; i + n <= live.size(); i += n) line->Process(&live[i], n);
  return live;
}

static bool Silent(const Samples& s) {
  for (float v : s) {
    if (v != 0) return false;
  }
  return true;
}

static float MaxStep(const Samples& s) {
  float m = 0;
  for (size_t i = 1; i < s.size(); ++i) m = std::max(m, std::fabs(s[i] - s[i - 1]));
  return m;
}

static double Rms(const Samples& s, size_t from, size_t n) {
  double sum = 0;
  for (size_t i = from; i < from + n; ++i) sum += s[i] * s[i];
  return std::sqrt(sum / static_cast<double>(n));
}

static void TestOrder() {
  woi::ReplayLine line(false);
  CHECK(Push(&line, Ramp(1000, 10)) == -1);
  Samples live = Ramp(9000, 480);
  CHECK(Run(&line, live, 24000) == live);  // passthrough before Begin

  line.Begin();
  CHECK(Push(&line, Ramp(1000, 1001)) == 0);  // not a whole number of frames
  CHECK(Push(&line, Ramp(2001, 1399)) == 0);
  CHECK(Silent(Run(&line, Ramp(3400, 2400), 24000)));  // hold
  CHECK(Push(&line, {}) == 100);
  line.Handover(-1);
  CHECK(Push(&line, {}) == 0);
  CHECK(Silent(Run(&line, Ramp(5800, 240), 24000)));  // still hold
  line.Play();
  const Samples out = Run(&line, Ramp(6040, 7200), 24000);
  CHECK(out == Ramp(1000, 7200));  // no gap, no duplicate, in order
  CHECK(line.active());
  line.End();
  CHECK(!line.active());
  live = Ramp(4000, 480);
  CHECK(Run(&line, live, 24000) == live);
  CHECK(Push(&line, {}) == -1);
}

static void TestKeepMs() {
  for (int keep : {0, 30, 1000}) {
    woi::ReplayLine line(false);
    line.Begin();
    Push(&line, Ramp(1000, 2400));
    Run(&line, Ramp(10000, 2400), 24000);
    line.Handover(keep);
    line.Play();
    const Samples out = Run(&line, Ramp(12400, 4800), 24000);
    const int kept = std::min(keep, 100) * 24;
    Samples want = Ramp(1000, 2400);
    Add(&want, Ramp(12400 - kept, 2400));
    CHECK(out == want);
  }
}

static void TestPlayBeforeHandover() {
  woi::ReplayLine line(false);
  line.Begin();
  line.Play();
  CHECK(Silent(Run(&line, Ramp(5000, 240), 24000)));  // empty queue
  Push(&line, Ramp(1000, 300));
  CHECK(Run(&line, Ramp(5240, 240), 24000) == Ramp(1000, 240));
  CHECK(Silent(Run(&line, Ramp(5480, 240), 24000)));  // 2.5 ms wait for more
  Push(&line, Ramp(1300, 180));
  CHECK(Run(&line, Ramp(5720, 240), 24000) == Ramp(1240, 240));
  line.Handover(-1);
  CHECK(Run(&line, Ramp(5960, 960), 24000) == Ramp(5000, 960));
}

static void TestResample(int rate) {
  // A tone pushed in odd chunks comes out at `rate`, as long and continuous.
  const double hz = 200, amp = 8000;
  const Samples tone = Tone(24000, 3, amp, hz);
  woi::ReplayLine line(false);
  line.Begin();
  for (size_t i = 0; i < tone.size(); i += 777) {
    Push(&line, Samples(tone.begin() + static_cast<std::ptrdiff_t>(i),
                        tone.begin() + static_cast<std::ptrdiff_t>(
                                           std::min(i + 777, tone.size()))));
  }
  line.Handover(-1);
  line.Play();
  const Samples live = Tone(rate, 4, amp, hz);
  const Samples out = Run(&line, live, rate);
  // Both tones start at phase 0 and 3 s is a whole number of periods, so the
  // live part must continue exactly where the pushed part ends.
  const double limit = amp * 2 * M_PI * hz / rate;
  CHECK(MaxStep(out) < limit * 1.05 + 2);
  for (size_t i = 0; i < out.size(); ++i) {
    const double want =
        amp * std::sin(2 * M_PI * hz * static_cast<double>(i) / rate);
    CHECK(std::fabs(out[i] - want) < 12);
  }
}

static void TestRateChange() {
  const double hz = 200, amp = 8000;
  woi::ReplayLine line(false);
  line.Begin();
  Push(&line, Tone(24000, 1, amp, hz));
  Run(&line, Tone(16000, 0.5, amp, hz), 16000);  // tail at 16 kHz
  line.Handover(-1);
  line.Play();
  Samples out = Run(&line, Tone(48000, 1, amp, hz), 48000);
  Samples rest = Run(&line, Tone(48000, 1.5, amp, hz), 48000);
  Add(&out, rest);
  CHECK(MaxStep(out) < amp * 2 * M_PI * hz / 48000 * 1.1 + 2);
  const Samples low = Run(&line, Tone(16000, 1, amp, hz), 16000);
  CHECK(MaxStep(low) < amp * 2 * M_PI * hz / 16000 * 1.1 + 2);
  for (size_t i = 0; i < low.size(); i += 160) CHECK(Rms(low, i, 160) > 1000);
}

// Recorded: 1 s speech, 1.5 s quiet, 1 s speech, 3 s quiet, 1 s speech; then
// live quiet. Every loud frame is sent, the pauses shrink.
static void TestCatchUpAndAutoEnd() {
  const int rate = 48000;
  const size_t n = 480;
  woi::ReplayLine line(false);
  Samples rec = Tone(24000, 1, 5000);
  Add(&rec, Tone(24000, 1.5, 20));
  Add(&rec, Tone(24000, 1, 5000));
  Add(&rec, Tone(24000, 3, 20));
  Add(&rec, Tone(24000, 1, 5000));
  line.Begin();
  Push(&line, rec);
  line.Handover(-1);
  line.Play();
  Samples out;
  int frames = 0;
  while (line.active() && frames < 2000) {
    Add(&out, Run(&line, Tone(rate, 0.01, 20), rate));
    ++frames;
  }
  CHECK(!line.active());
  int loud = 0;
  size_t last_loud = 0;
  std::vector<int> pauses;
  for (size_t f = 0; f < out.size() / n; ++f) {
    if (Rms(out, f * n, n) < 1000) continue;
    if (loud > 0 && f - last_loud > 1) {
      pauses.push_back(static_cast<int>(f - last_loud - 1));
    }
    ++loud;
    last_loud = f;
  }
  std::printf("catch-up: 7.5 s sent in %.2f s, pauses", frames / 100.0);
  for (int p : pauses) std::printf(" %d0 ms", p);
  std::printf("\n");
  CHECK(loud == 300);  // 3 s of speech, whole
  CHECK(pauses.size() == 2);
  CHECK(pauses[0] >= 45 && pauses[0] <= 55);
  CHECK(pauses[1] >= 45 && pauses[1] <= 55);
  // 200 ms of quiet, then at most 50 backlog frames go per call.
  CHECK(frames - static_cast<int>(last_loud) <= 55);
  const Samples live = Tone(rate, 0.5, 5000);
  CHECK(Run(&line, live, rate) == live);
}

// A loud room: noise of `rms` (S16) whose level wanders by +-3 dB.
static Samples Noise(int rate, double seconds, double rms) {
  static unsigned seed = 1;
  Samples s;
  for (int i = 0; i < static_cast<int>(rate * seconds); ++i) {
    seed = seed * 1103515245u + 12345u;
    const double white = ((seed >> 8) & 0xffff) / 32768.0 - 1.0;
    const double level = std::pow(10, 0.15 * std::sin(2 * M_PI * 0.7 * i / rate));
    s.push_back(static_cast<float>(std::lround(rms * 1.732 * level * white)));
  }
  return s;
}

// 2 s of room, 1.5 s speech, 2 s room: in a noisy room too, the quiet before
// the speech is short, the speech is whole and the delay goes away after it.
static void TestNoisyRoom() {
  for (double noise : {100.0, 250.0, 550.0}) {
    woi::ReplayLine line(false);
    line.Begin();
    Samples rec = Noise(24000, 2, noise);
    Add(&rec, Tone(24000, 1.5, 6000));
    Add(&rec, Noise(24000, 2, noise));
    Push(&line, rec);
    line.Handover(-1);
    line.Play();
    int first = -1, loud = 0, frames = 0;
    while (line.active() && frames < 600) {
      if (Rms(Run(&line, Noise(48000, 0.01, noise), 48000), 0, 480) > 2500) {
        if (first < 0) first = frames;
        ++loud;
      }
      ++frames;
    }
    std::printf("noise %.0f: speech after %d0 ms, caught up after %d0 ms\n",
                noise, first, frames);
    CHECK(loud == 150);
    CHECK(first >= 25 && first <= 90);
    CHECK(frames < 350);
  }
}

// Echo cancelling blanks some frames, which hides the noise of the room.
static void TestBlankedFrames() {
  for (bool faster : {false, true})
  for (double noise : {60.0, 150.0, 300.0}) {
    auto room = [noise](double seconds) {
      Samples s = Noise(24000, seconds, noise);
      for (size_t i = 0; i < s.size(); ++i) {
        if (i / 240 % 15 == 0) s[i] = 0;
      }
      return s;
    };
    woi::ReplayLine line(faster);
    line.Begin();
    Samples rec = room(0.5);
    Add(&rec, Tone(24000, 4, 9000));
    Push(&line, rec);
    line.Handover(-1);
    line.Play();
    int loud = 0, frames = 0;
    const Samples live = room(0.15);  // one blank frame in 15
    while (line.active() && frames < 1500) {
      const auto at = live.begin() + frames % 15 * 240;
      if (Rms(Run(&line, Samples(at, at + 240), 24000), 0, 240) > 2500) ++loud;
      ++frames;
    }
    std::printf("blanked noise %.0f%s: speech %d0 ms, caught up after %d0 ms\n",
                noise, faster ? " faster" : "", loud, frames);
    // Nothing is cut: 4 s as they are, or about 1.7 times as fast.
    CHECK(faster ? loud >= 225 && loud <= 250 : loud == 400);
    CHECK(frames < (faster ? 400 : 560));
  }
}

// The recording starts in the middle of a word, with a soft end.
static void TestStartsInSpeech() {
  woi::ReplayLine line(false);
  line.Begin();
  Samples rec = Tone(24000, 0.6, 6000);
  Add(&rec, Tone(24000, 0.15, 900));
  Add(&rec, Tone(24000, 0.6, 5000));
  Push(&line, rec);
  line.Handover(-1);
  line.Play();
  const Samples out = Run(&line, Noise(24000, 2, 250), 24000);
  CHECK(out.size() > rec.size());
  CHECK(std::equal(rec.begin(), rec.end(), out.begin()));
}

static void TestNeverDrops() {
  // Continuous loud speech keeps its delay; quiet speech over a low noise
  // floor is not taken for a pause.
  for (double amp : {5000.0, 150.0}) {
    woi::ReplayLine line(false);
    line.Begin();
    Samples rec = Tone(24000, 0.2, 20);  // too short to be cut
    Add(&rec, Tone(24000, 5, amp));
    Push(&line, rec);
    line.Handover(-1);
    line.Play();
    const Samples out = Run(&line, Tone(24000, 6, amp), 24000);
    Add(&rec, Tone(24000, 6, amp));
    CHECK(line.active());
    CHECK(std::equal(out.begin(), out.end(), rec.begin()));
  }
}

static void TestCap() {
  woi::ReplayLine line(false);
  line.Begin();
  Push(&line, Tone(24000, 50, 3000));
  Run(&line, Tone(16000, 30, 3000), 16000);
  CHECK(Push(&line, {}) == 30000);
  Run(&line, Tone(16000, 40, 3000), 16000);
  CHECK(Push(&line, {}) == 60000);
}

static void TestThreads() {
  woi::ReplayLine line;
  std::atomic<bool> stop{false};
  std::thread audio([&] {
    Samples frame(480);
    while (!stop) {
      std::fill(frame.begin(), frame.end(), 2000.0f);
      line.Process(frame.data(), frame.size());
    }
  });
  for (int i = 0; i < 300; ++i) {
    line.Begin();
    for (int k = 0; k < 20; ++k) Push(&line, Ramp(1000, 480));
    line.Handover(i % 3 == 0 ? -1 : 50);
    line.Play();
    std::this_thread::yield();
    if (i % 2 == 0) line.End();
  }
  stop = true;
  audio.join();
}

// Voice-like: a 120 Hz buzz whose loudness moves at syllable speed.
static Samples Voice(int rate, double seconds, double amp) {
  Samples s;
  for (int i = 0; i < static_cast<int>(rate * seconds); ++i) {
    const double t = static_cast<double>(i) / rate;
    double v = 0;
    for (int h = 1; h <= 8; ++h) v += std::sin(2 * M_PI * 120 * h * t + h) / h;
    s.push_back(static_cast<float>(
        std::lround(amp * v * (0.65 + 0.35 * std::sin(2 * M_PI * 4 * t)))));
  }
  return s;
}

// Seconds of `live` fed until the line switches itself off.
static double Drain(woi::ReplayLine* line, int rate, Samples* out) {
  int frames = 0;
  while (line->active() && frames < 3000) {
    Add(out, Run(line, Tone(rate, 0.01, 10), rate));
    ++frames;
  }
  CHECK(!line->active());
  return frames / 100.0;
}

// The usual wake: 2 s of quiet, then 3 s of speech. The quiet start is
// shortened to under 500 ms, the speech takes about 1 / 1.7 of its time.
static void TestFaster(int rate) {
  woi::ReplayLine line;
  Samples rec = Tone(24000, 2, 10);
  Add(&rec, Tone(24000, 3, 6000));
  line.Begin();
  Push(&line, rec);
  line.Handover(-1);
  line.Play();
  Samples out;
  const double took = Drain(&line, rate, &out);
  const size_t n = static_cast<size_t>(rate / 100);
  size_t first = 0, last = 0;
  int crossings = 0;
  for (size_t f = 0; f < out.size() / n; ++f) {
    if (Rms(out, f * n, n) < 1000) continue;
    if (last == 0) first = f;
    last = f;
  }
  for (size_t i = first * n + 1; i < last * n; ++i) {
    if (out[i - 1] < 0 && out[i] >= 0) ++crossings;
  }
  const double speech = static_cast<double>(last - first + 1) / 100;
  const double hz = crossings / speech;
  std::printf("faster at %d Hz: speech from %.2f s, 3 s in %.2f s, %.0f Hz, "
              "caught up after %.2f s\n", rate, static_cast<double>(first) / 100,
              speech, hz, took);
  CHECK(first >= 10 && first <= 50);
  CHECK(speech > 1.6 && speech < 1.95);
  CHECK(std::fabs(hz - 200) < 4);  // same pitch
  CHECK(MaxStep(out) < 6000 * 2 * M_PI * 200 / rate * 1.3 + 2);  // no click
  CHECK(took < 2.9);
}

// No part of the speech is lost: a jump is at most 21 ms, in order.
static void TestFasterKeepsAll() {
  woi::ReplayLine line;
  line.Begin();
  Push(&line, Ramp(1000, 24000));  // sample value = position
  line.Handover(-1);
  line.Play();
  const Samples out = Run(&line, Ramp(25000, 4800), 24000);
  for (size_t i = 1; i < out.size(); ++i) CHECK(out[i] > out[i - 1]);
  CHECK(MaxStep(out) <= 1 + 0.0205 * 24000 / 100);
}

// Recorder chunks still arriving: no hole although the line plays faster.
static void TestFasterBeforeHandover() {
  woi::ReplayLine line;
  const Samples rec = Voice(24000, 6, 4000);
  line.Begin();
  Push(&line, Samples(rec.begin(), rec.begin() + 24000));
  line.Play();
  Samples out;
  for (int k = 0; k < 40; ++k) {  // 100 ms chunks
    Add(&out, Run(&line, Tone(48000, 0.1, 10), 48000));
    Push(&line, Samples(rec.begin() + 24000 + k * 2400,
                        rec.begin() + 24000 + (k + 1) * 2400));
  }
  for (size_t i = 0; i + 480 <= out.size(); i += 480) CHECK(Rms(out, i, 480) > 500);
}

// Speech that goes on live: the delay is gone while the user still talks.
static void TestFasterDuringSpeech() {
  woi::ReplayLine line;
  const Samples all = Voice(48000, 10, 4000);
  line.Begin();
  Samples rec;
  for (size_t i = 0; i < 48000 * 3; i += 2) rec.push_back(all[i]);
  Push(&line, rec);
  line.Handover(-1);
  line.Play();
  const Samples live(all.begin() + 48000 * 3, all.end());
  const Samples out = Run(&line, live, 48000);
  // In the last second, find the lag of the output behind the live audio.
  const size_t from = 48000 * 6;
  double best = 1e30;
  int lag = -1;
  for (int d = 0; d < 48000; d += 8) {
    double diff = 0;
    for (size_t i = 0; i < 24000; i += 16) {
      const double e = out[from + i] - live[from + i - static_cast<size_t>(d)];
      diff += e * e;
    }
    if (diff < best) best = diff, lag = d;
  }
  std::printf("delay left after 6 s of going on talking: %d ms\n", lag / 48);
  CHECK(lag / 48 <= 60);
}

int main() {
  TestOrder();
  TestKeepMs();
  TestPlayBeforeHandover();
  for (int rate : {16000, 32000, 44100, 48000}) TestResample(rate);
  TestRateChange();
  TestCatchUpAndAutoEnd();
  TestNoisyRoom();
  TestBlankedFrames();
  TestStartsInSpeech();
  TestNeverDrops();
  TestCap();
  for (int rate : {16000, 32000, 44100, 48000}) TestFaster(rate);
  TestFasterKeepsAll();
  TestFasterBeforeHandover();
  TestFasterDuringSpeech();
  TestThreads();
  std::printf("all replay_line tests passed\n");
  return 0;
}
