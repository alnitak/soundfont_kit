### 1.3.0 (19 Dec 2026)
- **Requires `flutter_soloud` 5.6.1.**
- Added real-time `0xF8` MIDI Clock Slave synchronization (`MidiClockSlave` and `MidiClockSimulator`) in `MidiPlayer`.
- **Click-free note endings**: releases, chokes, All Sound Off (CC 120), `stopMixerOutput()` and `dispose()` now fade notes out instead of cutting them. Each zone of a layered preset ends with its own release.
- **Click-free effects**: CC 1, CC 91 and CC 93 fade the channel effects in and out and follow the controller smoothly. `SoundFontFilterRack.toggle` and `deactivateAll` fade filters over 30 ms.
- Added `SoundFontVoice.scheduleNoteOff()` to plan the release of a voice at an engine time, and `atTime` to `MidiChannelState.stopAllVoicesImmediate()`.

#### Fixes
- Notes played with a `duration` but without `atTime` were silent.
- Notes with a `duration` could be cut at their end without their release, with a click.
- Releasing a preset or an instrument during its attack could bring the sound back up and stop it late.
- The attack of notes scheduled ahead, as in MIDI playback, could be cut short, leaving them almost silent.
- A note played again on the same key no longer cuts the previous one before the new one starts.
- All Sound Off (CC 120) now happens at its time in the song instead of slightly early.
- Per-voice filter: a zone without a filter no longer sounds muffled when it shares its sample with a filtered zone; very resonant filters keep their resonance; cutoffs above 8 kHz now work (they stayed at 1 kHz); the filter now also works on the web.
- After `stopMixerOutput()`, a player with its own mixing bus is heard again.
- The isolate synthesizer renders at the engine's sample rate, so its output is not resampled when the engine runs at 48 kHz.

#### Behaviour changes
- Staccato (`sustain: 0.0`) and releases shorter than 5 ms now end with a 5 ms fade instead of a cut; `SoundFontVoice.stop()` fades over 10 ms (pass `fadeOut: Duration.zero` to cut).
- `SoundFontFilterRack.toggle` fades by default (pass `fade: Duration.zero` to switch at once), and `isActive` reports a filter that is fading out as inactive.
- `MidiChannelState.disposeBus()` now returns a `Future` that completes once the channel has faded out.

### 1.2.0
- **Dual Synthesis Engine (`SoundFontSynthMode`)**:
  - `soloudVoices` (default): added full 6-stage DAHDSR volume envelopes, exclusive class voice choking (e.g., hi-hats), and optional per-voice low-pass filtering (`enablePerVoiceFilter`).
  - `realtimeIsolateSynth` (new): sample-accurate background isolate synthesizer with Volume & Modulation envelopes, resonant State-Variable Filters (SVF), and LFOs across all platforms (including Web).
- **Global & Per-Bus Filter Rack (`SoundFontFilterRack`)**:
  - Support for both global master (`SoundFontFilterRack.global()`) and per-bus (`SoundFontFilterRack.forBus()`) effect chains.
  - Added `compressor`, `limiter`, `parametricEq`, `pitchShift`, `amplitudeModulator`, and 8 custom DSP/VST3 slots (`customSlot0`..`customSlot7`), plus parameter automation (`fadeParameter`, `oscillateParameter`).
- **Per-Channel Mixing Buses in `MidiPlayer`**:
  - Each MIDI channel now routes through its own `Bus` with an independent `filterRack`, isolated `CC 1` (Modulation Wheel), `CC 91` (Reverb Send), and `CC 93` (Chorus Send).
- **Desktop VST3 Plugin Hosting (`SoundFontVst3Manager`)**:
  - Scan and load `.vst3` audio effects and virtual instruments on macOS, Windows, and Linux, with native plugin GUI editor support and hybrid SoundFont + VST3 playback in `MidiPlayer`.
- **Low-Latency `SampleStreamer`**:
  - Added `openRealtimeSampleStream` and `openRealtimeStereoPcmStream` for low-latency real-time PCM streaming.
- **Fixes & Skills**:
  - Fixed SF3 loop offset calculation during seek and playback.
  - Added `soundfont-kit-vst3` agent skill and updated existing skills.

### 1.1.1
- fix web: now it compiles and runs on web
- fix web: add support to drag&drop files also in web

### 1.1.0
- Added Standard MIDI File (`MidiReader` and `MidiPlayer`) support with sample-accurate playback, multi-track parsing, and looping.
- Added RIFF / RMID MIDI container format support.
- Added real-time chord detection (`ChordDetector`), lyric extraction, and tempo map tracking.
- Added channel-level MIDI controls: volume, pan, pitch bend, program change, expression, and mute/solo.
- Unified sustain configuration into a single master `sustain` parameter with natural release envelope fallback.
- Added `baseVolume` parameter to player methods to preserve velocity dynamics independently of channel volume scaling.
- Fixed premature note-off execution and double volume attenuation during MIDI playback.
- Updated default fallback release duration to 250ms for natural acoustic decay.
- Added `soundfont-kit-midi` agent skill.
- Added comprehensive MIDI DAW-style example application with interactive piano roll, real-time FFT visualizer, and channel strips.

### 1.0.2
- removed ".github" for the possible location to install skills

### 1.0.1
- Rename agent skills to hyphenated names for Zed compatibility
- WASM compatibility

### 1.0.0
- First release.
