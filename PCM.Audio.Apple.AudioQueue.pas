unit PCM.Audio.Apple.AudioQueue;

interface

uses
  System.SysUtils, PCM.Audio.Backend;

const
  // AudioQueueStart can return this while a new output device is priming.
  AUDIO_QUEUE_ERR_CANNOT_START_YET = -66665;

type
  // C ABI declarations shared by macOS and iOS AudioToolbox. Keep natural
  // alignment: pointer fields in AudioQueueBuffer are aligned on 64-bit Apple.
  TAppleStreamFormat = record
    SampleRate: Double;
    FormatID: UInt32;
    FormatFlags: UInt32;
    BytesPerPacket: UInt32;
    FramesPerPacket: UInt32;
    BytesPerFrame: UInt32;
    ChannelsPerFrame: UInt32;
    BitsPerChannel: UInt32;
    Reserved: UInt32;
  end;

  PAppleStreamFormat = ^TAppleStreamFormat;

  TAppleQueueBuffer = record
    Capacity: Cardinal;
    Data: Pointer;
    ByteSize: Cardinal;
    UserData: Pointer;
    PacketCapacity: Cardinal;
    PacketDescriptions: Pointer;
    PacketCount: Cardinal;
  end;

  PAppleQueueBuffer = ^TAppleQueueBuffer;

  TAppleOutputCallback = procedure(UserData, Queue: Pointer; Buffer: PAppleQueueBuffer); cdecl;

  TAppleSelectDevice = function(Queue: Pointer; const EndpointId: string): Integer;

  TAppleAudioApi = record
    NewOutput: function(Format: PAppleStreamFormat; Callback: TAppleOutputCallback; UserData, RunLoop, RunLoopMode: Pointer; Flags: Cardinal; out Queue: Pointer): Integer; cdecl;
    AllocateBuffer: function(Queue: Pointer; Size: Cardinal; out Buffer: PAppleQueueBuffer): Integer; cdecl;
    EnqueueBuffer: function(Queue: Pointer; Buffer: PAppleQueueBuffer; PacketCount: Cardinal; Packets: Pointer): Integer; cdecl;
    Start: function(Queue, StartTime: Pointer): Integer; cdecl;
    Stop: function(Queue: Pointer; Immediate: Boolean): Integer; cdecl;
    Dispose: function(Queue: Pointer; Immediate: Boolean): Integer; cdecl;
    ActivateSession: function: Boolean;
    function Complete: Boolean;
  end;

  {$IF Defined(MACOS) and not Defined(IOS)}
  TAppleInputCallback = procedure(UserData, Queue: Pointer; Buffer: PAppleQueueBuffer; StartTime: Pointer; PacketCount: Cardinal; Packets: Pointer); cdecl;
  {$ENDIF}

  TPCMAudioBackendApple = class(TPCMAudioBackendBase, IPCMAudioBackend)
  private
    FApi: TAppleAudioApi;
    FSelectDevice: TAppleSelectDevice;
    FQueue: Pointer;
    FBuffers: array of PAppleQueueBuffer;
    FBusy: array of Integer;
    // AudioQueueStart is asynchronous. This prevents a second Start call
    // before kAudioQueueProperty_IsRunning has caught up on macOS.
    FStartRequested: Integer;
    FSubmitted, FDropped: UInt64;
    FClears: Cardinal;
    FError: string;
    FAudioFormat: TPCMAudioFormat;
    FEndpointRevision: Integer;
    procedure CheckDevice;
    procedure OpenPreferredDevice;
    procedure OpenDevice(const EndpointId: string);
    procedure CloseDevice;
    procedure Fail(const Operation: string; Code: Integer);
    function EnsureStarted: Boolean;
    {$IF Defined(MACOS) and not Defined(IOS)}
    class function SelectQueueDevice(Queue: Pointer; const EndpointId: string): Integer; static;
    {$ENDIF}
    class procedure BufferReturned(UserData, Queue: Pointer; Buffer: PAppleQueueBuffer); static; cdecl;
  public
    class function BackendKind: TPCMAudioBackendKind; override;
    class function CreatePlayback(const Format: TPCMAudioFormat; Usage: TPCMAudioUsage; const EndpointId: string): IPCMAudioBackend; override;
    {$IF Defined(MACOS) and not Defined(IOS)}
    class function OpenInputQueue(const EndpointId: string; SampleRate, BufferFrames: Integer; Callback: TAppleInputCallback; UserData: Pointer): Pointer; static;
    class procedure RecycleInputBuffer(Queue: Pointer; Buffer: PAppleQueueBuffer); static;
    class procedure CloseInputQueue(Queue: Pointer); static;
    {$ENDIF}
    class function SupportsDeviceSelection: Boolean; override;
    class function ListDevices(Kind: TAudioDeviceKind): TArray<TAudioDevice>; override;
    constructor Create(const AudioFormat: TPCMAudioFormat); overload;
    constructor Create(const AudioFormat: TPCMAudioFormat; const Api: TAppleAudioApi; SelectDevice: TAppleSelectDevice = nil); overload;
    destructor Destroy; override;
    procedure Clear;
    procedure Submit(const Samples: array of SmallInt; Count: Integer);
    function QueueState: TPCMAudioQueueState;
    function GetError: string;
  end;

