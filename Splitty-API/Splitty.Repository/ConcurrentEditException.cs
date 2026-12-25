namespace Splitty.Repository;

/// <summary>
/// An expense's <c>Version</c> moved, or a recurring expense added an expense, was edited or was
/// deleted, between the read and the save: another write won the race. Nothing of this save is
/// kept.
/// </summary>
public sealed class ConcurrentEditException(Exception? inner = null)
    : Exception("The expense changed while this edit was being saved.", inner);
