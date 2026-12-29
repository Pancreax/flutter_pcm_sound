// ignore_for_file: avoid_print

import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:math';
import 'dart:typed_data';
import 'package:flutter_pcm_sound/flutter_pcm_sound_platform_interface.dart';
import 'package:flutter_pcm_sound/pcm_array_int16.dart';
import 'package:flutter_pcm_sound/pcm_playback_position.dart';
import 'package:flutter_web_plugins/flutter_web_plugins.dart';
import 'package:web/web.dart';

// JS interop types
@JS('AudioContext')
external JSFunction get _audioContextConstructor;

@JS('AudioWorkletNode')
external JSFunction get _audioWorkletNodeConstructor;

@JS('Blob')
external JSFunction get _blobConstructor;

@JS('URL.createObjectURL')
external String _createObjectURL(JSObject blob);

@JS('URL.revokeObjectURL')
external void _revokeObjectURL(String url);

// Extension types
extension type AudioContext._(JSObject _) implements JSObject {
  external factory AudioContext({int? sampleRate});
  external AudioWorklet get audioWorklet;
  external JSAny get destination;
  external JSString get state;
  external JSFunction get resume;
  external JSFunction get close;
  external double get currentTime;
  external double? get baseLatency;
  external double? get outputLatency;
  external AudioTimestamp getOutputTimestamp();
  external set onstatechange(JSFunction? callback);
}

extension type AudioWorklet._(JSObject _) implements JSObject {
  external JSPromise addModule(String moduleURL);
}

extension type AudioWorkletNode._(JSObject _) implements JSObject {
  external factory AudioWorkletNode(
    AudioContext context,
    String name,
    JSObject options,
  );
  external MessagePort get port;
  external void connect(JSAny destination);
  external void disconnect();
}

extension type MessagePort._(JSObject _) implements JSObject {
  external void postMessage(JSAny message, [JSArray? transfer]);
  external set onmessage(JSFunction? callback);
}

/// Web implementation of the flutter_pcm_sound plugin.
class FlutterPcmSoundWeb extends FlutterPcmSoundPlatform {
  static void registerWith(Registrar registrar) {
    FlutterPcmSoundPlatform.instance = FlutterPcmSoundWeb();
  }

  AudioContext? _audioContext;
  AudioWorkletNode? _workletNode;
  Function(int)? _onFeedCallback;
  void Function(PcmPlaybackPosition)? _onPositionCallback;

  /// The last position the worklet reported, on the context's own clock.
  ({int frame, double contextTime, bool isPlaying})? _lastPosition;
  LogLevel _logLevel = LogLevel.standard;
  bool _isInitialized = false;
  Completer<void>? _setupCompleter;
  bool get isReady => _audioContext?.state.toDart == 'running';
  int? _pendingSampleRate;
  int? _pendingChannelCount;
  double _volume = 1.0;

  /// Samples posted to the current worklet, the count its requests for more are checked against.
  int _postedSamples = 0;

  @override
  Future<void> setLogLevel(LogLevel level) async {
    _logLevel = level;
    _log('Log level set to: $level');

    // Update worklet log level if already initialized
    if (_workletNode != null) {
      final configMessage = _createMessageData('config', {
        'logLevel': _logLevel.index,
      });
      _workletNode!.port.postMessage(configMessage);
    }
  }

  @override
  Future<void> resumeAudioContext() async {
    if (!_isInitialized) {
      throw Exception('PCM Sound not initialized');
    }

    try {
      // Initialize context if needed
      if (_audioContext == null) {
        await _initializeAudioContext();
      }

      if (_audioContext!.state.toDart != 'running') {
        final resumeFunc = _audioContext!.resume;
        final jsThis = _audioContext as JSObject;
        await (resumeFunc.callAsFunction(jsThis) as JSPromise).toDart;
        _log('AudioContext resumed successfully');
      }
    } catch (e) {
      _log('Failed to resume AudioContext: $e', LogLevel.error);
      rethrow;
    }
  }

