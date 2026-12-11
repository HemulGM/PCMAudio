# PCM audio layer

`PCM` is a portable PCM audio output layer. 

## Composition

| Unit | Purpose |
| --- | --- |
| `PCM.Audio` | Public facade: `TPCMAudio`, queue format and status. |
| `PCM.Audio.Backend` | The `IPCMAudioBackend` contract and common record types. |
| `PCM.Audio.Factory` | Selects a backend from the platform list and handles fallback. |
| `PCM.Audio.Platform` | Lists the native backend classes for the target. |
| `PCM.Audio.Windows.MMSystem` | Windows WaveOut (`winmm`). |
| `PCM.Audio.Windows.DirectSound` | Optional Windows DirectSound streaming buffer (`dsound`). |
| `PCM.Audio.Android.AudioTrack` | Android `AudioTrack`. |
| `PCM.Audio.Linux.Alsa` | ALSA. |
| `PCM.Audio.Linux.PulseAudio` | Optional asynchronous PulseAudio client (`libpulse.so.0`). |
| `PCM.Audio.Apple.AudioQueue` | macOS/iOS Audio Queue. |
| `PCM.Audio.Null` | Silent backend for unsupported platforms and tests. |

## Usage

```pascal
uses PCM.Audio;

var AudioFormat: TPCMAudioFormat;
AudioFormat.SampleRate := 44100;
AudioFormat.Channels := 1;
AudioFormat.BlockFrames := 1024;
AudioFormat.BlockCount := 4;

var Audio := TPCMAudio.Create(AudioFormat);
try
  Audio.Submit(Samples, FrameCount);
  var State := Audio.QueueState;
  if Audio.Error <> '' then
  begin
    // Pass Audio.Error to the log or the application status.
  end;
finally
  Audio.Free;
end;
```

`Samples` contains signed 16-bit PCM values (`SmallInt`) in
interleaved order. `Count` is the number of **frames**, not the number of values: for
stereo format, the array must contain at least `Count * Channels`
of elements. The `Count` must be in the range from `0` to `BlockFrames`.

Create, use, and destroy `TPCMAudio` in a single thread. This is especially
important for backends, whose native resources and callbacks are linked to
the owner's thread.

## Queue and errors

`Submit` does not wait for playback: the backend copies the block to its own buffer and
returns control. If the device is full or unavailable, frames
are discarded, which is reflected in `DroppedSamples`.

`QueueState` returns a snapshot of the status:

| Field | Value |
| --- | --- |
| `SubmittedSamples` | The accumulated number of frames received. |
| `DroppedSamples` | The accumulated number of dropped frames. |
| `Clears` | The number of cleanup calls; the counter is 32-bit. |
| `PlayedSamples` | Playback position, valid only for `PositionKnown = True`; can be reset after `Clear`. |
| `QueuedBlocks` | Estimation of the number of blocks awaiting output. |
| `DeviceOpen` | The device is successfully opened. |
| `PositionKnown` | The backend was able to determine the playback position. |

`Clear` immediately discards pending playback. The cumulative counters
of received and dropped frames are not reset to zero. Errors in the native backend are
available through the `Error` property; the application must periodically read it and
the queue status, rather than waiting for an exception for every device error.

## Selecting and switching backends

| Platform | Native backends in `Auto` order |
| --- | --- |
| Windows | `WaveOut`, `DirectSound` |
| Linux | `ALSA`, `PulseAudio` |
| Android | `AudioTrack` |
| macOS and iOS | `AudioQueue` |

`Auto` tries the native backends in order and selects the first that opens the
requested PCM format. On Linux, a configured preferred endpoint is tried first
when it matches the selection. If all attempts fail, or an explicitly requested backend
cannot be opened, playback goes to `Null` until the next selection. `Null` can
also be selected directly for silent output. Use `SupportedPCMAudioBackends`
from `PCM.Audio.Factory` to enumerate the choices implemented on the platform.

```pascal
uses PCM.Audio;

var Audio := TPCMAudio.Create(AudioFormat, TPCMAudioBackendKind.WaveOut);
try
  // On the thread that owns Audio:
  var SwitchError: string;
  if not Audio.SwitchBackend(TPCMAudioBackendKind.DirectSound, SwitchError) then
    Writeln(SwitchError);
finally
  Audio.Free;
end;
```

`BackendKind` gives the active backend. Inspect `SelectionError` after opening
to diagnose a fallback, and `Error` for problems with an already open device.
`SwitchBackend` returns false and supplies a diagnostic when it selects `Null`
because the requested native output is unavailable. Replacing the backend
discards queued PCM and starts with fresh backend counters, playback position
and pause state. Rebase playback clocks and submit new PCM after switching.

The native entry points for `winmm.dll`, `dsound.dll`, `libasound.so.2`,
`libpulse.so.0` and Apple's audio frameworks are resolved on demand. A backend
retains its library handles until its device and callbacks are shut down.
Android resolves its `AudioTrack` classes through JNI.

Use the injection constructor for custom device options or an implementation of
`IPCMAudioBackend`. Its initial `BackendKind` is `Custom`; it can also switch to
a built-in backend.

