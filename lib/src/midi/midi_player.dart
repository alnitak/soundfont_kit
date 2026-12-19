// ignore_for_file: experimental_member_use

import 'dart:async';

import 'package:flutter_soloud/flutter_soloud.dart';

import '../models/preset.dart';
import '../player/soundfont_player.dart';
import '../player/vst3/soundfont_vst3_manager.dart';
import 'chord_detector.dart';
import 'midi_channel_state.dart';
import 'midi_clock_slave.dart';
import 'midi_lyrics.dart';
import 'midi_models.dart';
import 'midi_timeline.dart';

/// Event type emitted during live MIDI playback.
enum MidiPlaybackEventType {
  /// A MIDI note-on event was triggered.
  noteOn,

  /// A MIDI note-off event was triggered.
  noteOff,

  /// A MIDI program (patch) change occurred on a channel.
  programChange,

  /// A MIDI control change (CC) message was processed on a channel.
  controlChange,

  /// A MIDI pitch bend message was processed on a channel.
  pitchBend,

  /// A tempo change (`SetTempoEvent`) occurred in the timeline.
  tempoChange,

  /// A synchronized lyric syllable (`LyricEvent`) was reached.
  lyric,

  /// A new musical chord was detected from the active melodic notes.
  chord,

  /// Playback state changed (play, pause, or stop).
  stateChange,

  /// The playback position was seeked to a new timestamp.
  seek,
}

/// Information packet emitted when an event occurs during MIDI playback.
class MidiPlaybackEvent {
  /// The category of playback event.
  final MidiPlaybackEventType type;

  /// The 0-based MIDI channel (`0..15`) associated with this event.
  final int channel;

  /// The MIDI key number (`0..127`) for note events.
  final int note;

  /// The MIDI velocity (`0..127`) for note events.
  final int velocity;

  /// The new program number (`0..127`) for [MidiPlaybackEventType.programChange] events.
  final int? program;

  /// The MIDI CC controller number (`0..127`) for [MidiPlaybackEventType.controlChange] events.
  final int? controller;

  /// The controller or pitch-bend value for CC and pitch-bend events.
  final int? value;

  /// The new tempo in Beats Per Minute for [MidiPlaybackEventType.tempoChange] events.
  final double? bpm;

  /// Lyric syllable or detected chord name for [MidiPlaybackEventType.lyric] and [MidiPlaybackEventType.chord] events.
  final String? text;

  /// The timeline position at which this event occurred.
  final Duration timestamp;

  /// Creates a [MidiPlaybackEvent].
  const MidiPlaybackEvent({
    required this.type,
    this.channel = 0,
    this.note = 0,
    this.velocity = 0,
    this.program,
    this.controller,
    this.value,
    this.bpm,
    this.text,
    required this.timestamp,
  });

  @override
  String toString() =>
      'MidiPlaybackEvent($type, ch: $channel, note: $note, vel: $velocity, text: $text, t: ${timestamp.inMilliseconds}ms)';
}

/// Comprehensive MIDI file sequencer and player backed by a [SoundFontPlayer].
class MidiPlayer {
  /// The underlying [SoundFontPlayer] responsible for audio synthesis.
  final SoundFontPlayer player;

  /// Optional [SoundFontVst3Manager] for desktop VST3 Effects and Instruments.
  final SoundFontVst3Manager vst3Manager;

  /// The active parsed MIDI timeline.
  MidiTimeline? _timeline;

  /// Active channel states for all 16 MIDI channels.
  final List<MidiChannelState> channels = List.generate(
    16,
    (i) => MidiChannelState(channel: i),
  );

  /// Global preset override. When set, all MIDI channels play through this preset.
  Preset? forcedPresetOverride;

  /// Optional global multi-timbral VST3 Virtual Instrument (such as HALion Sonic)
  /// shared across all 16 MIDI channels (unless a channel has its own override).
  Vst3InstrumentPlugin? globalVst3Instrument;

  /// Display name of the assigned [globalVst3Instrument], if any.
  String? globalVst3InstrumentName;

  SoundHandle? _globalVst3PlayHandle;

  /// Global semitone transposition offset applied to all non-percussion channels (default 0).
  int transpose = 0;

  /// Optional region loop start boundary. When set with [looping], playback loops from here.
  Duration? loopStart;

  /// Optional region loop end boundary. When reached with [looping], playback wraps to [loopStart].
  Duration? loopEnd;

  double? _overrideBpm;

  /// Fixed tempo override in BPM. When non-null, overrides the song's tempo map.
  double? get overrideBpm => _overrideBpm;
  set overrideBpm(double? value) {
    if (_overrideBpm == value) return;
    _reanchorPlaybackClock();
    _overrideBpm = value;
    _syncVst3Transport();
  }

  /// Built-in MIDI Clock Slave (`0xF8`, `0xFA`, `0xFB`, `0xFC`, `0xF2`) receiver.
  late final MidiClockSlave midiClock = MidiClockSlave(
    onStateChanged: _onMidiClockStateChanged,
  );

  bool _externalClockSync = false;
  double? _externalClockBpm;

  /// Whether playback transport and tempo follow external MIDI clock bytes fed
  /// into [midiClock] (or via [feedMidiClockByte] / [feedMidiClockBytes]).
  bool get externalClockSync => _externalClockSync;
  set externalClockSync(bool value) {
    if (_externalClockSync == value) return;
    _reanchorPlaybackClock();
    _externalClockSync = value;
    _externalClockBpm = value ? midiClock.bpm : null;
    _syncVst3Transport();
    if (_timeline != null) {
      _eventController.add(
        MidiPlaybackEvent(
          type: MidiPlaybackEventType.tempoChange,
          bpm: currentBpm,
          timestamp: _position,
        ),
      );
    }
  }