{$IF Defined(MACOS) and not Defined(IOS)}
function ListAppleAudioDevices(Kind: TAudioDeviceKind): TArray<TAudioDevice>;

function OpenAppleInputQueue(const EndpointId: string; SampleRate, BufferFrames: Integer; Callback: TAppleInputCallback; UserData: Pointer): Pointer;

procedure RecycleAppleInputBuffer(Queue: Pointer; Buffer: PAppleQueueBuffer);

procedure CloseAppleInputQueue(Queue: Pointer);
{$ENDIF}

implementation

uses
  {$IF Defined(MACOS) and not Defined(IOS)}
  Macapi.CoreAudio, Macapi.CoreFoundation,
  {$ENDIF}
  {$IFDEF IOS}
  iOSapi.AVFAudio, Macapi.ObjCRuntime,
  {$ENDIF}
  System.SyncObjs;

const
  {$IF Defined(MACOS) or Defined(IOS)}
  AudioToolbox = '/System/Library/Frameworks/AudioToolbox.framework/AudioToolbox';
  {$ENDIF}
  {$IF Defined(MACOS) and not Defined(IOS)}
  CoreAudio = '/System/Library/Frameworks/CoreAudio.framework/CoreAudio';
  {$ENDIF}
  {$IFDEF IOS}
  AVFoundation = '/System/Library/Frameworks/AVFoundation.framework/AVFoundation';
  {$ENDIF}
  // Two emulation blocks provide about 33–46 ms of PCM before AudioQueueStart.
  // This avoids an immediate startup underrun on macOS audio devices.
  START_QUEUE_BLOCKS = 2;

function ApplePCMFormat(SampleRate, Channels: Integer): TAppleStreamFormat;
begin
  Result := Default(TAppleStreamFormat);
  Result.SampleRate := SampleRate;
  Result.FormatID := $6C70636D; // 'lpcm'
  Result.FormatFlags := 4 or 8; // signed integer, packed, little endian
  Result.BytesPerPacket := Channels * SizeOf(SmallInt);
  Result.FramesPerPacket := 1;
  Result.BytesPerFrame := Result.BytesPerPacket;
  Result.ChannelsPerFrame := Channels;
  Result.BitsPerChannel := 16;
end;

{$IF Defined(MACOS) or Defined(IOS)}

function ActivateAppleSession: Boolean; forward;

{$IF Defined(MACOS) and not Defined(IOS)}
type
  TAudioQueueNewInput = function(Format: PAppleStreamFormat; Callback: TAppleInputCallback; UserData, RunLoop, RunLoopMode: Pointer; Flags: Cardinal; out Queue: Pointer): Integer; cdecl;

  TAudioQueueSetProperty = function(Queue: Pointer; PropertyId: Cardinal; Value: Pointer; Size: Cardinal): Integer; cdecl;

  TAudioObjectGetPropertyData = function(Device: AudioObjectID; Address: PAudioObjectPropertyAddress; QualifierSize: UInt32; Qualifier: Pointer; DataSize: PUInt32; Data: Pointer): Integer; cdecl;

  TAudioObjectGetPropertyDataSize = function(Device: AudioObjectID; Address: PAudioObjectPropertyAddress; QualifierSize: UInt32; Qualifier: Pointer; DataSize: PUInt32): Integer; cdecl;
{$ENDIF}

