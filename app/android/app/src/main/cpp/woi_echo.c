#include "woi_echo.h"
#include <math.h>
#include <stdlib.h>
#include <string.h>
#include "speex/speex_echo.h"
#include "speex/speex_preprocess.h"

// Reference alignment. The caller places the render reference from two audio
// clocks whose offset is only known to tens of milliseconds and is redrawn at
// every playback epoch. An adaptive filter that has learned the room at one
// alignment cancels nothing at another, so every reply started deaf. The
// aligner measures where the echo really sits (regularised deconvolution of
// the microphone by the reference, i.e. an impulse-response estimate) and
// delays the reference so the direct path always lands ALIGN_MARGIN into the
// filter. The filter then sees one fixed echo path whatever the clocks said.
// Only an early reference can be corrected (delaying the microphone would add
// latency), so the caller supplies it with a generous lead.
#define ALIGN_N 16384              // analysis window; lags 0..ALIGN_N/2 searched
#define ALIGN_MASK (ALIGN_N - 1)
#define ALIGN_CONFIDENCE 50.0      // peak power over mean power of all lags
#define HOLD_CONFIDENCE 400.0      // one estimate is enough during a hold
#define ALIGN_MIN_REFERENCE 900.0  // mean square (30 LSB rms)

typedef struct {
    SpeexEchoState *echo;
    SpeexPreprocessState *preprocess;
    int frame_size;
    int sample_rate;
    int quiet_frames;
    int tail_frames;
    int16_t *delayed_mic;
    // Alignment state.
    int16_t *mic_history, *reference_history, *aligned_reference;
    float *cosine, *sine, *ar, *ai, *br, *bi;
    long long total, epoch_start, next_estimate;
    int candidate, candidate_count, locked, lag, delay, late;
    // A hinted epoch: reference withheld from the filter until measured.
    int awaiting, hold;
    long long hold_deadline;
} WoiEcho;

static SpeexPreprocessState *new_preprocessor(WoiEcho *s) {
    SpeexPreprocessState *pre = speex_preprocess_state_init(s->frame_size, s->sample_rate);
    if (!pre) return NULL;
    speex_preprocess_ctl(pre, SPEEX_PREPROCESS_SET_ECHO_STATE, s->echo);
    int enabled = 1, disabled = 0, noise_db = 0, echo_db = -45, double_talk_db = -6;
    speex_preprocess_ctl(pre, SPEEX_PREPROCESS_SET_DENOISE, &enabled);
    speex_preprocess_ctl(pre, SPEEX_PREPROCESS_SET_NOISE_SUPPRESS, &noise_db);
    speex_preprocess_ctl(pre, SPEEX_PREPROCESS_SET_AGC, &disabled);
    speex_preprocess_ctl(pre, SPEEX_PREPROCESS_SET_ECHO_SUPPRESS, &echo_db);
    speex_preprocess_ctl(pre, SPEEX_PREPROCESS_SET_ECHO_SUPPRESS_ACTIVE, &double_talk_db);
    return pre;
}

static void fft(float *re, float *im, const float *cosine, const float *sine, int inverse) {
    for (int i = 1, j = 0; i < ALIGN_N; ++i) {
        int bit = ALIGN_N >> 1;
        for (; j & bit; bit >>= 1) j ^= bit;
        j ^= bit;
        if (i < j) {
            float t = re[i]; re[i] = re[j]; re[j] = t;
            t = im[i]; im[i] = im[j]; im[j] = t;
        }
    }
    for (int len = 2; len <= ALIGN_N; len <<= 1) {
        const int half = len >> 1, step = ALIGN_N / len;
        for (int i = 0; i < ALIGN_N; i += len) {
            for (int k = 0; k < half; ++k) {
                const float wr = cosine[k * step], wi = inverse ? sine[k * step] : -sine[k * step];
                const int a = i + k, b = a + half;
                const float xr = re[b] * wr - im[b] * wi, xi = re[b] * wi + im[b] * wr;
                re[b] = re[a] - xr; im[b] = im[a] - xi;
                re[a] += xr; im[a] += xi;
            }
        }
    }
}