  /// Feeds a single raw MIDI clock/transport byte (`0xF8`, `0xFA`, `0xFB`,
  /// `0xFC`, or `0xF2 <lsb> <msb>`) into [midiClock] and enables
  /// [externalClockSync].
  void feedMidiClockByte(int byte, {int? timestampUs}) {
    if (!_externalClockSync) {
      externalClockSync = true;
    }
    midiClock.feedByte(byte, timestampUs: timestampUs);
  }

  /// Feeds raw MIDI clock/transport bytes into [midiClock] and enables
  /// [externalClockSync].
  void feedMidiClockBytes(Iterable<int> bytes, {int? timestampUs}) {
    if (!_externalClockSync) {
      externalClockSync = true;
    }
    midiClock.feedBytes(bytes, timestampUs: timestampUs);
  }

  /// Set of 0-based track indices that are muted.
  final Set<int> _mutedTracks = {};

  /// Set of 0-based track indices that are soloed.
  final Set<int> _soloTracks = {};

  double _speedMultiplier = 1.0;

  /// Playback speed multiplier (e.g. 0.5 for half-speed, 2.0 for double-speed).
  double get speedMultiplier => _speedMultiplier;
  set speedMultiplier(double value) {
    final clamped = value.clamp(0.1, 10.0);
    if ((clamped - _speedMultiplier).abs() < 0.0001) return;

    // Re-anchor the wall clock baseline to the exact current virtual position
    // before applying the new speed multiplier, preventing sudden timeline jumps.
    _reanchorPlaybackClock();
    _speedMultiplier = clamped;
  }

  double _computeEffectiveSpeed() {
    if (_timeline == null) return _speedMultiplier;
    final curBpm = _timeline!.tempoMap.getBpmAtTick(
      _timeline!.tempoMap.durationToTick(_position),
    );
    final activeOverrideBpm = _externalClockSync
        ? (_externalClockBpm ?? midiClock.bpm)
        : _overrideBpm;
    final bpmFactor = activeOverrideBpm != null && curBpm > 0
        ? (activeOverrideBpm / curBpm).clamp(0.05, 20.0)
        : 1.0;
    return _speedMultiplier * bpmFactor;
  }

  void _reanchorPlaybackClock() {
    if (_isPlaying && _playbackWallStart != null) {
      final effectiveSpeed = _computeEffectiveSpeed();
      final elapsedWall = DateTime.now().difference(_playbackWallStart!);
      final virtualElapsed = Duration(
        microseconds: (elapsedWall.inMicroseconds * effectiveSpeed).round(),
      );
      _position = _playbackPosStart + virtualElapsed;
      _playbackPosStart = _position;
      _playbackWallStart = DateTime.now();
    }
  }

  void _onMidiClockStateChanged(MidiClockState state) {
    if (!_externalClockSync) return;

    switch (state.type) {
      case MidiClockEventType.start:
        _externalClockBpm = state.bpm;
        unawaited(_restartFromStartForClock());
      case MidiClockEventType.continuePlayback:
        _externalClockBpm = state.bpm;
        if (!_isPlaying) {
          unawaited(play());
        }
      case MidiClockEventType.stop:
        if (_isPlaying) {
          unawaited(pause());
        }
      case MidiClockEventType.songPosition:
        if (_timeline != null) {
          final targetTick =
              ((state.clockTickCount / kMidiClocksPerQuarterNote) *
                      _timeline!.file.ticksPerQuarterNote)
                  .round();
          final target = _timeline!.tempoMap.tickToDuration(targetTick);
          unawaited(seek(target));
        }
      case MidiClockEventType.clock:
        _externalClockBpm ??= state.bpm;
        if ((state.bpm - _externalClockBpm!).abs() >= 0.05) {
          _reanchorPlaybackClock();
          _externalClockBpm = state.bpm;
          _syncVst3Transport();
          _eventController.add(
            MidiPlaybackEvent(
              type: MidiPlaybackEventType.tempoChange,
              bpm: currentBpm,
              timestamp: _position,
            ),
          );
        }
    }
  }

  Future<void> _restartFromStartForClock() async {
    await seek(loopStart ?? Duration.zero);
    if (_externalClockSync && midiClock.isRunning && !_isPlaying) {
      await play();
    }
  }

  /// Whether playback automatically loops from the beginning upon reaching the end.
  bool looping = false;

  /// Lookahead window duration in milliseconds for sample-accurate scheduling.
  /// Pre-scheduling notes ahead of the audio engine write head (>= 25-35 ms)
  /// allows SoLoud to insert voices with sample-accurate hardware countdowns,
  /// completely avoiding retroactive re-mixing and eliminating audio thread
  /// contention during dense polyphony.
  int lookaheadMs = 35;

  /// Scheduling timer interval in milliseconds.
  int scheduleIntervalMs = 15;

  bool _isPlaying = false;
  bool _isPaused = false;
  Duration _position = Duration.zero;
  int _nextEventIndex = 0;
  int _playEpoch = 0;

  Timer? _scheduleTimer;
  DateTime? _playbackWallStart;
  Duration _playbackPosStart = Duration.zero;

  final StreamController<Duration> _positionController =
      StreamController<Duration>.broadcast();
  final StreamController<MidiPlaybackEvent> _eventController =
      StreamController<MidiPlaybackEvent>.broadcast();
  final StreamController<MidiLyricSpan> _lyricController =
      StreamController<MidiLyricSpan>.broadcast();
  final StreamController<String?> _chordController =
      StreamController<String?>.broadcast();

  String? _lastEmittedChord;

  /// Creates a [MidiPlayer] backed by [player] and an optional [vst3Manager].
  MidiPlayer({required this.player, SoundFontVst3Manager? vst3Manager})
    : vst3Manager = vst3Manager ?? SoundFontVst3Manager();

  /// Returns the current effective tempo in BPM at the active playback position.
  double get currentBpm {
    if (_externalClockSync) {
      return (_externalClockBpm ?? midiClock.bpm) * _speedMultiplier;
    }
    if (_overrideBpm != null && _overrideBpm! > 0) {
      return _overrideBpm! * _speedMultiplier;
    }
    if (_timeline == null) return 120.0 * _speedMultiplier;
    final tick = _timeline!.tempoMap.durationToTick(_position);
    final baseBpm = _timeline!.tempoMap.getBpmAtTick(tick);
    return (baseBpm > 0 ? baseBpm : 120.0) * _speedMultiplier;
  }

