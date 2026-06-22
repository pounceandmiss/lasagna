unit MainForm;

{ Lasagna main window — a chat-app-styled XMPP UI (à la the GTK gacky client):
  a header bar (account + connection status), a contacts sidebar (search +
  avatar/name/jid rows), and a message area of rounded bubbles with a composer.
  Driven by TTackyBridge over the tackyd-json daemon; a TTimer pumps Poll on the
  main thread where all backend callbacks/events are dispatched. }

{$mode objfpc}{$H+}

interface

uses
  Classes, SysUtils, Forms, Controls, StdCtrls, ExtCtrls, ComCtrls, Dialogs,
  Graphics, Types, LCLType, DateUtils, fpjson, TackyBridge, ChatView, AvatarCache;

type
  TMainFm = class(TForm)
  private
    FBridge: TTackyBridge;
    FAvatars: TAvatarCache;
    FPollTimer: TTimer;

    // header
    FCombo: TComboBox;          // accounts
    FBtnAdd: TButton;
    FHeaderStatus: TLabel;

    // sidebar
    FSearch: TEdit;
    FChatList: TListBox;        // owner-drawn contact rows
    FBtnOpenJid: TButton;

    // chat area
    FChatTitle: TLabel;
    FChat: TChatView;
    FEdtCompose: TEdit;
    FBtnSend: TButton;

    FStatusBar: TStatusBar;

    FCurAccount: string;
    FCurChat: string;
    FChatJids: TStringList;     // sidebar model: jids
    FChatNames: TStringList;    // parallel: display names
    FAuthors: TJSONObject;      // from_jid -> name for the open chat (owned)

    // open chat's message model: cloned message objects, kept sorted ascending
    // by timestamp and deduped, so we can lazily page older history in.
    FMsgs: TFPList;
    FMsgKeys: TStringList;      // dedup set (sorted)
    FLoadingOlder: Boolean;     // an older-history request is in flight
    FTopArmed: Boolean;         // scroll-to-top load-more is armed

    procedure BuildUI;
    procedure StartBridge;
    procedure RequestAccountList;

    procedure DoPoll(Sender: TObject);
    procedure ComboChange(Sender: TObject);
    procedure SearchChange(Sender: TObject);
    procedure ChatListClick(Sender: TObject);
    procedure ChatListDrawItem(Control: TWinControl; Index: Integer;
      ARect: TRect; State: TOwnerDrawState);
    procedure AddAccountClick(Sender: TObject);
    procedure OpenJidClick(Sender: TObject);
    procedure SendClick(Sender: TObject);
    procedure ComposeKeyPress(Sender: TObject; var Key: char);

    procedure OnBridgeLog(const Line: string);
    procedure OnBridgeEof(Sender: TObject);
    procedure OnBridgeEvent(const AModule, AName: string; Args: TJSONObject);
    procedure OnAvatarsChanged(Sender: TObject);

    procedure OnAccountList(Data: TJSONData);
    procedure OnChatlistSearch(Data: TJSONData);
    procedure OnAuthorGet(Data: TJSONData; const ATag: string);
    procedure OnHistory(Data: TJSONData; const ATag: string);
    procedure OnReqError(const Msg: string);

    procedure SetAccount(const Acc: string);
    procedure RefreshChatList;
    procedure AddChatRow(const Jid, AName: string);
    procedure OpenChat(const Jid: string);
    procedure RenderMessage(Msg: TJSONObject);
    function SenderName(Msg: TJSONObject): string;
    procedure ClearModel;
    function AddMsgToModel(Msg: TJSONObject): Boolean;
    procedure RenderAll;
    procedure LoadOlder;
    procedure SetStatus(const S: string);
  public
    constructor Create(AOwner: TComponent); override;
    destructor Destroy; override;
  end;

var
  MainFm: TMainFm;

implementation

const
  // Daemon binary, looked for next to the lasagna executable (override: argv[1]).
  DaemonName = {$IFDEF MSWINDOWS}'tackyd-json.exe'{$ELSE}'tackyd-json'{$ENDIF};
  ROW_H = 56;

{ ---- JSON helpers ---- }