var
  AudioToolboxLock: TCriticalSection;
  AudioToolboxModule: HMODULE;
  NativeApi: TAppleAudioApi;
  {$IF Defined(MACOS) and not Defined(IOS)}
  AudioQueueNewInput: TAudioQueueNewInput;
  AudioQueueSetProperty: TAudioQueueSetProperty;
  {$ENDIF}
  {$IFDEF IOS}
  SessionModule: HMODULE;
  {$ENDIF}

function LoadAudioToolbox: Boolean;
begin
  AudioToolboxLock.Acquire;
  try
    if AudioToolboxModule = 0 then
    begin
      AudioToolboxModule := LoadLibrary(AudioToolbox);
      if AudioToolboxModule = 0 then
        Exit(False);
      @NativeApi.NewOutput := GetProcAddress(AudioToolboxModule, 'AudioQueueNewOutput');
      @NativeApi.AllocateBuffer := GetProcAddress(AudioToolboxModule, 'AudioQueueAllocateBuffer');
      @NativeApi.EnqueueBuffer := GetProcAddress(AudioToolboxModule, 'AudioQueueEnqueueBuffer');
      @NativeApi.Start := GetProcAddress(AudioToolboxModule, 'AudioQueueStart');
      @NativeApi.Stop := GetProcAddress(AudioToolboxModule, 'AudioQueueStop');
      @NativeApi.Dispose := GetProcAddress(AudioToolboxModule, 'AudioQueueDispose');
      {$IF Defined(MACOS) and not Defined(IOS)}
      @AudioQueueNewInput := GetProcAddress(AudioToolboxModule, 'AudioQueueNewInput');
      @AudioQueueSetProperty := GetProcAddress(AudioToolboxModule, 'AudioQueueSetProperty');
      {$ENDIF}
    end;
    {$IFDEF IOS}
    if SessionModule = 0 then
    begin
      SessionModule := LoadLibrary(libAVFAudio);
      if SessionModule = 0 then
        SessionModule := LoadLibrary(AVFoundation);
    end;
    if (SessionModule = 0) or (objc_getClass('AVAudioSession') = nil) then
      Exit(False);
    {$ENDIF}
    if not Assigned(NativeApi.ActivateSession) then
      NativeApi.ActivateSession := ActivateAppleSession;
    Result := NativeApi.Complete;
  finally
    AudioToolboxLock.Release;
  end;
end;

{$IF Defined(MACOS) and not Defined(IOS)}
class function TPCMAudioBackendApple.SelectQueueDevice(Queue: Pointer; const EndpointId: string): Integer;
const
  kAudioQueueProperty_CurrentDevice = $61716364; // 'aqcd', a CFStringRef
begin
  var UID := CFStringCreateWithCharacters(nil, Pointer(PChar(EndpointId)), Length(EndpointId));
  if UID = nil then
    Exit(-50); // paramErr
  try
    Result := AudioQueueSetProperty(Queue, kAudioQueueProperty_CurrentDevice, @UID, SizeOf(UID));
  finally
    CFRelease(UID);
  end;
end;

function ListAppleAudioDevices(Kind: TAudioDeviceKind): TArray<TAudioDevice>;
begin
  Result := TPCMAudioBackendApple.ListDevices(Kind);
end;

class function TPCMAudioBackendApple.ListDevices(Kind: TAudioDeviceKind): TArray<TAudioDevice>;

  function AppleDeviceString(GetProperty: TAudioObjectGetPropertyData; Device: AudioDeviceID; PropertyId: Cardinal): string;
  begin
    Result := '';
    var Address: AudioObjectPropertyAddress;
    Address.mSelector := PropertyId;
    Address.mScope := kAudioObjectPropertyScopeGlobal;
    Address.mElement := kAudioObjectPropertyElementMaster;
    var Value: CFStringRef := nil;
    var Size: UInt32 := SizeOf(Value);
    if (GetProperty(Device, @Address, 0, nil, @Size, @Value) <> 0) or (Value = nil) then
      Exit;
    try
      var Count := CFStringGetLength(Value);
      SetLength(Result, Count);
      if Count > 0 then
        CFStringGetCharacters(Value, CFRangeMake(0, Count), Pointer(PChar(Result)));
    finally
      CFRelease(Value);
    end;
  end;

