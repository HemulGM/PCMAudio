unit PCM.Audio.Android.AudioTrack;

interface

uses
  System.SysUtils, System.Math, PCM.Audio.Backend;

const
  AUDIOTRACK_ERROR_DEAD_OBJECT = -6;

type
  IPCMAudioTrackDevice = interface
    ['{16990386-C211-4815-87E5-72CC27E736B7}']
    function Open(const AudioFormat: TPCMAudioFormat): Integer;
    function Write(const Samples: array of SmallInt; Count: Integer): Integer;
    function PlaybackHead: Cardinal;
    procedure Play;
    procedure Pause;
    procedure Flush;
    procedure Close;
  end;

  TPCMAudioBackendAndroid = class(TPCMAudioBackendBase, IPCMAudioBackend, IPCMAudioPlaybackControl)
  private
    FDevice: IPCMAudioTrackDevice;
    FDeviceOpen, FPlaying, FPaused: Boolean;
    FCapacity: Integer;
    FWrittenPosition, FClears: Cardinal;
    FSubmitted, FDropped: UInt64;
    FError: string;
    FAudioFormat: TPCMAudioFormat;
    function OpenDevice: Boolean;
    procedure CloseDevice;
    procedure StartDevice;
    procedure Fail(const MessageText: string);
    function ReadQueue(out Pending: Integer; out Played: Cardinal): Boolean;

  public
    class function BackendKind: TPCMAudioBackendKind; override;
    class function CreatePlayback(const Format: TPCMAudioFormat; Usage: TPCMAudioUsage; const EndpointId: string): IPCMAudioBackend; override;
    constructor Create(const AudioFormat: TPCMAudioFormat); overload;
    constructor Create(const AudioFormat: TPCMAudioFormat; Usage: TPCMAudioUsage); overload;
    constructor Create(const AudioFormat: TPCMAudioFormat; const Device: IPCMAudioTrackDevice); overload;
    destructor Destroy; override;
  public { IPCMAudioBackend }
    procedure Clear;
    procedure Submit(const Samples: array of SmallInt; Count: Integer);
    function QueueState: TPCMAudioQueueState;
    function GetError: string;
    function SetPaused(Value: Boolean): Boolean;
  end;

implementation

{$IFDEF ANDROID}

uses
  Androidapi.JNI.Media, Androidapi.JNI.Os, Androidapi.JNIBridge;

type
  TAndroidTrackDevice = class(TInterfacedObject, IPCMAudioTrackDevice)
  private
    FTrack: JAudioTrack;
    FSamples: TJavaArray<SmallInt>;
    FAudioFormat: TPCMAudioFormat;
    FUsage: TPCMAudioUsage;
  public
    constructor Create(Usage: TPCMAudioUsage);
    function Open(const AudioFormat: TPCMAudioFormat): Integer;
    function Write(const Samples: array of SmallInt; Count: Integer): Integer;
    function PlaybackHead: Cardinal;
    procedure Play;
    procedure Pause;
    procedure Flush;
    procedure Close;
  end;

constructor TAndroidTrackDevice.Create(Usage: TPCMAudioUsage);
begin
  inherited Create;
  if (Usage <> TPCMAudioUsage.Game) and (Usage <> TPCMAudioUsage.Media) then
    raise EArgumentOutOfRangeException.Create('Invalid audio usage');
  FUsage := Usage;
end;

