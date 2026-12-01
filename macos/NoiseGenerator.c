#include "NoiseGenerator.h"

#include <math.h>

enum { FadeFrames = NoiseSampleRate / 100, PinkRows = 12 };

typedef struct {
    double b0;
    double b1;
    double b2;
    double a1;
    double a2;
} Biquad;

// The Cinnamon preset's low shelf, peak, high shelf, and low-pass at 44.1 kHz.
static const Biquad SoftRushFilters[] = {
    {0.99808537431912, -1.98962764019353, 0.99155531337283, -1.98961777702562, 0.98965055085986},
    {1.05651754797889, -1.96122914081756, 0.90556484817821, -1.96122914081756, 0.96208239615709},
    {0.15524050340081, -0.17820128260355, 0.05319103000763, -1.66860040174071, 0.69883065254560},
    {0.07677694692610,  0.15355389385219, 0.07677694692610, -1.07791713656267, 0.38502492426705},
};

static float Uniform(NoiseChannel *channel)
{
    uint64_t value = channel->random;
    value ^= value >> 12;
    value ^= value << 25;
    value ^= value >> 27;
    channel->random = value;
    value *= UINT64_C(0x2545f4914f6cdd1d);
    return (float)(value >> 40) * (1.0f / 8388608.0f) - 1.0f;
}

static float Gaussian(NoiseChannel *channel)
{
    if (channel->hasGaussian) {
        channel->hasGaussian = false;
        return channel->nextGaussian;
    }

    float first, second, radius;
    do {
        first = Uniform(channel);
        second = Uniform(channel);
        radius = first * first + second * second;
    } while (radius >= 1.0f || radius == 0.0f);

    float gain = sqrtf(-2.0f * logf(radius) / radius);
    channel->nextGaussian = second * gain;
    channel->hasGaussian = true;
    return first * gain;
}

static float Pink(NoiseChannel *channel)
{
    // Voss–McCartney updates one row at a time, with slower rows supplying the bass.
    channel->pinkCounter = (channel->pinkCounter + 1) & ((1u << PinkRows) - 1);
    if (channel->pinkCounter) {
        int row = __builtin_ctz(channel->pinkCounter);
        float sample = Uniform(channel);
        channel->pinkSum += sample - channel->pinkRows[row];
        channel->pinkRows[row] = sample;
    }
    return channel->pinkSum + Uniform(channel);
}

static float SoftRush(NoiseChannel *channel)
{
    // Uniform noise scaled by √3 has unit variance, and the filters make the output close to Gaussian.
    double input = 0.142 * 1.7320508075688772 * Uniform(channel);
    for (unsigned int i = 0; i < sizeof(SoftRushFilters) / sizeof(SoftRushFilters[0]); ++i) {
        const Biquad *filter = &SoftRushFilters[i];
        NoiseFilterState *state = &channel->softRushFilters[i];
        double output = filter->b0 * input + state->previous1;
        state->previous1 = filter->b1 * input - filter->a1 * output + state->previous2;
        state->previous2 = filter->b2 * input - filter->a2 * output;
        input = output;
    }
    return (float)input;
}

static float NextSample(NoisePreset preset, NoiseChannel *channel)
{
    switch (preset) {
        case NoiseBrown:
            channel->previous += 0.02f * (Uniform(channel) - channel->previous);
            return 0.97f * channel->previous;
        case NoisePink:
            return 0.027f * Pink(channel);
        case NoiseWhite:
            return 0.097f * Uniform(channel);
        case NoiseGaussian:
            return 0.056f * Gaussian(channel);
        case NoiseBlue:
        case NoiseViolet: {
            float value = preset == NoiseBlue ? Pink(channel) : Uniform(channel);
            float previous = channel->previous;
            channel->previous = value;
            return (preset == NoiseBlue ? 0.049f : 0.069f) * (value - previous);
        }
        case NoiseSoftRush:
        case NoisePresetCount:
            return SoftRush(channel);
    }
    return 0;
}

void NoiseGeneratorInit(NoiseGenerator *generator, NoisePreset preset, uint64_t seed)
{
    *generator = (NoiseGenerator){
        .preset = (unsigned int)preset < NoisePresetCount ? preset : NoiseSoftRush,
        .left = {.random = seed ? seed : UINT64_C(0x6c07896525538767)},
        .right = {.random = seed ^ UINT64_C(0x9e3779b97f4a7c15)},
        .fadeFramesRemaining = FadeFrames,
    };
    if (!generator->right.random)
        generator->right.random = UINT64_C(0xb5ad4eceda1ce2a9);
}

// Inlining NextSample with a constant preset gives each preset its own loop, without a per-sample switch.
static inline __attribute__((always_inline)) void RenderFrames(NoisePreset preset, NoiseGenerator *generator,
                                                               float *left, float *right, uint32_t frames)
{
    for (uint32_t i = 0; i < frames; ++i) {
        left[i] = NextSample(preset, &generator->left);
        right[i] = NextSample(preset, &generator->right);
    }
}

void NoiseGeneratorRender(NoiseGenerator *generator, float *left, float *right, uint32_t frames)
{
    uint32_t faded = 0;
    for (; faded < frames && generator->fadeFramesRemaining; ++faded) {
        float gain = (float)(FadeFrames - generator->fadeFramesRemaining) / FadeFrames;
        --generator->fadeFramesRemaining;
        left[faded] = gain * NextSample(generator->preset, &generator->left);
        right[faded] = gain * NextSample(generator->preset, &generator->right);
    }
    left += faded;
    right += faded;
    frames -= faded;
    switch (generator->preset) {
        case NoiseBrown: RenderFrames(NoiseBrown, generator, left, right, frames); break;
        case NoisePink: RenderFrames(NoisePink, generator, left, right, frames); break;
        case NoiseWhite: RenderFrames(NoiseWhite, generator, left, right, frames); break;
        case NoiseGaussian: RenderFrames(NoiseGaussian, generator, left, right, frames); break;
        case NoiseBlue: RenderFrames(NoiseBlue, generator, left, right, frames); break;
        case NoiseViolet: RenderFrames(NoiseViolet, generator, left, right, frames); break;
        case NoiseSoftRush:
        case NoisePresetCount: RenderFrames(NoiseSoftRush, generator, left, right, frames); break;
    }
}
