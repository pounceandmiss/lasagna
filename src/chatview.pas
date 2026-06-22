unit ChatView;

{ Custom-painted chat thread: rounded bubbles (incoming gray, outgoing blue),
  photo/initials avatars, left/right lanes. LCL has no CSS, so bubbles are drawn
  by hand.

  TChatView is one double-buffered TCustomControl that paints every message at a
  manual scroll offset, with its own vertical scrollbar. A TScrollBox of child
  controls was tried first, but qt5 smears the avatars on scroll and collapses
  short threads to the top; painting in one pass avoids both and lets short
  threads bottom-anchor. }

{$mode objfpc}{$H+}

interface

uses
  Classes, SysUtils, Controls, Graphics, Forms, StdCtrls, LCLType, LCLIntf, Types;

const
  // Palette (GNOME-ish), since there's no libadwaita theme to borrow from.
  colBubbleIn      = TColor($00EAE7E4);   // light gray  (BGR)
  colBubbleInText  = TColor($00202020);
  colBubbleInMeta  = TColor($00808080);
  colBubbleOut     = TColor($00E48435);   // accent blue #3584e4
  colBubbleOutText = TColor($00FFFFFF);
  colBubbleOutMeta = TColor($00F0D8BC);
  colSidebarBg     = TColor($00F4F5F6);
  colHeaderBg      = TColor($00FAFAFA);
  colChatBg        = TColor($00FFFFFF);

type
  // Set by the app to resolve a real avatar image for a jid (nil = use initials).
  TAvatarLookupFunc = function(const Jid: string): TGraphic of object;

var
  AvatarLookup: TAvatarLookupFunc = nil;

procedure DrawAvatar(C: TCanvas; X, Y, ASize: Integer; const Seed, AName: string);

type
  { One message, measured and painted by the parent (not a control). }
  TBubble = class
  private
    FSeed, FSender, FBody, FTime: string;
    FOutgoing: Boolean;
    procedure ComputeLayout(AWidth: Integer; out BubbleX, BubbleW, BubbleH,
      MetaH, BodyH: Integer);
  public
    function MeasureHeight(AWidth: Integer): Integer;
    procedure Paint(C: TCanvas; ATop, AWidth: Integer);
    property Seed: string read FSeed write FSeed;
    property Sender: string read FSender write FSender;
    property Body: string read FBody write FBody;
    property Time: string read FTime write FTime;
    property Outgoing: Boolean read FOutgoing write FOutgoing;
  end;

  TChatView = class(TCustomControl)
  private
    FRows: TList;
    FHeights: array of Integer;
    FContentH: Integer;       // total laid-out height incl. top/bottom margins
    FMaxOffset: Integer;      // max scrollable offset (0 = no scrolling)
    FOffset: Integer;         // current scroll offset (0 = top)
    FWheelAccum: Integer;     // sub-step wheel delta (hi-res wheels send <120)
    FBar: TScrollBar;
    FSyncing: Boolean;        // guard against scrollbar/offset feedback
    procedure Recalc;
    procedure SetOffset(V: Integer);
    procedure BarChange(Sender: TObject);
    function GetContentHeight: Integer;
  protected
    procedure Paint; override;
    procedure Resize; override;
    function DoMouseWheel(Shift: TShiftState; WheelDelta: Integer;
      MousePos: TPoint): Boolean; override;
  public
    constructor Create(AOwner: TComponent); override;
    destructor Destroy; override;
    procedure ClearMessages;
    function AddMessage(const ASeed, ASender, ABody, ATime: string;
      AOutgoing: Boolean): TBubble;
    procedure ScrollToBottom;
    procedure RepaintBubbles;  // e.g. after an avatar image loads
    // TScrollBox-compatible scroll API used by the host form.
    property ScrollOffset: Integer read FOffset write SetOffset;
    property ContentHeight: Integer read GetContentHeight;
  end;

implementation

uses Math;

