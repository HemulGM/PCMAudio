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

function ListPlatformAudioDevices(Kind: TAudioDeviceKind): TArray<TAudioDevice>;

implementation

uses
  System.TypInfo, PCM.Audio.Null, PCM.Audio.Platform;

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

function ListPlatformAudioDevices(Kind: TAudioDeviceKind): TArray<TAudioDevice>;
begin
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