function JStr(O: TJSONObject; const Key: string; const Def: string = ''): string;
var d: TJSONData;
begin
  d := O.Find(Key);
  if (d = nil) or (d.JSONType = jtNull) then Exit(Def);
  Result := d.AsString;
end;

function JBool(O: TJSONObject; const Key: string; Def: Boolean = False): Boolean;
var d: TJSONData;
begin
  d := O.Find(Key);
  if (d = nil) or (d.JSONType = jtNull) then Exit(Def);
  Result := d.AsBoolean;
end;

function JInt64(O: TJSONObject; const Key: string; Def: Int64 = 0): Int64;
var d: TJSONData;
begin
  d := O.Find(Key);
  if (d = nil) or (d.JSONType = jtNull) then Exit(Def);
  try Result := d.AsInt64; except Result := Def; end;
end;

function LocalPart(const Jid: string): string;
var p: Integer;
begin
  p := Pos('@', Jid);
  if p > 0 then Result := Copy(Jid, 1, p - 1) else Result := Jid;
end;

// Backend timestamps are microseconds since the epoch (UTC).
function FmtTime(Usec: Int64): string;
var dt: TDateTime;
begin
  if Usec <= 0 then Exit('');
  dt := UniversalTimeToLocal(UnixToDateTime(Usec div 1000000));
  Result := FormatDateTime('hh:nn', dt);
end;

{ ---------------- TMainFm ---------------- }

constructor TMainFm.Create(AOwner: TComponent);
begin
  inherited CreateNew(AOwner);
  Caption := 'Lasagna';
  Width := 920;
  Height := 640;
  Position := poScreenCenter;

  FChatJids := TStringList.Create;
  FChatNames := TStringList.Create;
  FAuthors := TJSONObject.Create;
  FMsgs := TFPList.Create;
  FMsgKeys := TStringList.Create;
  FMsgKeys.Sorted := True;
  FMsgKeys.Duplicates := dupIgnore;

  BuildUI;

  FBridge := TTackyBridge.Create;
  FBridge.OnLog := @OnBridgeLog;
  FBridge.OnEof := @OnBridgeEof;
  FBridge.OnEvent := @OnBridgeEvent;

  FAvatars := TAvatarCache.Create(FBridge);
  FAvatars.OnChanged := @OnAvatarsChanged;
  ChatView.AvatarLookup := @FAvatars.Get;   // bubbles/sidebar draw real avatars

  FPollTimer := TTimer.Create(Self);
  FPollTimer.Interval := 30;
  FPollTimer.OnTimer := @DoPoll;
  FPollTimer.Enabled := True;

  StartBridge;
end;

destructor TMainFm.Destroy;
begin
  if Assigned(FPollTimer) then FPollTimer.Enabled := False;
  ChatView.AvatarLookup := nil;
  FreeAndNil(FAvatars);
  FreeAndNil(FBridge);
  FreeAndNil(FChatJids);
  FreeAndNil(FChatNames);
  FreeAndNil(FAuthors);
  ClearModel;
  FreeAndNil(FMsgs);
  FreeAndNil(FMsgKeys);
  inherited Destroy;
end;

procedure TMainFm.BuildUI;
var
  pnlHeader, pnlMain, pnlSidebar, pnlChat, pnlChatHdr, pnlComposer: TPanel;
  splitter: TSplitter;