static void align_clear(WoiEcho *s) {
    memset(s->mic_history, 0, ALIGN_N * sizeof(int16_t));
    memset(s->reference_history, 0, ALIGN_N * sizeof(int16_t));
    s->total = s->epoch_start = 0;
    s->next_estimate = s->sample_rate / 10;
    s->candidate = s->candidate_count = s->locked = s->lag = s->delay = s->late = 0;
    s->awaiting = s->hold = 0;
    s->hold_deadline = 0;
}

// One impulse-response estimate over the audio since the playback epoch
// began (at most ALIGN_N samples). Runs ten times a second for the first
// second of an epoch and twice a second afterwards.
static void align_estimate(WoiEcho *s) {
    long long valid = s->total - s->epoch_start;
    if (valid > ALIGN_N) valid = ALIGN_N;
    const int skip = ALIGN_N - (int)valid;
    const int start = (int)(s->total & ALIGN_MASK);  // oldest sample in the ring
    double reference_energy = 0;
    for (int i = 0; i < ALIGN_N; ++i) {
        const int at = (start + i) & ALIGN_MASK;
        s->ar[i] = i < skip ? 0 : s->mic_history[at];
        s->br[i] = i < skip ? 0 : s->reference_history[at];
        s->ai[i] = s->bi[i] = 0;
        reference_energy += (double)s->br[i] * s->br[i];
    }
    if (valid <= 0 || reference_energy / (double)valid < ALIGN_MIN_REFERENCE) return;
    fft(s->ar, s->ai, s->cosine, s->sine, 0);
    fft(s->br, s->bi, s->cosine, s->sine, 0);
    double mean = 0;
    for (int k = 0; k < ALIGN_N; ++k) mean += (double)s->br[k] * s->br[k] + (double)s->bi[k] * s->bi[k];
    const float floor = (float)(mean / ALIGN_N * 1e-2 + 1e-3);
    for (int k = 0; k < ALIGN_N; ++k) {
        const float weight = 1.f / (s->br[k] * s->br[k] + s->bi[k] * s->bi[k] + floor);
        const float cr = (s->ar[k] * s->br[k] + s->ai[k] * s->bi[k]) * weight;
        const float ci = (s->ai[k] * s->br[k] - s->ar[k] * s->bi[k]) * weight;
        s->ar[k] = cr; s->ai[k] = ci;
    }
    fft(s->ar, s->ai, s->cosine, s->sine, 1);
    double total = 0;
    float peak = 0;
    int peak_at = 0;
    for (int d = 0; d < ALIGN_N; ++d) {
        const float v = fabsf(s->ar[d]);
        total += (double)v * v;
        if (v > peak) { peak = v; peak_at = d; }
    }
    if (total <= 0 || (double)peak * peak * ALIGN_N < ALIGN_CONFIDENCE * total) return;
    // The direct path, not a louder-on-this-window reflection behind it.
    int at = peak_at;
    for (int d = peak_at < ALIGN_N / 2 ? 0 : ALIGN_N / 2; d < peak_at; ++d) {
        if (fabsf(s->ar[d]) >= .6f * peak) { at = d; break; }
    }
    // Upper half of the circular estimate: the echo precedes its reference.
    const int lag = at < ALIGN_N / 2 ? at : at - ALIGN_N;
    // Too little of the echo is inside the window to trust this lag yet.
    if (valid - abs(lag) < s->sample_rate / 16) return;
    if (s->candidate_count > 0 && abs(lag - s->candidate) <= 1) ++s->candidate_count;
    else { s->candidate = lag; s->candidate_count = 1; }
    // While a new epoch withholds the reference, one estimate suffices when
    // it confirms the previous lock or stands far above the noise: every
    // further 25 ms of hold lets the reply's echo through uncancelled.
    if (s->hold && ((s->locked && abs(lag - s->lag) <= 1) ||
                    (double)peak * peak * ALIGN_N >= HOLD_CONFIDENCE * total))
        s->candidate_count = 2;
    // Two agreeing estimates; a one-sample wobble never moves a locked filter.
    if (s->candidate_count < 2) return;
    s->hold = 0;
    if (s->candidate < 0) {
        // Not correctable without delaying the microphone. Use the reference
        // exactly as supplied.
        s->late = 1;
        s->locked = 0;
        s->delay = 0;
        return;
    }
    s->late = 0;
    if (!s->locked || abs(s->candidate - s->lag) >= 2) {
        const int margin = s->sample_rate / 100;
        s->lag = s->candidate;
        s->delay = s->lag > margin ? s->lag - margin : 0;
    }
    s->locked = 1;
}

