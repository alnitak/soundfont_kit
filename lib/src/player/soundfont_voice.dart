import 'dart:async';

import 'package:flutter_soloud/flutter_soloud.dart';

import 'realtime_synthesizer.dart';

/// Represents one or more active [SoundHandle] (or worker-isolate voice)
/// instances triggered for a note.
///
/// A voice never ends with a cut, which clicks: its release, a choke and
/// [stop] all fade the sound out with the engine's own stop fade
/// (`SoLoud.stop` and `SoLoud.stopScheduled` with a `fadeOut`). That fade is
/// separate from the volume, so the volume envelope and the channel volume
/// keep working while the voice fades out, and a later, longer release never
/// makes a voice last longer.
class SoundFontVoice {
  /// The shortest release a voice gets. A shorter one, or none at all, would
  /// end the sound with a click.
  static const Duration minimumRelease = Duration(milliseconds: 5);

  /// The fade [stop] uses by default: long enough to remove the click of a
  /// cut, too short to be heard as a fade.
  static const Duration stopFade = Duration(milliseconds: 10);

  /// The MIDI key (0..127) for this voice.
  final int key;

  /// The MIDI velocity (0..127) for this voice.
  final int velocity;

  /// The active SoLoud sound handles playing this voice.
  final List<SoundHandle> handles;

  /// The backing audio sources.
  final List<AudioSource> sources;

  /// The volume envelope release duration.
  final Duration releaseDuration;

  /// Optional ID of the SampleInfo played by this voice.
  final int? sampleId;

  /// The baseline relative play speed per handle (derived from pitch calculation).
  final List<double> baseSpeeds;

  /// The baseline volume per handle.
  final List<double> baseVolumes;

  /// The baseline stereo pan per handle (-1.0 to 1.0).
  final List<double> basePans;

  /// The DAHDSR sustain level ratio (`0.0..1.0` relative to peak volume) per handle.
  final List<double> sustainRatios;

  /// The DAHDSR decay duration per handle.
  final List<Duration> decayDurations;

  /// The engine timestamp when the DAHDSR decay stage starts per handle.
  final List<Duration> decayStartEngineTimes;

  /// Exclusive class (choke group) IDs associated with this voice (SF2 Gen 57 / SFZ `group`).
  final Set<int> exclusiveClasses;

  /// Worker-isolate voice IDs when played via [RealtimeSoundFontSynthesizer].
  final List<int> realtimeVoiceIds;

  /// Backing [RealtimeSoundFontSynthesizer] when played in isolate synth mode.
  final RealtimeSoundFontSynthesizer? realtimeSynth;

  /// The engine time (see `SoLoud.getEngineTime`) at which this voice starts,
  /// when known.
  final Duration? startTime;

  /// The voices this one is made of, when it plays several zones at once
  /// (an instrument or a preset). [release], [choke] and [stop] act on each
  /// of them, so every zone ends with its own release.
  final List<SoundFontVoice> children;

  final List<Timer> _envelopeTimers = [];
  final List<Timer> _volumeTimers = [];

  bool _isReleased = false;

  /// The engine time of a note-off planned with [scheduleNoteOff].
  Duration? _noteOffAt;

  /// The engine time at which the stop fade of this voice ends, once a
  /// release, a stop or a planned note-off has been scheduled.
  Duration? _endAt;

  /// Whether note-off release has already been triggered for this voice.
  ///
  /// For a note-off planned with [scheduleNoteOff] it becomes `true` when the
  /// engine reaches that time.
  bool get isReleased {
    if (_isReleased) return true;
    if (children.isNotEmpty) return children.every((c) => c.isReleased);
    final noteOffAt = _noteOffAt;
    return noteOffAt != null && _engineTime() >= noteOffAt;
  }

  /// Whether the end of this voice is already scheduled: a note-off planned
  /// with [scheduleNoteOff], a release or a stop.
  bool get hasScheduledEnd =>
      _endAt != null || children.any((c) => c.hasScheduledEnd);