  @override
  Future<void> setup({
    required int sampleRate,
    required int channelCount,
    IosAudioCategory iosAudioCategory = IosAudioCategory.playback,
  }) async {
    if (_setupCompleter?.isCompleted == false) {
      return _setupCompleter!.future;
    }
    _setupCompleter = Completer<void>();

    try {
      _log(
        'Setting up PCM Sound with sample rate: $sampleRate, channel count: $channelCount',
      );

      // Store parameters for later initialization
      _pendingSampleRate = sampleRate;
      _pendingChannelCount = channelCount;
      _isInitialized = true;
      _setupCompleter?.complete();

      _log('PCM Sound setup completed');
    } catch (e) {
      _log('Failed to setup PCM Sound: $e', LogLevel.error);
      _setupCompleter?.completeError(e);
      await release();
      rethrow;
    }
  }

  Future<void> _initializeAudioContext() async {
    if (_isIOSBrowser()) {
      _log('Initializing on iOS WebKit-based browser');
      try {
        if (_audioContext == null) {
          final ctx = _audioContextConstructor.callAsConstructor(
            {
              'sampleRate': _pendingSampleRate,
              'latencyHint': 'playback',
            }.jsify(),
          );

          if (ctx == null) throw Exception('Failed to create AudioContext');
          _audioContext = ctx as AudioContext;

          // Force a user interaction before proceeding
          await _ensureUserGesture();

          // Initialize worklet with additional error handling
          await _initializeWorkletSafely(_pendingChannelCount!);
        }
      } catch (e) {
        _log('iOS AudioContext initialization failed: $e', LogLevel.error);
        rethrow;
      }
    } else {
      if (_audioContext == null) {
        final ctx = _audioContextConstructor.callAsConstructor(
          {'sampleRate': _pendingSampleRate}.jsify(),
        );
        if (ctx == null) throw Exception('Failed to create AudioContext');
        _audioContext = ctx as AudioContext;

        // Initialize worklet after creating context
        await _initializeWorklet(_pendingChannelCount!);
      }
    }
  }

  bool _isIOSBrowser() {
    final userAgent = window.navigator.userAgent.toLowerCase();
    return userAgent.contains('iphone') ||
        userAgent.contains('ipad') ||
        userAgent.contains('ipod');
  }

  Future<void> _ensureUserGesture() async {
    if (_audioContext?.state.toDart != 'running') {
      _log('Waiting for user gesture to enable audio...');
      // You might want to show UI here requesting user interaction
      final resumeFunc = _audioContext!.resume;
      final jsThis = _audioContext as JSObject;
      try {
        await (resumeFunc.callAsFunction(jsThis) as JSPromise).toDart;
      } catch (e) {
        _log('Resume failed: $e', LogLevel.error);
        rethrow;
      }
    }
  }

  Future<void> _initializeWorkletSafely(int channelCount) async {
    try {
      final processorCode = _generateProcessorCode();
      final blob = _createBlob(processorCode);
      final url = _createObjectURL(blob);

      try {
        final workletPromise = _audioContext!.audioWorklet.addModule(url);

        _log('Waiting for worklet module to load...');
        await workletPromise.toDart;
        _log('Worklet module loaded successfully');

        final options = _createWorkletOptions(channelCount);
        final node = _audioWorkletNodeConstructor.callAsConstructor(
          _audioContext,
          'pcm-player'.toJS,
          options,
        );

        if (node == null) throw Exception('Failed to create AudioWorkletNode');
        _workletNode = node as AudioWorkletNode;

        _setupMessageHandling();
        _workletNode!.connect(_audioContext!.destination);

        // Send initial config including log level
        final configMessage = _createMessageData('config', {
          'channelCount': channelCount,
          'logLevel': _logLevel.index,
          'volume': _volume,
        });
        _workletNode!.port.postMessage(configMessage);
      } finally {
        _revokeObjectURL(url);
      }
    } catch (e) {
      _log('Worklet initialization failed: $e', LogLevel.error);
      rethrow;
    }
  }

