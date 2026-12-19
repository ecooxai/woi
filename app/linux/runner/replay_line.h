#ifndef WOI_REPLAY_LINE_H_
#define WOI_REPLAY_LINE_H_
// Delay line for the outgoing GPT-Live microphone: replaces the captured audio
// with earlier recorded PCM followed by the live capture, without a gap.
// The delay shrinks as it plays: long pauses are shortened and speech is sent
// faster at the same pitch (see Splice()).
// Dependency-free (C++14); test: linux/test/replay_line_test.cc.
//
// Process() runs on the WebRTC audio thread, everything else on the main
// thread. Samples are floats in the S16 range, one mono 10 ms frame per call.

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <deque>
#include <mutex>
#include <utility>
#include <vector>

namespace woi {

// FIFO of audio blocks that keep their own sample rate. Reading resamples
// linearly. Positions are exact integers ("ticks"), so nothing drifts, and
// interpolation runs across block borders, also where the rate changes.
class ReplayQueue {
 public:
  // A multiple of every usual sample rate (8 to 96 kHz, 44.1 kHz family).
  static constexpr int64_t kTicksPerSecond = 14112000;
  static constexpr int64_t kTicksPerFrame = kTicksPerSecond / 100;

  struct Block {
    int64_t step;  // ticks per sample
    std::vector<float> samples;
  };

  struct Cursor {
    size_t block;
    size_t sample;
    int64_t frac;  // ticks past `sample`
  };

  static Block MakeBlock(int rate) {
    return Block{kTicksPerSecond / rate, std::vector<float>()};
  }

  int64_t ticks() const { return ticks_; }
  bool empty() const { return blocks_.empty(); }

  void Append(Block&& block) {
    if (block.samples.empty()) return;
    ticks_ += block.step * static_cast<int64_t>(block.samples.size());
    blocks_.push_back(std::move(block));
  }

  void Append(int rate, const float* data, size_t n) {
    if (n == 0) return;
    const int64_t step = kTicksPerSecond / rate;
    if (blocks_.empty() || blocks_.back().step != step ||
        blocks_.back().samples.size() + n > blocks_.back().samples.capacity()) {
      blocks_.push_back(MakeBlock(rate));
      blocks_.back().samples.reserve(
          std::max(n, static_cast<size_t>(rate)));  // 1 s per allocation
    }
    auto& samples = blocks_.back().samples;
    samples.insert(samples.end(), data, data + n);
    ticks_ += step * static_cast<int64_t>(n);
  }

  // Moves everything of `other` to the end of this queue.
  void Splice(ReplayQueue* other) {
    other->DropPartialHead();
    ticks_ += other->ticks_;
    for (auto& block : other->blocks_) blocks_.push_back(std::move(block));
    other->Clear();
  }

  // Drops the oldest `ticks`.
  void Skip(int64_t ticks) {
    if (ticks <= 0) return;
    if (ticks >= ticks_) {
      Clear();
      return;
    }
    Advance(&head_, ticks);
    ticks_ -= ticks;
    while (head_.block > 0) {
      blocks_.pop_front();
      --head_.block;
    }
  }

  void Clear() {
    blocks_.clear();
    head_ = Cursor{0, 0, 0};
    ticks_ = 0;
  }

  Cursor head() const { return head_; }

  // Renders n samples at `rate` from `at` and moves it on. Past the end of the
  // queue the output is silence.
  void Render(Cursor* at, int rate, float* out, size_t n) const {
    const int64_t out_step = kTicksPerSecond / rate;
    for (size_t i = 0; i < n; ++i) {
      if (at->block >= blocks_.size()) {
        out[i] = 0.0f;
        continue;
      }
      const Block& block = blocks_[at->block];
      const float a = block.samples[at->sample];
      if (at->frac == 0) {
        out[i] = a;
      } else {
        float b = a;
        if (at->sample + 1 < block.samples.size()) {
          b = block.samples[at->sample + 1];
        } else if (at->block + 1 < blocks_.size()) {
          b = blocks_[at->block + 1].samples[0];
        }
        out[i] = a + (b - a) * (static_cast<float>(at->frac) /
                                static_cast<float>(block.step));
      }
      Advance(at, out_step);
    }
  }