  void _syncVst3Transport() {
    if (!vst3Manager.isSupported) return;
    final bpm = currentBpm;
    vst3Manager.updateTransport(bpm: bpm, isPlaying: _isPlaying);
    if (globalVst3Instrument != null && !globalVst3Instrument!.isDisposed) {
      globalVst3Instrument!.setTransport(bpm: bpm, isPlaying: _isPlaying);
    }
    for (final ch in channels) {
      final inst = ch.vst3Instrument;
      if (inst != null && !inst.isDisposed) {
        inst.setTransport(bpm: bpm, isPlaying: _isPlaying);
      }
    }
  }

  void _ensureGlobalVst3Playing() {
    final inst = globalVst3Instrument;
    if (inst == null || inst.isDisposed || !SoLoud.instance.isInitialized) {
      return;
    }
    if (_globalVst3PlayHandle == null ||
        !SoLoud.instance.getIsValidVoiceHandle(_globalVst3PlayHandle!)) {
      _globalVst3PlayHandle = SoLoud.instance.play(inst.audioSource);
    }
  }

  /// The currently loaded [MidiFile] (or null if none).
  MidiFile? get midiFile => _timeline?.file;

  /// The currently loaded [MidiTimeline].
  MidiTimeline? get timeline => _timeline;

  /// Total duration of the loaded MIDI file.
  Duration get duration => _timeline?.duration ?? Duration.zero;

  /// The set of 0-based MIDI channels (0-15) actively used by the loaded MIDI file.
  Set<int> get usedChannels => _timeline?.usedChannels ?? {};

  /// Returns all paired notes (with start and duration) for the given [channel] (0-15).
  List<MidiTimelineNote> getChannelNotes(int channel) =>
      _timeline?.getNotesForChannel(channel) ?? const [];

  /// Current playback position.
  Duration get position => _position;

  /// Whether the player is actively playing.
  bool get isPlaying => _isPlaying;

  /// Whether playback is currently paused.
  bool get isPaused => _isPaused;

  /// Broadcast stream emitting the current playback position as playback advances.
  Stream<Duration> get positionStream => _positionController.stream;

  /// Broadcast stream emitting live playback events (NoteOn, NoteOff, etc.) for UI visualizers.
  Stream<MidiPlaybackEvent> get eventStream => _eventController.stream;

  /// Broadcast stream emitting synchronized song lyrics, text markers, and rehearsal cues.
  Stream<MidiLyricSpan> get lyricStream => _lyricController.stream;

  /// Broadcast stream emitting the detected musical chord name (e.g. "C", "Am7", "G/B") as notes change.
  Stream<String?> get chordStream => _chordController.stream;

  /// Returns the detected chord name for all currently sounding melodic notes.
  String? get currentChord {
    final activeKeys = <int>{};
    for (int i = 0; i < 16; i++) {
      if (i == 9) continue; // Skip drum channel
      activeKeys.addAll(channels[i].heldNotes);
    }
    return ChordDetector.detectChord(activeKeys);
  }

  /// Loads a [MidiFile] into the player and prepares the timeline.
  ///
  /// If [autoPreload] is true (default), automatically scans all presets used by the song
  /// and preloads their audio samples into memory cache to guarantee glitch-free playback.
  Future<void> load(
    MidiFile file, {
    bool autoPreload = true,
    void Function(double progress, int loaded, int total)? onPreloadProgress,
  }) async {
    await stop();

    final timeline = MidiTimeline.fromMidiFile(file);
    _timeline = timeline;
    _position = Duration.zero;
    _nextEventIndex = 0;

    // Reset channel states to timeline start snapshot
    _applySnapshotAt(Duration.zero);

    if (autoPreload) {
      await preloadSongPresets(onProgress: onPreloadProgress);
    }
  }

  /// Preloads all presets referenced by ProgramChange events in the loaded MIDI song.
  Future<void> preloadSongPresets({
    void Function(double progress, int loaded, int total)? onProgress,
  }) async {
    if (_timeline == null) return;

    final presetsToLoad = <Preset>{};

    if (forcedPresetOverride != null) {
      presetsToLoad.add(forcedPresetOverride!);
    } else {
      // Gather all bank/program combinations in the song
      final bankProgramPairs = <(int bank, int program)>{};

      // Default Channel 1-16 programs
      for (int ch = 0; ch < 16; ch++) {
        bankProgramPairs.add((ch == 9 ? 128 : 0, 0));
      }

      for (final timed in _timeline!.events) {
        if (timed.event is ProgramChangeEvent) {
          final pce = timed.event as ProgramChangeEvent;
          final bank = pce.channel == 9 ? 128 : 0;
          bankProgramPairs.add((bank, pce.program));
        }
      }

      for (final (bank, prog) in bankProgramPairs) {
        final preset = player.soundFont.findPreset(bank: bank, program: prog);
        if (preset != null) {
          presetsToLoad.add(preset);
        }
      }

      if (presetsToLoad.isEmpty && player.soundFont.presets.isNotEmpty) {
        presetsToLoad.add(player.soundFont.presets.first);
      }
    }

    final total = presetsToLoad.length;
    int loaded = 0;
    for (final preset in presetsToLoad) {
      await player.preloadPreset(preset);
      loaded++;
      onProgress?.call((loaded / total).clamp(0.0, 1.0), loaded, total);
    }
  }

  /// Preloads the active or assigned preset for [channel] on its respective SoundFont player.
  Future<void> preloadChannelPreset(int channel) async {
    if (channel < 0 || channel >= channels.length) return;
    final ch = channels[channel];
    final preset = _resolvePresetForChannel(ch);
    if (preset != null) {
      final targetPlayer = ch.customPlayer ?? player;
      await targetPlayer.preloadPreset(preset);
    }
  }