begin
  Color := colChatBg;

  // ---------- header bar ----------
  pnlHeader := TPanel.Create(Self);
  pnlHeader.Parent := Self;
  pnlHeader.Align := alTop;
  pnlHeader.Height := 48;
  pnlHeader.BevelOuter := bvNone;
  pnlHeader.Color := colHeaderBg;
  pnlHeader.ParentColor := False;

  FCombo := TComboBox.Create(Self);
  FCombo.Parent := pnlHeader;
  FCombo.Style := csDropDownList;
  FCombo.Left := 10; FCombo.Top := 11; FCombo.Width := 240;
  FCombo.OnChange := @ComboChange;

  FBtnAdd := TButton.Create(Self);
  FBtnAdd.Parent := pnlHeader;
  FBtnAdd.Left := 258; FBtnAdd.Top := 10; FBtnAdd.Width := 36; FBtnAdd.Height := 28;
  FBtnAdd.Caption := '+';
  FBtnAdd.OnClick := @AddAccountClick;

  FHeaderStatus := TLabel.Create(Self);
  FHeaderStatus.Parent := pnlHeader;
  FHeaderStatus.Align := alRight;
  FHeaderStatus.Layout := tlCenter;
  FHeaderStatus.Alignment := taRightJustify;
  FHeaderStatus.BorderSpacing.Right := 12;
  FHeaderStatus.Font.Color := clGray;
  FHeaderStatus.Caption := 'starting…';

  // ---------- main split ----------
  pnlMain := TPanel.Create(Self);
  pnlMain.Parent := Self;
  pnlMain.Align := alClient;
  pnlMain.BevelOuter := bvNone;

  pnlSidebar := TPanel.Create(Self);
  pnlSidebar.Parent := pnlMain;
  pnlSidebar.Align := alLeft;
  pnlSidebar.Width := 272;
  pnlSidebar.BevelOuter := bvNone;
  pnlSidebar.Color := colSidebarBg;
  pnlSidebar.ParentColor := False;

  FSearch := TEdit.Create(Self);
  FSearch.Parent := pnlSidebar;
  FSearch.Align := alTop;
  FSearch.BorderSpacing.Around := 6;
  FSearch.TextHint := 'Search contacts';
  FSearch.OnChange := @SearchChange;

  FBtnOpenJid := TButton.Create(Self);
  FBtnOpenJid.Parent := pnlSidebar;
  FBtnOpenJid.Align := alBottom;
  FBtnOpenJid.Height := 30;
  FBtnOpenJid.Caption := 'Open chat by JID…';
  FBtnOpenJid.OnClick := @OpenJidClick;

  FChatList := TListBox.Create(Self);
  FChatList.Parent := pnlSidebar;
  FChatList.Align := alClient;
  FChatList.BorderStyle := bsNone;
  FChatList.Color := colSidebarBg;
  FChatList.Style := lbOwnerDrawFixed;
  FChatList.ItemHeight := ROW_H;
  FChatList.OnDrawItem := @ChatListDrawItem;
  FChatList.OnClick := @ChatListClick;

  splitter := TSplitter.Create(Self);
  splitter.Parent := pnlMain;
  splitter.Align := alLeft;
  splitter.Left := pnlSidebar.Width + 1;
  splitter.Width := 3;

  // ---------- chat area ----------
  pnlChat := TPanel.Create(Self);
  pnlChat.Parent := pnlMain;
  pnlChat.Align := alClient;
  pnlChat.BevelOuter := bvNone;
  pnlChat.Color := colChatBg;
  pnlChat.ParentColor := False;

  pnlChatHdr := TPanel.Create(Self);
  pnlChatHdr.Parent := pnlChat;
  pnlChatHdr.Align := alTop;
  pnlChatHdr.Height := 42;
  pnlChatHdr.BevelOuter := bvNone;
  pnlChatHdr.Color := colHeaderBg;
  pnlChatHdr.ParentColor := False;

  FChatTitle := TLabel.Create(Self);
  FChatTitle.Parent := pnlChatHdr;
  FChatTitle.Align := alClient;
  FChatTitle.Layout := tlCenter;
  FChatTitle.BorderSpacing.Left := 14;
  FChatTitle.Font.Style := [fsBold];
  FChatTitle.Font.Height := -15;
  FChatTitle.Caption := 'Select a chat';

  pnlComposer := TPanel.Create(Self);
  pnlComposer.Parent := pnlChat;
  pnlComposer.Align := alBottom;
  pnlComposer.Height := 48;
  pnlComposer.BevelOuter := bvNone;
  pnlComposer.Color := colHeaderBg;
  pnlComposer.ParentColor := False;

  FBtnSend := TButton.Create(Self);
  FBtnSend.Parent := pnlComposer;
  FBtnSend.Align := alRight;
  FBtnSend.Width := 84;
  FBtnSend.BorderSpacing.Around := 8;
  FBtnSend.Caption := 'Send';
  FBtnSend.OnClick := @SendClick;

  FEdtCompose := TEdit.Create(Self);
  FEdtCompose.Parent := pnlComposer;
  FEdtCompose.Align := alClient;
  FEdtCompose.BorderSpacing.Around := 8;
  FEdtCompose.TextHint := 'Message';
  FEdtCompose.OnKeyPress := @ComposeKeyPress;

  FChat := TChatView.Create(Self);
  FChat.Parent := pnlChat;
  FChat.Align := alClient;

  FStatusBar := TStatusBar.Create(Self);
  FStatusBar.Parent := Self;
  FStatusBar.SimplePanel := True;
  FStatusBar.SimpleText := 'idle';
