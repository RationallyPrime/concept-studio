import ShotsMedia

extension SceneCrop {
    /// The middle of the picture, `zoom` times closer.
    static func centered(zoom: Double) -> SceneCrop {
        let span = 1 / zoom
        return SceneCrop(x: (1 - span) / 2, y: (1 - span) / 2, width: span, height: span)
    }
}