  /// Starts or resumes playback.
  Future<void> play() async {
    if (_timeline == null || _isPlaying) return;

    if (SoLoud.instance.isInitialized) {
      try {
        SoLoud.instance.setMaxActiveVoiceCount(512);
      } catch (_) {}
    }

    _isPlaying = true;
    _isPaused = false;
    _playEpoch++;
    _playbackWallStart = DateTime.now();
    _playbackPosStart = _position;
    _syncVst3Transport();

    _scheduleTimer?.cancel();
    _scheduleTimer = Timer.periodic(
      Duration(milliseconds: scheduleIntervalMs),
      _onScheduleTick,
    );

    _eventController.add(
      MidiPlaybackEvent(
        type: MidiPlaybackEventType.stateChange,
        timestamp: _position,
      ),
    );
  }

  /// Pauses playback, holding the current position.
  Future<void> pause() async {
    if (!_isPlaying) return;

    _scheduleTimer?.cancel();
    _scheduleTimer = null;
    _isPlaying = false;
    _isPaused = true;
    _playEpoch++;
    _syncVst3Transport();

    // Immediately stop and release all sounding voices
    await _releaseAllChannelVoices();

    _eventController.add(
      MidiPlaybackEvent(
        type: MidiPlaybackEventType.stateChange,
        timestamp: _position,
      ),
    );
  }

  /// Stops playback and resets the position to the beginning.
  Future<void> stop() async {
    _scheduleTimer?.cancel();
    _scheduleTimer = null;
    _isPlaying = false;
    _isPaused = false;
    _playEpoch++;
    _position = Duration.zero;
    _nextEventIndex = 0;
    _syncVst3Transport();

    await _releaseAllChannelVoices();
    _applySnapshotAt(Duration.zero);
    _positionController.add(Duration.zero);

    _eventController.add(
      MidiPlaybackEvent(
        type: MidiPlaybackEventType.stateChange,
        timestamp: Duration.zero,
      ),
    );
  }

  /// Seeks to [target] duration.
  Future<void> seek(Duration target) async {
    if (_timeline == null) return;
    var clamped = target;
    final minBound = loopStart ?? Duration.zero;
    final maxBound = loopEnd ?? _timeline!.duration;
    if (clamped < minBound) clamped = minBound;
    if (clamped > maxBound) clamped = maxBound;

    // Immediately update positioning and event index synchronously to prevent
    // lookahead timer ticks from scheduling stale events during async voice release.
    _playEpoch++;
    _position = clamped;
    _playbackPosStart = clamped;
    _playbackWallStart = DateTime.now();
    _applySnapshotAt(clamped);

    await _releaseAllChannelVoices();

    if (_isPlaying) {
      _playbackPosStart = _position;
      _playbackWallStart = DateTime.now();
    }

    _positionController.add(_position);
    _eventController.add(
      MidiPlaybackEvent(type: MidiPlaybackEventType.seek, timestamp: clamped),
    );
  }

  /// Whether an A-B loop playback region is currently configured.
  bool get isLoopActive => loopStart != null && loopEnd != null;

  /// Sets an A-B loop playback region.
  void setLoopRange(Duration start, Duration end) {
    if (start > end) {
      loopStart = end;
      loopEnd = start;
    } else {
      loopStart = start;
      loopEnd = end;
    }
  }

  /// Clears the A-B loop region, returning to full file playback boundaries.
  void clearLoopRange() {
    loopStart = null;
    loopEnd = null;
  }

  /// Sets whether the track at [trackIndex] is muted.
  void setTrackMute(int trackIndex, bool mute) {
    if (mute) {
      _mutedTracks.add(trackIndex);
    } else {
      _mutedTracks.remove(trackIndex);
    }
  }

  /// Sets whether the track at [trackIndex] is soloed.
  void setTrackSolo(int trackIndex, bool solo) {
    if (solo) {
      _soloTracks.add(trackIndex);
    } else {
      _soloTracks.remove(trackIndex);
    }
  }

  /// Whether the track at [trackIndex] is currently muted.
  bool isTrackMuted(int trackIndex) => _mutedTracks.contains(trackIndex);

  /// Whether the track at [trackIndex] is currently soloed.
  bool isTrackSolo(int trackIndex) => _soloTracks.contains(trackIndex);

  /// Mutes or unmutes a specific MIDI [channel].
  void setChannelMute(int channel, bool muted) {
    if (channel >= 0 && channel < 16) {
      channels[channel].isMuted = muted;
      if (muted) {
        channels[channel].releaseAllVoices();
      }
    }
  }

  /// Sets Solo mode for a specific MIDI [channel].
  void setChannelSolo(int channel, bool solo) {
    if (channel >= 0 && channel < 16) {
      channels[channel].isSolo = solo;
      // If soloing, release voices on non-soloed channels
      if (solo) {
        for (int i = 0; i < 16; i++) {
          if (i != channel && !channels[i].isSolo) {
            channels[i].releaseAllVoices();
          }
        }
      }
    }
  }

  /// Sets the volume multiplier (0.0 to 1.0) for [channel].
  void setChannelVolume(int channel, double volume) {
    if (channel >= 0 && channel < 16) {
      channels[channel].volume = volume.clamp(0.0, 1.0);
    }
  }

  /// Sets the stereo pan position (-1.0 to 1.0) for [channel].
  void setChannelPan(int channel, double pan) {
    if (channel >= 0 && channel < 16) {
      channels[channel].pan = pan.clamp(-1.0, 1.0);
    }
  }

  /// Returns the suggested or active instrument name for [channel].
  String getSuggestedInstrumentName(int channel) {
    if (channel < 0 || channel >= 16) return 'Unknown';
    if (forcedPresetOverride != null) return forcedPresetOverride!.name;
    final ch = channels[channel];
    return ch.getSuggestedInstrumentName(
      soundFont: ch.customPlayer?.soundFont ?? player.soundFont,
      midiFile: midiFile,
    );
  }