begin
  Result := nil;
  var Module := LoadLibrary(CoreAudio);
  if Module = 0 then
    Exit;
  try
    var GetProperty: TAudioObjectGetPropertyData;
    var GetPropertySize: TAudioObjectGetPropertyDataSize;
    @GetProperty := GetProcAddress(Module, 'AudioObjectGetPropertyData');
    @GetPropertySize := GetProcAddress(Module, 'AudioObjectGetPropertyDataSize');
    if not Assigned(GetProperty) or not Assigned(GetPropertySize) then
      Exit;
    var Address: AudioObjectPropertyAddress;
    Address.mSelector := kAudioHardwarePropertyDevices;
    Address.mScope := kAudioObjectPropertyScopeGlobal;
    Address.mElement := kAudioObjectPropertyElementMaster;
    var Size: UInt32 := 0;
    if (GetPropertySize(kAudioObjectSystemObject, @Address, 0, nil, @Size) <> 0) or
      (Size < SizeOf(AudioDeviceID)) then
      Exit;
    var Devices: TArray<AudioDeviceID>;
    SetLength(Devices, Size div SizeOf(AudioDeviceID));
    if GetProperty(kAudioObjectSystemObject, @Address, 0, nil, @Size, @Devices[0]) <> 0 then
      Exit;
    SetLength(Devices, Size div SizeOf(AudioDeviceID));
    Address.mSelector := kAudioDevicePropertyStreams;
    if Kind = TAudioDeviceKind.Capture then
      Address.mScope := kAudioObjectPropertyScopeInput
    else
      Address.mScope := kAudioObjectPropertyScopeOutput;
    for var Id in Devices do
    begin
      var StreamBytes: UInt32 := 0;
      if (GetPropertySize(Id, @Address, 0, nil, @StreamBytes) <> 0) or (StreamBytes = 0) then
        Continue;
      var Device: TAudioDevice;
      Device.EndpointId := AppleDeviceString(GetProperty, Id, kAudioDevicePropertyDeviceUID);
      if Device.EndpointId = '' then
        Continue;
      Device.Name := AppleDeviceString(GetProperty, Id, kAudioObjectPropertyName);
      if Device.Name = '' then
        Device.Name := Device.EndpointId;
      Result := Result + [Device];
    end;
  finally
    FreeLibrary(Module);
  end;
end;

function OpenAppleInputQueue(const EndpointId: string; SampleRate, BufferFrames: Integer; Callback: TAppleInputCallback; UserData: Pointer): Pointer;
begin
  Result := TPCMAudioBackendApple.OpenInputQueue(EndpointId, SampleRate, BufferFrames, Callback, UserData);
end;

class function TPCMAudioBackendApple.OpenInputQueue(const EndpointId: string; SampleRate, BufferFrames: Integer; Callback: TAppleInputCallback; UserData: Pointer): Pointer;
begin
  Result := nil;
  if not LoadAudioToolbox or not Assigned(AudioQueueNewInput) or
    ((EndpointId <> '') and not Assigned(AudioQueueSetProperty)) then
    Exit;
  var Format := ApplePCMFormat(SampleRate, 1);
  var Queue: Pointer := nil;
  if AudioQueueNewInput(@Format, Callback, UserData, nil, nil, 0, Queue) <> 0 then
    Exit;
  try
    if (EndpointId <> '') and (SelectQueueDevice(Queue, EndpointId) <> 0) then
      Exit;
    for var Index := 1 to 4 do
    begin
      var Buffer: PAppleQueueBuffer;
      if (NativeApi.AllocateBuffer(Queue, BufferFrames * SizeOf(SmallInt), Buffer) <> 0) or
        (NativeApi.EnqueueBuffer(Queue, Buffer, 0, nil) <> 0) then
        Exit;
    end;
    if NativeApi.Start(Queue, nil) = 0 then
    begin
      Result := Queue;
      Queue := nil;
    end;
  finally
    CloseInputQueue(Queue);
  end;