```pascal
uses PCM.Audio, PCM.Audio.Windows.DirectSound;

var Audio := TPCMAudio.Create(AudioFormat,
  TPCMAudioBackendDirectSound.Create(AudioFormat));
```

On Linux, use `PCM.Audio.Linux.PulseAudio` and
`TPCMAudioBackendPulseAudio.Create(AudioFormat)` instead. Its optional second
argument is a UTF-8 sink name; an empty name selects the server's default sink.
DirectSound accepts an optional window HWND; zero uses the desktop HWND.
Neither backend bundles binaries: DirectSound uses Windows' system API, and
PulseAudio loads the installed system client library. Linux also needs an
accessible PulseAudio-compatible server.

DirectSound services and silences its ring on a private worker thread, even when
the owner stops polling. PulseAudio uses its native threaded main loop and copies
data through the asynchronous API. Both support mono/stereo PCM16, bounded queues
(including short blocks), paused preroll, and cumulative submitted/dropped counters.
Opening PulseAudio and acknowledging pause/flush operations have a three-second
deadline. `Submit` never waits for those acknowledgements or for playback/buffer
space. Closing cancels operations, joins native/worker threads and never drains.

## Enumerating devices

WaveOut, DirectSound, ALSA, PulseAudio and macOS Audio Queue expose
`ListDevices(Kind)`. DirectSound enumerates playback devices. `SupportsDeviceSelection`
describes whether a backend offers device selection. `ListDevices` returns the
current inventory and may be empty when the library, server or device is
unavailable. `ListPlatformAudioDevices` combines these inventories.

On Windows and Linux, `SetPreferredAudioEndpoint` changes the active playback
device on the audio thread through `PCM.Audio.EndpointPlayback`. `Auto` can
follow an endpoint to a different backend. An explicit backend stays selected
and uses its default device if the requested endpoint belongs to another
backend or is unavailable. Reopening discards queued PCM and preserves the
cumulative queue counters.

## Android audio usage

Choose the Android AudioAttributes usage per instance, without changing the PCM
format or process-wide flags:

```pascal
var Player := TPCMAudio.Create(AudioFormat, TPCMAudioUsage.Media); // USAGE_MEDIA
var Game := TPCMAudio.Create(AudioFormat, TPCMAudioUsage.Game);   // USAGE_GAME
```

The original `TPCMAudio.Create(AudioFormat)` keeps `Game` for compatibility.
The same overload is available on `CreatePlatformPCMAudioBackend` and
`TPCMAudioBackendAndroid`. Other platforms ignore the usage hint. Each Android
device retains its usage when AudioTrack is recreated after a dead device;
the setting takes effect at creation. `CONTENT_TYPE_MUSIC` and the existing
start-threshold configuration are unchanged.

## Adding a backend

The new implementation must implement the `IPCMAudioBackend` and honor the contract:

1. Copy the input PCM data before returning from the `Submit`.
2. Do not block the calling thread while waiting for playback.
3. Limit the queue to `BlockCount` blocks and account for overflow in `DroppedSamples`.
4. Cancel the pending playback in `Clear`.
5. Stop native callbacks before releasing buffers.
6. Report device failure via `Error` and `QueueState`.

For a built-in backend, derive from `TPCMAudioBackendBase`, implement
`BackendKind` and `CreatePlayback`, then add the class to
`PCM.Audio.Platform` for the relevant target. Clients can inject their own
`IPCMAudioBackend` directly through the constructor.

## Optional playback control

`TPCMAudio.SetPaused(Boolean)` forwards to `IPCMAudioPlaybackControl` when a
backend supports paused preroll. It returns false for an unsupported capability
without changing the normal Submit contract. Existing clients continue to play
immediately unless they call this method. WaveOut, DirectSound and PulseAudio
support it; Submit still copies and queues PCM while paused.
Callers can fill a bounded queue before restarting playback. Clear resets the
device position, so device-clock users must rebase their submitted-frame epoch.

## Backend validation

`Tests/PCMBackendTests.dproj` is a console test project with Debug/Release and
Win32/Win64/Linux64 targets. It selects DirectSound on Windows and PulseAudio
on Linux, exercises actual devices with silent PCM, and fails when a device/server
is unavailable. It covers mono/stereo, pause/preroll, short blocks, overflow,
clearing, playback positions, underrun/reuse, factory selection and Linux errors.
Build with `MSBuild Tests/PCMBackendTests.dproj /t:Build /p:Config=Debug /p:Platform=Win64`,
then run `Tests/Win64/Debug/PCMBackendTests.exe`. Repeat for Release and Win32.

Native API references: [DirectSound streaming](https://learn.microsoft.com/en-us/previous-versions/windows/desktop/ee419014%28v%3Dvs.85%29),
[PulseAudio streams](https://www.freedesktop.org/software/pulseaudio/doxygen/streams.html),
[PulseAudio threaded main loop](https://www.freedesktop.org/software/pulseaudio/doxygen/threaded_mainloop.html),
[Android AudioAttributes](https://developer.android.com/reference/android/media/AudioAttributes).