  Future<void> _initializeWorklet(int channelCount) async {
    final processorCode = _generateProcessorCode();
    final blob = _createBlob(processorCode);
    final url = _createObjectURL(blob);

    try {
      await _audioContext!.audioWorklet.addModule(url).toDart;

      final options = _createWorkletOptions(channelCount);
      final node = _audioWorkletNodeConstructor.callAsConstructor(
        _audioContext,
        'pcm-player'.toJS,
        options,
      );

      if (node == null) throw Exception('Failed to create AudioWorkletNode');
      _workletNode = node as AudioWorkletNode;

      _setupMessageHandling();
      _workletNode!.connect(_audioContext!.destination);

      final configMessage = _createMessageData('config', {
        'channelCount': channelCount,
        'logLevel': _logLevel.index,
        'volume': _volume,
      });
      _workletNode!.port.postMessage(configMessage);
    } finally {
      _revokeObjectURL(url);
    }
  }

  @override
  Future<void> feed(PcmArrayInt16 buffer) async {
    if (!_isInitialized || _workletNode == null) {
      throw Exception('PCM Sound not initialized');
    }

    if (_audioContext?.state.toDart != 'running') {
      _log(
        'Warning: AudioContext not running, audio may not play',
        LogLevel.error,
      );
    }

    final bufferLength = buffer.bytes.lengthInBytes;
    _log('Feeding $bufferLength bytes');

    if (bufferLength > 0) {
      try {
        // Get the raw buffer data
        final rawBuffer = buffer.bytes.buffer.asUint8List(
          buffer.bytes.offsetInBytes,
          buffer.bytes.lengthInBytes,
        );
        _log('Raw buffer created with ${rawBuffer.length} bytes');

        // Create ArrayBuffer for transfer
        final jsArray = Uint8List.fromList(rawBuffer);
        _log('Created transferable array with ${jsArray.length} bytes');

        // Debug: Log first few samples
        final sampleDebug = StringBuffer('First few samples: ');
        for (var i = 0; i < min(5, bufferLength ~/ 2); i++) {
          if (i > 0) sampleDebug.write(', ');
          sampleDebug.write(buffer.bytes.getInt16(i * 2, Endian.little));
        }
        _log(sampleDebug.toString());

        // Create message with buffer
        final message = _createMessageData('feed', {'buffer': jsArray.buffer});

        // Post message to worklet node
        _workletNode!.port.postMessage(message);
        _postedSamples += bufferLength ~/ 2;
      } catch (e, stack) {
        _log('Error in feed: $e\n$stack', LogLevel.error);
        rethrow;
      }
    } else {
      _log('Warning: Received empty buffer', LogLevel.error);
    }
  }

  @override
  Future<void> setFeedThreshold(int threshold) async {
    if (_workletNode == null) return;

    final message = _createMessageData('config', {'feedThreshold': threshold});

    _workletNode!.port.postMessage(message);
  }

  @override
  void setFeedCallback(Function(int)? callback) {
    _onFeedCallback = callback;
  }

  @override
  void setPositionCallback(void Function(PcmPlaybackPosition)? callback) {
    _onPositionCallback = callback;
  }

  @override
  Future<void> clearBuffer({bool force = false}) async {
    if (_workletNode == null) return;

    // Log that we're clearing with force
    _log(
      'Clear buffer command sent to worklet ${force ? "with FORCE flag" : "normally"}',
    );

    final message = _createMessageData('clear', {'force': force});
    _workletNode!.port.postMessage(message);
  }

  @override
  Future<void> release() async {
    if (_workletNode != null) {
      // A message already on its way must not be read against the next context.
      _workletNode!.port.onmessage = null;
      _workletNode!.disconnect();
      _workletNode = null;
      _lastPosition = null;
      _postedSamples = 0;
    }

    if (_audioContext != null) {
      _audioContext!.onstatechange = null;
      try {
        final closeFunc = _audioContext!.close;
        final jsThis = _audioContext as JSObject;
        await (closeFunc.callAsFunction(jsThis) as JSPromise).toDart;
      } catch (e) {
        _log('Error closing AudioContext: $e', LogLevel.error);
      }
      _audioContext = null;
    }

    _onFeedCallback = null;
    _onPositionCallback = null;
    _log('PCM Sound released');
  }

