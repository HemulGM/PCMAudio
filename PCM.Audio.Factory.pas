unit PCM.Audio.Factory;

interface

uses
  PCM.Audio.Backend;

// Backends implemented on this platform, regardless of library/device availability.
function SupportedPCMAudioBackends: TPCMAudioBackendKinds;

function CreatePCMAudioBackend(const Format: TPCMAudioFormat; Kind: TPCMAudioBackendKind; Usage: TPCMAudioUsage = TPCMAudioUsage.Game): IPCMAudioBackend; overload;

function CreatePCMAudioBackend(const Format: TPCMAudioFormat; Kind: TPCMAudioBackendKind; Usage: TPCMAudioUsage; out Active: TPCMAudioBackendKind; out SelectionError: string): IPCMAudioBackend; overload;

function CreatePlatformPCMAudioBackend(const Format: TPCMAudioFormat): IPCMAudioBackend; overload;

function CreatePlatformPCMAudioBackend(const Format: TPCMAudioFormat; Usage: TPCMAudioUsage): IPCMAudioBackend; overload;

function PlatformSupportsAudioDeviceSelection: Boolean;

function ListPlatformAudioDevices(Kind: TAudioDeviceKind; const Selected: string = ''): TArray<TAudioDevice>;

implementation

uses
  System.SysUtils, System.TypInfo, PCM.Audio.Null, PCM.Audio.Platform
  {$IF Defined(MSWINDOWS)}
    , PCM.Audio.Windows.MMSystem, PCM.Audio.Windows.DirectSound
  {$ELSEIF Defined(LINUX) and not Defined(ANDROID)}
    , PCM.Audio.Linux.PulseAudio, PCM.Audio.Linux.Alsa
  {$ENDIF}
;

function SupportedPCMAudioBackends: TPCMAudioBackendKinds;
begin
  Result := [TPCMAudioBackendKind.Null];
  for var Backend in PlatformAudioBackends do
    Include(Result, Backend.BackendKind);
end;

function PlatformSupportsAudioDeviceSelection: Boolean;
begin
  for var Backend in PlatformAudioBackends do
    if Backend.SupportsDeviceSelection then
      Exit(True);
  Result := False;
end;

{$IF Defined(MSWINDOWS) or (Defined(LINUX) and not Defined(ANDROID))}
function UniqueHardwareMatch(const Devices: TArray<TAudioDevice>; const HardwareId: string): Integer;
begin
  Result := -1;
  if HardwareId = '' then
    Exit;
  for var Index := 0 to High(Devices) do
    if SameText(Devices[Index].HardwareId, HardwareId) then
    begin
      if Result >= 0 then
        Exit(-1);
      Result := Index;
    end;
end;

function SamePlaybackEndpoint(const Left, Right: string): Boolean;
begin
  {$IFDEF MSWINDOWS}
  Result := SameText(Left, Right);
  {$ELSE}
  Result := Left = Right;
  {$ENDIF}
end;

function ListPlaybackDevices(const Selected: string; out Alternate: string): TArray<TAudioDevice>;
var
  Primary, Secondary: TArray<TAudioDevice>;
begin
  {$IFDEF MSWINDOWS}
  Primary := ListWaveAudioDevices(TAudioDeviceKind.Playback);
  Secondary := TPCMAudioBackendDirectSound.ListDevices(TAudioDeviceKind.Playback);
  if Length(Secondary) > 0 then
  begin
    for var Index := 0 to High(Primary) do
      Primary[Index].HardwareId := DirectSoundEndpointId(Primary[Index].EndpointId);
    for var Index := 0 to High(Secondary) do
      Secondary[Index].HardwareId := Secondary[Index].EndpointId;
  end;
  {$ELSE}
  Primary := ListPulseAudioDevices(TAudioDeviceKind.Playback);
  Secondary := ListAlsaAudioDevices(TAudioDeviceKind.Playback);
  {$ENDIF}

  Alternate := '';
  Result := Copy(Primary);
  for var Index := 0 to High(Primary) do
  begin
    var HardwareId := Primary[Index].HardwareId;
    if UniqueHardwareMatch(Primary, HardwareId) <> Index then
      Continue;
    var Match := UniqueHardwareMatch(Secondary, HardwareId);
    if Match < 0 then
      Continue;

    var SecondaryId := Secondary[Match].EndpointId;
    if SamePlaybackEndpoint(Selected, SecondaryId) then
    begin
      Alternate := Primary[Index].EndpointId;
      Result[Index].EndpointId := Selected;
    end
    else if SamePlaybackEndpoint(Selected, Primary[Index].EndpointId) then
      Alternate := SecondaryId;
    Secondary[Match].EndpointId := '';
  end;
  for var Device in Secondary do
    if Device.EndpointId <> '' then
      Result := Result + [Device];