const
  SIDE      = 12;   // lane left/right margin
  GAP       = 8;    // avatar<->bubble gap
  AVATAR    = 34;   // avatar diameter
  PADH      = 11;   // bubble inner horizontal padding
  PADV      = 7;    // bubble inner vertical padding
  ROWGAP    = 4;    // vertical gap between rows
  METAFONT  = -11;  // body font height baseline; meta is a bit smaller
  WHEELSTEP = 48;   // px scrolled per wheel notch

var
  MeasureBmp: TBitmap;   // offscreen canvas for text measurement

function MeasureCanvas: TCanvas;
begin
  if MeasureBmp = nil then
  begin
    MeasureBmp := TBitmap.Create;
    MeasureBmp.SetSize(8, 8);
  end;
  Result := MeasureBmp.Canvas;
end;

{ Deterministic avatar color + initials from a JID-ish seed. }
procedure DrawAvatar(C: TCanvas; X, Y, ASize: Integer; const Seed, AName: string);
const
  Palette: array[0..7] of TColor = (
    TColor($00E48435), TColor($003BC0F6), TColor($0062C33D),
    TColor($002FA1F6), TColor($00C9711C), TColor($00A56E9D),
    TColor($004B62E0), TColor($002BB5C0));
var
  h, i: Integer;
  s, initials: string;
  tw, th: Integer;
  oldStyle: TBrushStyle;
  img: TGraphic;
  rgn: HRGN;
begin
  // Real avatar image (circular-clipped) when one is cached; else initials.
  if Assigned(AvatarLookup) then
  begin
    img := AvatarLookup(Seed);
    if (img <> nil) and not img.Empty then
    begin
      C.AntialiasingMode := amOn;
      rgn := CreateEllipticRgn(X, Y, X + ASize + 1, Y + ASize + 1);
      SelectClipRgn(C.Handle, rgn);
      C.StretchDraw(Rect(X, Y, X + ASize, Y + ASize), img);
      SelectClipRgn(C.Handle, 0);
      DeleteObject(rgn);
      Exit;
    end;
  end;

  h := 0;
  for i := 1 to Length(Seed) do h := (h * 31 + Ord(Seed[i])) and $7FFFFFFF;

  oldStyle := C.Brush.Style;
  C.AntialiasingMode := amOn;        // smooth circle edges (qt backend)
  C.Brush.Style := bsSolid;
  C.Brush.Color := Palette[h mod Length(Palette)];
  C.Pen.Style := psClear;
  C.Ellipse(X, Y, X + ASize, Y + ASize);
  C.Pen.Style := psSolid;

  // Initial: first letter of name, else of the seed's local part.
  s := Trim(AName);
  if s = '' then s := Seed;
  initials := '';
  if s <> '' then initials := UpperCase(Copy(s, 1, 1));

  C.Font.Color := clWhite;
  C.Font.Height := -(ASize div 2);
  C.Font.Style := [fsBold];
  C.Brush.Style := bsClear;
  tw := C.TextWidth(initials);
  th := C.TextHeight(initials);
  C.TextOut(X + (ASize - tw) div 2, Y + (ASize - th) div 2, initials);

  C.Font.Style := [];
  C.Brush.Style := oldStyle;
end;

{ ---------------- TBubble ---------------- }

procedure TBubble.ComputeLayout(AWidth: Integer; out BubbleX, BubbleW, BubbleH,
  MetaH, BodyH: Integer);
var
  C: TCanvas;
  maxBubbleW, bodyW, metaW, contentW: Integer;
  textW: Integer;
  R: TRect;