 private:
  void Advance(Cursor* at, int64_t ticks) const {
    ticks += at->frac;
    at->frac = 0;
    while (at->block < blocks_.size()) {
      const Block& block = blocks_[at->block];
      const int64_t left = static_cast<int64_t>(block.samples.size()) -
                           static_cast<int64_t>(at->sample);
      if (ticks < left * block.step) {
        at->sample += static_cast<size_t>(ticks / block.step);
        at->frac = ticks % block.step;
        return;
      }
      ticks -= left * block.step;
      ++at->block;
      at->sample = 0;
    }
  }

  // Makes the first block start at the head, so it can follow other blocks.
  void DropPartialHead() {
    if (blocks_.empty() || (head_.sample == 0 && head_.frac == 0)) return;
    auto& block = blocks_.front();
    block.samples.erase(
        block.samples.begin(),
        block.samples.begin() + static_cast<std::ptrdiff_t>(head_.sample));
    ticks_ += head_.frac;
    head_ = Cursor{0, 0, 0};
  }

  std::deque<Block> blocks_;
  Cursor head_{0, 0, 0};
  int64_t ticks_ = 0;
};

class ReplayLine {
 public:
  static constexpr int kPushRate = 24000;
  static constexpr int kMaxSeconds = 60;
  static constexpr int kQuietRunFrames = 20;    // 200 ms of quiet is kept
  static constexpr int kPrerollFrames = 25;     // quiet kept before speech
  static constexpr int kMaxScanFrames = 60;     // work limit per Process()
  static constexpr int kEndFrames = 2;
  // Every second frame jumps ahead by about 14 ms: 1.7 times real time.
  static constexpr int kSpliceEvery = 2;
  static constexpr int kJumpUs = 14000;
  static constexpr int kJumpRangeUs = 6500;  // either way; a period of 77 Hz
  // Audio left queued by a jump: before the handover the rest still has to
  // arrive in chunks, and running dry would put a hole into a word.
  static constexpr int kReserveFrames = 1;
  static constexpr int kReserveFramesUnjoined = 70;
  static constexpr float kMinFloor = 15.0f;
  static constexpr float kFloorRise = 1.001f;  // per 10 ms, doubles in 7 s

  // faster = false: speech keeps its own speed (tests compare samples).
  explicit ReplayLine(bool faster = true) : faster_(faster) {}

  // Starts a fresh replay in HOLD.
  void Begin() { Restart(true); }

  // Back to passthrough.
  void End() { Restart(false); }

  // Appends PCM16 LE 24 kHz mono. Returns the ms of live audio in the tail,
  // -1 when no replay is active.
  int Push(const uint8_t* pcm, size_t bytes) {
    // Converted outside the lock.
    ReplayQueue::Block block = ReplayQueue::MakeBlock(kPushRate);
    const size_t n = bytes / 2;
    block.samples.resize(n);
    for (size_t i = 0; i < n; ++i) {
      block.samples[i] = static_cast<float>(static_cast<int16_t>(
          static_cast<uint16_t>(pcm[2 * i] | (pcm[2 * i + 1] << 8))));
    }
    float peak = 0.0f;
    const size_t frame = kPushRate / 100;
    for (size_t i = 0; i + frame <= n; i += frame) {
      peak = std::max(peak, Rms(block.samples.data() + i, frame));
    }
    std::lock_guard<std::mutex> lock(mutex_);
    if (!active_) return -1;
    peak_ = std::max(peak_, peak);
    main_.Append(std::move(block));
    Cap();
    return static_cast<int>(tail_.ticks() * 1000 /
                            ReplayQueue::kTicksPerSecond);
  }

  // Appends the newest keep_ms of the tail (-1 = all) to the main queue; live
  // frames go there directly from now on.
  void Handover(int64_t keep_ms) {
    std::lock_guard<std::mutex> lock(mutex_);
    if (!active_ || handed_over_) return;
    handed_over_ = true;
    if (keep_ms >= 0 && keep_ms < kMaxSeconds * 1000) {
      tail_.Skip(tail_.ticks() -
                 keep_ms * (ReplayQueue::kTicksPerSecond / 1000));
    }
    main_.Splice(&tail_);
  }

