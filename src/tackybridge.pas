unit TackyBridge;

{ Transport to the tacky JSON daemon (bin/tackyd-json.tcl, shipped as the
  tackyd-json executable). Speaks the length-prefixed lenpipe protocol over the
  child process's stdin/stdout:

      <byte_count>\n<utf8_payload>

  Requests are JSON arrays [module, method, {args}] with an optional integer
  token; a token gets exactly one ["result",token,data] or ["error",token,msg]
  reply. Unsolicited ["event",module,name,{args}] frames arrive at any time.

  Design notes relevant to portability (esp. Windows):
   - The pipes are binary; we never let the RTL translate CRLF. Frame lengths
     are UTF-8 *byte* counts, matching the daemon (lenpipe.tcl).
   - A reader thread drains stdout continuously so the daemon never blocks on a
     full pipe. Parsed frames go onto a thread-safe queue; the owner calls Poll
     (from a GUI timer/idle or a console loop) to dispatch them on its thread,
     so callbacks never fire on the reader thread. }

{$mode objfpc}{$H+}

interface

uses
  Classes, SysUtils, syncobjs, process, fpjson, jsonparser;

type
  TJSONResultCb    = procedure(Data: TJSONData) of object;
  TJSONResultTagCb = procedure(Data: TJSONData; const Tag: string) of object;
  TJSONErrorCb     = procedure(const Msg: string) of object;
  TJSONEventCb     = procedure(const AModule, AName: string; Args: TJSONObject) of object;
  TBridgeLogCb     = procedure(const Line: string) of object;

  TTackyBridge = class;

  { Drains the daemon's stdout, frames lenpipe messages, hands raw payloads
    (UTF-8) to the bridge's thread-safe inbox. Parsing/dispatch happen later,
    on the owner's thread, in Poll. }
  TReaderThread = class(TThread)
  private
    FBridge: TTackyBridge;
    FStream: TStream;
    function ReadByte(out B: Byte): Boolean;
    function ReadLengthLine(out Len: Integer): Boolean;
    function ReadPayload(Len: Integer; out S: string): Boolean;
  protected
    procedure Execute; override;
  public
    constructor Create(ABridge: TTackyBridge; AStream: TStream);
  end;

  { Drains the daemon's stderr (log lines) so the child never blocks on a full
    stderr pipe. Lines are forwarded to the bridge's stderr queue, surfaced via
    OnLog in Poll. }
  TStderrThread = class(TThread)
  private
    FBridge: TTackyBridge;
    FStream: TStream;
  protected
    procedure Execute; override;
  public
    constructor Create(ABridge: TTackyBridge; AStream: TStream);
  end;

  { A request awaiting its reply, keyed by token. }
  TPending = class
    OnResult:    TJSONResultCb;
    OnResultTag: TJSONResultTagCb;   // alternative: receives Tag too
    OnError:     TJSONErrorCb;
    Tag:         string;             // caller context (e.g. the target chat jid)
  end;

  TTackyBridge = class
  private
    FProc: TProcess;
    FReader: TReaderThread;
    FErrReader: TStderrThread;
    FInbox: TThreadList;          // of TStringHolder payloads (raw JSON)
    FErrQueue: TThreadList;       // of TStringHolder stderr lines
    FPending: TStringList;        // token(string) -> TPending (Objects[])
    FTokenCounter: Integer;
    FLock: TCriticalSection;
    FOnEvent: TJSONEventCb;
    FOnLog: TBridgeLogCb;
    FOnEof: TNotifyEvent;
    FRunning: Boolean;
    procedure EnqueueRaw(const Payload: string);
    procedure EnqueueErr(const Line: string);
    procedure SignalEof;
    procedure Dispatch(const Raw: string);
    procedure WriteFrame(const Payload: string);
    procedure WriteCall(const AModule, AMethod: string; Args: TJSONObject;
      AToken: Integer; AWithToken: Boolean);
    function AddPending(P: TPending): Integer;
    function NextToken: Integer;
    procedure Log(const S: string);
  public
    constructor Create;
    destructor Destroy; override;

    { Spawn the daemon. ExePath is the tackyd-json binary (or interpreter);
      ExtraArgs are appended (e.g. '-transient', '0'). }
    procedure Start(const ExePath: string; const ExtraArgs: array of string);
    procedure Stop;

    { Fire-and-forget: no token, no reply wired. }
    procedure Send(const AModule, AMethod: string; Args: TJSONObject);
    { Request/response: returns the token; OnResult or OnError fires in Poll. }
    function Request(const AModule, AMethod: string; Args: TJSONObject;
      OnResult: TJSONResultCb; OnError: TJSONErrorCb): Integer; overload;
    { Tagged variant: the result callback also receives ATag (e.g. the target
      chat jid), so a late reply for a chat you've switched away from can be
      recognised and dropped. }
    function Request(const AModule, AMethod: string; Args: TJSONObject;
      const ATag: string; OnResult: TJSONResultTagCb;
      OnError: TJSONErrorCb): Integer; overload;

    { Drain queued frames and dispatch them on the calling thread. Returns the
      number of frames handled. Call from a GUI timer/idle or a console loop. }
    function Poll: Integer;

    property Running: Boolean read FRunning;
    property OnEvent: TJSONEventCb read FOnEvent write FOnEvent;
    property OnLog: TBridgeLogCb read FOnLog write FOnLog;
    property OnEof: TNotifyEvent read FOnEof write FOnEof;
  end;

implementation

{ Small wrapper so we can store strings as objects in a TThreadList. }
type
  TStringHolder = class
    Value: string;
    constructor Create(const AValue: string);
  end;

constructor TStringHolder.Create(const AValue: string);
begin
  Value := AValue;
end;

{ ---------------- TReaderThread ---------------- }

constructor TReaderThread.Create(ABridge: TTackyBridge; AStream: TStream);
begin
  FBridge := ABridge;
  FStream := AStream;
  FreeOnTerminate := False;
  inherited Create(False);
end;

function TReaderThread.ReadByte(out B: Byte): Boolean;
begin
  // Blocking read of one byte; 0 means EOF (pipe closed / child exited).
  Result := FStream.Read(B, 1) = 1;
end;

function TReaderThread.ReadLengthLine(out Len: Integer): Boolean;
var
  B: Byte;
  S: string;
begin
  S := '';
  Len := 0;
  while not Terminated do
  begin
    if not ReadByte(B) then Exit(False);   // EOF
    if B = 10 then                          // LF terminates the count
    begin
      Len := StrToIntDef(Trim(S), -1);
      Exit(Len >= 0);
    end;
    if B <> 13 then                         // tolerate stray CR defensively
      S := S + Chr(B);
  end;
  Result := False;
end;

function TReaderThread.ReadPayload(Len: Integer; out S: string): Boolean;
var
  Buf: TBytes;
  Got, N: Integer;
begin
  S := '';
  if Len = 0 then Exit(True);
  SetLength(Buf, Len);
  Got := 0;
  while Got < Len do
  begin
    if Terminated then Exit(False);
    N := FStream.Read(Buf[Got], Len - Got);
    if N <= 0 then Exit(False);             // EOF mid-frame
    Inc(Got, N);
  end;
  // Bytes are UTF-8 on the wire; keep them as a raw byte string. fpjson parses
  // UTF-8 content fine, and we treat strings as UTF-8 throughout.
  SetLength(S, Len);
  Move(Buf[0], S[1], Len);
  Result := True;
end;

procedure TReaderThread.Execute;
var
  Len: Integer;
  Payload: string;
begin
  while not Terminated do
  begin
    if not ReadLengthLine(Len) then Break;
    if not ReadPayload(Len, Payload) then Break;
    FBridge.EnqueueRaw(Payload);
  end;
  FBridge.SignalEof;
end;

{ ---------------- TStderrThread ---------------- }

constructor TStderrThread.Create(ABridge: TTackyBridge; AStream: TStream);
begin
  FBridge := ABridge;
  FStream := AStream;
  FreeOnTerminate := False;
  inherited Create(False);
end;

procedure TStderrThread.Execute;
var
  Buf: array[0..1023] of Byte;
  Acc: string;
  N, i: Integer;
  Line: string;
begin
  Acc := '';
  while not Terminated do
  begin
    N := FStream.Read(Buf[0], SizeOf(Buf));
    if N <= 0 then Break;                  // EOF
    SetLength(Line, N);
    Move(Buf[0], Line[1], N);
    Acc := Acc + Line;
    // Surface complete lines; keep any trailing partial in Acc.
    i := Pos(#10, Acc);
    while i > 0 do
    begin
      FBridge.EnqueueErr(TrimRight(Copy(Acc, 1, i - 1)));
      Delete(Acc, 1, i);
      i := Pos(#10, Acc);
    end;
  end;
  if Acc <> '' then FBridge.EnqueueErr(TrimRight(Acc));
end;

{ ---------------- TTackyBridge ---------------- }

constructor TTackyBridge.Create;
begin
  FInbox := TThreadList.Create;
  FErrQueue := TThreadList.Create;
  FPending := TStringList.Create;
  // We own the TPending lifetime explicitly (freed after dispatch, or in Stop
  // for any still in flight); never let the list free them out from under us.
  FPending.OwnsObjects := False;
  FLock := TCriticalSection.Create;
  FTokenCounter := 0;
  FRunning := False;
end;

destructor TTackyBridge.Destroy;
begin
  Stop;
  FreeAndNil(FPending);
  FreeAndNil(FLock);
  FreeAndNil(FInbox);
  FreeAndNil(FErrQueue);
  inherited Destroy;
end;

procedure TTackyBridge.Log(const S: string);
begin
  if Assigned(FOnLog) then FOnLog(S);
end;

function TTackyBridge.NextToken: Integer;
begin
  FLock.Acquire;
  try
    Inc(FTokenCounter);
    Result := FTokenCounter;
  finally
    FLock.Release;
  end;
end;

procedure TTackyBridge.Start(const ExePath: string; const ExtraArgs: array of string);
var
  i: Integer;
begin
  if FRunning then Exit;
  FProc := TProcess.Create(nil);
  FProc.Executable := ExePath;
  for i := Low(ExtraArgs) to High(ExtraArgs) do
    FProc.Parameters.Add(ExtraArgs[i]);
  // Binary pipes for stdin/stdout/stderr; hide any console window on Windows.
  // Crucially NOT poStderrToOutPut: merging stderr into stdout would corrupt the
  // lenpipe framing. stderr is drained on its own thread instead.
  FProc.Options := [poUsePipes];
  FProc.ShowWindow := swoHIDE;
  FProc.Execute;
  FRunning := True;
  FReader := TReaderThread.Create(Self, FProc.Output);
  FErrReader := TStderrThread.Create(Self, FProc.Stderr);
  Log('bridge: started ' + ExePath);
end;

procedure TTackyBridge.Stop;
var
  i: Integer;
begin
  if not FRunning then Exit;
  FRunning := False;
  // Closing stdin signals EOF; the daemon's lenpipe -oneof tears down and exits.
  try
    if Assigned(FProc) and (FProc.Input <> nil) then
      FProc.CloseInput;
  except
  end;
  if Assigned(FReader) then
  begin
    FReader.Terminate;
    FReader.WaitFor;
    FreeAndNil(FReader);
  end;
  if Assigned(FErrReader) then
  begin
    FErrReader.Terminate;
    FErrReader.WaitFor;
    FreeAndNil(FErrReader);
  end;
  if Assigned(FProc) then
  begin
    try
      if FProc.Running then
      begin
        FProc.Terminate(0);
      end;
    except
    end;
    FreeAndNil(FProc);
  end;
  // Free any requests still awaiting a reply the dead daemon will never send.
  FLock.Acquire;
  try
    for i := 0 to FPending.Count - 1 do
      FPending.Objects[i].Free;
    FPending.Clear;
  finally
    FLock.Release;
  end;
  Log('bridge: stopped');
end;

procedure TTackyBridge.EnqueueRaw(const Payload: string);
begin
  // Called on the reader thread.
  FInbox.Add(TStringHolder.Create(Payload));
end;

procedure TTackyBridge.EnqueueErr(const Line: string);
begin
  // Called on the stderr thread.
  if Line <> '' then
    FErrQueue.Add(TStringHolder.Create(Line));
end;

procedure TTackyBridge.SignalEof;
begin
  // Called on the reader thread; enqueue a nil marker so Poll observes EOF on
  // the owner's thread (keeps OnEof off the reader thread).
  FInbox.Add(nil);
end;

procedure TTackyBridge.WriteFrame(const Payload: string);
var
  Header: string;
begin
  // Payload is a UTF-8 byte string (one char per byte), so Length is the byte
  // count the daemon expects. Header is "<count>\n", a single LF, never CRLF.
  Header := IntToStr(Length(Payload)) + #10;
  FProc.Input.Write(Header[1], Length(Header));
  if Length(Payload) > 0 then
    FProc.Input.Write(Payload[1], Length(Payload));
end;

procedure TTackyBridge.WriteCall(const AModule, AMethod: string; Args: TJSONObject;
  AToken: Integer; AWithToken: Boolean);
var
  Arr: TJSONArray;
begin
  Arr := TJSONArray.Create;
  try
    Arr.Add(AModule);
    Arr.Add(AMethod);
    if Args <> nil then Arr.Add(Args) else Arr.Add(TJSONObject.Create);
    if AWithToken then Arr.Add(AToken);
    WriteFrame(Arr.AsJSON);
  finally
    Arr.Free;  // frees Args too (added by reference)
  end;
end;

procedure TTackyBridge.Send(const AModule, AMethod: string; Args: TJSONObject);
begin
  WriteCall(AModule, AMethod, Args, 0, False);
end;

function TTackyBridge.AddPending(P: TPending): Integer;
begin
  Result := NextToken;
  FLock.Acquire;
  try
    FPending.AddObject(IntToStr(Result), P);
  finally
    FLock.Release;
  end;
end;

function TTackyBridge.Request(const AModule, AMethod: string; Args: TJSONObject;
  OnResult: TJSONResultCb; OnError: TJSONErrorCb): Integer;
var
  P: TPending;
begin
  P := TPending.Create;
  P.OnResult := OnResult;
  P.OnError := OnError;
  Result := AddPending(P);
  WriteCall(AModule, AMethod, Args, Result, True);
end;

function TTackyBridge.Request(const AModule, AMethod: string; Args: TJSONObject;
  const ATag: string; OnResult: TJSONResultTagCb; OnError: TJSONErrorCb): Integer;
var
  P: TPending;
begin
  P := TPending.Create;
  P.OnResultTag := OnResult;
  P.OnError := OnError;
  P.Tag := ATag;
  Result := AddPending(P);
  WriteCall(AModule, AMethod, Args, Result, True);
end;

procedure TTackyBridge.Dispatch(const Raw: string);
var
  Data: TJSONData;
  Arr: TJSONArray;
  Kind: string;
  idx: Integer;
  P: TPending;
  Token: string;
begin
  Data := nil;
  try
    try
      Data := GetJSON(Raw);
    except
      on E: Exception do
      begin
        Log('bridge: bad JSON frame: ' + E.Message);
        Exit;
      end;
    end;
    if not (Data is TJSONArray) then Exit;
    Arr := TJSONArray(Data);
    if Arr.Count = 0 then Exit;
    Kind := Arr.Strings[0];

    if Kind = 'event' then
    begin
      // ["event", module, "<Name>", {args}]
      if Assigned(FOnEvent) and (Arr.Count >= 4) and (Arr.Items[3] is TJSONObject) then
        FOnEvent(Arr.Strings[1], Arr.Strings[2], TJSONObject(Arr.Items[3]));
    end
    else if (Kind = 'result') or (Kind = 'error') then
    begin
      // ["result", token, data] / ["error", token, message]
      Token := Arr.Items[1].AsString;
      P := nil;
      FLock.Acquire;
      try
        idx := FPending.IndexOf(Token);
        if idx >= 0 then
        begin
          P := TPending(FPending.Objects[idx]);
          FPending.Delete(idx);  // OwnsObjects=False: P survives, freed below
        end;
      finally
        FLock.Release;
      end;
      if P <> nil then
      try
        if Kind = 'result' then
        begin
          if Assigned(P.OnResultTag) then P.OnResultTag(Arr.Items[2], P.Tag)
          else if Assigned(P.OnResult) then P.OnResult(Arr.Items[2]);
        end
        else
        begin
          if Assigned(P.OnError) then P.OnError(Arr.Items[2].AsString);
        end;
      finally
        P.Free;
      end;
    end;
  finally
    Data.Free;
  end;
end;

function TTackyBridge.Poll: Integer;
var
  L: TList;
  i: Integer;
  Holder: TStringHolder;
  Items: array of TStringHolder;
  GotEof: Boolean;
begin
  Result := 0;
  GotEof := False;
  // Surface any stderr lines collected since the last Poll.
  L := FErrQueue.LockList;
  try
    for i := 0 to L.Count - 1 do
    begin
      Log(TStringHolder(L[i]).Value);
      TStringHolder(L[i]).Free;
    end;
    L.Clear;
  finally
    FErrQueue.UnlockList;
  end;
  // Snapshot and clear the inbox under lock, then dispatch outside it so
  // callbacks can safely re-enter the bridge (e.g. send follow-up requests).
  L := FInbox.LockList;
  try
    SetLength(Items, L.Count);
    for i := 0 to L.Count - 1 do
      Items[i] := TStringHolder(L[i]);
    L.Clear;
  finally
    FInbox.UnlockList;
  end;
  for i := 0 to High(Items) do
  begin
    Holder := Items[i];
    if Holder = nil then
    begin
      GotEof := True;
      Continue;
    end;
    try
      Dispatch(Holder.Value);
      Inc(Result);
    finally
      Holder.Free;
    end;
  end;
  if GotEof then
  begin
    FRunning := False;
    if Assigned(FOnEof) then FOnEof(Self);
  end;
end;

end.
