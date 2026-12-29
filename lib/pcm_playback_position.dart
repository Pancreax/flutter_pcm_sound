/// Ties a frame of the fed audio to the moment it is heard.
class PcmPlaybackPosition {
  /// Index of the frame among all the frames fed since the output was set up, whether they were
  /// played or dropped: the first frame of a feed is the sum of the lengths of the feeds before it.
  final int frame;

  /// When [frame] leaves the output, on the clock [DateTime.now] reads. Usually a few milliseconds
  /// ahead, since the audio is rendered before it is heard. As good as the output latency the browser
  /// reports, which can fall short of a Bluetooth device's.
  final DateTime soundsAt;

  /// Whether audio plays from [frame] on. False when the sound stopped there: the queue ran out or was
  /// cleared, or the browser suspended the output.
  final bool isPlaying;

  const PcmPlaybackPosition({
    required this.frame,
    required this.soundsAt,
    required this.isPlaying,
  });

  @override
  String toString() =>
      'PcmPlaybackPosition(frame: $frame, soundsAt: $soundsAt, isPlaying: $isPlaying)';
}