end;

procedure RecycleAppleInputBuffer(Queue: Pointer; Buffer: PAppleQueueBuffer);
begin
  TPCMAudioBackendApple.RecycleInputBuffer(Queue, Buffer);
end;

class procedure TPCMAudioBackendApple.RecycleInputBuffer(Queue: Pointer; Buffer: PAppleQueueBuffer);
begin
  NativeApi.EnqueueBuffer(Queue, Buffer, 0, nil);
end;

procedure CloseAppleInputQueue(Queue: Pointer);
begin
  TPCMAudioBackendApple.CloseInputQueue(Queue);
end;

class procedure TPCMAudioBackendApple.CloseInputQueue(Queue: Pointer);
begin
  if Queue <> nil then
    NativeApi.Dispose(Queue, True);
end;
{$ENDIF}

function ActivateAppleSession: Boolean;
begin
  {$IFDEF IOS}
  // Use the application's session/category (and respect the silent switch).
  // Activation is also retried when an interrupted queue is started again.
  Result := TAVAudioSession.OCClass.sharedInstance.setActive(True, nil);
  {$ELSE}
  Result := True;
  {$ENDIF}
end;

{$ENDIF}
function TAppleAudioApi.Complete: Boolean;
begin
  Result :=
    Assigned(NewOutput) and
    Assigned(AllocateBuffer) and
    Assigned(EnqueueBuffer) and
    Assigned(Start) and
    Assigned(Stop) and
    Assigned(Dispose) and
    Assigned(ActivateSession);
end;

class function TPCMAudioBackendApple.BackendKind: TPCMAudioBackendKind;
begin
  Result := TPCMAudioBackendKind.AudioQueue;
end;

class function TPCMAudioBackendApple.CreatePlayback(const Format: TPCMAudioFormat; Usage: TPCMAudioUsage; const EndpointId: string): IPCMAudioBackend;
begin
  Result := TPCMAudioBackendApple.Create(Format);
end;

class function TPCMAudioBackendApple.SupportsDeviceSelection: Boolean;
begin
  {$IF Defined(MACOS) and not Defined(IOS)}
  Result := True;
  {$ELSE}
  Result := False;
  {$ENDIF}
end;

{$IF not Defined(MACOS) or Defined(IOS)}
class function TPCMAudioBackendApple.ListDevices(Kind: TAudioDeviceKind): TArray<TAudioDevice>;
begin
  Result := nil;
end;
{$ENDIF}

constructor TPCMAudioBackendApple.Create(const AudioFormat: TPCMAudioFormat);
begin
  inherited Create;
  AudioFormat.Validate;
  FAudioFormat := AudioFormat;
  {$IF Defined(MACOS) or Defined(IOS)}
  if not LoadAudioToolbox then
  begin
    FError := 'Cannot load the Apple audio framework or its required symbols';
    Exit;
  end;
  FApi := NativeApi;
  {$IF Defined(MACOS) and not Defined(IOS)}
  if Assigned(AudioQueueSetProperty) then
    FSelectDevice := SelectQueueDevice;
  {$ENDIF}
  OpenPreferredDevice;
  {$ELSE}
  FError := 'Audio Queue is unavailable on this platform';
  {$ENDIF}
end;

constructor TPCMAudioBackendApple.Create(const AudioFormat: TPCMAudioFormat; const Api: TAppleAudioApi; SelectDevice: TAppleSelectDevice);
begin
  inherited Create;
  AudioFormat.Validate;
  FAudioFormat := AudioFormat;
  FApi := Api;
  FSelectDevice := SelectDevice;
  if not FApi.Complete then
    FError := 'Incomplete AudioQueue function table'
  else
    OpenPreferredDevice;
end;

