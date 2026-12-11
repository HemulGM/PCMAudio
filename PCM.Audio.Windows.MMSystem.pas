unit PCM.Audio.Windows.MMSystem;

interface

uses
  System.SysUtils, Winapi.Windows, Winapi.MMSystem, PCM.Audio.Backend;

type
  TWaveAudioDeviceKind = TAudioDeviceKind;

  TWaveAudioDevice = TAudioDevice;

function ListWaveAudioDevices(Kind: TWaveAudioDeviceKind): TArray<TWaveAudioDevice>;

procedure SetPreferredWaveAudioEndpoint(Kind: TWaveAudioDeviceKind; const EndpointId: string);

function PreferredWaveAudioDevice(Kind: TWaveAudioDeviceKind): Cardinal;

type
  TPCMAudioBackendWindows = class(TPCMAudioBackendBase, IPCMAudioBackend, IPCMAudioPlaybackControl)
  private
    type
      TWaveOutApi = record
        Open: function(Device: PHWaveOut; DeviceID: UINT; Format: PWaveFormatEx; Callback, Instance: DWORD_PTR; Flags: DWORD): MMRESULT; stdcall;
        Close: function(Device: HWAVEOUT): MMRESULT; stdcall;
        PrepareHeader: function(Device: HWAVEOUT; Header: PWaveHdr; Size: UINT): MMRESULT; stdcall;
        UnprepareHeader: function(Device: HWAVEOUT; Header: PWaveHdr; Size: UINT): MMRESULT; stdcall; Write: function(Device: HWAVEOUT; Header: PWaveHdr; Size: UINT): MMRESULT; stdcall;
        Reset: function(Device: HWAVEOUT): MMRESULT; stdcall;
        Pause: function(Device: HWAVEOUT): MMRESULT; stdcall;
        Restart: function(Device: HWAVEOUT): MMRESULT; stdcall;
        GetPosition: function(Device: HWAVEOUT; Position: PMMTime; Size: UINT): MMRESULT; stdcall;
        GetErrorText: function(Code: MMRESULT; Text: PWideChar; Size: UINT): MMRESULT; stdcall;
        InGetNumDevs: function: UINT; stdcall;
        OutGetNumDevs: function: UINT; stdcall;
        InMessage: function(Device: HWAVEIN; Msg: UINT; Param1, Param2: DWORD_PTR): MMRESULT; stdcall;
        OutMessage: function(Device: HWAVEOUT; Msg: UINT; Param1, Param2: DWORD_PTR): MMRESULT; stdcall;
        InGetDevCaps: function(DeviceID: UIntPtr; Caps: PWaveInCaps; Size: UINT): MMRESULT; stdcall;
        OutGetDevCaps: function(DeviceID: UIntPtr; Caps: PWaveOutCaps; Size: UINT): MMRESULT; stdcall;
      end;
  private
    FModule: HMODULE;
    FApi: TWaveOutApi;
    FDevice: HWAVEOUT;
    FFormat: TWaveFormatEx;
    FEndpointRevision: Integer;
    FFollowPreferredEndpoint: Boolean;
    FPaused: Boolean;
    FClearPosition, FPositionOffset: UInt64;
    FHeaders: array of TWaveHdr;
    FBuffers: array of array of SmallInt;
    FPrepared: Integer;
    FError: string;
    FSubmittedSamples: UInt64;
    FDroppedSamples: UInt64;
    FClears: Cardinal;
    FBlockFrames: Integer;
    FChannels: Integer;
    class function DeviceCount(const Api: TWaveOutApi; Kind: TWaveAudioDeviceKind): Integer; static;
    class function QueryDevice(const Api: TWaveOutApi; Kind: TWaveAudioDeviceKind; DeviceId, MessageId: Cardinal; Param1, Param2: DWORD_PTR): MMRESULT; static;
    class function DeviceEndpointId(const Api: TWaveOutApi; Kind: TWaveAudioDeviceKind; DeviceId: Cardinal): string; static;
    class function ResolvePreferredDevice(const Api: TWaveOutApi; Kind: TWaveAudioDeviceKind; out Revision: Integer): Cardinal; static;
    procedure CheckDevice;
    procedure OpenDevice(DeviceId: Cardinal);
    constructor CreateForEndpoint(const AudioFormat: TPCMAudioFormat; const EndpointId: string; FollowPreferredEndpoint: Boolean);
    procedure Close;
    function ApplyPause(Value: Boolean): Boolean;
  public
    class function BackendKind: TPCMAudioBackendKind; override;
    class function CreatePlayback(const Format: TPCMAudioFormat; Usage: TPCMAudioUsage; const EndpointId: string): IPCMAudioBackend; override;
    class procedure SetPreferredEndpoint(Kind: TWaveAudioDeviceKind; const EndpointId: string); static;
    class function PreferredDevice(Kind: TWaveAudioDeviceKind): Cardinal; static;
    class function SupportsDeviceSelection: Boolean; override;
    class function AcceptsPlaybackEndpoint: Boolean; override;
    class function MatchesEndpoint(const EndpointId: string): Boolean; override;
    class function ListDevices(Kind: TAudioDeviceKind): TArray<TAudioDevice>; override;
    constructor Create(const AudioFormat: TPCMAudioFormat);
    destructor Destroy; override;
  public { IPCMAudioBackend }
    procedure Clear;
    function SetPaused(Value: Boolean): Boolean;
    procedure Submit(const Samples: array of SmallInt; Count: Integer);
    function QueueState: TPCMAudioQueueState;
    function GetError: string;
  end;

