unit PCM.Audio.Backend;

interface

type
  {$SCOPEDENUMS ON}
  TAudioDeviceKind = (Playback, Capture);

  TPCMAudioUsage = (Game, Media);

  TPCMAudioBackendKind = (Auto, Null, WaveOut, DirectSound, ALSA, PulseAudio, AudioTrack, AudioQueue, Custom);

  TPCMAudioBackendKinds = set of TPCMAudioBackendKind;
  {$SCOPEDENUMS OFF}

  TAudioDevice = record
    EndpointId: string;
    Name: string;
    // Optional identity shared by backends on the same host during enumeration.
    HardwareId: string;
  end;

  TPCMAudioFormat = record
    SampleRate: Integer;
    Channels: Integer;
    BlockFrames: Integer;
    BlockCount: Integer;
    procedure Validate;
  end;

  TPCMAudioQueueState = record
    // Lifetime counters; Clear does not discard submitted/dropped totals.
    SubmittedSamples: UInt64;
    DroppedSamples: UInt64;
    // Clears and the device playback position wrap at 32 bits.
    Clears: Cardinal;
    // PlayedSamples is valid only when PositionKnown, and may reset on Clear.
    PlayedSamples: Cardinal;
    QueuedBlocks: Integer;
    DeviceOpen: Boolean;
    PositionKnown: Boolean;
  end;

  // PCM16 signed samples. Create, use and release on the
  // owning thread. Implementations synchronize their own native callbacks.
  // Submit must copy samples before returning and must not wait for playback.
  // Keep at most AUDIO_BLOCK_COUNT blocks; count overflow as dropped samples.
  // Clear discards pending playback. Destruction stops callbacks before freeing
  // their buffers. Device failures are exposed through Error and QueueState.
  IPCMAudioBackend = interface
    ['{7AF07CE4-5773-485D-8427-A2065839694C}']
    procedure Clear;
    // The facade validates 0 < Count <= Min(Length(Samples), AUDIO_BLOCK_SAMPLES).
    procedure Submit(const Samples: array of SmallInt; Count: Integer);
    function QueueState: TPCMAudioQueueState;
    function GetError: string;
    property Error: string read GetError;
  end;

  TPCMAudioBackendBase = class(TInterfacedObject)
  public
    class function BackendKind: TPCMAudioBackendKind; virtual; abstract;
    class function CreatePlayback(const Format: TPCMAudioFormat; Usage: TPCMAudioUsage; const EndpointId: string): IPCMAudioBackend; virtual; abstract;
    class function SupportsDeviceSelection: Boolean; virtual;
    class function ListDevices(Kind: TAudioDeviceKind): TArray<TAudioDevice>; virtual;
    // True when CreatePlayback can open a caller-supplied playback endpoint.
    class function AcceptsPlaybackEndpoint: Boolean; virtual;
    class function MatchesEndpoint(const EndpointId: string): Boolean; virtual;
  end;

  TPCMAudioBackendClass = class of TPCMAudioBackendBase;

  TPCMAudioBackendSelector = function(const Format: TPCMAudioFormat; Kind: TPCMAudioBackendKind; Usage: TPCMAudioUsage; const EndpointId: string; out Active: TPCMAudioBackendKind; out SelectionError: string): IPCMAudioBackend;

  // Optional: queue a complete preroll before starting the device clock.
  // Existing backends/clients retain their immediate-playback contract.
  IPCMAudioPlaybackControl = interface
    ['{8D33CC5A-C27F-4AAD-8452-294E424B0D01}']
    function SetPaused(Value: Boolean): Boolean;
  end;

type
  IPCMAudioBackendSelection = interface
    ['{30EA7316-007B-44E0-AC95-C7309A1BF4DC}']
    function GetBackendKind: TPCMAudioBackendKind;
    function GetSelectionError: string;
  end;

procedure SetPreferredAudioEndpoint(Kind: TAudioDeviceKind; const EndpointId: string);

function PreferredAudioEndpoint(Kind: TAudioDeviceKind; out Revision: Integer): string;

function AudioEndpointRevision(Kind: TAudioDeviceKind): Integer;

implementation

uses
  System.SysUtils, System.SyncObjs;

var
  EndpointLock: TCriticalSection;
  EndpointIds: array[TAudioDeviceKind] of string;
  EndpointRevisions: array[TAudioDeviceKind] of Integer;

procedure SetPreferredAudioEndpoint(Kind: TAudioDeviceKind; const EndpointId: string);
begin
  EndpointLock.Acquire;
  try
    if EndpointIds[Kind] <> EndpointId then
    begin
      EndpointIds[Kind] := EndpointId;
      TInterlocked.Increment(EndpointRevisions[Kind]);
    end;
  finally
    EndpointLock.Release;
  end;
end;

function PreferredAudioEndpoint(Kind: TAudioDeviceKind; out Revision: Integer): string;
begin
  EndpointLock.Acquire;
  try
    Result := EndpointIds[Kind];
    Revision := EndpointRevisions[Kind];
  finally
    EndpointLock.Release;
  end;
end;

function AudioEndpointRevision(Kind: TAudioDeviceKind): Integer;
begin
  Result := TInterlocked.CompareExchange(EndpointRevisions[Kind], 0, 0);
end;

class function TPCMAudioBackendBase.SupportsDeviceSelection: Boolean;
begin
  Result := False;
end;

class function TPCMAudioBackendBase.ListDevices(Kind: TAudioDeviceKind): TArray<TAudioDevice>;
begin
  Result := nil;
end;

class function TPCMAudioBackendBase.AcceptsPlaybackEndpoint: Boolean;
begin
  Result := False;
end;

class function TPCMAudioBackendBase.MatchesEndpoint(const EndpointId: string): Boolean;
begin
  Result := False;
end;

procedure TPCMAudioFormat.Validate;
begin
  if (SampleRate <= 0) or (Channels < 1) or (Channels > 2) or
    (BlockFrames <= 0) or (BlockCount <= 0) or
    (Int64(BlockFrames) * Channels * SizeOf(SmallInt) > MaxInt) or
    (Int64(BlockFrames) * BlockCount > MaxInt) or
    (Int64(BlockFrames) * BlockCount * Channels * SizeOf(SmallInt) > MaxInt) or
    (Int64(SampleRate) * Channels * SizeOf(SmallInt) > MaxInt) then
    raise EArgumentOutOfRangeException.Create('Invalid PCM audio format');
end;

initialization
  EndpointLock := TCriticalSection.Create;

finalization
  EndpointLock.Free;

end.