  /// Returns the instrument family name or custom SoundFont name for [channel].
  String getSuggestedFamilyName(int channel) {
    if (channel < 0 || channel >= 16) return 'Unknown';
    return channels[channel].getSuggestedFamilyName();
  }

  // ---------------------------------------------------------------------------
  // Internal Scheduler
  // ---------------------------------------------------------------------------

  void _onScheduleTick(Timer timer) {
    if (!_isPlaying || _timeline == null || _playbackWallStart == null) return;

    final effectiveSpeed = _computeEffectiveSpeed();

    final elapsedWall = DateTime.now().difference(_playbackWallStart!);
    final virtualElapsed = Duration(
      microseconds: (elapsedWall.inMicroseconds * effectiveSpeed).round(),
    );
    _position = _playbackPosStart + virtualElapsed;

    _positionController.add(_position);

    final effectiveEnd = loopEnd ?? _timeline!.duration;
    if (_position >= effectiveEnd) {
      final target = loopStart ?? Duration.zero;
      if (looping) {
        seek(target);
        return;
      } else {
        stop();
        return;
      }
    }

    final lookaheadDuration = Duration(
      microseconds: (lookaheadMs * 1000 * effectiveSpeed).round(),
    );
    final windowEnd = _position + lookaheadDuration;

    final events = _timeline!.events;
    final anySolo = channels.any((c) => c.isSolo);

    while (_nextEventIndex < events.length) {
      final timed = events[_nextEventIndex];
      if (timed.timestamp > windowEnd) {
        break;
      }

      _nextEventIndex++;
      _processTimedEvent(timed, anySolo, effectiveSpeed);
    }
  }