void *woi_echo_create(int sample_rate, int frame_size, int tail_samples) {
    if (sample_rate <= 0 || frame_size <= 0 || tail_samples < frame_size || frame_size > ALIGN_N / 4) return NULL;
    WoiEcho *s = (WoiEcho *)calloc(1, sizeof(*s));
    if (!s) return NULL;
    s->frame_size = frame_size;
    s->sample_rate = sample_rate;
    s->tail_frames = (tail_samples + frame_size - 1) / frame_size;
    s->quiet_frames = s->tail_frames + 2;
    s->delayed_mic = (int16_t *)calloc((size_t)frame_size, sizeof(int16_t));
    s->aligned_reference = (int16_t *)calloc((size_t)frame_size, sizeof(int16_t));
    s->mic_history = (int16_t *)calloc(ALIGN_N, sizeof(int16_t));
    s->reference_history = (int16_t *)calloc(ALIGN_N, sizeof(int16_t));
    s->cosine = (float *)malloc(ALIGN_N / 2 * sizeof(float));
    s->sine = (float *)malloc(ALIGN_N / 2 * sizeof(float));
    s->ar = (float *)malloc(ALIGN_N * sizeof(float));
    s->ai = (float *)malloc(ALIGN_N * sizeof(float));
    s->br = (float *)malloc(ALIGN_N * sizeof(float));
    s->bi = (float *)malloc(ALIGN_N * sizeof(float));
    s->echo = speex_echo_state_init(frame_size, tail_samples);
    if (s->echo) s->preprocess = new_preprocessor(s);
    if (!s->echo || !s->preprocess || !s->delayed_mic || !s->aligned_reference || !s->mic_history ||
        !s->reference_history || !s->cosine || !s->sine || !s->ar || !s->ai || !s->br || !s->bi) {
        woi_echo_destroy(s);
        return NULL;
    }
    for (int k = 0; k < ALIGN_N / 2; ++k) {
        s->cosine[k] = (float)cos(2 * 3.14159265358979323846 * k / ALIGN_N);
        s->sine[k] = (float)sin(2 * 3.14159265358979323846 * k / ALIGN_N);
    }
    align_clear(s);
    speex_echo_ctl(s->echo, SPEEX_ECHO_SET_SAMPLING_RATE, &sample_rate);
    return s;
}

void woi_echo_destroy(void *state) {
    WoiEcho *s = (WoiEcho *)state;
    if (!s) return;
    if (s->preprocess) speex_preprocess_state_destroy(s->preprocess);
    if (s->echo) speex_echo_state_destroy(s->echo);
    free(s->delayed_mic);
    free(s->aligned_reference);
    free(s->mic_history);
    free(s->reference_history);
    free(s->cosine); free(s->sine);
    free(s->ar); free(s->ai); free(s->br); free(s->bi);
    free(s);
}

int woi_echo_reset(void *state) {
    WoiEcho *s = (WoiEcho *)state;
    if (!s) return 0;
    // Reset all signal history, including the preprocess overlap/add buffer
    // and noise/SNR estimates. Resetting only the adaptive filter can replay
    // a pre-reset frame as soon as the next nonzero reference arrives.
    SpeexPreprocessState *replacement = new_preprocessor(s);
    if (!replacement) return 0;
    speex_echo_state_reset(s->echo);
    speex_preprocess_state_destroy(s->preprocess);
    s->preprocess = replacement;
    memset(s->delayed_mic, 0, (size_t)s->frame_size * sizeof(int16_t));
    s->quiet_frames = s->tail_frames + 2;
    align_clear(s);
    return 1;
}