  // Ends HOLD.
  void Play() {
    std::lock_guard<std::mutex> lock(mutex_);
    hold_ = false;
  }

  bool active() {
    std::lock_guard<std::mutex> lock(mutex_);
    return active_;
  }

  // Replaces one captured 10 ms frame of n samples (rate = 100 n) in place.
  void Process(float* data, size_t n) {
    if (data == nullptr || n == 0) return;
    const int rate = static_cast<int>(n) * 100;
    std::lock_guard<std::mutex> lock(mutex_);
    if (!active_) return;

    const float live_rms = Rms(data, n);
    peak_ = std::max(peak_, live_rms);
    (handed_over_ ? main_ : tail_).Append(rate, data, n);
    Cap();
    // Less than a frame can only be left before the handover: it waits for
    // the audio that follows it.
    if (hold_ || main_.ticks() < ReplayQueue::kTicksPerFrame) {
      std::fill(data, data + n, 0.0f);
      return;
    }

    if (quiet_run_ >= kQuietRunFrames) {
      CatchUp(rate, n);
    }
    if (!faster_ || ++since_splice_ < kSpliceEvery || !Splice(rate, data, n)) {
      ReplayQueue::Cursor at = main_.head();
      main_.Render(&at, rate, data, n);
      main_.Skip(ReplayQueue::kTicksPerFrame);
    }
    const float rms = Rms(data, n);
    UpdateFloor(rms);
    quiet_run_ = IsQuiet(rms) ? quiet_run_ + 1 : 0;

    // Caught up: what is still queued (at most 20 ms, all quiet) is skipped.
    if (handed_over_ && main_.ticks() <= kEndFrames * ReplayQueue::kTicksPerFrame &&
        quiet_run_ > 0 && IsQuiet(live_rms) && RestIsQuiet(rate, n)) {
      active_ = false;
      main_.Clear();
      tail_.Clear();
    }
  }

 private:
  static float Rms(const float* data, size_t n) {
    float sum = 0.0f;
    for (size_t i = 0; i < n; ++i) sum += data[i] * data[i];
    return std::sqrt(sum / static_cast<float>(n));
  }

  void UpdateFloor(float rms) {
    const float risen = floor_ < 0.0f ? rms : std::min(rms, floor_ * kFloorRise);
    floor_ = risen < kMinFloor ? kMinFloor : risen;
  }

  // Near the room's noise, or far below the loudest speech so far: a fixed
  // limit would take a noisy room for speech and never catch up. The noise
  // alone is not enough: echo cancelling blanks some frames, and the floor
  // then says nothing about the room.
  bool IsQuiet(float rms) const {
    const float limit = std::max(327.0f, peak_ / 5.0f);
    const float noise = std::max(std::max(2.0f * floor_, 30.0f), peak_ / 16.0f);
    return rms < std::min(noise, limit);
  }

  // Renders the next frame at `at` into scratch_; false if it is not quiet.
  bool NextIsQuiet(ReplayQueue::Cursor* at, int rate, size_t n) {
    scratch_.resize(n);
    main_.Render(at, rate, scratch_.data(), n);
    return IsQuiet(Rms(scratch_.data(), n));
  }

  bool RestIsQuiet(int rate, size_t n) {
    ReplayQueue::Cursor at = main_.head();
    for (int64_t left = main_.ticks(); left > 0;
         left -= ReplayQueue::kTicksPerFrame) {
      if (!NextIsQuiet(&at, rate, n)) return false;
    }
    return true;
  }

