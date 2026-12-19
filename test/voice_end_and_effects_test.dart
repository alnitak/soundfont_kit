import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_soloud/flutter_soloud.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:soundfont_kit/soundfont_kit.dart';

/// Tests of how voices end (planned note-offs, releases, stops), of the
/// per-voice filter and of the channel effects. They play through the audio
/// device.
void main() {
  late SoundFontFile sf;
  late SampleInfo loopSample;
  final meter = _PeakMeter();

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (MethodCall methodCall) async => Directory.systemTemp.path,
        );
    await SoLoud.instance.init(bufferSize: 1024);
    SoLoud.instance.setAudioDeviceIdleTimeout(null);
    meter.start();
    sf = await SoundFontFile.fromFile('example/assets/RatAttack.sf2');
    // A mono sample with a loop plays for as long as its voice lasts, so the
    // end of the voice is the end of its envelope.
    loopSample = sf.samples.firstWhere(
      (s) =>
          s.isMono &&
          s.compression == SampleCompression.pcm16 &&
          s.loopEnd - s.loopStart >= 16,
    );
    // Engine time well past the durations used below.
    await _wait(1200);
  });

  tearDownAll(() async {
    await meter.stop();
    SoLoud.instance.deinit();
  });

  Duration now() => SoLoud.instance.getEngineTime();
  bool isPlaying(SoundFontVoice voice) =>
      voice.handles.any(SoLoud.instance.getIsValidVoiceHandle);

  Zone loopZone({
    double? attack,
    double? hold,
    double? decay,
    double? sustain,
    double release = 0.1,
    double? cutoff,
  }) => Zone(
    sampleRef: loopSample,
    loopMode: LoopMode.continuous,
    volEnvAttack: attack,
    volEnvHold: hold,
    volEnvDecay: decay,
    volEnvSustain: sustain,
    volEnvRelease: release,
    initialFilterCutoff: cutoff,
  );

  group('Notes with a duration', () {
    test('a note played now with a duration is heard', () async {
      final player = sf.createPlayer();
      meter.reset();
      final voice = await player.playPreset(
        sf.presets[1],
        key: 60,
        duration: const Duration(milliseconds: 800),
      );
      expect(isPlaying(voice), isTrue);
      await _wait(300);
      expect(meter.peak, greaterThan(0.05));
      await player.dispose();
    });

    test(
      'a note played now ends with its release after its duration',
      () async {
        final player = sf.createPlayer();
        final voice = await player.playSample(
          loopSample,
          zone: loopZone(release: 0.3),
          duration: const Duration(milliseconds: 200),
        );
        await _wait(100);
        expect(voice.isReleased, isFalse);
        // In the release: still fading out.
        await _wait(250);
        expect(voice.isReleased, isTrue);
        expect(isPlaying(voice), isTrue);
        await _wait(450);
        expect(isPlaying(voice), isFalse);
        await player.dispose();
      },
    );

    test('a scheduled note ends at its note-off even when its decay to '
        'silence is longer', () async {
      final player = sf.createPlayer();
      final voice = await player.playSample(
        loopSample,
        zone: loopZone(decay: 3.0, sustain: 1.0, release: 0.1),
        atTime: now() + const Duration(milliseconds: 100),
        duration: const Duration(milliseconds: 200),
      );
      await _wait(250);
      expect(isPlaying(voice), isTrue);
      // Note-off at 300 ms, release 100 ms: over well before the decay.
      await _wait(450);
      expect(isPlaying(voice), isFalse);
      await player.dispose();
    });
  });

  group('Releases', () {
    test('releasing an instrument cancels the decay of its zones', () async {
      final player = sf.createPlayer();
      final instrument = Instrument(
        id: 0,
        name: 'decaying',
        zones: [loopZone(attack: 0.1, hold: 0, decay: 3.0, sustain: 1.0)],
      );
      final voice = await player.playInstrument(instrument, key: 60);
      await _wait(50);
      // Released during the attack, before the decay starts at 100 ms.
      await voice.release();
      await _wait(450);
      expect(isPlaying(voice), isFalse);
      await player.dispose();
    });

    test('a release never makes a voice last longer', () async {
      final player = sf.createPlayer();
      final voice = await player.playSample(
        loopSample,
        zone: loopZone(release: 2.0),
      );
      await _wait(100);
      await voice.choke();
      await voice.release();
      await _wait(250);
      expect(isPlaying(voice), isFalse);
      await player.dispose();
    });

    test('the attack of a scheduled note is not cut by its decay', () async {
      final player = sf.createPlayer();
      final voice = await player.playSample(
        loopSample,
        velocity: 127,
        zone: loopZone(attack: 0.2, hold: 0, decay: 2.0, sustain: 0.06),
        atTime: now() + const Duration(milliseconds: 300),
      );
      // The attack runs from 300 to 500 ms: at 520 ms the voice is near its
      // peak, which is about 1 for full velocity.
      await _wait(520);
      final volume = SoLoud.instance.getVolume(voice.handles.single);
      expect(volume, greaterThan(0.7));
      await voice.stop();
      await player.dispose();
    });

    test(
      'a note replayed later dampens the previous one when it starts',
      () async {
        final player = sf.createPlayer();
        final first = await player.playSample(
          loopSample,
          key: 60,
          zone: loopZone(release: 2.0),
        );
        await player.playSample(
          loopSample,
          key: 60,
          zone: loopZone(release: 2.0),
          atTime: now() + const Duration(milliseconds: 300),
        );
        await _wait(150);
        expect(isPlaying(first), isTrue);
        await _wait(350);
        expect(isPlaying(first), isFalse);
        await player.dispose();
      },
    );

    test('stop fades the voice out and completes when it has ended', () async {
      final player = sf.createPlayer();
      final voice = await player.playSample(loopSample, zone: loopZone());
      await _wait(100);
      final stopped = voice.stop();
      expect(isPlaying(voice), isTrue);
      await stopped;
      expect(isPlaying(voice), isFalse);
      await player.dispose();
    });
  });

  group('Per-voice filter', () {
    test('a zone without a filter plays dry on a sample whose filter another '
        'zone activated', () async {
      final player = sf.createPlayer();
      final filtered = await player.playSample(
        loopSample,
        zone: loopZone(cutoff: 1200),
        trackVoice: false,
      );
      final plain = await player.playSample(
        loopSample,
        zone: loopZone(),
        trackVoice: false,
      );
      final biquad = plain.sources.single.filters.biquadResonantFilter;
      expect(biquad.isActive, isTrue);
      expect(
        biquad.wet(soundHandle: filtered.handles.single).value,
        closeTo(1, 1e-6),
      );
      expect(
        biquad.wet(soundHandle: plain.handles.single).value,
        closeTo(0, 1e-6),
      );
      await player.dispose();
    });

    test('a strong SF2 resonance stays within the range of the biquad', () {
      final params = VoiceCalculator.calculateFilterParams(
        zone: const Zone(initialFilterCutoff: 1000, initialFilterQ: 90),
      );
      expect(params.enabled, isTrue);
      expect(
        params.resonanceQ,
        lessThanOrEqualTo(BiquadResonantEnum.resonance.max),
      );
    });
  });

  group('Channel effects and All Sound Off', () {
    test('the reverb send fades the reverb out, and back in when it comes '
        'back within the fade', () async {
      final ch = MidiChannelState(channel: 0);
      final bus = ch.ensureBus();
      // Something must play through the bus for the fade to take time.
      final player = sf.createPlayer();
      final voice = await player.playSample(
        loopSample,
        zone: loopZone(),
        busId: bus.busId,
      );
      final reverb = bus.filters.freeverbFilter;

      ch.applyReverbSend(0.5);
      expect(reverb.isActive, isTrue);
      // A filter that nothing has played through yet is removed at once.
      await _wait(100);
      ch.applyReverbSend(0);
      // Fading out, not removed at once.
      expect(reverb.isActive, isTrue);
      await _wait(300);
      expect(reverb.isActive, isFalse);

      ch.applyReverbSend(0.5);
      await _wait(100);
      ch.applyReverbSend(0);
      ch.applyReverbSend(0.5);
      await _wait(300);
      expect(reverb.isActive, isTrue);

      await voice.stop();
      await player.dispose();
      await ch.disposeBus();
    });

    test('the filter rack fades a filter out and keeps it when turned back on '
        'during the fade', () async {
      final player = sf.createPlayer();
      final bus = player.enableMixingBus();
      final voice = await player.playSample(loopSample, zone: loopZone());
      final rack = player.busFilters;

      rack.toggle(SoundFontFilterType.echo, true);
      expect(rack.isActive(SoundFontFilterType.echo), isTrue);
      await _wait(100);
      rack.toggle(SoundFontFilterType.echo, false);
      expect(rack.isActive(SoundFontFilterType.echo), isFalse);
      // Still fading out in the engine.
      expect(bus.filters.echoFilter.isActive, isTrue);
      rack.toggle(SoundFontFilterType.echo, true);
      await _wait(300);
      expect(bus.filters.echoFilter.isActive, isTrue);
      expect(rack.isActive(SoundFontFilterType.echo), isTrue);

      await voice.stop();
      await player.dispose();
    });

    test('All Sound Off fades the voices out at its time', () async {
      final ch = MidiChannelState(channel: 0);
      final player = sf.createPlayer();
      final voice = await player.playSample(
        loopSample,
        zone: loopZone(release: 2.0),
        trackVoice: false,
      );
      ch.markNoteOn(60);
      ch.addVoice(60, voice);

      await ch.stopAllVoicesImmediate(
        atTime: now() + const Duration(milliseconds: 200),
      );
      await _wait(100);
      expect(isPlaying(voice), isTrue);
      await _wait(300);
      expect(isPlaying(voice), isFalse);

      final second = await player.playSample(
        loopSample,
        zone: loopZone(release: 2.0),
        trackVoice: false,
      );
      ch.markNoteOn(62);
      ch.addVoice(62, second);
      // A voice that has not been heard yet is stopped at once.
      await _wait(100);
      final stopped = ch.stopAllVoicesImmediate();
      // Fading out, not cut.
      expect(isPlaying(second), isTrue);
      await stopped;
      expect(isPlaying(second), isFalse);
      await player.dispose();
    });
  });

  test('stopMixerOutput keeps the mixing bus of the player playing', () async {
    final player = sf.createPlayer();
    player.enableMixingBus();
    await player.playPreset(sf.presets[1], key: 60);
    await _wait(100);
    await player.stopMixerOutput();
    await _wait(100);
    meter.reset();
    await player.playPreset(sf.presets[1], key: 60);
    await _wait(300);
    expect(meter.peak, greaterThan(0.05));
    await player.dispose();
  });
}

Future<void> _wait(int ms) => Future<void>.delayed(Duration(milliseconds: ms));

/// The peak level of what the engine plays, read from its output stream.
class _PeakMeter {
  double peak = 0;
  StreamSubscription<Uint8List>? _sub;

  void start() {
    _sub = SoLoud.instance
        .startMixerOutputStream(
          format: MixerOutputFormat.pcmF32le,
          chunkPCMFrames: 2048,
        )
        .listen((chunk) {
          final samples = chunk.buffer.asFloat32List(
            chunk.offsetInBytes,
            chunk.lengthInBytes ~/ 4,
          );
          for (final s in samples) {
            if (s.abs() > peak) peak = s.abs();
          }
        });
  }

  void reset() => peak = 0;

  Future<void> stop() async {
    await _sub?.cancel();
    SoLoud.instance.stopMixerOutputStream();
  }
}