end;

procedure TMainFm.StartBridge;
var ExePath: string;
begin
  if ParamCount >= 1 then ExePath := ParamStr(1)
  else ExePath := ExtractFilePath(ParamStr(0)) + DaemonName;
  if not FileExists(ExePath) then
  begin
    SetStatus('daemon not found');
    FStatusBar.SimpleText := 'daemon not found: ' + ExePath;
    Exit;
  end;
  FBridge.Start(ExePath, ['-transient', '0']);
  SetStatus('connecting…');
  RequestAccountList;
end;

procedure TMainFm.RequestAccountList;
begin
  FBridge.Request('account', 'list', TJSONObject.Create, @OnAccountList, @OnReqError);
end;

procedure TMainFm.DoPoll(Sender: TObject);
begin
  if Assigned(FBridge) then FBridge.Poll;
  // Scroll-to-top pages older history in (armed once per upward gesture so a
  // page that returns nothing new doesn't spin).
  if (FCurChat <> '') and (FMsgs.Count > 0) then
  begin
    if FChat.ScrollOffset > 60 then FTopArmed := True;
    if FTopArmed and (not FLoadingOlder) and (FChat.ScrollOffset <= 0) then
    begin
      FTopArmed := False;
      LoadOlder;
    end;
  end;
end;

{ ---- accounts ---- }

procedure TMainFm.OnAccountList(Data: TJSONData);
var arr: TJSONArray; i: Integer; acc: string;
begin
  FCombo.Items.BeginUpdate;
  try
    FCombo.Items.Clear;
    if Data is TJSONArray then
    begin
      arr := TJSONArray(Data);
      for i := 0 to arr.Count - 1 do
      begin
        if arr.Items[i] is TJSONObject then acc := JStr(TJSONObject(arr.Items[i]), 'acc')
        else acc := arr.Items[i].AsString;
        if acc <> '' then FCombo.Items.Add(acc);
      end;
    end;
  finally
    FCombo.Items.EndUpdate;
  end;
  FStatusBar.SimpleText := Format('%d account(s)', [FCombo.Items.Count]);
  if FCurAccount <> '' then
    // Repopulated (e.g. after account <Added>): keep the current selection.
    FCombo.ItemIndex := FCombo.Items.IndexOf(FCurAccount)
  else if FCombo.Items.Count > 0 then
  begin
    FCombo.ItemIndex := 0;
    SetAccount(FCombo.Items[0]);
  end;
end;

procedure TMainFm.SetAccount(const Acc: string);
var o: TJSONObject;
begin
  FCurAccount := Acc;
  FAvatars.SetAccount(Acc);
  SetStatus(Acc + ' — connecting…');
  o := TJSONObject.Create; o.Add('acc', Acc);
  FBridge.Send('account', 'enable', o);   // idempotent (re)connect
  RefreshChatList;
end;

procedure TMainFm.ComboChange(Sender: TObject);
begin
  if FCombo.ItemIndex >= 0 then SetAccount(FCombo.Items[FCombo.ItemIndex]);
end;

{ ---- chat list ---- }

procedure TMainFm.RefreshChatList;
var o: TJSONObject;
begin
  if FCurAccount = '' then Exit;
  o := TJSONObject.Create;
  o.Add('acc', FCurAccount);
  o.Add('query', FSearch.Text);
  FBridge.Request('chatlist', 'search', o, @OnChatlistSearch, @OnReqError);
end;

procedure TMainFm.SearchChange(Sender: TObject);
begin
  RefreshChatList;
end;

procedure TMainFm.AddChatRow(const Jid, AName: string);
begin
  if (Jid = '') or (FChatJids.IndexOf(Jid) >= 0) then Exit;
  FChatJids.Add(Jid);
  if AName <> '' then FChatNames.Add(AName) else FChatNames.Add(LocalPart(Jid));
  FChatList.Items.Add(Jid);   // count parity; drawing reads the model