  // Private helper methods
  JSObject _createWorkletOptions(int channelCount) {
    return {
      'numberOfInputs': 0,
      'numberOfOutputs': 1,
      'outputChannelCount': [channelCount],
    }.jsify() as JSObject;
  }

  JSObject _createMessageData(String type, Map<String, dynamic> data) {
    return {'type': type, 'data': data}.jsify() as JSObject;
  }

  void _setupMessageHandling() {
    _audioContext!.onstatechange = ((JSAny _) => _onContextStateChange()).toJS;
    _workletNode!.port.onmessage = ((JSAny messageEvent) {
      try {
        final event = messageEvent as MessageEvent;
        // First convert to Map<Object?, Object?>
        final rawData = event.data.dartify() as Map<Object?, Object?>;

        // Then safely convert to Map<String, dynamic>
        final data = Map<String, dynamic>.fromEntries(
          rawData.entries.map(
            (entry) => MapEntry(entry.key?.toString() ?? '', entry.value),
          ),
        );

        //print('Received message: $data');

        // The worklet asks again on every block until it is fed. Requests made before the last feed
        // reached it are already answered: serving them too, after a freeze of this thread let them
        // pile up, would queue seconds of audio.
        if (data['type'] == 'needMore' &&
            _onFeedCallback != null &&
            (data['fedSamples'] as num) >= _postedSamples) {
          // Safely cast the remaining value
          final remaining = (data['remaining'] as num).toInt();
          _onFeedCallback!(remaining);
        } else if (data['type'] == 'position') {
          _reportPosition(
            frame: (data['frame'] as num).toInt(),
            contextTime: (data['contextTime'] as num).toDouble(),
            isPlaying: data['isPlaying'] as bool,
          );
        }
      } catch (e, stack) {
        _log('Error processing message: $e\n$stack', LogLevel.error);
      }
    }).toJS;
  }

  /// A report the worklet sent just before the output was suspended can arrive after it: nothing
  /// plays while the context is not running, whatever [isPlaying] says.
  void _reportPosition({required int frame, required double contextTime, required bool isPlaying}) {
    _lastPosition = (frame: frame, contextTime: contextTime, isPlaying: isPlaying);
    _onPositionCallback?.call(
      PcmPlaybackPosition(frame: frame, soundsAt: _soundsAt(contextTime), isPlaying: isPlaying && isReady),
    );
  }

  /// The browser can suspend the output on its own, as iOS does during a call. The worklet stops with
  /// it and reports nothing, so the silence, and the sound coming back, are reported from here.
  void _onContextStateChange() {
    final last = _lastPosition;
    if (last == null || !last.isPlaying) {
      return;
    }
    final contextTime = max(last.contextTime, _audioContext!.currentTime);
    _onPositionCallback?.call(
      PcmPlaybackPosition(
        frame: last.frame + ((contextTime - last.contextTime) * _pendingSampleRate!).round(),
        soundsAt: isReady ? _soundsAt(contextTime) : DateTime.now(),
        isPlaying: isReady,
      ),
    );
  }

  /// The wall-clock moment the audio rendered at [contextTime] leaves the output.
  ///
  /// Anchored on [DateTime.now] at every call rather than on `performance.timeOrigin`: each document
  /// has its own origin, and they drift apart when the machine sleeps between two page loads.
  DateTime _soundsAt(double contextTime) {
    final context = _audioContext!;
    final latency = context.outputLatency ?? context.baseLatency ?? 0;
    var millisecondsAhead = (contextTime - context.currentTime + latency) * 1000;
    final timestamp = context.getOutputTimestamp();
    // Zeroed by the browsers until the output has started. Only Chrome counts the latency in it: in
    // Firefox and Safari the moment above, which adds the latency they report apart, comes later.
    if (timestamp.performanceTime > 0) {
      millisecondsAhead = max(
        millisecondsAhead,
        timestamp.performanceTime - window.performance.now() + (contextTime - timestamp.contextTime) * 1000,
      );
    }
    return DateTime.now().add(Duration(microseconds: (millisecondsAhead * 1000).round()));
  }