  void _processTimedEvent(
    TimedMidiEvent timed,
    bool anySolo,
    double currentSpeed,
  ) {
    // Check track mute/solo
    final tIdx = timed.trackIndex;
    if (_mutedTracks.contains(tIdx)) return;
    if (_soloTracks.isNotEmpty && !_soloTracks.contains(tIdx)) return;

    final event = timed.event;

    // Calculate delay from current virtual time
    final deltaUs = timed.timestamp.inMicroseconds - _position.inMicroseconds;
    final speed = currentSpeed > 0 ? currentSpeed : 1.0;
    final delay = deltaUs > 0
        ? Duration(microseconds: (deltaUs / speed).round())
        : Duration.zero;

    if (event is NoteOnEvent) {
      final ch = channels[event.channel];
      final effectiveNote = event.channel == 9
          ? event.note
          : (event.note + transpose + ch.transpose).clamp(0, 127);

      if (event.isNoteOff) {
        final scheduledAt = SoLoud.instance.isInitialized
            ? SoLoud.instance.getEngineTime() + delay
            : null;
        if (ch.effectiveVst3Instrument != null && delay > Duration.zero) {
          final currentEpoch = _playEpoch;
          Timer(delay, () {
            if (_isPlaying && _playEpoch == currentEpoch) {
              ch.handleNoteOff(effectiveNote);
            }
          });
        } else {
          ch.handleNoteOff(effectiveNote, atTime: scheduledAt);
        }
        void emitNoteOff() {
          _notifyChordChanged();
          _eventController.add(
            MidiPlaybackEvent(
              type: MidiPlaybackEventType.noteOff,
              channel: event.channel,
              note: effectiveNote,
              velocity: 0,
              timestamp: timed.timestamp,
            ),
          );
        }

        if (delay > Duration.zero) {
          final currentEpoch = _playEpoch;
          Timer(delay, () {
            if (_isPlaying && _playEpoch == currentEpoch) {
              emitNoteOff();
            }
          });
        } else {
          emitNoteOff();
        }
      } else {
        ch.markNoteOn(effectiveNote);
        final shouldPlay = !ch.isMuted && (!anySolo || ch.isSolo);
        if (shouldPlay) {
          if (ch.effectiveVst3Instrument != null) {
            if (ch.vst3Instrument == null && globalVst3Instrument != null) {
              _ensureGlobalVst3Playing();
            }
            if (delay > Duration.zero) {
              final currentEpoch = _playEpoch;
              Timer(delay, () {
                if (_isPlaying && _playEpoch == currentEpoch) {
                  ch.triggerVst3NoteOn(effectiveNote, event.velocity);
                }
              });
            } else {
              ch.triggerVst3NoteOn(effectiveNote, event.velocity);
            }
          } else {
            final targetPlayer = ch.customPlayer ?? player;
            final preset = _resolvePresetForChannel(ch);
            if (preset != null) {
              final currentEpoch = _playEpoch;
              final scheduledAt = SoLoud.instance.isInitialized
                  ? SoLoud.instance.getEngineTime() + delay
                  : delay;
              targetPlayer
                  .playPreset(
                    preset,
                    atTime: scheduledAt,
                    key: effectiveNote,
                    velocity: event.velocity,
                    volumeScale: ch.effectiveVolume,
                    panOffset: ch.pan,
                    trackVoice: false,
                    busId: ch.effectiveBusId != 0 ? ch.effectiveBusId : null,
                  )
                  .then((voice) {
                    if (!_isPlaying || _playEpoch != currentEpoch) {
                      voice.release(
                        customRelease: const Duration(milliseconds: 15),
                      );
                    } else {
                      ch.addVoice(effectiveNote, voice);
                    }
                  });
            }
          }
        }

        void emitNoteOn() {
          _notifyChordChanged();
          _eventController.add(
            MidiPlaybackEvent(
              type: MidiPlaybackEventType.noteOn,
              channel: event.channel,
              note: effectiveNote,
              velocity: event.velocity,
              timestamp: timed.timestamp,
            ),
          );
        }

        if (delay > Duration.zero) {
          final currentEpoch = _playEpoch;
          Timer(delay, () {
            if (_isPlaying && _playEpoch == currentEpoch) {
              emitNoteOn();
            }
          });
        } else {
          emitNoteOn();
        }
      }
    } else if (event is NoteOffEvent) {
      final ch = channels[event.channel];
      final effectiveNote = event.channel == 9
          ? event.note
          : (event.note + transpose + ch.transpose).clamp(0, 127);
      final scheduledAt = SoLoud.instance.isInitialized
          ? SoLoud.instance.getEngineTime() + delay
          : null;
      if (ch.effectiveVst3Instrument != null && delay > Duration.zero) {
        final currentEpoch = _playEpoch;
        Timer(delay, () {
          if (_isPlaying && _playEpoch == currentEpoch) {
            ch.handleNoteOff(effectiveNote);
          }
        });
      } else {
        ch.handleNoteOff(effectiveNote, atTime: scheduledAt);
      }
      void emitNoteOff() {
        _notifyChordChanged();
        _eventController.add(
          MidiPlaybackEvent(
            type: MidiPlaybackEventType.noteOff,
            channel: event.channel,
            note: effectiveNote,
            velocity: event.velocity,
            timestamp: timed.timestamp,
          ),
        );
      }

      if (delay > Duration.zero) {
        final currentEpoch = _playEpoch;
        Timer(delay, () {
          if (_isPlaying && _playEpoch == currentEpoch) {
            emitNoteOff();
          }
        });
      } else {
        emitNoteOff();
      }
    } else if (event is ProgramChangeEvent) {
      channels[event.channel].program = event.program;
      void emitProgramChange() {
        _eventController.add(
          MidiPlaybackEvent(
            type: MidiPlaybackEventType.programChange,
            channel: event.channel,
            program: event.program,
            timestamp: timed.timestamp,
          ),
        );
      }

      if (delay > Duration.zero) {
        final currentEpoch = _playEpoch;
        Timer(delay, () {
          if (_isPlaying && _playEpoch == currentEpoch) {
            emitProgramChange();
          }
        });
      } else {
        emitProgramChange();
      }
    } else if (event is ControlChangeEvent) {
      final ch = channels[event.channel];
      final scheduledAt = SoLoud.instance.isInitialized
          ? SoLoud.instance.getEngineTime() + delay
          : null;
      if (event.controller == 0) {
        // Bank Select MSB
        ch.bankMsb = event.value;
        if (event.channel != 9) ch.bank = (ch.bankMsb << 7) | ch.bankLsb;
      } else if (event.controller == 32) {
        // Bank Select LSB
        ch.bankLsb = event.value;
        if (event.channel != 9) ch.bank = (ch.bankMsb << 7) | ch.bankLsb;
      } else if (event.controller == 1) {
        // Modulation Wheel (CC 1) -> scoped strictly to this channel's mixing Bus!
        ch.applyModulation(event.value / 127.0);
      } else if (event.controller == 91) {
        // Reverb Send (CC 91) -> scoped to this channel's mixing Bus Freeverb!
        ch.applyReverbSend(event.value / 127.0);
      } else if (event.controller == 93) {
        // Chorus Send (CC 93) -> scoped to this channel's mixing Bus Flanger!
        ch.applyChorusSend(event.value / 127.0);
      } else if (event.isSustainPedal) {
        ch.setSustainPedal(event.isSustainOn, atTime: scheduledAt);
      } else if (event.controller == 66) {
        // Sostenuto Pedal (CC 66)
        ch.setSostenutoPedal(event.value >= 64, atTime: scheduledAt);
      } else if (event.controller == 67) {
        // Soft Pedal / Una Corda (CC 67)
        ch.setSoftPedal(event.value >= 64, atTime: scheduledAt);
      } else if (event.controller == 7) {
        ch.applyVolume(event.value / 127.0, atTime: scheduledAt);
      } else if (event.controller == 10) {
        ch.applyPan((event.value - 64) / 64.0);
      } else if (event.controller == 11) {
        ch.applyExpression(event.value / 127.0, atTime: scheduledAt);
      } else if (event.controller == 120) {
        // All Sound Off
        ch.stopAllVoicesImmediate(atTime: scheduledAt);
      } else if (event.controller == 121) {
        // Reset All Controllers
        ch.resetControllers();
      } else if (event.isAllNotesOff) {
        ch.releaseAllVoices(atTime: scheduledAt);
      }

      void emitCc() {
        _eventController.add(
          MidiPlaybackEvent(
            type: MidiPlaybackEventType.controlChange,
            channel: event.channel,
            controller: event.controller,
            value: event.value,
            timestamp: timed.timestamp,
          ),
        );
      }

      if (delay > Duration.zero) {
        final currentEpoch = _playEpoch;
        Timer(delay, () {
          if (_isPlaying && _playEpoch == currentEpoch) {
            emitCc();
          }
        });
      } else {
        emitCc();
      }
    } else if (event is PitchBendEvent) {
      channels[event.channel].applyPitchBend(event.normalized);
      void emitPitchBend() {
        _eventController.add(
          MidiPlaybackEvent(
            type: MidiPlaybackEventType.pitchBend,
            channel: event.channel,
            value: event.value,
            timestamp: timed.timestamp,
          ),
        );
      }

      if (delay > Duration.zero) {
        final currentEpoch = _playEpoch;
        Timer(delay, () {
          if (_isPlaying && _playEpoch == currentEpoch) {
            emitPitchBend();
          }
        });
      } else {
        emitPitchBend();
      }
    } else if (event is SetTempoEvent) {
      _syncVst3Transport();
      _eventController.add(
        MidiPlaybackEvent(
          type: MidiPlaybackEventType.tempoChange,
          bpm: _externalClockSync ? currentBpm : event.bpm,
          timestamp: timed.timestamp,
        ),
      );
    } else if (event is LyricEvent) {
      final span = MidiLyricSpan(
        timestamp: timed.timestamp,
        text: event.text,
        type: MidiLyricType.lyric,
        trackIndex: timed.trackIndex,
        absoluteTick: timed.absoluteTick,
      );
      _lyricController.add(span);
      _eventController.add(
        MidiPlaybackEvent(
          type: MidiPlaybackEventType.lyric,
          timestamp: timed.timestamp,
          text: event.text,
        ),
      );
    } else if (event is TextEvent ||
        event is MarkerEvent ||
        event is CuePointEvent) {
      final text = (event as dynamic).text as String;
      final type = event is MarkerEvent
          ? MidiLyricType.marker
          : (event is CuePointEvent
                ? MidiLyricType.cuePoint
                : MidiLyricType.text);
      _lyricController.add(
        MidiLyricSpan(
          timestamp: timed.timestamp,
          text: text,
          type: type,
          trackIndex: timed.trackIndex,
          absoluteTick: timed.absoluteTick,
        ),
      );
    }
  }