implementation

const
  WAVEOUT_LIBRARY = 'winmm.dll';
  LOAD_LIBRARY_SEARCH_SYSTEM32 = $00000800;

function LoadWaveApi(out Api: TPCMAudioBackendWindows.TWaveOutApi; out Module: HMODULE; out Error: string): Boolean;

  function Resolve(Name: PAnsiChar): Pointer;
  begin
    Result := Winapi.Windows.GetProcAddress(Module, Name);
    if (Result = nil) and (Error = '') then
      Error := 'Missing export in ' + WAVEOUT_LIBRARY + ': ' + string(AnsiString(Name));
  end;

begin
  Error := '';
  Module := LoadLibraryEx(WAVEOUT_LIBRARY, 0, LOAD_LIBRARY_SEARCH_SYSTEM32);
  if Module = 0 then
  begin
    Error := 'Cannot load ' + WAVEOUT_LIBRARY + ': ' + SysErrorMessage(GetLastError);
    Exit(False);
  end;

  @Api.Open := Resolve('waveOutOpen');
  @Api.Close := Resolve('waveOutClose');
  @Api.PrepareHeader := Resolve('waveOutPrepareHeader');
  @Api.UnprepareHeader := Resolve('waveOutUnprepareHeader');
  @Api.Write := Resolve('waveOutWrite');
  @Api.Reset := Resolve('waveOutReset');
  @Api.Pause := Resolve('waveOutPause');
  @Api.Restart := Resolve('waveOutRestart');
  @Api.GetPosition := Resolve('waveOutGetPosition');
  @Api.GetErrorText := Resolve('waveOutGetErrorTextW');
  @Api.InGetNumDevs := Resolve('waveInGetNumDevs');
  @Api.OutGetNumDevs := Resolve('waveOutGetNumDevs');
  @Api.InMessage := Resolve('waveInMessage');
  @Api.OutMessage := Resolve('waveOutMessage');
  @Api.InGetDevCaps := Resolve('waveInGetDevCapsW');
  @Api.OutGetDevCaps := Resolve('waveOutGetDevCapsW');
  Result := Error = '';
  if not Result then
  begin
    Winapi.Windows.FreeLibrary(Module);
    Module := 0;
  end;