function TAndroidTrackDevice.Open(const AudioFormat: TPCMAudioFormat): Integer;
begin
  Close;
  FAudioFormat := AudioFormat;
  if TJBuild_VERSION.JavaClass.SDK_INT < 23 then
    raise Exception.Create('AudioTrack requires Android 6.0 / API 23 or newer');
  var ChannelMask: Integer;
  if FAudioFormat.Channels = 1 then
    ChannelMask := TJAudioFormat.JavaClass.CHANNEL_OUT_MONO
  else if FAudioFormat.Channels = 2 then
    ChannelMask := TJAudioFormat.JavaClass.CHANNEL_OUT_STEREO
  else
    raise Exception.CreateFmt('Unsupported channel count: %d', [FAudioFormat.Channels]);

  var FrameSize := FAudioFormat.Channels * SizeOf(SmallInt);
  var MaxBufferFrames := FAudioFormat.BlockCount * FAudioFormat.BlockFrames;
  var MaxBufferBytes := MaxBufferFrames * FrameSize;

  var MinimumBytes := TJAudioTrack.JavaClass.getMinBufferSize(FAudioFormat.SampleRate,
    ChannelMask, TJAudioFormat.JavaClass.ENCODING_PCM_16BIT);

  if MinimumBytes <= 0 then
    raise Exception.CreateFmt('AudioTrack cannot configure %d-channel PCM16 at %d Hz (%d)', [FAudioFormat.Channels, FAudioFormat.SampleRate, MinimumBytes]);

  if MinimumBytes > MaxBufferBytes then
    raise Exception.CreateFmt('AudioTrack requires %d buffer bytes; queue limit is %d', [MinimumBytes, MaxBufferBytes]);

  var NativeUsage := TJAudioAttributes.JavaClass.USAGE_GAME;
  if FUsage = TPCMAudioUsage.Media then
    NativeUsage := TJAudioAttributes.JavaClass.USAGE_MEDIA;
  var Attributes := TJAudioAttributes_Builder.JavaClass.init
    .setUsage(NativeUsage)
    .setContentType(TJAudioAttributes.JavaClass.CONTENT_TYPE_MUSIC).build;

  var Format := TJAudioFormat_Builder.JavaClass.init
    .setEncoding(TJAudioFormat.JavaClass.ENCODING_PCM_16BIT)
    .setSampleRate(FAudioFormat.SampleRate)
    .setChannelMask(ChannelMask).build;

  FTrack := TJAudioTrack_Builder.JavaClass.init
    .setAudioAttributes(Attributes)
    .setAudioFormat(Format)
    .setTransferMode(TJAudioTrack.JavaClass.MODE_STREAM)
    .setBufferSizeInBytes(MaxBufferBytes).build;

  if (FTrack = nil) or (FTrack.getState <> TJAudioTrack.JavaClass.STATE_INITIALIZED) then
    raise Exception.Create('AudioTrack initialization failed');

  // Capacity is queue headroom, not a requirement to prime the whole queue.
  // The engine intentionally buffers less than this capacity. AudioTrack's
  // default start threshold equals capacity and would otherwise stall forever.
  if TJBuild_VERSION.JavaClass.SDK_INT >= 31 then
  begin
    var StartThreshold := FTrack.setStartThresholdInFrames(1);
    if StartThreshold <> 1 then
      raise Exception.CreateFmt('AudioTrack cannot configure immediate start (%d)', [StartThreshold]);
  end;

  FSamples := TJavaArray<SmallInt>.Create(FAudioFormat.BlockFrames * FAudioFormat.Channels);

  Result := FTrack.getBufferSizeInFrames;
end;

function TAndroidTrackDevice.Write(const Samples: array of SmallInt; Count: Integer): Integer;
begin
  var SampleCount := Count * FAudioFormat.Channels;

  Move(Samples[0], FSamples.Data^, SampleCount * SizeOf(SmallInt));
  FSamples.Sync;

  var WrittenSamples := FTrack.write(FSamples, 0, SampleCount, TJAudioTrack.JavaClass.WRITE_NON_BLOCKING);

  if WrittenSamples < 0 then
    Exit(WrittenSamples);

  if WrittenSamples mod FAudioFormat.Channels <> 0 then
    raise Exception.CreateFmt('AudioTrack wrote incomplete audio frame (%d samples)', [WrittenSamples]);

  Result := WrittenSamples div FAudioFormat.Channels;
end;

function TAndroidTrackDevice.PlaybackHead: Cardinal;
begin
  // Java returns a signed int containing an unsigned wrapping frame counter.
  Result := UInt64(Int64(FTrack.getPlaybackHeadPosition) and $FFFFFFFF);
end;

procedure TAndroidTrackDevice.Play;
begin
  FTrack.play;
end;