  void _notifyChordChanged() {
    final chord = currentChord;
    if (chord != _lastEmittedChord) {
      _lastEmittedChord = chord;
      _chordController.add(chord);
      if (chord != null) {
        _eventController.add(
          MidiPlaybackEvent(
            type: MidiPlaybackEventType.chord,
            timestamp: _position,
            text: chord,
          ),
        );
      }
    }
  }

  /// Sets or clears a custom [SoundFontPlayer] and [Preset] for a specific MIDI channel (0-15).
  void setChannelSoundFont(
    int channel, {
    SoundFontPlayer? customPlayer,
    Preset? preset,
  }) {
    if (channel < 0 || channel >= channels.length) return;
    setChannelVst3Instrument(channel, null);
    channels[channel].customPlayer = customPlayer;
    channels[channel].presetOverride = preset;
  }

  /// Assigns (or clears) a desktop [Vst3InstrumentPlugin] for a specific MIDI [channel] (`0..15`).
  ///
  /// When assigned, MIDI notes on [channel] are synthesized by the VST3 Virtual
  /// Instrument routed through [channel]'s dedicated SoLoud mixing [Bus] alongside
  /// the other SoundFont channels!
  void setChannelVst3Instrument(
    int channel,
    Vst3InstrumentPlugin? instrument, {
    String? name,
  }) {
    if (channel < 0 || channel >= channels.length) return;
    final ch = channels[channel];
    ch.releaseAllVoices(releaseDuration: Duration.zero);
    if (ch.vst3PlayHandle != null &&
        SoLoud.instance.isInitialized &&
        SoLoud.instance.getIsValidVoiceHandle(ch.vst3PlayHandle!)) {
      try {
        SoLoud.instance.stop(ch.vst3PlayHandle!);
      } catch (_) {}
      ch.vst3PlayHandle = null;
    }
    final oldInst = ch.vst3Instrument;
    if (oldInst != null && !identical(oldInst, instrument)) {
      try {
        oldInst.closeEditorWindow();
      } catch (_) {}
      SoundFontVst3Manager.instance.unloadInstrument(oldInst);
    }
    ch.vst3Instrument = instrument;
    ch.vst3InstrumentName = name;
    if (instrument != null && !instrument.isDisposed) {
      instrument.setTransport(bpm: currentBpm, isPlaying: _isPlaying);
      if (SoLoud.instance.isInitialized) {
        final bus = ch.ensureBus();
        ch.vst3PlayHandle = SoLoud.instance.play(
          instrument.audioSource,
          volume: ch.effectiveVolume,
          pan: ch.pan,
          busId: bus.busId,
        );
      }
    }
  }

  /// Assigns (or clears) a multi-timbral desktop [Vst3InstrumentPlugin] (e.g.
  /// Steinberg HALion Sonic) shared across all 16 MIDI channels (`0..15`).
  ///
  /// The VST3 instrument's audio source is played once on the engine while each
  /// MIDI channel (`0..15`) dispatches its events tagged with `channel: ch.channel`
  /// into the shared plugin instance.
  void setGlobalVst3Instrument(
    Vst3InstrumentPlugin? instrument, {
    String? name,
  }) {
    for (final ch in channels) {
      ch.releaseAllVoices(releaseDuration: Duration.zero);
    }
    if (_globalVst3PlayHandle != null &&
        SoLoud.instance.isInitialized &&
        SoLoud.instance.getIsValidVoiceHandle(_globalVst3PlayHandle!)) {
      try {
        SoLoud.instance.stop(_globalVst3PlayHandle!);
      } catch (_) {}
      _globalVst3PlayHandle = null;
    }
    final oldInst = globalVst3Instrument;
    if (oldInst != null && !identical(oldInst, instrument)) {
      try {
        oldInst.closeEditorWindow();
      } catch (_) {}
      SoundFontVst3Manager.instance.unloadInstrument(oldInst);
    }
    globalVst3Instrument = instrument;
    globalVst3InstrumentName = name;
    for (final ch in channels) {
      ch.sharedVst3Instrument = instrument;
      ch.sharedVst3InstrumentName = name;
    }
    if (instrument != null && !instrument.isDisposed) {
      instrument.setTransport(bpm: currentBpm, isPlaying: _isPlaying);
      _ensureGlobalVst3Playing();
    }
  }

  /// Clears any custom SoundFont, preset, or VST3 instrument overrides for a specific MIDI channel (0-15).
  void clearChannelOverride(int channel) {
    if (channel < 0 || channel >= channels.length) return;
    setChannelVst3Instrument(channel, null);
    channels[channel].customPlayer = null;
    channels[channel].presetOverride = null;
  }

  /// Resolves the effective [Preset] configured or assigned for the given [channel] (0-15).
  Preset? resolvePresetForChannel(int channel) {
    if (channel < 0 || channel >= channels.length) return null;
    return _resolvePresetForChannel(channels[channel]);
  }

