unit PCM.Audio.platform;

interface

uses
  PCM.Audio.Backend;

// Enumeration order for device lists. Auto uses the backend kind order.
function PlatformAudioBackends: TArray<TPCMAudioBackendClass>;

function CreatePlatformAudioPlayback(const Format: TPCMAudioFormat; Kind: TPCMAudioBackendKind; Usage: TPCMAudioUsage; SelectBackend: TPCMAudioBackendSelector; out Active: TPCMAudioBackendKind; out SelectionError: string): IPCMAudioBackend;

implementation

uses
  PCM.Audio.EndpointPlayback
  {$IF Defined(MSWINDOWS)}
    , PCM.Audio.Windows.MMSystem, PCM.Audio.Windows.DirectSound
  {$ELSEIF Defined(ANDROID)}
    , PCM.Audio.Android.AudioTrack
  {$ELSEIF Defined(LINUX)}
    , PCM.Audio.Linux.PulseAudio, PCM.Audio.Linux.Alsa
  {$ELSEIF Defined(MACOS) or Defined(IOS)}
    , PCM.Audio.Apple.AudioQueue
  {$ENDIF}
;

function PlatformAudioBackends: TArray<TPCMAudioBackendClass>;
begin
  {$IF Defined(MSWINDOWS)}
  Result := [TPCMAudioBackendWindows, TPCMAudioBackendDirectSound];
  {$ELSEIF Defined(ANDROID)}
  Result := [TPCMAudioBackendAndroid];
  {$ELSEIF Defined(LINUX)}
  Result := [TPCMAudioBackendPulseAudio, TPCMAudioBackendLinux];
  {$ELSEIF Defined(MACOS) or Defined(IOS)}
  Result := [TPCMAudioBackendApple];
  {$ELSE}
  Result := nil;
  {$ENDIF}
end;

function CreatePlatformAudioPlayback(const Format: TPCMAudioFormat; Kind: TPCMAudioBackendKind; Usage: TPCMAudioUsage; SelectBackend: TPCMAudioBackendSelector; out Active: TPCMAudioBackendKind; out SelectionError: string): IPCMAudioBackend;
begin
  for var Provider in PlatformAudioBackends do
    if ((Kind = TPCMAudioBackendKind.Auto) or (Kind = Provider.BackendKind)) and Provider.AcceptsPlaybackEndpoint then
    begin
      var Playback := TPCMAudioEndpointPlayback.Create(Format, Kind, Usage, SelectBackend);
      Result := Playback;
      Active := Playback.GetBackendKind;
      SelectionError := Playback.GetSelectionError;
      Exit;
    end;
  Result := SelectBackend(Format, Kind, Usage, '', Active, SelectionError);
end;

end.

