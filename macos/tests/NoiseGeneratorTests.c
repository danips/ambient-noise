#include "../NoiseGenerator.h"

#include <assert.h>
#include <math.h>
#include <stdio.h>
#include <string.h>

static void TestBlockBoundaries(NoisePreset preset)
{
    enum { Frames = 4096, FirstBlock = 137 };
    float wholeLeft[Frames], wholeRight[Frames], splitLeft[Frames], splitRight[Frames];
    NoiseGenerator whole, split;
    NoiseGeneratorInit(&whole, preset, 42);
    NoiseGeneratorInit(&split, preset, 42);
    NoiseGeneratorRender(&whole, wholeLeft, wholeRight, Frames);
    NoiseGeneratorRender(&split, splitLeft, splitRight, FirstBlock);
    NoiseGeneratorRender(&split, splitLeft + FirstBlock, splitRight + FirstBlock, Frames - FirstBlock);
    assert(wholeLeft[0] == 0 && wholeRight[0] == 0);
    assert(memcmp(wholeLeft, splitLeft, sizeof(wholeLeft)) == 0);
    assert(memcmp(wholeRight, splitRight, sizeof(wholeRight)) == 0);
}

static void TestStereoLevels(NoisePreset preset)
{
    enum { Frames = 441, Blocks = 600 };
    float left[Frames], right[Frames];
    NoiseGenerator generator;
    NoiseGeneratorInit(&generator, preset, 0);
    double leftPower = 0, rightPower = 0, product = 0;
    for (int block = 0; block < Blocks; ++block) {
        NoiseGeneratorRender(&generator, left, right, Frames);
        for (int i = 0; i < Frames; ++i) {
            assert(isfinite(left[i]) && fabsf(left[i]) < 1);
            assert(isfinite(right[i]) && fabsf(right[i]) < 1);
            leftPower += (double)left[i] * left[i];
            rightPower += (double)right[i] * right[i];
            product += (double)left[i] * right[i];
        }
    }
    double leftRms = sqrt(leftPower / (Frames * Blocks));
    double rightRms = sqrt(rightPower / (Frames * Blocks));
    double minRms = preset == NoiseSoftRush ? 0.070 : 0.049;
    double maxRms = preset == NoiseSoftRush ? 0.077 : 0.062;
    assert(leftRms > minRms && leftRms < maxRms);
    assert(rightRms > minRms && rightRms < maxRms);
    assert(fabs(product / sqrt(leftPower * rightPower)) < 0.08);
}

int main(void)
{
    for (NoisePreset preset = NoiseSoftRush; preset < NoisePresetCount; ++preset) {
        TestBlockBoundaries(preset);
        TestStereoLevels(preset);
    }
    puts("All seven noise presets passed the block boundary and stereo level tests.");
    return 0;
}