end;

const
  // From the Windows SDK mmddk.h. The messages take a WinMM device number.
  DRV_QUERYFUNCTIONINSTANCEID = DRV_RESERVED + 17;
  DRV_QUERYFUNCTIONINSTANCEIDSIZE = DRV_RESERVED + 18;

class function TPCMAudioBackendWindows.DeviceCount(const Api: TPCMAudioBackendWindows.TWaveOutApi; Kind: TWaveAudioDeviceKind): Integer;
begin
  if Kind = TWaveAudioDeviceKind.Capture then
    Result := Api.InGetNumDevs
  else
    Result := Api.OutGetNumDevs;
end;

class function TPCMAudioBackendWindows.QueryDevice(const Api: TPCMAudioBackendWindows.TWaveOutApi; Kind: TWaveAudioDeviceKind; DeviceId, MessageId: Cardinal; Param1, Param2: DWORD_PTR): MMRESULT;
begin
  if Kind = TWaveAudioDeviceKind.Capture then
    Result := Api.InMessage(HWAVEIN(DeviceId), MessageId, Param1, Param2)
  else
    Result := Api.OutMessage(HWAVEOUT(DeviceId), MessageId, Param1, Param2);
end;

class function TPCMAudioBackendWindows.DeviceEndpointId(const Api: TPCMAudioBackendWindows.TWaveOutApi; Kind: TWaveAudioDeviceKind; DeviceId: Cardinal): string;
begin
  Result := '';
  var Bytes: NativeUInt := 0;
  if (QueryDevice(Api, Kind, DeviceId, DRV_QUERYFUNCTIONINSTANCEIDSIZE, DWORD_PTR(@Bytes), 0) <> MMSYSERR_NOERROR) or
    (Bytes <= SizeOf(Char)) then
    Exit;
  var Buffer: string;
  SetLength(Buffer, Bytes div SizeOf(Char));
  if QueryDevice(Api, Kind, DeviceId, DRV_QUERYFUNCTIONINSTANCEID, DWORD_PTR(PChar(Buffer)), Bytes) = MMSYSERR_NOERROR then
    Result := PChar(Buffer);
end;

function ListWaveAudioDevices(Kind: TWaveAudioDeviceKind): TArray<TWaveAudioDevice>;
begin
  Result := TPCMAudioBackendWindows.ListDevices(Kind);
end;

class function TPCMAudioBackendWindows.ListDevices(Kind: TWaveAudioDeviceKind): TArray<TWaveAudioDevice>;
begin
  Result := nil;
  var Api: TPCMAudioBackendWindows.TWaveOutApi;
  var Module: HMODULE;
  var Error: string;
  if not LoadWaveApi(Api, Module, Error) then
    Exit;
  try
    for var DeviceId := 0 to DeviceCount(Api, Kind) - 1 do
    begin
      var Device: TWaveAudioDevice;
      Device.EndpointId := DeviceEndpointId(Api, Kind, DeviceId);
      for var Existing in Result do
        if SameText(Existing.EndpointId, Device.EndpointId) then
        begin
          Device.EndpointId := '';
          Break;
        end;
      if Device.EndpointId = '' then
        Continue;
      if Kind = TWaveAudioDeviceKind.Capture then
      begin
        var Caps: TWaveInCaps;
        if Api.InGetDevCaps(DeviceId, @Caps, SizeOf(Caps)) <> MMSYSERR_NOERROR then
          Continue;
        Device.Name := string(Caps.szPname);
      end
      else
      begin
        var Caps: TWaveOutCaps;
        if Api.OutGetDevCaps(DeviceId, @Caps, SizeOf(Caps)) <> MMSYSERR_NOERROR then
          Continue;
        Device.Name := string(Caps.szPname);
      end;
      Result := Result + [Device];
    end;
  finally
    Winapi.Windows.FreeLibrary(Module);
  end;
