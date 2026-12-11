unit PCM.Audio;

interface

uses
  PCM.Audio.Backend;

type
  TPCMAudioQueueState = PCM.Audio.Backend.TPCMAudioQueueState;

  TPCMAudioFormat = PCM.Audio.Backend.TPCMAudioFormat;

  TPCMAudioUsage = PCM.Audio.Backend.TPCMAudioUsage;

  TPCMAudioBackendKind = PCM.Audio.Backend.TPCMAudioBackendKind;

  TPCMAudio = class
  private
    FBackend: IPCMAudioBackend;
    FFormat: TPCMAudioFormat;
    FUsage: TPCMAudioUsage;
    FBackendKind, FRequestedBackend: TPCMAudioBackendKind;
    FSelectionError: string;
    function GetError: string;
    function GetBackendKind: TPCMAudioBackendKind;
    function GetSelectionError: string;
  public
    constructor Create(const AudioFormat: TPCMAudioFormat); overload;
    constructor Create(const AudioFormat: TPCMAudioFormat; Usage: TPCMAudioUsage); overload;
    constructor Create(const AudioFormat: TPCMAudioFormat; Kind: TPCMAudioBackendKind; Usage: TPCMAudioUsage = TPCMAudioUsage.Game); overload;
    constructor Create(const AudioFormat: TPCMAudioFormat; const Backend: IPCMAudioBackend); overload;
    // A replacement starts with an empty queue. False means Null was selected
    // because none of the requested native devices could be opened.
    function SwitchBackend(Kind: TPCMAudioBackendKind; out Error: string): Boolean;
    procedure Clear;
    function SetPaused(Value: Boolean): Boolean;
    procedure Submit(const Samples: array of SmallInt; Count: Integer);
    function QueueState: TPCMAudioQueueState;
    property SelectionError: string read GetSelectionError;
    property BackendKind: TPCMAudioBackendKind read GetBackendKind;
    property Error: string read GetError;
  end;

implementation

uses
  System.SysUtils, PCM.Audio.Factory;

constructor TPCMAudio.Create(const AudioFormat: TPCMAudioFormat);
begin
  Create(AudioFormat, TPCMAudioUsage.Game);
end;

constructor TPCMAudio.Create(const AudioFormat: TPCMAudioFormat; Usage: TPCMAudioUsage);
begin
  Create(AudioFormat, TPCMAudioBackendKind.Auto, Usage);
end;

constructor TPCMAudio.Create(const AudioFormat: TPCMAudioFormat; Kind: TPCMAudioBackendKind; Usage: TPCMAudioUsage);
begin
  inherited Create;
  FBackend := CreatePCMAudioBackend(AudioFormat, Kind, Usage, FBackendKind, FSelectionError);
  FFormat := AudioFormat;
  FUsage := Usage;
  FRequestedBackend := Kind;
end;

constructor TPCMAudio.Create(const AudioFormat: TPCMAudioFormat; const Backend: IPCMAudioBackend);
begin
  inherited Create;
  AudioFormat.Validate;
  if Backend = nil then
    raise EArgumentNilException.Create('Audio backend must not be nil');
  FBackend := Backend;
  FFormat := AudioFormat;
  FUsage := TPCMAudioUsage.Game;
  FBackendKind := TPCMAudioBackendKind.Custom;
  FRequestedBackend := FBackendKind;
end;

function TPCMAudio.SwitchBackend(Kind: TPCMAudioBackendKind; out Error: string): Boolean;
var
  Active: TPCMAudioBackendKind;
  Candidate: IPCMAudioBackend;
begin
  Error := '';
  if (Kind <> TPCMAudioBackendKind.Custom) and
    (Kind = FRequestedBackend) and
    (((BackendKind = TPCMAudioBackendKind.Null) and (Kind = TPCMAudioBackendKind.Null)) or
    (FBackend.QueueState.DeviceOpen and (FBackend.Error = ''))) then
  begin
    Exit(True);
  end;

  Candidate := CreatePCMAudioBackend(FFormat, Kind, FUsage, Active, Error);
  // A caller may still hold a reference to an injected backend.
  if FBackendKind = TPCMAudioBackendKind.Custom then
    FBackend.Clear;
  FBackend := Candidate;
  FBackendKind := Active;
  FRequestedBackend := Kind;
  FSelectionError := Error;
  Result := (Active <> TPCMAudioBackendKind.Null) or (Kind = TPCMAudioBackendKind.Null);
end;

procedure TPCMAudio.Clear;
begin
  FBackend.Clear;
end;

function TPCMAudio.SetPaused(Value: Boolean): Boolean;
begin
  var Control: IPCMAudioPlaybackControl;
  Result := Supports(FBackend, IPCMAudioPlaybackControl, Control);
  if Result then
    Result := Control.SetPaused(Value);
end;

procedure TPCMAudio.Submit(const Samples: array of SmallInt; Count: Integer);
begin
  if (Count < 0) or (Count > FFormat.BlockFrames) or (Count > Length(Samples) div FFormat.Channels) then
    raise EArgumentOutOfRangeException.Create('Invalid audio sample count');
  if Count > 0 then
    FBackend.Submit(Samples, Count);
end;

function TPCMAudio.QueueState: TPCMAudioQueueState;
begin
  Result := FBackend.QueueState;
end;

function TPCMAudio.GetBackendKind: TPCMAudioBackendKind;
begin
  var Selection: IPCMAudioBackendSelection;
  if Supports(FBackend, IPCMAudioBackendSelection, Selection) then
    Result := Selection.GetBackendKind
  else
    Result := FBackendKind;
end;

function TPCMAudio.GetSelectionError: string;
begin
  var Selection: IPCMAudioBackendSelection;
  if Supports(FBackend, IPCMAudioBackendSelection, Selection) then
    Result := Selection.GetSelectionError
  else
    Result := FSelectionError;
end;

function TPCMAudio.GetError: string;
begin
  Result := FBackend.Error;
end;

end.