  /// Creates a [SoundFontVoice] tracking active [handles] for MIDI [key] and [velocity].
  SoundFontVoice({
    required this.key,
    required this.velocity,
    required this.handles,
    this.sources = const [],
    this.releaseDuration = const Duration(milliseconds: 150),
    this.sampleId,
    List<double>? baseSpeeds,
    List<double>? baseVolumes,
    List<double>? basePans,
    List<double>? sustainRatios,
    List<Duration>? decayDurations,
    List<Duration>? decayStartEngineTimes,
    double? initialVolumeMultiplier,
    double? initialPanOffset,
    Set<int>? exclusiveClasses,
    this.realtimeVoiceIds = const [],
    this.realtimeSynth,
    this.startTime,
    this.children = const [],
  }) : baseSpeeds = baseSpeeds ?? List.filled(handles.length, 1.0),
       baseVolumes = baseVolumes ?? List.filled(handles.length, 1.0),
       basePans = basePans ?? List.filled(handles.length, 0.0),
       sustainRatios = sustainRatios ?? List.filled(handles.length, 1.0),
       decayDurations =
           decayDurations ?? List.filled(handles.length, Duration.zero),
       decayStartEngineTimes =
           decayStartEngineTimes ?? List.filled(handles.length, Duration.zero),
       _lastVolumeMultiplier = initialVolumeMultiplier,
       _lastPan = initialPanOffset,
       exclusiveClasses = exclusiveClasses ?? const {};

  static Duration _engineTime() => SoLoud.instance.isInitialized
      ? SoLoud.instance.getEngineTime()
      : Duration.zero;

  static Duration _releaseFade(Duration release) =>
      release < minimumRelease ? minimumRelease : release;

  bool _isValid(SoundHandle handle) =>
      SoLoud.instance.isInitialized &&
      SoLoud.instance.getIsValidVoiceHandle(handle);

  /// Registers an internal DAHDSR stage [timer] that will be automatically
  /// cancelled if the voice is released or stopped early.
  void addEnvelopeTimer(Timer timer) {
    if (_isReleased) {
      timer.cancel();
      return;
    }
    _envelopeTimers.add(timer);
  }

  void _cancelVolumeTimers() {
    for (final t in _volumeTimers) {
      t.cancel();
    }
    _volumeTimers.clear();
  }

  void _cancelEnvelopeTimers() {
    _cancelVolumeTimers();
    for (final t in _envelopeTimers) {
      t.cancel();
    }
    _envelopeTimers.clear();
  }

  /// Fast 6 ms anti-click choke used when an Exclusive Class (`exclusiveClass` / `off_by`)
  /// group is re-triggered (e.g. Closed Hi-Hat choking Open Hi-Hat), optionally scheduled at [atTime].
  Future<void> choke({Duration? atTime}) async {
    _cancelEnvelopeTimers();
    await release(
      customRelease: const Duration(milliseconds: 6),
      atTime: atTime,
    );
  }

  /// Plans the note-off of this voice at the engine time [atTime], for a
  /// note played with a known duration.
  ///
  /// Unlike [release], the voice is not released now: its envelope goes on
  /// until [atTime], when the release ([customRelease], or
  /// [releaseDuration]) starts. The engine schedules it with sample
  /// accuracy, so no timer is involved. An [atTime] that has passed starts
  /// the release now.
  ///
  /// Unlike a [release] that starts now, this lets a voice that has not been
  /// heard yet play its release: a note released while it was being prepared
  /// is still heard.
  void scheduleNoteOff(Duration atTime, {Duration? customRelease}) {
    if (_isReleased) return;
    if (children.isNotEmpty) {
      for (final child in children) {
        child.scheduleNoteOff(atTime, customRelease: customRelease);
      }
      return;
    }
    final fade = _releaseFade(customRelease ?? releaseDuration);
    final now = _engineTime();
    final noteOffAt = atTime > now ? atTime : now;
    final end = noteOffAt + fade;
    final previousEnd = _endAt;
    if (previousEnd != null && end >= previousEnd) return;
    _noteOffAt = noteOffAt;
    _endAt = end;
    for (final handle in handles) {
      if (!_isValid(handle)) continue;
      try {
        SoLoud.instance.stopScheduled(handle, end, fadeOut: fade);
      } catch (_) {}
    }
  }

  /// Triggers the note-off: the voice fades out over [customRelease] (or
  /// [releaseDuration]) starting at the engine time [atTime], or now.
  ///
  /// A release never makes the voice last longer than a release, stop or
  /// planned note-off it already has. Releases shorter than
  /// [minimumRelease] last [minimumRelease]. A release that starts now stops
  /// a voice that is not heard yet, such as one scheduled to start later, at
  /// once.
  Future<void> release({Duration? customRelease, Duration? atTime}) async {
    _cancelEnvelopeTimers();
    if (children.isNotEmpty) {
      _isReleased = true;
      for (final child in children) {
        await child.release(customRelease: customRelease, atTime: atTime);
      }
      return;
    }
    _isReleased = true;

    final fade = _releaseFade(customRelease ?? releaseDuration);
    final now = _engineTime();
    final startsNow = atTime == null || atTime <= now;
    final end = (startsNow ? now : atTime) + fade;
    final previousEnd = _endAt;
    if (previousEnd != null &&
        end > previousEnd - const Duration(milliseconds: 1)) {
      return;
    }
    _endAt = end;

    if (realtimeSynth != null && realtimeVoiceIds.isNotEmpty) {
      for (final id in realtimeVoiceIds) {
        realtimeSynth!.releaseVoiceId(id, customRelease: fade);
      }
    }

    for (final handle in handles) {
      if (!_isValid(handle)) continue;
      try {
        if (startsNow) {
          // The fade starts at once (after the audio that is already mixed,
          // with the render-ahead ring); the future completes at its end.
          unawaited(
            SoLoud.instance.stop(handle, fadeOut: fade).catchError((_) {}),
          );
        } else {
          SoLoud.instance.stopScheduled(handle, end, fadeOut: fade);
        }
      } catch (_) {}
    }
  }