procedure TPCMAudioBackendApple.CheckDevice;
begin
  if not Assigned(FSelectDevice) or
    (FEndpointRevision = AudioEndpointRevision(TAudioDeviceKind.Playback)) or not FApi.Complete then
    Exit;
  if FQueue <> nil then
    FClears := (UInt64(FClears) + 1) and High(Cardinal);
  CloseDevice;
  OpenPreferredDevice;
end;

procedure TPCMAudioBackendApple.OpenPreferredDevice;
begin
  var EndpointId := '';
  if Assigned(FSelectDevice) then
    EndpointId := PreferredAudioEndpoint(TAudioDeviceKind.Playback, FEndpointRevision);
  OpenDevice(EndpointId);
  if (FQueue = nil) and (EndpointId <> '') then
    OpenDevice('');
end;

procedure TPCMAudioBackendApple.OpenDevice(const EndpointId: string);
begin
  FError := '';
  var Format := ApplePCMFormat(FAudioFormat.SampleRate, FAudioFormat.Channels);
  // A nil run loop delivers callbacks on Audio Queue's internal thread.
  var Code := FApi.NewOutput(@Format, BufferReturned, Self, nil, nil, 0, FQueue);
  if Code <> 0 then
  begin
    FQueue := nil;
    Fail('create', Code);
    Exit;
  end;
  if EndpointId <> '' then
  begin
    Code := FSelectDevice(FQueue, EndpointId);
    if Code <> 0 then
    begin
      Fail('select device', Code);
      Exit;
    end;
  end;
  SetLength(FBuffers, FAudioFormat.BlockCount);
  SetLength(FBusy, FAudioFormat.BlockCount);
  for var i := 0 to High(FBuffers) do
  begin
    Code := FApi.AllocateBuffer(FQueue,
      FAudioFormat.BlockFrames * FAudioFormat.Channels * SizeOf(SmallInt), FBuffers[i]);
    if Code <> 0 then
    begin
      Fail('allocate buffer', Code);
      Exit;
    end;
  end;
end;

class procedure TPCMAudioBackendApple.BufferReturned(UserData, Queue: Pointer; Buffer: PAppleQueueBuffer);
begin
  var Backend := TPCMAudioBackendApple(UserData);
  // No locks, allocations or native calls on the callback thread. Buffer
  // return means reusable, not audibly played; do not invent a playback clock.
  for var i := 0 to High(Backend.FBuffers) do
    if Backend.FBuffers[i] = Buffer then
    begin
      TInterlocked.Exchange(Backend.FBusy[i], 0);
      // A completely drained queue needs a new start after a later Submit.
      // This is only a recovery path; continuous emulation retains the start.
      for var j := 0 to High(Backend.FBusy) do
        if TInterlocked.CompareExchange(Backend.FBusy[j], 0, 0) <> 0 then
          Exit;
      TInterlocked.Exchange(Backend.FStartRequested, 0);
      Exit;
    end;
end;

procedure TPCMAudioBackendApple.CloseDevice;
begin
  if FQueue = nil then
    Exit;
  // Synchronous disposal stops callbacks and frees all native buffers. Never
  // hold a callback lock here, and retain Self/buffer pointers until it returns.
  FApi.Dispose(FQueue, True);
  FQueue := nil;
  TInterlocked.Exchange(FStartRequested, 0);
  for var i := 0 to High(FBuffers) do
  begin
    FBuffers[i] := nil;
    FBusy[i] := 0;
  end;
end;

destructor TPCMAudioBackendApple.Destroy;
begin
  CloseDevice;
  inherited;
end;

procedure TPCMAudioBackendApple.Fail(const Operation: string; Code: Integer);
begin
  FError := Format('Audio Queue %s: OSStatus %d', [Operation, Code]);
  CloseDevice;
end;

