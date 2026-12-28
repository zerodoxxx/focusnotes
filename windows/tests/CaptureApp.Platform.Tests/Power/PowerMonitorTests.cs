using System;
using System.Collections.Generic;
using CaptureApp.Platform.Power;
using Xunit;

namespace CaptureApp.Platform.Tests.Power;

public sealed class PowerMonitorTests
{
    [Fact]
    public void ImageEmbeddingGateRequiresAcAndBatterySaverOff()
    {
        var source = new FakePowerSource(isOnAc: false);
        using var monitor = new PowerMonitor(source);
        var changes = new List<bool>();
        monitor.ImageEmbeddingAllowedChanged += (_, allowed) => changes.Add(allowed);
        Assert.False(monitor.IsImageEmbeddingAllowed);
        source.SetPower(isOnAc: true, isBatterySaverOn: false);
        Assert.True(monitor.IsImageEmbeddingAllowed);
        source.SetPower(isOnAc: true, isBatterySaverOn: true);
        Assert.False(monitor.IsImageEmbeddingAllowed);
        source.SetPower(isOnAc: false, isBatterySaverOn: true);
        Assert.False(monitor.IsImageEmbeddingAllowed);
        Assert.Equal(new[] { true, false }, changes);
    }

    [Fact]
    public void SuspendAndResumeEventsPassThroughThePowerSource()
    {
        var source = new FakePowerSource();
        using var monitor = new PowerMonitor(source);
        var suspendCount = 0;
        var resumeCount = 0;
        monitor.Suspending += (_, _) => suspendCount++;
        monitor.Resumed += (_, _) => resumeCount++;

        source.SignalSuspending();
        source.SignalResumed();

        Assert.Equal(1, suspendCount);
        Assert.Equal(1, resumeCount);
    }
}