procedure TAndroidTrackDevice.Pause;
begin
  FTrack.pause;
end;

procedure TAndroidTrackDevice.Flush;
begin
  FTrack.flush;
end;

procedure TAndroidTrackDevice.Close;
begin
  var Track := FTrack;
  FTrack := nil;
  FreeAndNil(FSamples);
  if Track <> nil then
  try
    if Track.getState = TJAudioTrack.JavaClass.STATE_INITIALIZED then
    try
      Track.pause;
    finally
      Track.flush;
    end;
  finally
    // Never stop/drain and wait for queued audio; always release, even if a
    // disconnected device throws during pause/flush.
    Track.release;
  end;
end;

{$ENDIF}
class function TPCMAudioBackendAndroid.BackendKind: TPCMAudioBackendKind;
begin
  Result := TPCMAudioBackendKind.AudioTrack;
end;

class function TPCMAudioBackendAndroid.CreatePlayback(const Format: TPCMAudioFormat; Usage: TPCMAudioUsage; const EndpointId: string): IPCMAudioBackend;
begin
  Result := TPCMAudioBackendAndroid.Create(Format, Usage);
end;

constructor TPCMAudioBackendAndroid.Create(const AudioFormat: TPCMAudioFormat);
begin
  Create(AudioFormat, TPCMAudioUsage.Game);
end;

constructor TPCMAudioBackendAndroid.Create(const AudioFormat: TPCMAudioFormat; Usage: TPCMAudioUsage);
begin
  if (Usage <> TPCMAudioUsage.Game) and (Usage <> TPCMAudioUsage.Media) then
    raise EArgumentOutOfRangeException.Create('Invalid audio usage');
  {$IFDEF ANDROID}
  Create(AudioFormat, TAndroidTrackDevice.Create(Usage));
  {$ELSE}
  Create(AudioFormat, nil);
  {$ENDIF}
end;

constructor TPCMAudioBackendAndroid.Create(const AudioFormat: TPCMAudioFormat; const Device: IPCMAudioTrackDevice);
begin
  inherited Create;
  AudioFormat.Validate;
  FAudioFormat := AudioFormat;
  FDevice := Device;
  if FDevice = nil then
    FError := 'AudioTrack device is unavailable'
  else
    OpenDevice;
end;

function TPCMAudioBackendAndroid.OpenDevice: Boolean;
begin
  Result := False;
  try
    var MaxBufferFrames := FAudioFormat.BlockCount * FAudioFormat.BlockFrames;

    FCapacity := FDevice.Open(FAudioFormat);

    if (FCapacity <= 0) or (FCapacity > MaxBufferFrames) then
      raise Exception.CreateFmt('AudioTrack buffer size %d exceeds the supported queue', [FCapacity]);

    FWrittenPosition := FDevice.PlaybackHead;
    FPlaying := False;
    FDeviceOpen := True;
    FError := '';
    Result := True;
  except
    on E: Exception do
      Fail(E.Message);
  end;
end;

procedure TPCMAudioBackendAndroid.CloseDevice;
begin
  FDeviceOpen := False;
  FPlaying := False;
  try
    if FDevice <> nil then
      FDevice.Close;
  except
    on E: Exception do
      if FError = '' then
        FError := 'AudioTrack release: ' + E.Message;
  end;
end;

destructor TPCMAudioBackendAndroid.Destroy;
begin
  CloseDevice;
  inherited;
end;

procedure TPCMAudioBackendAndroid.Fail(const MessageText: string);
begin
  FError := 'AudioTrack: ' + MessageText;
  CloseDevice;
end;

function TPCMAudioBackendAndroid.ReadQueue(out Pending: Integer; out Played: Cardinal): Boolean;
begin
  Result := False;
  Pending := 0;
  Played := 0;
  if not FDeviceOpen then
    Exit;
  try
    Played := FDevice.PlaybackHead;
    // Difference modulo 2^32 handles both Java's sign bit and the ~27-hour wrap.
    var Difference := (UInt64(FWrittenPosition) + UInt64($100000000) - Played) and $FFFFFFFF;
    if Difference > UInt64(FCapacity) then
      raise Exception.Create('Invalid playback head position');
    Pending := Integer(Difference);
    Result := True;
  except
    on E: Exception do
      Fail(E.Message);
  end;
