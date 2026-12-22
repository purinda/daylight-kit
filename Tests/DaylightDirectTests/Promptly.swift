import Testing

/// Runs `body`, which waits for one end to hear that the other closed the
/// connection. Fails if it heard only because the connection ended by
/// itself, as one that nobody closes does after thirty quiet seconds.
func promptly<Value>(sourceLocation: SourceLocation = #_sourceLocation,
                     _ body: () async throws -> Value) async rethrows -> Value {
    let start = ContinuousClock.now
    let value = try await body()
    #expect(start.duration(to: .now) < .seconds(15), sourceLocation: sourceLocation)
    return value
}