begin
  C := MeasureCanvas;

  maxBubbleW := Max(140, Round(AWidth * 0.72) - AVATAR - GAP - 2 * SIDE);
  textW := maxBubbleW - 2 * PADH;

  // body (wrapped)
  C.Font.Height := METAFONT - 2;
  C.Font.Style := [];
  R := Rect(0, 0, textW, 0);
  if FBody <> '' then
    DrawText(C.Handle, PChar(FBody), Length(FBody), R,
      DT_CALCRECT or DT_WORDBREAK or DT_NOPREFIX);
  BodyH := R.Bottom - R.Top;
  bodyW := R.Right - R.Left;
  if BodyH = 0 then BodyH := C.TextHeight('Ag');

  // meta line (sender · time), slightly smaller
  C.Font.Height := METAFONT + 1;
  metaW := C.TextWidth(FSender + '  ·  ' + FTime);
  MetaH := C.TextHeight('Ag');

  contentW := Max(Min(bodyW, textW), Min(metaW, textW));
  BubbleW := contentW + 2 * PADH;
  BubbleH := PADV + MetaH + 3 + BodyH + PADV;

  if FOutgoing then
    BubbleX := AWidth - SIDE - AVATAR - GAP - BubbleW
  else
    BubbleX := SIDE + AVATAR + GAP;
  if BubbleX < SIDE then BubbleX := SIDE;
end;

function TBubble.MeasureHeight(AWidth: Integer): Integer;
var
  bx, bw, bh, mh, dh: Integer;
begin
  ComputeLayout(AWidth, bx, bw, bh, mh, dh);
  Result := Max(bh, AVATAR) + ROWGAP;
end;

procedure TBubble.Paint(C: TCanvas; ATop, AWidth: Integer);
var
  bx, bw, bh, mh, dh, avX, avY, by: Integer;
  R: TRect;
  metaColor, bodyColor: TColor;
begin
  ComputeLayout(AWidth, bx, bw, bh, mh, dh);
  by := ATop;

  // avatar, bottom-aligned to the bubble
  avY := by + Max(0, bh - AVATAR);
  if FOutgoing then avX := AWidth - SIDE - AVATAR
  else avX := SIDE;
  DrawAvatar(C, avX, avY, AVATAR, FSeed, FSender);

  // bubble
  if FOutgoing then
  begin
    C.Brush.Color := colBubbleOut;
    bodyColor := colBubbleOutText;
    metaColor := colBubbleOutMeta;
  end
  else
  begin
    C.Brush.Color := colBubbleIn;
    bodyColor := colBubbleInText;
    metaColor := colBubbleInMeta;
  end;
  C.AntialiasingMode := amOn;   // smooth bubble corners
  C.Brush.Style := bsSolid;
  C.Pen.Style := psClear;
  C.RoundRect(bx, by, bx + bw, by + bh, 16, 16);
  C.Pen.Style := psSolid;

  C.Brush.Style := bsClear;

  // meta
  C.Font.Height := METAFONT + 1;
  C.Font.Style := [];
  C.Font.Color := metaColor;
  C.TextOut(bx + PADH, by + PADV, FSender + '  ·  ' + FTime);

  // body (wrapped)
  C.Font.Height := METAFONT - 2;
  C.Font.Color := bodyColor;
  R := Rect(bx + PADH, by + PADV + mh + 3, bx + bw - PADH, by + bh - PADV + 2);
  if FBody <> '' then
    DrawText(C.Handle, PChar(FBody), Length(FBody), R,
      DT_WORDBREAK or DT_NOPREFIX);
end;

{ ---------------- TChatView ---------------- }

constructor TChatView.Create(AOwner: TComponent);
begin
  inherited Create(AOwner);
  FRows := TList.Create;
  DoubleBuffered := True;          // single clean repaint, no scroll smearing
  Color := colChatBg;

  FBar := TScrollBar.Create(Self);
  FBar.Parent := Self;
  FBar.Kind := sbVertical;
  FBar.Align := alRight;
  FBar.OnChange := @BarChange;
  FBar.Visible := False;
end;

destructor TChatView.Destroy;
begin
  ClearMessages;
  FRows.Free;
  inherited Destroy;
end;

procedure TChatView.ClearMessages;
var i: Integer;
begin
  for i := 0 to FRows.Count - 1 do
    TBubble(FRows[i]).Free;
  FRows.Clear;
  FOffset := 0;
  Recalc;
  Invalidate;
end;

function TChatView.AddMessage(const ASeed, ASender, ABody, ATime: string;
  AOutgoing: Boolean): TBubble;
