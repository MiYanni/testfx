using System;
using System.IO;
using System.Runtime.CompilerServices;
using System.Threading;

using Microsoft.VisualStudio.TestTools.UnitTesting;

internal static class OriginalConsole
{
    // Captured before MSTest installs its console routers, like a logger that keeps a reference to Console.Out.
    public static TextWriter Out = null!;

    [ModuleInitializer]
    internal static void Capture() => Out = Console.Out;

    // Progress goes to a file: a deadlocked console cannot report anything.
    public static void Status(string message)
    {
        string? path = Environment.GetEnvironmentVariable("SCENARIO_STATUS_FILE");
        if (path is not null)
        {
            File.AppendAllText(path, $"{DateTime.UtcNow:O} {message}{Environment.NewLine}");
        }
    }

    // Holds the original writer's lock on another thread, as a thread writing through it would.
    public static Thread HoldOriginalWriter(int milliseconds)
    {
        using var held = new ManualResetEventSlim();
        var holder = new Thread(() =>
        {
            lock (Out)
            {
                held.Set();
                Thread.Sleep(milliseconds);
            }
        })
        {
            IsBackground = true,
        };
        holder.Start();
        held.Wait();
        return holder;
    }
}

[TestClass]
public class ContentionTests
{
    [TestMethod]
    public void OriginalAndCurrentConsoleWritersDoNotDeadlock()
    {
        Assert.AreNotSame(OriginalConsole.Out, Console.Out, "MSTest should have replaced Console.Out with its router.");
        OriginalConsole.Status("test-started");

        const int Iterations = 20000;
        int originalWrites = 0;
        int currentWrites = 0;
        using var start = new ManualResetEventSlim();

        // On Unix, a write through the original writer holds its lock and then locks the current Console.Out in the
        // console stream. A write through Console.Out holds that lock and then reaches the router, which forwards to
        // the original writer: the two threads take the same two locks in opposite orders.
        var original = new Thread(() =>
        {
            start.Wait();
            for (int i = 0; i < Iterations; i++)
            {
                OriginalConsole.Out.Write('o');
                Interlocked.Increment(ref originalWrites);
            }
        })
        {
            IsBackground = true,
        };
        var current = new Thread(() =>
        {
            start.Wait();
            for (int i = 0; i < Iterations; i++)
            {
                Console.Out.Write('c');
                Interlocked.Increment(ref currentWrites);
            }
        })
        {
            IsBackground = true,
        };

        original.Start();
        current.Start();
        start.Set();

        bool originalFinished = original.Join(TimeSpan.FromSeconds(60));
        bool currentFinished = current.Join(TimeSpan.FromSeconds(60));
        OriginalConsole.Status($"threads-joined original={originalFinished}:{Volatile.Read(ref originalWrites)} current={currentFinished}:{Volatile.Read(ref currentWrites)}");
        Assert.IsTrue(originalFinished && currentFinished, $"Console writers deadlocked: original={originalWrites}, current={currentWrites}.");

        Console.WriteLine();

        // The test's last output is written while the original writer is busy.
        Thread holder = OriginalConsole.HoldOriginalWriter(500);
        Console.WriteLine("SCENARIO_FINAL_TEST_MARKER");
        OriginalConsole.Status("final-test-marker-written");
        holder.Join();
    }

    [AssemblyCleanup]
    public static void WriteExitMarker()
    {
        // The run's last output is written while the original writer is busy, just before the host exits normally.
        OriginalConsole.HoldOriginalWriter(1000);
        Console.WriteLine("SCENARIO_FINAL_EXIT_MARKER");
        OriginalConsole.Status("exit-marker-written");
    }
}