end;

procedure SetPreferredWaveAudioEndpoint(Kind: TWaveAudioDeviceKind; const EndpointId: string);
begin
  TPCMAudioBackendWindows.SetPreferredEndpoint(Kind, EndpointId);
end;

class procedure TPCMAudioBackendWindows.SetPreferredEndpoint(Kind: TWaveAudioDeviceKind; const EndpointId: string);
begin
  SetPreferredAudioEndpoint(Kind, EndpointId);
end;

class function TPCMAudioBackendWindows.ResolvePreferredDevice(const Api: TPCMAudioBackendWindows.TWaveOutApi; Kind: TWaveAudioDeviceKind; out Revision: Integer): Cardinal;
begin
  var EndpointId := PreferredAudioEndpoint(Kind, Revision);
  if EndpointId <> '' then
    for var DeviceId := 0 to DeviceCount(Api, Kind) - 1 do
      if SameText(DeviceEndpointId(Api, Kind, DeviceId), EndpointId) then
        Exit(DeviceId);
  Result := WAVE_MAPPER;
end;

function PreferredWaveAudioDevice(Kind: TWaveAudioDeviceKind): Cardinal;
begin
  Result := TPCMAudioBackendWindows.PreferredDevice(Kind);
end;

class function TPCMAudioBackendWindows.PreferredDevice(Kind: TWaveAudioDeviceKind): Cardinal;
begin
  Result := WAVE_MAPPER;
  var Api: TPCMAudioBackendWindows.TWaveOutApi;
  var Module: HMODULE;
  var Error: string;
  if not LoadWaveApi(Api, Module, Error) then
    Exit;
  try
    var Revision: Integer;
    Result := ResolvePreferredDevice(Api, Kind, Revision);
  finally
    Winapi.Windows.FreeLibrary(Module);
  end;
end;

function TPCMAudioBackendWindows.GetError: string;
begin
  CheckDevice;
  Result := FError;
end;

class function TPCMAudioBackendWindows.BackendKind: TPCMAudioBackendKind;
begin
  Result := TPCMAudioBackendKind.WaveOut;
end;

class function TPCMAudioBackendWindows.CreatePlayback(const Format: TPCMAudioFormat; Usage: TPCMAudioUsage; const EndpointId: string): IPCMAudioBackend;
begin
  Result := TPCMAudioBackendWindows.CreateForEndpoint(Format, EndpointId, False);
end;

class function TPCMAudioBackendWindows.AcceptsPlaybackEndpoint: Boolean;
begin
  Result := True;
end;

class function TPCMAudioBackendWindows.MatchesEndpoint(const EndpointId: string): Boolean;
begin
  for var Device in ListDevices(TAudioDeviceKind.Playback) do
    if SameText(Device.EndpointId, EndpointId) then
      Exit(True);
  Result := False;
end;

class function TPCMAudioBackendWindows.SupportsDeviceSelection: Boolean;
begin
  Result := True;
end;

constructor TPCMAudioBackendWindows.Create(const AudioFormat: TPCMAudioFormat);
begin
  CreateForEndpoint(AudioFormat, '', True);
end;

