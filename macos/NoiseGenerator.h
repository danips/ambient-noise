#ifndef NOISE_GENERATOR_H
#define NOISE_GENERATOR_H

#include <stdbool.h>
#include <stdint.h>

enum { NoiseSampleRate = 44100 };

typedef enum {
    NoiseSoftRush,
    NoiseBrown,
    NoisePink,
    NoiseWhite,
    NoiseGaussian,
    NoiseBlue,
    NoiseViolet,
    NoisePresetCount
} NoisePreset;

typedef struct {
    double previous1;
    double previous2;
} NoiseFilterState;

typedef struct {
    uint64_t random;
    bool hasGaussian;
    float nextGaussian;
    float previous;
    float pinkSum;
    float pinkRows[12];
    unsigned int pinkCounter;
    NoiseFilterState softRushFilters[4];
} NoiseChannel;

typedef struct {
    NoisePreset preset;
    NoiseChannel left;
    NoiseChannel right;
    uint32_t fadeFramesRemaining;
} NoiseGenerator;

void NoiseGeneratorInit(NoiseGenerator *generator, NoisePreset preset, uint64_t seed);
void NoiseGeneratorRender(NoiseGenerator *generator, float *left, float *right, uint32_t frames);

#endif