void woi_echo_output_epoch(void *state) {
    WoiEcho *s = (WoiEcho *)state;
    if (!s) return;
    // Audio from the next rendered sample on is placed with a new, unknown
    // clock offset. See woi_echo_process for what happens then.
    s->awaiting = 1;
}

int woi_echo_alignment(void *state) {
    WoiEcho *s = (WoiEcho *)state;
    if (!s) return -1;
    if (s->late) return -2;
    return s->locked ? s->lag : -1;
}

int woi_echo_process(void *state, const int16_t *mic, const int16_t *reference, int16_t *out, int count) {
    WoiEcho *s = (WoiEcho *)state;
    // The caller must submit whole frames. Reject invalid input before any
    // state/output mutation; never return an undelayed raw trailing fragment.
    if (!s || count < 0 || count % s->frame_size != 0) return -1;
    if (count == 0) return 0;
    if (!mic || !reference || !out) return -1;
    int off = 0;
    for (; off + s->frame_size <= count; off += s->frame_size) {
        int has_reference = 0, raw_reference = 0;
        for (int i = 0; i < s->frame_size; ++i) {
            const int at = (int)((s->total + i) & ALIGN_MASK);
            s->mic_history[at] = mic[off + i];
            s->reference_history[at] = reference[off + i];
            raw_reference |= reference[off + i] != 0;
        }
        s->total += s->frame_size;
        if (s->awaiting && raw_reference) {
            // First audio of a hinted epoch. Adapting at the previous offset
            // would unlearn the room within a few frames, so the filter gets
            // no reference until the new offset is measured (or, when the
            // echo is too quiet to measure, for at most half a second). The
            // echo passes meanwhile, then the learned filter applies at once.
            s->awaiting = 0;
            s->epoch_start = s->total - s->frame_size;
            s->candidate_count = 0;
            s->hold = 1;
            s->hold_deadline = s->epoch_start + s->sample_rate / 2;
            s->next_estimate = s->epoch_start + s->sample_rate / 16;
        }
        if (s->total >= s->next_estimate) {
            const long long age = s->total - s->epoch_start;
            s->next_estimate = s->total + (s->hold ? s->sample_rate / 40 :
                                           age <= s->sample_rate ? s->sample_rate / 10 : s->sample_rate / 2);
            // Nothing to measure while the render side is silent.
            if (raw_reference || s->quiet_frames == 0) align_estimate(s);
        }
        if (s->hold && s->total >= s->hold_deadline) s->hold = 0;
        const long long first = s->total - s->frame_size - s->delay;
        for (int i = 0; i < s->frame_size; ++i) {
            const int16_t v = s->hold || first + i < 0 ? 0 : s->reference_history[(int)((first + i) & ALIGN_MASK)];
            s->aligned_reference[i] = v;
            has_reference |= v != 0;
        }
        // The undelayed reference counts too: its echo may arrive before the
        // aligned copy when a new epoch's offset has not been measured yet.
        if (has_reference || raw_reference) s->quiet_frames = 0;
        else if (s->quiet_frames < s->tail_frames + 2) ++s->quiet_frames;
        speex_echo_cancellation(s->echo, mic + off, s->aligned_reference, out + off);
        speex_preprocess_run(s->preprocess, out + off);
        // With no render reference for an entire echo tail, suppressing speech
        // serves no purpose. Preserve it exactly, using the same one-frame
        // latency as Speex's overlap/add output so turn boundaries never skip
        // or repeat samples. Keep clocking the filter for the next reply.
        if (s->quiet_frames >= s->tail_frames + 2)
            memcpy(out + off, s->delayed_mic, (size_t)s->frame_size * sizeof(int16_t));
        memcpy(s->delayed_mic, mic + off, (size_t)s->frame_size * sizeof(int16_t));
    }
    return count;
}
