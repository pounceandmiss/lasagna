unit AvatarCache;

{ Lazy avatar image cache, mirroring tacky's avatarcache/gacky's AvatarCache:
  fetch on demand, cache one decoded image per bare jid, refresh on
  `avatar <Update>`. Backends fetch lazily, so we poke `avatar visible` to start
  a fetch and read the thumbnail via `avatar thumb` (base64 PNG). Contacts with
  no avatar are cached as "none" so the initials fallback stays put without
  re-hitting the backend. }

{$mode objfpc}{$H+}

interface

uses
  Classes, SysUtils, Graphics, base64, fpjson, TackyBridge;

type
  TAvatarCache = class
  private
    FBridge: TTackyBridge;
    FAccount: string;
    FImages: TStringList;    // bare jid -> TGraphic (nil Object = known "no avatar")
    FInFlight: TStringList;  // bare jids with a thumb request outstanding
    FOnChanged: TNotifyEvent;
    function BareJid(const Jid: string): string;
    procedure OnThumb(Data: TJSONData; const ATag: string);
    procedure OnThumbError(const Msg: string);
  public
    constructor Create(ABridge: TTackyBridge);
    destructor Destroy; override;
    procedure SetAccount(const Acc: string);
    // Cached image for a jid, or nil (also kicks off a fetch when unseen).
    function Get(const Jid: string): TGraphic;
    // Feed avatar module events here (for <Update>).
    procedure HandleEvent(const AModule, AName: string; Args: TJSONObject);
    property OnChanged: TNotifyEvent read FOnChanged write FOnChanged;
  end;

implementation

constructor TAvatarCache.Create(ABridge: TTackyBridge);
begin
  FBridge := ABridge;
  FImages := TStringList.Create;
  FImages.Sorted := True;
  FImages.OwnsObjects := True;   // frees the TGraphic objects
  FInFlight := TStringList.Create;
  FInFlight.Sorted := True;
  FInFlight.Duplicates := dupIgnore;
end;

destructor TAvatarCache.Destroy;
begin
  FreeAndNil(FImages);
  FreeAndNil(FInFlight);
  inherited Destroy;
end;

procedure TAvatarCache.SetAccount(const Acc: string);
begin
  if Acc = FAccount then Exit;
  FAccount := Acc;
  // Account switch invalidates everything (avatars are per-account).
  FImages.Clear;
  FInFlight.Clear;
  if Assigned(FOnChanged) then FOnChanged(Self);
end;

function TAvatarCache.BareJid(const Jid: string): string;
var p: Integer;
begin
  // Strip the chat-list "?join" suffix; avatars live under the bare jid.
  Result := Jid;
  p := Pos('?', Result);
  if p > 0 then Result := Copy(Result, 1, p - 1);
end;

function TAvatarCache.Get(const Jid: string): TGraphic;
var
  bare: string;
  idx: Integer;
  o: TJSONObject;
begin
  Result := nil;
  bare := BareJid(Jid);
  if (bare = '') or (FAccount = '') then Exit;

  idx := FImages.IndexOf(bare);
  if idx >= 0 then
    Exit(TGraphic(FImages.Objects[idx]));   // may be nil ("no avatar")

  if FInFlight.IndexOf(bare) >= 0 then Exit; // already fetching

  FInFlight.Add(bare);
  // Poke the backend to (lazily) make this avatar available, then ask for it.
  o := TJSONObject.Create;
  o.Add('acc', FAccount); o.Add('jid', bare);
  FBridge.Send('avatar', 'visible', o);

  o := TJSONObject.Create;
  o.Add('acc', FAccount); o.Add('jid', bare);
  FBridge.Request('avatar', 'thumb', o, bare, @OnThumb, @OnThumbError);
end;

procedure TAvatarCache.OnThumb(Data: TJSONData; const ATag: string);
var
  b64, raw: string;
  ms: TMemoryStream;
  png: TPortableNetworkGraphic;
  i: Integer;
begin
  i := FInFlight.IndexOf(ATag);
  if i >= 0 then FInFlight.Delete(i);

  b64 := '';
  if (Data <> nil) and (Data.JSONType = jtString) then b64 := Data.AsString;

  png := nil;
  if b64 <> '' then
  try
    raw := DecodeStringBase64(b64);
    if raw <> '' then
    begin
      ms := TMemoryStream.Create;
      try
        ms.WriteBuffer(raw[1], Length(raw));
        ms.Position := 0;
        png := TPortableNetworkGraphic.Create;
        png.LoadFromStream(ms);
      finally
        ms.Free;
      end;
    end;
  except
    FreeAndNil(png);
  end;

  // Cache the image, or nil to remember "no avatar" and avoid refetching.
  if FImages.IndexOf(ATag) < 0 then
    FImages.AddObject(ATag, png)
  else
    png.Free;
  if Assigned(FOnChanged) then FOnChanged(Self);
end;

procedure TAvatarCache.OnThumbError(const Msg: string);
begin
  // Leave it absent; a later <Update> or reopen can retry.
end;

procedure TAvatarCache.HandleEvent(const AModule, AName: string; Args: TJSONObject);
var
  bare: string;
  idx: Integer;
  d: TJSONData;
begin
  if (AModule <> 'avatar') or (AName <> '<Update>') then Exit;
  d := Args.Find('jid');
  if d = nil then Exit;
  bare := BareJid(d.AsString);
  idx := FImages.IndexOf(bare);
  if idx >= 0 then FImages.Delete(idx);   // OwnsObjects frees the old image
  idx := FInFlight.IndexOf(bare);
  if idx >= 0 then FInFlight.Delete(idx);
  if Assigned(FOnChanged) then FOnChanged(Self);
end;

end.
