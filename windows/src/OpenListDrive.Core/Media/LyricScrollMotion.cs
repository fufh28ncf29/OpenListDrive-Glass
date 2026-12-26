// SPDX-License-Identifier: GPL-3.0-only
// Adapted from jayfunc/BetterLyrics, dad48ab9af30cbd59cd7f6908031978811963fb2
// src/BetterLyrics.DotNet/BetterLyrics.Core/Helpers/ValueTransition.cs
// Glass changes: single numeric target, no keyframe queue, reuse velocity on retarget.
// Copyright BetterLyrics contributors. See THIRD_PARTY_LICENSES/BetterLyrics/LICENSE.
namespace OpenListDrive.Core.Media;

public sealed class LyricScrollMotion
{
    public double Value { get; private set; }
    public double Velocity { get; private set; }
    public double TargetValue { get; private set; }
    public bool IsTransitioning { get; private set; }
    private const double _stepDuration = 0.42;

    public void Move(double current, double target)
    {
        if (!IsTransitioning) Velocity = 0;
        Value = current;
        TargetValue = target;
        IsTransitioning = true;
    }

    public void Stop()
    {
        IsTransitioning = false;
        Velocity = 0;
    }

    public void Update(double seconds)
    {
        if (!IsTransitioning || seconds <= 0 || !double.IsFinite(seconds)) return;
        // Reference: Apple Music-like critically damped spring physics
        // Note: This algorithm is a collaborative open-source evolution. It was initially inspired by
        // earlier versions of BetterLyrics, mathematically enhanced by Johnwikix in original-sound-hq-player,
        // and has now been ported back to BetterLyrics.
        // Ported back from: https://github.com/Johnwikix/original-sound-hq-player/blob/201e424e05cf56ad2679abab7f9bd8841f7ca887/External/AnimatedWin2dControls/AnimatedWin2dControls/Controls/AnimatedLyricsLineControl/Advance/Animation/LyricScrollMotion.cs
        double omega = 7.0 / Math.Max(0.01, _stepDuration);
        double target = TargetValue;
        double current = Value;

        double displacement = current - target;
        double coefficient = Velocity + omega * displacement;
        double decay = Math.Exp(-omega * seconds);

        double newValue = target + (displacement + coefficient * seconds) * decay;
        Velocity = (Velocity - omega * coefficient * seconds) * decay;

        Value = newValue;

        if (Math.Abs(newValue - target) < 0.01 && Math.Abs(Velocity) < 0.01)
        {
            Value = TargetValue;
            Velocity = 0;
            IsTransitioning = false;
        }
    }
}