end;

procedure TMainFm.OnChatlistSearch(Data: TJSONData);

  procedure AddSection(const Key: string);
  var sec: TJSONData; arr: TJSONArray; i: Integer; o: TJSONObject;
  begin
    if not (Data is TJSONObject) then Exit;
    sec := TJSONObject(Data).Find(Key);
    if not (sec is TJSONArray) then Exit;
    arr := TJSONArray(sec);
    for i := 0 to arr.Count - 1 do
      if arr.Items[i] is TJSONObject then
      begin
        o := TJSONObject(arr.Items[i]);
        AddChatRow(JStr(o, 'jid'), JStr(o, 'name'));
      end;
  end;

begin
  FChatJids.Clear; FChatNames.Clear; FChatList.Items.Clear;
  AddSection('recent');
  AddSection('roster');
  AddSection('bookmarks');
  FChatList.Invalidate;
  FStatusBar.SimpleText := Format('%d chat(s)', [FChatJids.Count]);
end;

procedure TMainFm.ChatListDrawItem(Control: TWinControl; Index: Integer;
  ARect: TRect; State: TOwnerDrawState);
var
  cv: TCanvas;
  jid, cname: string;
  ax, ty: Integer;
begin
  cv := FChatList.Canvas;
  if odSelected in State then cv.Brush.Color := TColor($00E9DCC8)
  else cv.Brush.Color := colSidebarBg;
  cv.FillRect(ARect);
  if (Index < 0) or (Index >= FChatJids.Count) then Exit;

  jid := FChatJids[Index];
  cname := FChatNames[Index];

  ax := ARect.Left + 8;
  DrawAvatar(cv, ax, ARect.Top + (ROW_H - 38) div 2, 38, jid, cname);

  ty := ARect.Top + 9;
  cv.Brush.Style := bsClear;
  cv.Font.Style := [fsBold];
  cv.Font.Height := -13;
  cv.Font.Color := colBubbleInText;
  cv.TextOut(ax + 38 + 10, ty, cname);

  cv.Font.Style := [];
  cv.Font.Height := -11;
  cv.Font.Color := clGray;
  cv.TextOut(ax + 38 + 10, ty + 18, jid);
end;

procedure TMainFm.ChatListClick(Sender: TObject);
begin
  if (FChatList.ItemIndex >= 0) and (FChatList.ItemIndex < FChatJids.Count) then
    OpenChat(FChatJids[FChatList.ItemIndex]);
end;

{ ---- messages ---- }

procedure TMainFm.OpenChat(const Jid: string);
var o: TJSONObject;
begin
  if (FCurAccount = '') or (Jid = '') then Exit;
  FCurChat := Jid;
  FChatTitle.Caption := LocalPart(Jid);
  FEdtCompose.Enabled := True;
  FChat.ClearMessages;
  ClearModel;
  FLoadingOlder := False;
  FTopArmed := False;
  FreeAndNil(FAuthors);
  FAuthors := TJSONObject.Create;

  o := TJSONObject.Create; o.Add('acc', FCurAccount); o.Add('chat', Jid);
  FBridge.Request('author', 'get', o, Jid, @OnAuthorGet, @OnReqError);

  o := TJSONObject.Create;
  o.Add('acc', FCurAccount); o.Add('chat', Jid); o.Add('limit', 50);
  FBridge.Request('message', 'history', o, Jid, @OnHistory, @OnReqError);
end;

{ ---- message model (sorted, deduped) ---- }

function MsgTs(O: TJSONObject): Int64;
begin
  Result := JInt64(O, 'timestamp');
end;

procedure TMainFm.ClearModel;
var i: Integer;
begin
  for i := 0 to FMsgs.Count - 1 do
    TJSONObject(FMsgs[i]).Free;
  FMsgs.Clear;
  FMsgKeys.Clear;
end;

// Returns True if the message was new (inserted). Keeps FMsgs sorted ascending
// by timestamp; dedupes on timestamp+from_jid+own_id so overlapping pages and
// re-delivered catchup messages don't double up.
function TMainFm.AddMsgToModel(Msg: TJSONObject): Boolean;
var
  key: string;
  ts: Int64;
  i, lo, hi, mid: Integer;