  /// Stops this voice at an absolute engine time [atTime] with sample accuracy,
  /// fading it out over [fadeOut] so that it is silent at [atTime].
  void stopScheduled(Duration atTime, {Duration fadeOut = stopFade}) {
    unawaited(stop(fadeOut: fadeOut, atTime: atTime));
  }

  /// Fades this voice to volume [to] over [time] starting at absolute engine time [atTime],
  /// optionally stopping the voice when the fade completes if [thenStop] is `true`.
  void fadeScheduled(
    Duration atTime, {
    required double to,
    required Duration time,
    bool thenStop = false,
  }) {
    for (final handle in handles) {
      if (!_isValid(handle)) continue;
      try {
        SoLoud.instance.fadeScheduled(
          handle,
          atTime,
          to,
          time,
          thenStop: thenStop,
        );
      } catch (_) {}
    }
  }

  /// Stops all voice handles, fading them out over [fadeOut] (no fade with
  /// [Duration.zero]).
  ///
  /// With [atTime] in the future the voice is silent at that engine time;
  /// otherwise the fade starts now and the returned future completes when
  /// every handle has ended.
  Future<void> stop({Duration fadeOut = stopFade, Duration? atTime}) async {
    _cancelEnvelopeTimers();
    _isReleased = true;
    if (children.isNotEmpty) {
      await Future.wait([
        for (final child in children)
          child.stop(fadeOut: fadeOut, atTime: atTime),
      ]);
      return;
    }
    if (realtimeSynth != null && realtimeVoiceIds.isNotEmpty) {
      for (final id in realtimeVoiceIds) {
        realtimeSynth!.stopVoiceId(id);
      }
    }

    final now = _engineTime();
    if (atTime != null && atTime > now) {
      final previousEnd = _endAt;
      if (previousEnd != null && atTime >= previousEnd) return;
      _endAt = atTime;
      for (final handle in handles) {
        if (!_isValid(handle)) continue;
        try {
          SoLoud.instance.stopScheduled(handle, atTime, fadeOut: fadeOut);
        } catch (_) {}
      }
      return;
    }

    final end = now + fadeOut;
    final previousEnd = _endAt;
    if (previousEnd == null || end < previousEnd) _endAt = end;
    final stops = <Future<void>>[];
    for (final handle in handles) {
      if (!_isValid(handle)) continue;
      try {
        stops.add(
          SoLoud.instance.stop(handle, fadeOut: fadeOut).catchError((_) {}),
        );
      } catch (_) {}
    }
    await Future.wait(stops);
  }

  /// Dynamically applies a relative pitch bend [bendMultiplier] to all active handles.
  void applyPitchBend(double bendMultiplier) {
    if (isReleased) return;
    if (_lastPitchBendMultiplier != null &&
        (_lastPitchBendMultiplier! - bendMultiplier).abs() < 0.0005) {
      return;
    }
    _lastPitchBendMultiplier = bendMultiplier;
    realtimeSynth?.setPitchBend(bendMultiplier);
    for (int i = 0; i < handles.length; i++) {
      final handle = handles[i];
      if (!_isValid(handle)) continue;
      final base = i < baseSpeeds.length ? baseSpeeds[i] : 1.0;
      try {
        SoLoud.instance.setRelativePlaySpeed(handle, base * bendMultiplier);
      } catch (_) {}
    }
  }

  double? _lastPitchBendMultiplier = 1.0;
  double? _lastVolumeMultiplier;
  double? _lastPan;