end;
{$ENDIF}

function ListPlatformAudioDevices(Kind: TAudioDeviceKind; const Selected: string): TArray<TAudioDevice>;
begin
  {$IF Defined(MSWINDOWS) or (Defined(LINUX) and not Defined(ANDROID))}
  if Kind = TAudioDeviceKind.Playback then
  begin
    var Alternate: string;
    Exit(ListPlaybackDevices(Selected, Alternate));
  end;
  {$ENDIF}
  Result := nil;
  for var Backend in PlatformAudioBackends do
    Result := Result + Backend.ListDevices(Kind);
end;

function SelectBackend(const Format: TPCMAudioFormat; Kind: TPCMAudioBackendKind; Usage: TPCMAudioUsage; const EndpointId: string; out Active: TPCMAudioBackendKind; out SelectionError: string): IPCMAudioBackend;
var
  Backends: array[TPCMAudioBackendKind] of TPCMAudioBackendClass;
  Candidate: TPCMAudioBackendKind;
  Choices: TPCMAudioBackendKinds;

  function TryOpen(BackendKind: TPCMAudioBackendKind; const Device: string; out Backend: IPCMAudioBackend): Boolean;
  begin
    Backend := Backends[BackendKind].CreatePlayback(Format, Usage, Device);
    Result := Backend.QueueState.DeviceOpen and (Backend.Error = '');
    if Result then
    begin
      Active := BackendKind;
      SelectionError := '';
    end
    else
    begin
      SelectionError := Backend.Error;
      Backend := nil;
    end;
  end;

begin
  Format.Validate;
  Active := TPCMAudioBackendKind.Null;
  SelectionError := '';
  Choices := [];
  for var Backend in PlatformAudioBackends do
  begin
    Candidate := Backend.BackendKind;
    if (Kind = TPCMAudioBackendKind.Auto) or (Kind = Candidate) then
    begin
      Include(Choices, Candidate);
      Backends[Candidate] := Backend;
    end;
  end;

  if EndpointId <> '' then
    for Candidate in Choices do
      if Backends[Candidate].MatchesEndpoint(EndpointId) then
      begin
        if TryOpen(Candidate, EndpointId, Result) then
          Exit;
        Break; // The preferred endpoint disappeared. Try the defaults.
      end;

  {$IF Defined(LINUX) and not Defined(ANDROID)}
  if (EndpointId <> '') and (Kind in [TPCMAudioBackendKind.ALSA, TPCMAudioBackendKind.PulseAudio]) and
    (Kind in Choices) and not Backends[Kind].MatchesEndpoint(EndpointId) then
  begin
    // The device choice can refer to the same PCM under the other backend.
    var Alternate: string;
    ListPlaybackDevices(EndpointId, Alternate);
    if (Alternate <> '') and Backends[Kind].MatchesEndpoint(Alternate) and
      TryOpen(Kind, Alternate, Result) then
      Exit;
  end;
  {$ENDIF}

  for Candidate in Choices do
    if TryOpen(Candidate, '', Result) then
      Exit;
  if (SelectionError = '') and (Kind <> TPCMAudioBackendKind.Null) then
    if Kind = TPCMAudioBackendKind.Auto then
      SelectionError := 'No native audio backend is available'
    else
      SelectionError := 'Audio backend unavailable: ' +
        GetEnumName(TypeInfo(TPCMAudioBackendKind), Ord(Kind));
  Result := TPCMAudioBackendNull.Create(Format);
end;

function CreatePCMAudioBackend(const Format: TPCMAudioFormat; Kind: TPCMAudioBackendKind; Usage: TPCMAudioUsage; out Active: TPCMAudioBackendKind; out SelectionError: string): IPCMAudioBackend;
begin
  Result := CreatePlatformAudioPlayback(Format, Kind, Usage, SelectBackend, Active, SelectionError);
end;

function CreatePCMAudioBackend(const Format: TPCMAudioFormat; Kind: TPCMAudioBackendKind; Usage: TPCMAudioUsage): IPCMAudioBackend;
var
  Active: TPCMAudioBackendKind;
  SelectionError: string;
begin
  Result := CreatePCMAudioBackend(Format, Kind, Usage, Active, SelectionError);
end;

function CreatePlatformPCMAudioBackend(const Format: TPCMAudioFormat): IPCMAudioBackend;
begin
  Result := CreatePlatformPCMAudioBackend(Format, TPCMAudioUsage.Game);
end;

function CreatePlatformPCMAudioBackend(const Format: TPCMAudioFormat; Usage: TPCMAudioUsage): IPCMAudioBackend;
begin
  Result := CreatePCMAudioBackend(Format, TPCMAudioBackendKind.Auto, Usage);
end;

end.

