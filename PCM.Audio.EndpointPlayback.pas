unit PCM.Audio.EndpointPlayback;

interface

uses
  PCM.Audio.Backend;

type
  TPCMAudioEndpointPlayback = class(TInterfacedObject, IPCMAudioBackend, IPCMAudioPlaybackControl, IPCMAudioBackendSelection)
  private
    FFormat: TPCMAudioFormat;
    FUsage: TPCMAudioUsage;
    FSelectBackend: TPCMAudioBackendSelector;
    FBackend: IPCMAudioBackend;
    FEndpointRevision: Integer;
    FKind, FActive: TPCMAudioBackendKind;
    FSelectionError: string;
    FPreviousSubmitted, FPreviousDropped: UInt64;
    FPreviousClears: Cardinal;
    FSubmittedAtClear, FPositionOffset: UInt64;
    FPaused: Boolean;
    procedure CheckDevice;
    procedure OpenBackend(const EndpointId: string);
  public
    constructor Create(const Format: TPCMAudioFormat; Kind: TPCMAudioBackendKind; Usage: TPCMAudioUsage; SelectBackend: TPCMAudioBackendSelector);
    procedure Clear;
    procedure Submit(const Samples: array of SmallInt; Count: Integer);
    function QueueState: TPCMAudioQueueState;
    function SetPaused(Value: Boolean): Boolean;
    function GetError: string;
    function GetBackendKind: TPCMAudioBackendKind;
    function GetSelectionError: string;
  end;

implementation

uses
  System.SysUtils;

constructor TPCMAudioEndpointPlayback.Create(const Format: TPCMAudioFormat; Kind: TPCMAudioBackendKind; Usage: TPCMAudioUsage; SelectBackend: TPCMAudioBackendSelector);
begin
  inherited Create;
  FFormat := Format;
  FKind := Kind;
  FUsage := Usage;
  FSelectBackend := SelectBackend;
  OpenBackend(PreferredAudioEndpoint(TAudioDeviceKind.Playback, FEndpointRevision));
end;

procedure TPCMAudioEndpointPlayback.OpenBackend(const EndpointId: string);
begin
  FBackend := FSelectBackend(FFormat, FKind, FUsage, EndpointId, FActive, FSelectionError);
end;

function TPCMAudioEndpointPlayback.GetBackendKind: TPCMAudioBackendKind;
begin
  CheckDevice;
  Result := FActive;
end;

function TPCMAudioEndpointPlayback.GetSelectionError: string;
begin
  CheckDevice;
  Result := FSelectionError;
end;

procedure TPCMAudioEndpointPlayback.CheckDevice;
begin
  if FEndpointRevision = AudioEndpointRevision(TAudioDeviceKind.Playback) then
    Exit;
  var EndpointId := PreferredAudioEndpoint(TAudioDeviceKind.Playback, FEndpointRevision);
  var State := FBackend.QueueState;
  Inc(FPreviousSubmitted, State.SubmittedSamples);
  FPositionOffset := FPreviousSubmitted - FSubmittedAtClear;
  Inc(FPreviousDropped, State.DroppedSamples);
  FPreviousClears := (UInt64(FPreviousClears) + State.Clears + Cardinal(State.DeviceOpen)) and High(Cardinal);
  FBackend := nil;
  OpenBackend(EndpointId);
  if FPaused then
  begin
    var Control: IPCMAudioPlaybackControl;
    if Supports(FBackend, IPCMAudioPlaybackControl, Control) then
      Control.SetPaused(True);
  end;
end;

procedure TPCMAudioEndpointPlayback.Clear;
begin
  CheckDevice;
  FBackend.Clear;
  FSubmittedAtClear := FPreviousSubmitted + FBackend.QueueState.SubmittedSamples;
  FPositionOffset := 0;
end;

procedure TPCMAudioEndpointPlayback.Submit(const Samples: array of SmallInt; Count: Integer);
begin
  CheckDevice;
  FBackend.Submit(Samples, Count);
end;

function TPCMAudioEndpointPlayback.QueueState: TPCMAudioQueueState;
begin
  CheckDevice;
  Result := FBackend.QueueState;
  Inc(Result.SubmittedSamples, FPreviousSubmitted);
  Inc(Result.DroppedSamples, FPreviousDropped);
  Result.Clears := (UInt64(Result.Clears) + FPreviousClears) and High(Cardinal);
  if Result.PositionKnown then
    // Rebase the new hardware clock to the stream position after the discarded queue.
    Result.PlayedSamples := (UInt64(Result.PlayedSamples) + FPositionOffset) and High(Cardinal);
end;

function TPCMAudioEndpointPlayback.SetPaused(Value: Boolean): Boolean;
begin
  CheckDevice;
  var Control: IPCMAudioPlaybackControl;
  Result := False;
  if Supports(FBackend, IPCMAudioPlaybackControl, Control) then
    Result := Control.SetPaused(Value);
  if Result or not Value then
    FPaused := Value;
end;

function TPCMAudioEndpointPlayback.GetError: string;
begin
  CheckDevice;
  Result := FBackend.Error;
end;

end.