constructor TPCMAudioBackendWindows.CreateForEndpoint(const AudioFormat: TPCMAudioFormat; const EndpointId: string; FollowPreferredEndpoint: Boolean);
begin
  inherited Create;
  FFollowPreferredEndpoint := FollowPreferredEndpoint;
  AudioFormat.Validate;
  if not LoadWaveApi(FApi, FModule, FError) then
    Exit;
  FBlockFrames := AudioFormat.BlockFrames;
  FChannels := AudioFormat.Channels;
  SetLength(FHeaders, AudioFormat.BlockCount);
  SetLength(FBuffers, AudioFormat.BlockCount, AudioFormat.BlockFrames * AudioFormat.Channels);
  FFormat.wFormatTag := WAVE_FORMAT_PCM;
  FFormat.nChannels := AudioFormat.Channels;
  FFormat.nSamplesPerSec := AudioFormat.SampleRate;
  FFormat.wBitsPerSample := 16;
  FFormat.nBlockAlign := FFormat.nChannels * (FFormat.wBitsPerSample div 8);
  FFormat.nAvgBytesPerSec := FFormat.nSamplesPerSec * FFormat.nBlockAlign;
  if FFollowPreferredEndpoint then
    OpenDevice(ResolvePreferredDevice(FApi, TAudioDeviceKind.Playback, FEndpointRevision))
  else if EndpointId = '' then
    OpenDevice(WAVE_MAPPER)
  else
  begin
    for var DeviceId := 0 to DeviceCount(FApi, TAudioDeviceKind.Playback) - 1 do
      if SameText(DeviceEndpointId(FApi, TAudioDeviceKind.Playback, DeviceId), EndpointId) then
      begin
        OpenDevice(DeviceId);
        Exit;
      end;
    FError := 'WaveOut endpoint is unavailable: ' + EndpointId;
  end;
end;

procedure TPCMAudioBackendWindows.CheckDevice;
begin
  if not FFollowPreferredEndpoint or (FModule = 0) or (FEndpointRevision = AudioEndpointRevision(TAudioDeviceKind.Playback)) then
    Exit;
  var DeviceId := ResolvePreferredDevice(FApi, TWaveAudioDeviceKind.Playback, FEndpointRevision);
  Close;
  // The old queue was discarded. Keep position relative to the last Clear.
  FPositionOffset := FSubmittedSamples - FClearPosition;
  OpenDevice(DeviceId);
  if FPaused and (FDevice <> 0) then
    ApplyPause(True);
end;

procedure TPCMAudioBackendWindows.OpenDevice(DeviceId: Cardinal);
begin
  FError := '';
  var Code := FApi.Open(@FDevice, DeviceId, @FFormat, 0, 0, CALLBACK_NULL);
  if FFollowPreferredEndpoint and (Code <> MMSYSERR_NOERROR) and (DeviceId <> WAVE_MAPPER) then
  begin
    FDevice := 0;
    Code := FApi.Open(@FDevice, WAVE_MAPPER, @FFormat, 0, 0, CALLBACK_NULL);
  end;
  if Code = MMSYSERR_NOERROR then
    for var i := 0 to High(FHeaders) do
    begin
      FHeaders[i] := Default(TWaveHdr);
      FHeaders[i].lpData := PAnsiChar(@FBuffers[i, 0]);
      FHeaders[i].dwBufferLength := Length(FBuffers[i]) * SizeOf(SmallInt);
      Code := FApi.PrepareHeader(FDevice, @FHeaders[i], SizeOf(TWaveHdr));
      if Code <> MMSYSERR_NOERROR then
        Break;
      Inc(FPrepared);
    end;
  if Code <> MMSYSERR_NOERROR then
  begin
    var ErrorText: array[0..255] of Char;
    if FApi.GetErrorText(Code, ErrorText, Length(ErrorText)) = MMSYSERR_NOERROR then
      FError := string(ErrorText)
    else
      FError := Format('Cannot open audio output (%d)', [Code]);
    Close;
  end;
end;

destructor TPCMAudioBackendWindows.Destroy;
begin
  Close;
  if FModule <> 0 then
    Winapi.Windows.FreeLibrary(FModule);
  inherited;
end;

procedure TPCMAudioBackendWindows.Clear;
begin
  CheckDevice;
  if FDevice <> 0 then
  begin
    FApi.Reset(FDevice);
    FClears := (UInt64(FClears) + 1) and $FFFFFFFF;
  end;
  FClearPosition := FSubmittedSamples;
  FPositionOffset := 0;
end;