function TPCMAudioBackendApple.EnsureStarted: Boolean;
begin
  Result := False;
  if TInterlocked.CompareExchange(FStartRequested, 0, 0) <> 0 then
    Exit(True);
  var QueuedBlocks := 0;
  for var i := 0 to High(FBusy) do
    Inc(QueuedBlocks, TInterlocked.CompareExchange(FBusy[i], 0, 0));
  var StartQueueBlocks := Length(FBuffers);
  if StartQueueBlocks > START_QUEUE_BLOCKS then
    StartQueueBlocks := START_QUEUE_BLOCKS;
  if QueuedBlocks < StartQueueBlocks then
    Exit;
  if TInterlocked.CompareExchange(FStartRequested, 1, 0) <> 0 then
    Exit(True);
  if not FApi.ActivateSession() then
  begin
    TInterlocked.Exchange(FStartRequested, 0);
    // An iOS interruption can temporarily deny activation. Clear queued
    // stale sound and try again on a subsequent Submit, without spinning.
    Clear;
    if FQueue <> nil then
      FError := 'Audio session activation unavailable';
    Exit;
  end;
  var Code := FApi.Start(FQueue, nil);
  if Code = AUDIO_QUEUE_ERR_CANNOT_START_YET then
  begin
    // Keep the PCM already queued. The next Submit retries once more data
    // is available instead of closing a healthy but not-yet-primed device.
    TInterlocked.Exchange(FStartRequested, 0);
    Exit;
  end;
  if Code <> 0 then
  begin
    TInterlocked.Exchange(FStartRequested, 0);
    Fail('start', Code);
    Exit;
  end;
  FError := '';
  Result := True;
end;

procedure TPCMAudioBackendApple.Clear;
begin
  CheckDevice;
  if FQueue = nil then
    Exit;
  var Code := FApi.Stop(FQueue, True); // synchronous stop also resets the queue
  if Code <> 0 then
  begin
    Fail('stop', Code);
    Exit;
  end;
  for var i := 0 to High(FBusy) do
    TInterlocked.Exchange(FBusy[i], 0);
  TInterlocked.Exchange(FStartRequested, 0);
  FClears := (UInt64(FClears) + 1) and $FFFFFFFF;
end;

procedure TPCMAudioBackendApple.Submit(const Samples: array of SmallInt; Count: Integer);
begin
  if (Count < 0) or (Count > FAudioFormat.BlockFrames) or
    (Count * FAudioFormat.Channels > Length(Samples)) then
    raise EArgumentOutOfRangeException.Create('Invalid audio frame count');
  if Count = 0 then
    Exit;
  CheckDevice;
  if FQueue <> nil then
    for var i := 0 to High(FBuffers) do
      if TInterlocked.CompareExchange(FBusy[i], 1, 0) = 0 then
      begin
        var ByteCount := Count * FAudioFormat.Channels * SizeOf(SmallInt);
        Move(Samples[0], FBuffers[i].Data^, ByteCount);
        FBuffers[i].ByteSize := ByteCount;
        var Code := FApi.EnqueueBuffer(FQueue, FBuffers[i], 0, nil);
        if Code <> 0 then
        begin
          Inc(FDropped, Count);
          Fail('enqueue', Code);
          Exit;
        end;
        Inc(FSubmitted, Count);
        EnsureStarted;
        Exit;
      end;
  Inc(FDropped, Count);
  // A stopped/interrupted full queue must still get a chance to restart.
  if FQueue <> nil then
    EnsureStarted;
end;

function TPCMAudioBackendApple.QueueState: TPCMAudioQueueState;
begin
  CheckDevice;
  Result := Default(TPCMAudioQueueState);
  Result.SubmittedSamples := FSubmitted;
  Result.DroppedSamples := FDropped;
  Result.Clears := FClears;
  Result.DeviceOpen := FQueue <> nil;
  for var i := 0 to High(FBusy) do
    Inc(Result.QueuedBlocks, TInterlocked.CompareExchange(FBusy[i], 0, 0));
end;

function TPCMAudioBackendApple.GetError: string;
begin
  CheckDevice;
  Result := FError;
end;

{$IF Defined(MACOS) or Defined(IOS)}
initialization
  AudioToolboxLock := TCriticalSection.Create;

finalization
  {$IFDEF IOS}
  if SessionModule <> 0 then
    FreeLibrary(SessionModule);
  {$ENDIF}
  if AudioToolboxModule <> 0 then
    FreeLibrary(AudioToolboxModule);
  AudioToolboxLock.Free;
{$ENDIF}

end.