  JSObject _createBlob(String content) {
    final array = [content].jsify() as JSArray;
    final options = {'type': 'text/javascript'}.jsify() as JSObject;
    return _blobConstructor.callAsConstructor(array, options);
  }

  String _generateProcessorCode() {
    return '''
class PCMPlayer extends AudioWorkletProcessor {
  constructor() {
    super();

    this.buffer = new Float32Array(0);
    this.channelCount = 1;
    this.feedThreshold = 4096;
    this.sampleCount = 0;
    this.isClearing = false;
    this.forceStop = false;
    this.clearingSampleCount = 0;
    this.samplesUntilClearingDone = 128; // Reduced for faster clearing (about 3ms)
    this.logLevel = 2; // Default to standard logging (LogLevel.standard.index)
    this.volume = 1.0; // Default volume
    this.fedSamples = 0; // Every sample received, dropped ones included
    this.bufferStarts = []; // First sample of each queued buffer yet to start playing
    this.isPlaying = false;

    // Log level constants matching Dart LogLevel enum
    this.LOG_NONE = 0;
    this.LOG_ERROR = 1;
    this.LOG_STANDARD = 2;
    this.LOG_VERBOSE = 3;

    // Helper function for conditional logging
    this.log = (message, level = this.LOG_STANDARD) => {
      if (level <= this.logLevel) {
        console.log(message);
      }
    };

    this.reportPosition = (sample, contextTime, isPlaying) => {
      this.isPlaying = isPlaying;
      this.port.postMessage({
        type: 'position',
        frame: sample / this.channelCount,
        contextTime,
        isPlaying
      });
    };

    // Reports, once, that the output went silent
    this.reportSilence = () => {
      if (this.isPlaying) {
        this.reportPosition(this.fedSamples - this.buffer.length, currentTime, false);
      }
    };

    this.log('PCMPlayer: Initialized from _generateProcessorCode');

    this.port.onmessage = (event) => {
      const {type, data} = event.data;
      this.log(`PCMPlayer: Received event of type: \${type}`);

      if (type === 'config') {
        this.log('PCMPlayer: Received config: ' + JSON.stringify(data));
        if (data.channelCount != null) {
          this.channelCount = data.channelCount;
        }
        if (data.feedThreshold != null) {
          this.feedThreshold = data.feedThreshold;
        }
        if (data.logLevel != null) {
          this.logLevel = data.logLevel;
        }
        if (data.volume != null) {
          this.volume = Math.max(0.0, Math.min(1.0, data.volume));
        }
      } else if (type === 'setVolume') {
        this.log('PCMPlayer: Setting volume to: ' + data.volume);
        this.volume = Math.max(0.0, Math.min(1.0, data.volume));
      } else if (type === 'clear') {
        this.log('PCMPlayer: Clearing buffer with priority: ' + (data.force ? 'HIGH' : 'normal'));
        this.isClearing = true;
        this.clearingSampleCount = 0;
        this.forceStop = data.force === true; // Set force flag if requested

        // Reported before the queue goes, while it still tells which sample the sound stopped at
        this.reportSilence();

        // Immediately clear buffer
        this.buffer = new Float32Array(0);
        this.bufferStarts = [];

        // Notify that buffer was cleared
        this.port.postMessage({
          type: 'bufferCleared',
          force: this.forceStop
        });
      } else if (type === 'feed') {
        const start = this.fedSamples;
        this.fedSamples += data.buffer.byteLength / 2;

        // Drop incoming audio during clearing state or force stop
        if (this.isClearing || this.forceStop) {
          this.log('PCMPlayer: Dropping feed during clear operation');
          return;
        }

        this.log('PCMPlayer: Received feed data of length: ' + data.buffer.byteLength);

        // Create DataView for proper byte handling
        const dataView = new DataView(data.buffer);
        const float32Data = new Float32Array(data.buffer.byteLength / 2);

        // Convert Int16 to Float32 with proper endianness
        for (let i = 0; i < float32Data.length; i++) {
          const int16Sample = dataView.getInt16(i * 2, true); // true = little-endian
          float32Data[i] = int16Sample / 32768.0;
        }

        // Create new buffer with combined data
        const newBuffer = new Float32Array(this.buffer.length + float32Data.length);
        newBuffer.set(this.buffer);
        newBuffer.set(float32Data, this.buffer.length);
        this.buffer = newBuffer;
        this.bufferStarts.push(start);
      }
    };
  }

  process(inputs, outputs) {
    const output = outputs[0];
    const channelCount = Math.min(output.length, this.channelCount);
    const samplesPerChannel = output[0].length;

    this.sampleCount += samplesPerChannel;

    // For immediate force stop, just output silence immediately
    if (this.forceStop) {
      this.reportSilence();
      for (let channel = 0; channel < channelCount; channel++) {
        output[channel].fill(0);
      }
      return true;
    }

    // Handle clearing state
    if (this.isClearing) {
      this.clearingSampleCount += samplesPerChannel;
      if (this.clearingSampleCount >= this.samplesUntilClearingDone) {
        this.log('PCMPlayer: Clearing state complete');
        this.isClearing = false;
        this.clearingSampleCount = 0;
      }

      // Output silence during clearing
      this.reportSilence();
      for (let channel = 0; channel < channelCount; channel++) {
        output[channel].fill(0);
      }
      return true;
    }

    // Request more data if buffer is running low
    if (this.buffer.length < this.feedThreshold) {
      this.port.postMessage({
        type: 'needMore',
        remaining: this.buffer.length,
        fedSamples: this.fedSamples
      });
    }

    // Output silence if buffer is empty
    if (this.buffer.length === 0) {
      this.reportSilence();
      for (let channel = 0; channel < channelCount; channel++) {
        output[channel].fill(0);
      }
      return true;
    }

    // Report every buffer that starts within this block, at the exact sample it starts on
    const position = this.fedSamples - this.buffer.length;
    while (this.bufferStarts.length > 0 && this.bufferStarts[0] < position + samplesPerChannel * channelCount) {
      const start = this.bufferStarts.shift();
      this.reportPosition(start, currentTime + (start - position) / channelCount / sampleRate, true);
    }

    // Process audio data
    let didOutput = false;
    for (let channel = 0; channel < channelCount; channel++) {
      const outputChannel = output[channel];

      if (this.buffer.length >= outputChannel.length) {
        const audioData = this.buffer.subarray(0, outputChannel.length);
        // Apply volume control
        for (let i = 0; i < audioData.length; i++) {
          outputChannel[i] = audioData[i] * this.volume;
        }
        this.buffer = this.buffer.subarray(outputChannel.length);
        didOutput = true;
      } else {
        // Apply volume control to remaining buffer
        for (let i = 0; i < this.buffer.length; i++) {
          outputChannel[i] = this.buffer[i] * this.volume;
        }
        outputChannel.fill(0, this.buffer.length);
        this.buffer = new Float32Array(0);
        didOutput = true;
      }
    }

    // Log output state periodically
    if (didOutput && this.sampleCount % (sampleRate / 10) === 0) {
      this.log('PCMPlayer: Audio output active: ' + JSON.stringify({
        remainingBuffer: this.buffer.length,
        didOutput,
        timestamp: currentTime,
        isClearing: this.isClearing
      }), this.LOG_VERBOSE);
    }

    return true;
  }
}

registerProcessor('pcm-player', PCMPlayer);
''';
  }

  @override
  Future<void> setVolume(double volume) async {
    _volume = volume.clamp(0.0, 1.0);
    
    if (_workletNode != null) {
      final message = _createMessageData('setVolume', {'volume': _volume});
      _workletNode!.port.postMessage(message);
    }
  }

  @override
  Future<double> getVolume() async {
    return _volume;
  }

  void _log(String message, [LogLevel level = LogLevel.standard]) {
    if (level.index <= _logLevel.index) {
      print('[PCM${level == LogLevel.error ? ' ERROR' : ''}] $message');
    }
  }
}