function TPCMAudioBackendWindows.QueueState: TPCMAudioQueueState;
begin
  CheckDevice;
  Result := Default(TPCMAudioQueueState);
  Result.SubmittedSamples := FSubmittedSamples;
  Result.DroppedSamples := FDroppedSamples;
  Result.Clears := FClears;
  Result.DeviceOpen := FDevice <> 0;
  for var i := 0 to FPrepared - 1 do
    if (FHeaders[i].dwFlags and WHDR_INQUEUE) <> 0 then
      Inc(Result.QueuedBlocks);
  if FDevice = 0 then
    Exit;
  var Position: TMMTime;
  FillChar(Position, SizeOf(Position), 0);
  Position.wType := TIME_SAMPLES;
  if FApi.GetPosition(FDevice, @Position, SizeOf(Position)) = MMSYSERR_NOERROR then
    case Position.wType of
      TIME_SAMPLES:
        begin
          Result.PlayedSamples := (FPositionOffset + Position.sample) and High(Cardinal);
          Result.PositionKnown := True;
        end;
      TIME_BYTES:
        begin
          Result.PlayedSamples := (FPositionOffset + Position.cb div Cardinal(FChannels * SizeOf(SmallInt))) and High(Cardinal);
          Result.PositionKnown := True;
        end;
    end;
end;

procedure TPCMAudioBackendWindows.Close;
begin
  if FDevice = 0 then
    Exit;
  FApi.Reset(FDevice);
  FClears := (UInt64(FClears) + 1) and $FFFFFFFF;
  for var i := 0 to FPrepared - 1 do
    FApi.UnprepareHeader(FDevice, @FHeaders[i], SizeOf(TWaveHdr));
  FPrepared := 0;
  FApi.Close(FDevice);
  FDevice := 0;
end;

function TPCMAudioBackendWindows.SetPaused(Value: Boolean): Boolean;
begin
  CheckDevice;
  Result := ApplyPause(Value);
  if Result then
    FPaused := Value;
end;

function TPCMAudioBackendWindows.ApplyPause(Value: Boolean): Boolean;
begin
  Result := False;
  if FDevice = 0 then
    Exit;
  var Code: MMRESULT;
  if Value then
    Code := FApi.Pause(FDevice)
  else
    Code := FApi.Restart(FDevice);
  Result := Code = MMSYSERR_NOERROR;
  if not Result and (Code <> MMSYSERR_NOTSUPPORTED) then
  begin
    FError := 'Audio device playback control failed';
    Close;
  end;
end;

procedure TPCMAudioBackendWindows.Submit(const Samples: array of SmallInt; Count: Integer);
begin
  if Count <= 0 then
    Exit;

  if Count > FBlockFrames then
    raise EArgumentOutOfRangeException.Create('Audio block is too large');

  var SampleCount := Count * FChannels;

  if SampleCount > Length(Samples) then
    raise EArgumentOutOfRangeException.Create('Not enough PCM samples');

  CheckDevice;
  if FDevice = 0 then
  begin
    Inc(FDroppedSamples, Count);
    Exit;
  end;

  var ByteCount := SampleCount * SizeOf(SmallInt);

  for var I := 0 to FPrepared - 1 do
    if (FHeaders[I].dwFlags and WHDR_INQUEUE) = 0 then
    begin
      Move(Samples[0], FBuffers[I, 0], ByteCount);
      FHeaders[I].dwBufferLength := ByteCount;

      var Code := FApi.Write(FDevice, @FHeaders[I], SizeOf(TWaveHdr));
      if Code <> MMSYSERR_NOERROR then
      begin
        Inc(FDroppedSamples, Count);
        FError := 'Audio device stopped accepting samples';
        Close;
      end
      else
        Inc(FSubmittedSamples, Count);

      Exit;
    end;

  // Все буферы заняты — отбрасываем новый блок, чтобы не увеличивать latency.
  Inc(FDroppedSamples, Count);
end;

end.