begin
  ts := MsgTs(Msg);
  key := IntToStr(ts) + '|' + JStr(Msg, 'from_jid') + '|' + JStr(Msg, 'own_id');
  if FMsgKeys.IndexOf(key) >= 0 then Exit(False);
  FMsgKeys.Add(key);

  // binary search for insert position (first element with ts > this one)
  lo := 0; hi := FMsgs.Count;
  while lo < hi do
  begin
    mid := (lo + hi) div 2;
    if MsgTs(TJSONObject(FMsgs[mid])) <= ts then lo := mid + 1 else hi := mid;
  end;
  i := lo;
  FMsgs.Insert(i, Msg.Clone);
  Result := True;
end;

procedure TMainFm.RenderAll;
var i: Integer;
begin
  FChat.ClearMessages;
  for i := 0 to FMsgs.Count - 1 do
    RenderMessage(TJSONObject(FMsgs[i]));
end;

// Page older history in by re-issuing `history` with a `before` cursor on the
// oldest message we have — this is what makes the backend's MAM fill kick in
// (an initial cursorless load only returns the local cache).
procedure TMainFm.LoadOlder;
var o: TJSONObject; before: Int64;
begin
  if FLoadingOlder or (FCurChat = '') or (FMsgs.Count = 0) then Exit;
  before := MsgTs(TJSONObject(FMsgs[0]));
  if before <= 0 then Exit;
  FLoadingOlder := True;
  o := TJSONObject.Create;
  o.Add('acc', FCurAccount); o.Add('chat', FCurChat);
  o.Add('before', before); o.Add('limit', 50);
  FBridge.Request('message', 'history', o, FCurChat, @OnHistory, @OnReqError);
end;

procedure TMainFm.OnAuthorGet(Data: TJSONData; const ATag: string);
begin
  if ATag <> FCurChat then Exit;   // stale reply for a chat we left
  FreeAndNil(FAuthors);
  if Data is TJSONObject then FAuthors := TJSONObject(Data.Clone)
  else FAuthors := TJSONObject.Create;
end;

function TMainFm.SenderName(Msg: TJSONObject): string;
var from: string;
begin
  if JBool(Msg, 'is_outgoing') then Exit('me');
  from := JStr(Msg, 'from_jid');
  if (from <> '') and (FAuthors.Find(from) <> nil) then Exit(JStr(FAuthors, from));
  if from <> '' then Exit(LocalPart(from));
  Result := LocalPart(JStr(Msg, 'chat_jid', FCurChat));
end;

procedure TMainFm.RenderMessage(Msg: TJSONObject);
var
  outgoing: Boolean;
  body, seed: string;
begin
  outgoing := JBool(Msg, 'is_outgoing');
  body := JStr(Msg, 'body');
  if outgoing then seed := FCurAccount
  else
  begin
    seed := JStr(Msg, 'from_jid');
    if seed = '' then seed := FCurChat;
  end;
  FChat.AddMessage(seed, SenderName(Msg), body, FmtTime(JInt64(Msg, 'timestamp')), outgoing);
end;

procedure TMainFm.OnHistory(Data: TJSONData; const ATag: string);
var
  msgs: TJSONArray;
  i, added: Integer;
  f: TJSONData;
  wasOlder: Boolean;
  oldRange, oldPos: Integer;
begin
  // History items carry no chat context, so the request tag (the chat we asked
  // about) is what tells us a late reply belongs to a chat we've since left.
  if ATag <> FCurChat then Exit;

  if Data is TJSONArray then msgs := TJSONArray(Data)
  else if (Data is TJSONObject) then
  begin
    f := TJSONObject(Data).Find('messages');
    if f is TJSONArray then msgs := TJSONArray(f) else Exit;
  end
  else Exit;

  wasOlder := FLoadingOlder;
  FLoadingOlder := False;
  oldRange := FChat.ContentHeight;
  oldPos := FChat.ScrollOffset;

  added := 0;
  for i := 0 to msgs.Count - 1 do
    if (msgs.Items[i] is TJSONObject) and AddMsgToModel(TJSONObject(msgs.Items[i])) then
      Inc(added);
  if added > 0 then RenderAll;

  if wasOlder then
    // User-driven older page: keep the previously-visible message in place.
    FChat.ScrollOffset := oldPos + (FChat.ContentHeight - oldRange)
  else
    // Opening a chat: show the newest message.
    FChat.ScrollToBottom;
