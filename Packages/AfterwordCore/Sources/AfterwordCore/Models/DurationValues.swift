extension Duration {
    public var seconds: Double { self / .seconds(1) }
    /// Rounded to the nearest.
    public var milliseconds: Int { Int((self / .milliseconds(1)).rounded()) }
}