begin
  Result := TBubble.Create;
  Result.Seed := ASeed;
  Result.Sender := ASender;
  Result.Body := ABody;
  Result.Time := ATime;
  Result.Outgoing := AOutgoing;
  FRows.Add(Result);
  Recalc;
  Invalidate;
end;

procedure TChatView.Recalc;
var
  i, w, sumH: Integer;
begin
  if FRows = nil then Exit;
  w := ClientWidth;
  if w <= 0 then Exit;

  SetLength(FHeights, FRows.Count);
  sumH := 0;
  for i := 0 to FRows.Count - 1 do
  begin
    FHeights[i] := TBubble(FRows[i]).MeasureHeight(w);
    Inc(sumH, FHeights[i]);
  end;
  FContentH := sumH + 2 * ROWGAP;
  FMaxOffset := Max(0, FContentH - ClientHeight);
  if FOffset > FMaxOffset then FOffset := FMaxOffset;
  if FOffset < 0 then FOffset := 0;

  FSyncing := True;
  try
    FBar.Visible := FMaxOffset > 0;
    if FBar.Visible then
    begin
      FBar.Min := 0;
      FBar.PageSize := Max(1, ClientHeight);
      FBar.LargeChange := Max(1, ClientHeight - WHEELSTEP);
      FBar.SmallChange := WHEELSTEP;
      FBar.Max := FContentH;
      FBar.Position := FOffset;
    end;
  finally
    FSyncing := False;
  end;
end;

function TChatView.GetContentHeight: Integer;
begin
  Recalc;
  Result := FContentH;
end;

procedure TChatView.SetOffset(V: Integer);
begin
  Recalc;
  if V < 0 then V := 0;
  if V > FMaxOffset then V := FMaxOffset;
  if V = FOffset then Exit;
  FOffset := V;
  FSyncing := True;
  try
    if FBar.Visible then FBar.Position := FOffset;
  finally
    FSyncing := False;
  end;
  Invalidate;
end;

procedure TChatView.BarChange(Sender: TObject);
begin
  if FSyncing then Exit;
  FOffset := FBar.Position;
  if FOffset > FMaxOffset then FOffset := FMaxOffset;
  Invalidate;
end;

procedure TChatView.ScrollToBottom;
begin
  Recalc;
  SetOffset(FMaxOffset);
end;

function TChatView.DoMouseWheel(Shift: TShiftState; WheelDelta: Integer;
  MousePos: TPoint): Boolean;
var step: Integer;
begin
  // Accumulate so hi-res wheels (qt5/libinput send deltas smaller than one
  // 120-unit notch) still scroll, without losing the remainder.
  Inc(FWheelAccum, WheelDelta * WHEELSTEP);
  step := FWheelAccum div 120;
  Dec(FWheelAccum, step * 120);
  if step <> 0 then SetOffset(FOffset - step);
  Result := True;
end;

procedure TChatView.Paint;
var
  i, y, w: Integer;
begin
  Recalc;
  w := ClientWidth;

  Canvas.Brush.Style := bsSolid;
  Canvas.Brush.Color := colChatBg;
  Canvas.Pen.Style := psClear;
  Canvas.FillRect(ClientRect);
  Canvas.Pen.Style := psSolid;

  if FRows.Count = 0 then Exit;

  // Short threads bottom-anchor (empty space above); long threads scroll.
  if FContentH <= ClientHeight then
    y := ClientHeight - (FContentH - 2 * ROWGAP) - ROWGAP
  else
    y := ROWGAP - FOffset;

  for i := 0 to FRows.Count - 1 do
  begin
    // Skip rows fully outside the viewport (cheap clipping for long threads).
    if (y + FHeights[i] > 0) and (y < ClientHeight) then
      TBubble(FRows[i]).Paint(Canvas, y, w);
    Inc(y, FHeights[i]);
  end;
end;

procedure TChatView.Resize;
begin
  inherited Resize;
  Recalc;
  Invalidate;
end;

procedure TChatView.RepaintBubbles;
begin
  Invalidate;
end;

finalization
  FreeAndNil(MeasureBmp);

end.