end;

procedure TPCMAudioBackendAndroid.StartDevice;
begin
  if not FDeviceOpen or FPlaying or FPaused then
    Exit;
  try
    FDevice.Play;
    FPlaying := True;
  except
    on E: Exception do
      Fail(E.Message);
  end;
end;

function TPCMAudioBackendAndroid.SetPaused(Value: Boolean): Boolean;
begin
  if not FDeviceOpen then
    Exit(False);
  if FPaused = Value then
    Exit(True);
  FPaused := Value;
  if FPaused then
  begin
    if FPlaying then
    try
      FDevice.Pause;
      FPlaying := False;
    except
      on E: Exception do
        Fail(E.Message);
    end;
  end
  else
  begin
    var Pending: Integer;
    var Played: Cardinal;
    if ReadQueue(Pending, Played) and (Pending > 0) then
      StartDevice;
  end;
  Result := FDeviceOpen;
end;

procedure TPCMAudioBackendAndroid.Clear;
begin
  if not FDeviceOpen then
    Exit;
  try
    // flush only discards queued PCM while paused/stopped; it resets the head.
    FDevice.Pause;
    FDevice.Flush;
    FWrittenPosition := FDevice.PlaybackHead;
    FPlaying := False;
    FClears := (UInt64(FClears) + 1) and $FFFFFFFF;
  except
    on E: Exception do
      Fail(E.Message);
  end;
end;

procedure TPCMAudioBackendAndroid.Submit(const Samples: array of SmallInt; Count: Integer);
const
  AUDIOTRACK_ERROR_DEAD_OBJECT = -6;
begin
  if (Count < 0) or (Count > FAudioFormat.BlockFrames) or
    (Count * FAudioFormat.Channels > Length(Samples)) then
    raise EArgumentOutOfRangeException.Create('Invalid audio frame count');

  if Count = 0 then
    Exit;

  var Pending: Integer;
  var Played: Cardinal;

  if not ReadQueue(Pending, Played) then
  begin
    Inc(FDropped, Count);
    Exit;
  end;

  var ToWrite := Min(Count, FCapacity - Pending);
  var Written := 0;

  try
    if ToWrite > 0 then
    begin
      Written := FDevice.Write(Samples, ToWrite);

      if Written = AUDIOTRACK_ERROR_DEAD_OBJECT then
      begin
        CloseDevice;

        if OpenDevice then
        begin
          FClears := (UInt64(FClears) + 1) and $FFFFFFFF;
          ToWrite := Min(Count, FCapacity);
          Written := FDevice.Write(Samples, ToWrite);
        end;
      end;

      if (Written < 0) or (Written > ToWrite) then
      begin
        if FError = '' then
          Fail(Format('write failed (%d)', [Written]));

        Written := 0;
      end;
    end;
  except
    on E: Exception do
    begin
      Fail(E.Message);
      Written := 0;
    end;
  end;

  Inc(FSubmitted, Written);
  Inc(FDropped, Count - Written);

  FWrittenPosition := (UInt64(FWrittenPosition) + Cardinal(Written)) and $FFFFFFFF;

  if Written > 0 then
    StartDevice;
end;

function TPCMAudioBackendAndroid.QueueState: TPCMAudioQueueState;
begin
  Result := Default(TPCMAudioQueueState);

  var Pending: Integer;
  var Played: Cardinal;

  if ReadQueue(Pending, Played) then
  begin
    Result.QueuedBlocks := (Pending + FAudioFormat.BlockFrames - 1) div FAudioFormat.BlockFrames;
    Result.PlayedSamples := Played;
    Result.PositionKnown := True;
  end;

  Result.DeviceOpen := FDeviceOpen;
  Result.SubmittedSamples := FSubmitted;
  Result.DroppedSamples := FDropped;
  Result.Clears := FClears;
end;

function TPCMAudioBackendAndroid.GetError: string;
begin
  Result := FError;
end;

end.