  /// Dynamically scales the volume of all active handles by [multiplier],
  /// optionally scheduled at engine time [atTime].
  void applyVolumeMultiplier(double multiplier, {Duration? atTime}) {
    if (isReleased) return;
    if (_lastVolumeMultiplier != null &&
        (_lastVolumeMultiplier! - multiplier).abs() < 0.002) {
      return;
    }
    _lastVolumeMultiplier = multiplier;
    _cancelVolumeTimers();
    final nowEngine = _engineTime();
    final effectiveAt = (atTime != null && atTime > nowEngine)
        ? atTime
        : nowEngine;
    // A decay that reaches silence may stop the voice, unless its end is
    // already scheduled: the stop of the decay would replace that one.
    final stopAtSilence = !hasScheduledEnd;
    for (int i = 0; i < handles.length; i++) {
      final handle = handles[i];
      if (!_isValid(handle)) continue;
      final base = i < baseVolumes.length ? baseVolumes[i] : 1.0;
      final peak = (base * multiplier).clamp(0.0, 1.0);
      final sustainRatio = i < sustainRatios.length ? sustainRatios[i] : 1.0;
      final decayDur = i < decayDurations.length
          ? decayDurations[i]
          : Duration.zero;
      final decayStart = i < decayStartEngineTimes.length
          ? decayStartEngineTimes[i]
          : Duration.zero;
      final hasDecay =
          decayDur > const Duration(milliseconds: 5) &&
          (1.0 - sustainRatio).abs() > 0.005;
      try {
        if (!hasDecay) {
          SoLoud.instance.fadeScheduled(
            handle,
            effectiveAt,
            peak,
            const Duration(milliseconds: 10),
          );
        } else if (effectiveAt <= decayStart) {
          SoLoud.instance.fadeScheduled(
            handle,
            effectiveAt,
            peak,
            const Duration(milliseconds: 6),
          );
          final targetSustain = (peak * sustainRatio).clamp(0.0, 1.0);
          final timeToDecay = decayStart - nowEngine;
          if (timeToDecay > Duration.zero) {
            _volumeTimers.add(
              Timer(timeToDecay, () {
                if (!isReleased && _isValid(handle)) {
                  try {
                    SoLoud.instance.fadeScheduled(
                      handle,
                      decayStart,
                      targetSustain,
                      decayDur,
                      thenStop: stopAtSilence && targetSustain <= 0.0005,
                    );
                  } catch (_) {}
                }
              }),
            );
          }
        } else {
          final elapsedUs = (effectiveAt - decayStart).inMicroseconds;
          final totalDecayUs = decayDur.inMicroseconds;
          final targetSustain = (peak * sustainRatio).clamp(0.0, 1.0);
          if (elapsedUs >= totalDecayUs) {
            SoLoud.instance.fadeScheduled(
              handle,
              effectiveAt,
              targetSustain,
              const Duration(milliseconds: 10),
            );
          } else {
            final t = (elapsedUs / totalDecayUs).clamp(0.0, 1.0);
            final currentVol = (peak + (targetSustain - peak) * t).clamp(
              0.0,
              1.0,
            );
            final remainingUs = totalDecayUs - elapsedUs;
            const rampDur = Duration(milliseconds: 12);
            SoLoud.instance.fadeScheduled(
              handle,
              effectiveAt,
              currentVol,
              rampDur,
            );
            if (remainingUs > 20000) {
              final resumeEngineAt = effectiveAt + rampDur;
              final resumeWallDelay =
                  (effectiveAt > nowEngine
                      ? effectiveAt - nowEngine
                      : Duration.zero) +
                  const Duration(milliseconds: 15);
              final remainingAfterRamp = Duration(
                microseconds: remainingUs - rampDur.inMicroseconds,
              );
              _volumeTimers.add(
                Timer(resumeWallDelay, () {
                  if (!isReleased && _isValid(handle)) {
                    try {
                      SoLoud.instance.fadeScheduled(
                        handle,
                        resumeEngineAt,
                        targetSustain,
                        remainingAfterRamp,
                        thenStop: stopAtSilence && targetSustain <= 0.0005,
                      );
                    } catch (_) {}
                  }
                }),
              );
            }
          }
        }
      } catch (_) {}
    }
  }

  /// Dynamically adjusts the stereo [pan] (`-1.0` to `1.0`) of all active handles.
  void applyPan(double pan) {
    if (isReleased) return;
    if (_lastPan != null && (_lastPan! - pan).abs() < 0.002) {
      return;
    }
    _lastPan = pan;
    for (int i = 0; i < handles.length; i++) {
      final handle = handles[i];
      if (!_isValid(handle)) continue;
      final basePan = i < basePans.length ? basePans[i] : 0.0;
      try {
        SoLoud.instance.setPan(handle, (basePan + pan).clamp(-1.0, 1.0));
      } catch (_) {}
    }
  }
}