  // Sends one frame that fades from the head of the queue into the audio a few
  // ms later, where the waveform is most alike: time passes, the pitch stays.
  // False, with nothing done, when too little is queued.
  bool Splice(int rate, float* out, size_t n) {
    const int range = static_cast<int>(int64_t{rate} * kJumpRangeUs / 1000000);
    const int aim = static_cast<int>(int64_t{rate} * kJumpUs / 1000000) + owed_;
    const int low = std::max(rate / 500, aim - range);
    const int high = std::max(low, aim + range);
    const size_t need = static_cast<size_t>(high) + n;
    const int reserve = handed_over_ ? kReserveFrames : kReserveFramesUnjoined;
    const int64_t step = ReplayQueue::kTicksPerSecond / rate;
    if (main_.ticks() < static_cast<int64_t>(need) * step +
                            reserve * ReplayQueue::kTicksPerFrame) {
      return false;
    }
    scratch_.resize(need);
    ReplayQueue::Cursor at = main_.head();
    main_.Render(&at, rate, scratch_.data(), need);
    // Coarse at about 8 kHz, then exact around the best match.
    const int coarse = std::max(1, rate / 8000);
    int best = low;
    float best_score = -2.0f;
    for (int d = low; d <= high; d += coarse) {
      const float score = Likeness(d, n, static_cast<size_t>(coarse));
      if (score > best_score) best_score = score, best = d;
    }
    if (coarse > 1) {
      const int from = std::max(low, best - coarse + 1);
      const int to = std::min(high, best + coarse - 1);
      best_score = -2.0f;
      for (int d = from; d <= to; ++d) {
        const float score = Likeness(d, n, 1);
        if (score > best_score) best_score = score, best = d;
      }
    }
    for (size_t i = 0; i < n; ++i) {
      const float t = static_cast<float>(i + 1) / static_cast<float>(n + 1);
      const float a = scratch_[i];
      out[i] = a + (scratch_[i + static_cast<size_t>(best)] - a) * t;
    }
    main_.Skip(ReplayQueue::kTicksPerFrame + best * step);
    owed_ = aim - best;  // keeps the average speed
    since_splice_ = 0;
    return true;
  }

  // Normalized correlation of the first n scratch samples with those d later.
  float Likeness(int d, size_t n, size_t stride) const {
    const float* a = scratch_.data();
    const float* b = a + d;
    float ab = 0.0f, aa = 1.0f, bb = 1.0f;
    for (size_t i = 0; i < n; i += stride) {
      ab += a[i] * b[i];
      aa += a[i] * a[i];
      bb += b[i] * b[i];
    }
    return ab / std::sqrt(aa * bb);
  }

  // Drops quiet frames from the head, but keeps the preroll before the next
  // frame that is not quiet (or not known yet).
  void CatchUp(int rate, size_t n) {
    const int64_t available = main_.ticks() / ReplayQueue::kTicksPerFrame;
    ReplayQueue::Cursor at = main_.head();
    int quiet = 0;
    while (quiet < kMaxScanFrames && quiet < available &&
           NextIsQuiet(&at, rate, n)) {
      ++quiet;
    }
    // Quiet up to the live end: only the newest frame has to be sent.
    const bool to_the_end = handed_over_ && quiet == available;
    const int drop = quiet - (to_the_end ? 1 : kPrerollFrames);
    if (drop > 0) main_.Skip(drop * ReplayQueue::kTicksPerFrame);
  }

  // Bounds the memory: the oldest audio goes first.
  void Cap() {
    const int64_t max = kMaxSeconds * ReplayQueue::kTicksPerSecond;
    const int64_t over = main_.ticks() + tail_.ticks() - max;
    if (over <= 0) return;
    const int64_t from_main = std::min(over, main_.ticks());
    main_.Skip(from_main);
    tail_.Skip(over - from_main);
  }

  void Restart(bool active) {
    ReplayQueue main, tail;  // the old audio is freed outside the lock
    std::lock_guard<std::mutex> lock(mutex_);
    std::swap(main, main_);
    std::swap(tail, tail_);
    active_ = active;
    hold_ = true;
    handed_over_ = false;
    peak_ = 0.0f;
    since_splice_ = 0;
    owed_ = 0;
    quiet_run_ = 0;
    floor_ = -1.0f;
  }

  const bool faster_;
  std::mutex mutex_;
  ReplayQueue main_;
  ReplayQueue tail_;
  bool active_ = false;
  bool hold_ = true;
  bool handed_over_ = false;
  float peak_ = 0.0f;  // loudest 10 ms that came in
  int64_t quiet_run_ = 0;
  int since_splice_ = 0;
  int owed_ = 0;  // samples the jumps so far were too short
  float floor_ = -1.0f;
  std::vector<float> scratch_;
};

}  // namespace woi

#endif  // WOI_REPLAY_LINE_H_