  /// Triggers a Note-On on [channel] (0-15) using the channel's assigned instrument
  /// (routing to a VST3 Virtual Instrument if assigned, or synthesizing via the channel's SoundFont preset).
  Future<void> noteOn(
    int note,
    int velocity, {
    int channel = 0,
    bool applyTranspose = false,
  }) async {
    if (channel < 0 || channel >= channels.length) return;
    final ch = channels[channel];
    final effectiveNote = (channel == 9 || !applyTranspose)
        ? note
        : (note + transpose + ch.transpose).clamp(0, 127);

    ch.markNoteOn(effectiveNote);

    final inst = ch.effectiveVst3Instrument ?? globalVst3Instrument;
    if (inst != null && !inst.isDisposed) {
      if (ch.vst3Instrument == null && globalVst3Instrument != null) {
        _ensureGlobalVst3Playing();
      }
      ch.triggerVst3NoteOn(effectiveNote, velocity);
      return;
    }

    final targetPlayer = ch.customPlayer ?? player;
    final preset = _resolvePresetForChannel(ch);
    if (preset != null) {
      final volumeScale =
          (ch.isMuted
                  ? (ch.volume > 0 ? ch.volume * ch.expression : 1.0)
                  : ch.effectiveVolume)
              .clamp(0.0, 1.0);
      final voice = await targetPlayer.playPreset(
        preset,
        key: effectiveNote,
        velocity: velocity,
        volumeScale: volumeScale,
        panOffset: ch.pan,
        trackVoice: false,
        busId: ch.effectiveBusId != 0 ? ch.effectiveBusId : null,
      );
      ch.addVoice(effectiveNote, voice);
    }
  }

  /// Triggers a Note-Off for [note] on [channel] (0-15).
  Future<void> noteOff(
    int note, {
    int channel = 0,
    bool applyTranspose = false,
    Duration? releaseDuration,
  }) async {
    if (channel < 0 || channel >= channels.length) return;
    final ch = channels[channel];
    final effectiveNote = (channel == 9 || !applyTranspose)
        ? note
        : (note + transpose + ch.transpose).clamp(0, 127);
    await ch.handleNoteOff(effectiveNote, releaseDuration: releaseDuration);
  }

  Preset? _resolvePresetForChannel(MidiChannelState ch) {
    if (forcedPresetOverride != null) {
      return forcedPresetOverride;
    }
    if (ch.presetOverride != null) {
      return ch.presetOverride;
    }
    final targetPlayer = ch.customPlayer ?? player;
    final sf = targetPlayer.soundFont;
    if (sf.presets.isEmpty) return null;

    // Channel 9 (MIDI Channel 10) is dedicated to drums / percussion
    if (ch.channel == 9) {
      final drumPreset =
          sf.findPreset(bank: 128, program: ch.program) ??
          sf.findPreset(bank: 128, program: 0) ??
          sf.presets
              .where(
                (p) => p.bank == 128 || p.name.toLowerCase().contains('drum'),
              )
              .firstOrNull;
      if (drumPreset != null) return drumPreset;
    }

    // Exact match on bank & program
    final preset = sf.findPreset(bank: ch.bank, program: ch.program);
    if (preset != null) return preset;

    // Fallback: search Bank 0 if requested bank was not found
    if (ch.bank != 0) {
      final fallbackBank0 = sf.findPreset(bank: 0, program: ch.program);
      if (fallbackBank0 != null) return fallbackBank0;
    }

    // Fallback: if multiple melodic presets are available, map channel index to distinct presets
    final melodicPresets = sf.presets.where((p) => p.bank != 128).toList();
    if (melodicPresets.isNotEmpty) {
      return melodicPresets[ch.channel % melodicPresets.length];
    }

    // Default fallback: first preset in soundfont
    return sf.presets.first;
  }

  void _applySnapshotAt(Duration timestamp) {
    if (_timeline == null) return;
    final (snapshots, nextIndex) = _timeline!.getSnapshotAt(timestamp);
    _nextEventIndex = nextIndex;

    for (final entry in snapshots.entries) {
      final ch = channels[entry.key];
      final snap = entry.value;
      ch.bankMsb = snap.bankMsb;
      ch.bankLsb = snap.bankLsb;
      ch.bank = snap.bank;
      ch.program = snap.program;
      ch.volume = snap.volume / 127.0;
      ch.expression = snap.expression / 127.0;
      ch.pan = (snap.pan - 64) / 64.0;
      ch.pitchBend = (snap.pitchBend - 8192) / 8192.0;
      ch.isSustainPedalOn = snap.isSustainPedalOn;
      ch.isSostenutoPedalOn = snap.isSostenutoPedalOn;
      ch.isSoftPedalOn = snap.isSoftPedalOn;
      ch.applyModulation(snap.modulation / 127.0);
      ch.applyReverbSend(snap.reverbSend / 127.0);
      ch.applyChorusSend(snap.chorusSend / 127.0);
    }
  }

  Future<void> _releaseAllChannelVoices({
    Duration releaseDuration = const Duration(milliseconds: 15),
  }) async {
    _lastEmittedChord = null;
    _chordController.add(null);
    for (final ch in channels) {
      await ch.releaseAllVoices(releaseDuration: releaseDuration);
    }
    await player.allNotesOff(releaseDuration: releaseDuration);
    for (final ch in channels) {
      if (ch.customPlayer != null) {
        await ch.customPlayer!.allNotesOff(releaseDuration: releaseDuration);
      }
    }
  }

  /// Disposes of the player, stopping active playback and closing streams.
  Future<void> dispose() async {
    await stop();
    if (_globalVst3PlayHandle != null &&
        SoLoud.instance.isInitialized &&
        SoLoud.instance.getIsValidVoiceHandle(_globalVst3PlayHandle!)) {
      try {
        SoLoud.instance.stop(_globalVst3PlayHandle!);
      } catch (_) {}
      _globalVst3PlayHandle = null;
    }
    await Future.wait([for (final ch in channels) ch.disposeBus()]);
    vst3Manager.disposeAll();
    await midiClock.dispose();
    _positionController.close();
    _eventController.close();
    _lyricController.close();
    _chordController.close();
  }
}
