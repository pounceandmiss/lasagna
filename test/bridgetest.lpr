program bridgetest;

{ Headless end-to-end check of TTackyBridge against the real tackyd-json daemon.
  Spawns the daemon, requests account/list, prints the reply, exits. Proves the
  Pascal <-> daemon lenpipe/JSON round-trip without any GUI. }

{$mode objfpc}{$H+}

uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, fpjson, TackyBridge;

type
  THarness = class
    Bridge: TTackyBridge;
    Done: Boolean;
    Failed: Boolean;
    procedure OnLog(const Line: string);
    procedure OnResult(Data: TJSONData);
    procedure OnError(const Msg: string);
    procedure OnEvent(const AModule, AName: string; Args: TJSONObject);
    procedure OnEof(Sender: TObject);
  end;

procedure THarness.OnLog(const Line: string);
begin
  WriteLn(StdErr, '[log] ', Line);
end;

procedure THarness.OnResult(Data: TJSONData);
begin
  WriteLn('RESULT: ', Data.AsJSON);
  Done := True;
end;

procedure THarness.OnError(const Msg: string);
begin
  WriteLn('ERROR: ', Msg);
  Failed := True;
  Done := True;
end;

procedure THarness.OnEvent(const AModule, AName: string; Args: TJSONObject);
begin
  WriteLn('EVENT: ', AModule, ' ', AName, ' ', Args.AsJSON);
end;

procedure THarness.OnEof(Sender: TObject);
begin
  WriteLn('EOF: daemon closed the pipe');
  Failed := True;
  Done := True;
end;

var
  H: THarness;
  ExePath: string;
  Deadline: TDateTime;
begin
  if ParamCount >= 1 then
    ExePath := ParamStr(1)
  else
    ExePath := ExpandFileName(GetUserDir + 'dev/tacky_t/dist/tackyd-json');

  if not FileExists(ExePath) then
  begin
    WriteLn(StdErr, 'daemon not found: ', ExePath);
    Halt(2);
  end;

  H := THarness.Create;
  H.Bridge := TTackyBridge.Create;
  try
    H.Bridge.OnLog := @H.OnLog;
    H.Bridge.OnEvent := @H.OnEvent;
    H.Bridge.OnEof := @H.OnEof;

    H.Bridge.Start(ExePath, []);
    H.Bridge.Request('account', 'list', TJSONObject.Create, @H.OnResult, @H.OnError);

    Deadline := Now + EncodeTime(0, 0, 10, 0);   // 10s timeout
    while (not H.Done) and (Now < Deadline) do
    begin
      H.Bridge.Poll;
      Sleep(10);
    end;

    if not H.Done then
    begin
      WriteLn(StdErr, 'TIMEOUT waiting for reply');
      H.Failed := True;
    end;

    H.Bridge.Stop;
  finally
    H.Bridge.Free;
  end;

  if H.Failed then Halt(1);
  WriteLn('OK');
  H.Free;
end.