end;

procedure TMainFm.OnReqError(const Msg: string);
begin
  FStatusBar.SimpleText := 'error: ' + Msg;
end;

{ ---- compose / send ---- }

procedure TMainFm.SendClick(Sender: TObject);
var o: TJSONObject; body: string;
begin
  body := Trim(FEdtCompose.Text);
  if body = '' then Exit;
  if (FCurAccount = '') or (FCurChat = '') then Exit;
  o := TJSONObject.Create;
  o.Add('acc', FCurAccount); o.Add('chat_jid', FCurChat); o.Add('body', body);
  FBridge.Send('message', 'send', o);
  // The backend emits message <Sent> immediately (optimistic), which renders
  // through the model — no need to add a transient bubble here.
  FEdtCompose.Clear;
end;

procedure TMainFm.ComposeKeyPress(Sender: TObject; var Key: char);
begin
  if Key = #13 then begin Key := #0; SendClick(nil); end;
end;

procedure TMainFm.OpenJidClick(Sender: TObject);
var jid: string;
begin
  if FCurAccount = '' then Exit;
  jid := '';
  if not InputQuery('Open chat', 'Contact / room JID:', jid) then Exit;
  jid := Trim(jid);
  if jid = '' then Exit;
  AddChatRow(jid, LocalPart(jid));
  FChatList.Invalidate;
  OpenChat(jid);
end;

procedure TMainFm.AddAccountClick(Sender: TObject);
var jid, pw: string; o: TJSONObject;
begin
  jid := '';
  if not InputQuery('Add account', 'JID (user@domain):', jid) then Exit;
  jid := Trim(jid);
  if jid = '' then Exit;
  pw := '';
  if not InputQuery('Add account', 'Password:', True, pw) then Exit;
  o := TJSONObject.Create; o.Add('acc', jid); o.Add('password', pw);
  FBridge.Send('account', 'add', o);
  o := TJSONObject.Create; o.Add('acc', jid);
  FBridge.Send('account', 'enable', o);
  RequestAccountList;
end;

{ ---- bridge events ---- }

procedure TMainFm.OnBridgeLog(const Line: string);
begin
  FStatusBar.SimpleText := Line;
end;

procedure TMainFm.OnBridgeEof(Sender: TObject);
begin
  SetStatus('daemon exited');
end;

procedure TMainFm.OnAvatarsChanged(Sender: TObject);
begin
  FChatList.Invalidate;     // sidebar rows
  FChat.RepaintBubbles;     // open thread
end;

procedure TMainFm.OnBridgeEvent(const AModule, AName: string; Args: TJSONObject);
var acc, jid, state: string; msgObj: TJSONData;
begin
  if AModule = 'avatar' then
  begin
    FAvatars.HandleEvent(AModule, AName, Args);
    Exit;
  end;
  if (AModule = 'conn') and (AName = '<State>') then
  begin
    acc := JStr(Args, 'acc'); state := JStr(Args, 'state');
    if acc = FCurAccount then SetStatus(acc + ' — ' + state);
  end
  else if (AModule = 'account') and (AName = '<Added>') then
    RequestAccountList
  else if (AModule = 'chatlist') and (AName = '<Changed>') then
    RefreshChatList
  else if (AModule = 'message') and ((AName = '<Received>') or (AName = '<Sent>')) then
  begin
    acc := JStr(Args, 'acc'); jid := JStr(Args, 'jid');
    if (acc = FCurAccount) and (jid = FCurChat) then
    begin
      msgObj := Args.Find('message');
      if (msgObj is TJSONObject) and AddMsgToModel(TJSONObject(msgObj)) then
      begin
        RenderAll;
        FChat.ScrollToBottom;
      end;
    end;
  end;
end;

procedure TMainFm.SetStatus(const S: string);
begin
  FHeaderStatus.Caption := S;
end;

end.
