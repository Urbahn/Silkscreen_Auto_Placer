// Auto Place Silkscreen
//
// How to use:
// 1) Run script from pcb layout (select components first to place only those)
// 2) Pick options in the GUI and press Run
// 3) A popup message box will appear on completion
// 4) Ctrl+Z undoes the whole run in one step
//
// HALT EXECUTION: ctrl + PauseBreak
//
// How it works:
// - Every designator in scope is first parked outside the board, then each
//   one is placed in turn, smallest components first.
// - Obstacles (pads, tracks, arcs, vias, component bodies, other silkscreen)
//   near each component are cached once into in-memory rectangle lists.
//   Candidate positions are then tested with pure integer math.
// - One search engine (Place_Designator) is used by every pass. It scans a
//   ring grid around each enabled autoposition and keeps the best-scoring
//   clear spot (closest to the ideal spot, earlier positions in the list
//   preferred, not crowding other silkscreen, closest to its own component).
// - Undo: the whole run is one PreProcess/PostProcess block, and every
//   designator/component is recorded (PCBM_BeginModify) before its first
//   change, so a single Ctrl+Z restores the original board. Trial moves in
//   between are made without notifications for speed; that is safe because
//   the first record of each object always holds its original state.

// TODO:
// - Only allow 2 silk designators close to eachother if they are perpendicular to eachother
// - Use the real component body / courtyard shape instead of its bounding box
// - Take clearances from the board's silkscreen design rules

uses
  Winapi, ShellApi, Win32.NTDef, Windows, Messages, SysUtils, Classes,
  Graphics,
  Controls, Forms, Dialogs, System, System.Diagnostics;

const
  NEWLINECODE = #13#10;
  TEXTBOXINIT = 'Example:' + NEWLINECODE + 'J3' + NEWLINECODE + 'SH1';
  SLKPAD = 40000; // Allowed silk-to-silk designator overlap = 4 mil
  PADPAD = 10000; // Margin beyond pad = 1 mil
  // TList stores untyped pointers: on 64-bit Altium they read back as unsigned,
  // so negative values overflow. All coordinates stored in the obstacle TLists
  // are offset by this bias to guarantee they stay positive.
  COORD_BIAS = 100000000;

  // Text size limits [mils]
  MIN_SILK_SIZE = 30; // Smallest automatic starting size
  ABS_MIN_SILK_SIZE = 25; // Never shrink below this
  SILK_SIZE_DELTA = 5; // Shrink by this much when no spot is found

  // Search grids (radius in steps, step in mils)
  PASS1_RADIUS = 2; // First pass: +/- 10 mil around each position
  PASS1_STEP = 5;
  RETRY_RADIUS = 8; // Retry pass: +/- 40 mil
  RETRY_STEP = 5;
  WIGGLE_RADIUS = 10; // 2nd pass: +/- 100 mil
  WIGGLE_STEP = 10;

  // Scoring [mils^2]; lower is better. Distance from the ideal spot is the
  // squared offset in mils, the rest are penalties added on top.
  ORDER_WEIGHT = 10; // Per place further down the Position list
  CROWD_MARGIN = 100000; // 10 mil: other silkscreen closer than this ...
  CROWD_PENALTY = 50; // ... costs this much per text object
  AMBIG_PENALTY = 100000; // 2nd pass: ambiguous spot only as a last resort
  AMBIG_TOL_MILS = 2; // Other part must be this much closer to count

  // How Place_Designator treats spots closer to another component
  AMBIG_IGNORE = 0;
  AMBIG_REJECT = 1;
  AMBIG_PENALIZE = 2;

var
  AllowUnderList: TStringList;
  MechLayerIDList: TStringList;
  Board: IPCB_Board;
  // -2 = every component is an obstacle, -1 = components with a 3D body on
  // any layer, otherwise components with a body on this mechanical layer
  CmpOutlineLayerID: Integer;
  AvoidVias: Boolean;
  DictionaryCache: TStringList;
  TextProperites: TStringList;
  FormCheckListBox1: TCheckListBox;
  SilkscreenPositionDelta: TCoord;
  SilkscreenFixedWidth: TCoord;
  SilkscreenFixedSize: TCoord;
  SilkscreenIsFixedWidth: Boolean;
  SilkscreenIsFixedSize: Boolean;
  TryAlteredRotation: Integer;
  RotationStrategy: Integer;
  WiggleEnabled: Boolean;
  UnhideAllDesignators: Boolean;
  AvoidAmbiguous: Boolean;
  UseClearanceRules: Boolean;

  // Clearances, from the board's design rules (or the old fixed defaults)
  PadMargin: TCoord; // Grow pads by this (solder mask expansion + gap)
  SilkLineGrow: TCoord; // Grow silk tracks/arcs by this (silk-to-silk gap)
  DesigShrink: TCoord; // Shrink other designators by this (negative = grow)
  TextShrink: TCoord; // Shrink other silk text by this (negative = grow)
  CandShrink: TCoord; // Shrink the moving designator vs. silk text

  // Obstacle cache. Rebuilt once per component; rectangles are stored with any
  // padding margins and COORD_BIAS already baked in so candidate tests are
  // simple positive-vs-positive compares (never signed arithmetic on TList items).
  ObsAL, ObsAB, ObsAR, ObsAT: TList; // Pads/tracks/arcs/vias/component bodies
  ObsBL, ObsBB, ObsBR, ObsBT: TList; // Silkscreen text on the same overlay
  // Base candidate rectangle/anchor per enabled autoposition (current
  // size/rotation). Stored as strings so StrToInt returns clean signed
  // integers that are safe to add negative offsets to.
  BaseL, BaseB, BaseR, BaseT: TStringList;
  BaseX, BaseY, BaseIdx: TStringList;
  // Neighbor component rectangles (real coordinates, as strings) and the own
  // component rectangle, used to reject spots closer to another component
  NbrL, NbrB, NbrR, NbrT: TStringList;
  OwnL, OwnB, OwnR, OwnT: TCoord;
  // Component body rectangles occupy the first BodyRectCnt slots of the group A
  // lists; anything fully covered by one of them is pruned at cache-build time
  BodyRectCnt: Integer;
  BoardRect: TCoordRect;
  BoardIsRectangular: Boolean;
  // Where designators are parked while waiting / when they fail
  ParkX, ParkY: TCoord;

  // May want different Bounding Rectangles depending on the object
function Get_Obj_Rect(Obj: IPCB_ObjectClass): TCoordRect;
var
  Rect: TCoordRect;
  ObjID: Integer;
begin
  ObjID := Obj.ObjectId;
  if ObjID = eBoardObject then
  begin
    Rect := Obj.BoardOutline.BoundingRectangle;
  end
  else if ObjID = eComponentObject then
  begin
    // Rect := Obj.BoundingRectangleNoNameComment;
    Rect := Obj.BoundingRectangleNoNameCommentForSignals;
  end
  else
  begin
    Rect := Obj.BoundingRectangle;
  end;

  result := Rect;
end;

// Guess silkscreen size based on component size
function Get_Silk_Size(Slk: IPCB_Text; Min_Size: Integer): Integer;
var
  Rect: TCoordRect;
  area: Integer;
  size: Integer;
begin
  // Stroke Width & Text Height
  Rect := Get_Obj_Rect(Slk.Component);
  area := CoordToMils(Rect.Right - Rect.Left) *
    CoordToMils(Rect.Top - Rect.Bottom);

  size := Int((82 * area) / (16700 + area));
  if size < Min_Size then
    size := Min_Size;

  result := size;
end;

// Returns correct layer set given the object being used
function Get_LayerSet(SlkLayer: Integer; ObjID: Integer): PAnsiChar;
var
  TopBot: Integer;
begin
  TopBot := eTopLayer;
  if (Layer2String(SlkLayer) = 'Bottom Overlay') then
    TopBot := eBottomLayer;

  result := MkSet(SlkLayer); // Default layer set
  if (ObjID = eComponentObject) or (ObjID = ePadObject) or (ObjID = eViaObject)
  then
  begin
    result := MkSet(TopBot, eMultiLayer);
  end
  else if (ObjID = eComponentBodyObject) then
  begin
    result := MkSet(CmpOutlineLayerID);
  end;
end;

function Allow_Under(Cmp: IPCB_Component; AllowUnderList: TStringList): Boolean;
var
  refdes: TPCB_String;
  i: Integer;
begin
  if (AllowUnderList <> nil) and (AllowUnderList.Count > 0) then
  begin
    For i := 0 to AllowUnderList.Count - 1 do
    begin
      refdes := LowerCase(AllowUnderList.Get(i));
      if LowerCase(Cmp.Name.Text) = refdes then
      begin
        result := True;
        Exit;
      end;
    end;
  end;
  result := False;
end;

// Read a length typed in the GUI. A bare number is taken as mm and a comma
// is accepted as decimal point. Returns -1 if the text is not a valid length.
function Parse_Length(S: String): TCoord;
var
  i: Integer;
  c: String;
  HasUnit: Boolean;
  V: TCoord;
begin
  S := StringReplace(Trim(S), ',', '.', rfReplaceAll);
  HasUnit := False;
  For i := 1 to Length(S) do
  begin
    c := LowerCase(Copy(S, i, 1));
    if (c >= 'a') and (c <= 'z') then
      HasUnit := True;
  end;
  if not HasUnit then
    S := S + 'mm';

  V := 0;
  result := -1;
  if S = 'mm' then
    Exit;
  if StringToCoordUnit(S, V, eMetric) then
    if V >= 0 then
      result := V;
end;

// Value of a rule, read from its description text, e.g.
// "Silk To Solder Mask (Clearance=0.15mm) (IsPad),(All)" -> 0.15 mm.
// Text after the first "=" in the first bracket, or the whole first bracket.
// Returns -1 if no length can be read.
function Rule_Value(Rule: IPCB_Rule): TCoord;
var
  D: String;
  p: Integer;
begin
  result := -1;
  D := Rule.Descriptor;
  p := Pos('(', D);
  if p = 0 then
    Exit;
  D := Copy(D, p + 1, Length(D));
  p := Pos(')', D);
  if p = 0 then
    Exit;
  D := Copy(D, 1, p - 1);
  p := Pos('=', D);
  if p > 0 then
    D := Copy(D, p + 1, Length(D));
  result := Parse_Length(D);
end;

// Read the silkscreen clearance rules from the board. The largest enabled
// value of each kind is used everywhere (conservative). Without rules, or with
// the option off, the old fixed margins are used. Returns a summary message.
function Read_Clearance_Rules(Dummy: Integer): String;
var
  Iterator: IPCB_BoardIterator;
  Rule: IPCB_Rule;
  SilkGap, MaskGap, MaskExp, V: TCoord;
  Found: String;
begin
  // Old defaults: 1 mil around pads, designators may overlap by 4 mil
  PadMargin := PADPAD;
  SilkLineGrow := 0;
  DesigShrink := SLKPAD;
  TextShrink := 0;
  CandShrink := SLKPAD;
  result := 'Clearance rules not used (fixed defaults)';

  if not UseClearanceRules then
    Exit;

  SilkGap := -1;
  MaskGap := -1;
  MaskExp := 0;
  Found := '';

  Iterator := Board.BoardIterator_Create;
  Iterator.AddFilter_ObjectSet(MkSet(eRuleObject));
  Iterator.AddFilter_LayerSet(AllLayers);
  Iterator.AddFilter_Method(eProcessAll);
  Rule := Iterator.FirstPCBObject;
  while Rule <> nil do
  begin
    try
      if Rule.Enabled then
      begin
        if Rule.RuleKind = eRule_SilkToSolderMaskClearance then
        begin
          V := Rule_Value(Rule);
          Found := Found + ' | ' + Rule.Descriptor + ' -> ' +
            FloatToStr(CoordToMMs(V)) + 'mm';
          if V > MaskGap then
            MaskGap := V;
        end
        else if Rule.RuleKind = eRule_SilkToSilkClearance then
        begin
          V := Rule_Value(Rule);
          Found := Found + ' | ' + Rule.Descriptor + ' -> ' +
            FloatToStr(CoordToMMs(V)) + 'mm';
          if V > SilkGap then
            SilkGap := V;
        end
        else if Rule.RuleKind = eRule_SolderMaskExpansion then
        begin
          V := Rule_Value(Rule);
          Found := Found + ' | ' + Rule.Descriptor + ' -> ' +
            FloatToStr(CoordToMMs(V)) + 'mm';
          if V > MaskExp then
            MaskExp := V;
        end;
      end;
    except
    end;
    Rule := Iterator.NextPCBObject;
  end;
  Board.BoardIterator_Destroy(Iterator);

  // Silk to solder mask: keep the gap from the mask opening, which is the
  // pad grown by the solder mask expansion
  if MaskGap >= 0 then
  begin
    PadMargin := MaskExp + MaskGap;
    if PadMargin < PADPAD then
      PadMargin := PADPAD;
  end;

  // Silk to silk: no overlap allowed any more, keep the full gap instead
  if SilkGap >= 0 then
  begin
    SilkLineGrow := SilkGap;
    DesigShrink := -SilkGap;
    TextShrink := -SilkGap;
    CandShrink := 0;
  end;

  result := 'Clearances used: pads ' + FloatToStr(CoordToMMs(PadMargin)) +
    'mm (solder mask expansion ' + FloatToStr(CoordToMMs(MaskExp)) +
    'mm + silk to mask gap), silk to silk ' +
    FloatToStr(CoordToMMs(SilkLineGrow)) + 'mm';
  if MaskGap < 0 then
    result := result + '. No Silk To Solder Mask rule value found';
  if SilkGap < 0 then
    result := result + '. No Silk To Silk rule value found';
  result := result + Found;
end;

{ ..............................................................................
  Undo support: record an object's state before changing it. Inside the
  PreProcess/PostProcess block of Main every record joins one undo step.
  .............................................................................. }
procedure Begin_Modify(Obj: IPCB_Primitive);
begin
  PCBServer.SendMessageToRobots(Obj.I_ObjectAddress, c_Broadcast,
    PCBM_BeginModify, c_NoEventData);
  Obj.BeginModify;
end;

procedure End_Modify(Obj: IPCB_Primitive);
begin
  Obj.EndModify;
  PCBServer.SendMessageToRobots(Obj.I_ObjectAddress, c_Broadcast,
    PCBM_EndModify, c_NoEventData);
end;

// Starting text height for a designator (fixed, or scaled to the component)
function Start_Size(Slk: IPCB_Text): TCoord;
begin
  if SilkscreenIsFixedSize then
    result := SilkscreenFixedSize
  else
    result := MilsToCoord(Get_Silk_Size(Slk, MIN_SILK_SIZE));
end;

// Apply a text height; the stroke width follows it (1/5) unless fixed
procedure Apply_Size(Slk: IPCB_Text; SizeC: TCoord);
begin
  Slk.Size := SizeC;
  if SilkscreenIsFixedWidth then
    Slk.Width := SilkscreenFixedWidth
  else
    Slk.Width := SizeC div 5;
end;

// True if an angle is closer to horizontal (0/180) than to vertical (90/270)
function Is_Rot_Horizontal(Rot: Float): Boolean;
var
  a: Integer;
begin
  a := Round(Rot) mod 180;
  if a < 0 then
    a := a + 180;
  result := (a < 45) or (a >= 135);
end;

// Add one obstacle rectangle to the cache. GroupB is silkscreen text, which the
// moving designator is allowed to overlap by SLKPAD. COORD_BIAS keeps every
// stored value positive so it survives the round trip through TList pointers.
procedure Cache_Add_Rect(GroupB: Boolean; L: TCoord; B: TCoord; R: TCoord;
  T: TCoord);
var
  j: Integer;
  Lb, Bb, Rb, Tb: TCoord;
begin
  Lb := L + COORD_BIAS;
  Bb := B + COORD_BIAS;
  Rb := R + COORD_BIAS;
  Tb := T + COORD_BIAS;

  if GroupB then
  begin
    ObsBL.Add(Lb);
    ObsBB.Add(Bb);
    ObsBR.Add(Rb);
    ObsBT.Add(Tb);
  end
  else
  begin
    // Skip rectangles fully covered by a component body rectangle already in
    // the cache (e.g. a neighbor's pads): any candidate hitting them hits the
    // body too, so pruning them can never change the outcome, but it shrinks
    // the list every candidate is tested against.
    For j := 0 to BodyRectCnt - 1 do
    begin
      if not((Lb < ObsAL.Items[j]) or (Rb > ObsAR.Items[j]) or
        (Bb < ObsAB.Items[j]) or (Tb > ObsAT.Items[j])) then
        Exit;
    end;

    ObsAL.Add(Lb);
    ObsAB.Add(Bb);
    ObsAR.Add(Rb);
    ObsAT.Add(Tb);
  end;
end;

// Collect every obstacle rectangle near the component with a single set of
// spatial queries. All candidate positions are then tested purely in memory.
procedure Build_Obstacle_Cache(Slk: IPCB_Text; RegionL: TCoord; RegionB: TCoord;
  RegionR: TCoord; RegionT: TCoord);
var
  Iterator: IPCB_SpatialIterator;
  Obj: IPCB_ObjectClass;
  Cmp: IPCB_Component;
  Own: IPCB_Component;
  Rect: TCoordRect;
  Delta: TCoord;
begin
  ObsAL.Clear;
  ObsAB.Clear;
  ObsAR.Clear;
  ObsAT.Clear;
  ObsBL.Clear;
  ObsBB.Clear;
  ObsBR.Clear;
  ObsBT.Clear;
  NbrL.Clear;
  NbrB.Clear;
  NbrR.Clear;
  NbrT.Clear;
  BodyRectCnt := 0;

  Own := Slk.Component;
  Rect := Get_Obj_Rect(Own);
  OwnL := Rect.Left;
  OwnB := Rect.Bottom;
  OwnR := Rect.Right;
  OwnT := Rect.Top;

  // Components on the same side. In "Any component" mode every one of them
  // is an obstacle; they also feed the "closest to own part" check.
  // Obstacles from components and bodies go FIRST so everything they fully
  // cover (a neighbor's pads etc.) can be pruned.
  if (CmpOutlineLayerID = -2) or AvoidAmbiguous then
  begin
    Iterator := Board.SpatialIterator_Create;
    Iterator.AddFilter_ObjectSet(MkSet(eComponentObject));
    Iterator.AddFilter_LayerSet(MkSet(Own.Layer));
    Iterator.AddFilter_Area(RegionL, RegionB, RegionR, RegionT);
    Cmp := Iterator.FirstPCBObject;
    while Cmp <> nil do
    begin
      if (Cmp.Layer = Own.Layer) and (not Allow_Under(Cmp, AllowUnderList))
      then
      begin
        Rect := Get_Obj_Rect(Cmp);
        if CmpOutlineLayerID = -2 then
          Cache_Add_Rect(False, Rect.Left, Rect.Bottom, Rect.Right, Rect.Top);
        if AvoidAmbiguous and (Cmp.I_ObjectAddress <> Own.I_ObjectAddress) then
        begin
          NbrL.Add(IntToStr(Rect.Left));
          NbrB.Add(IntToStr(Rect.Bottom));
          NbrR.Add(IntToStr(Rect.Right));
          NbrT.Add(IntToStr(Rect.Top));
        end;
      end;
      Cmp := Iterator.NextPCBObject;
    end;
    Board.SpatialIterator_Destroy(Iterator);
  end;

  // Component bodies -> parent component footprint rectangles. One chosen
  // mechanical layer, or any layer (top and bottom bodies usually sit on a
  // pair of layers, so this covers both sides at once).
  if (CmpOutlineLayerID = -1) or (CmpOutlineLayerID > 0) then
  begin
    Iterator := Board.SpatialIterator_Create;
    Iterator.AddFilter_ObjectSet(MkSet(eComponentBodyObject));
    if CmpOutlineLayerID = -1 then
      Iterator.AddFilter_LayerSet(AllLayers)
    else
      Iterator.AddFilter_LayerSet(MkSet(CmpOutlineLayerID));
    Iterator.AddFilter_Area(RegionL, RegionB, RegionR, RegionT);
    Obj := Iterator.FirstPCBObject;
    while Obj <> nil do
    begin
      if not Obj.IsHidden then
      begin
        Cmp := Obj.Component;

        // Allow under are user defined reference designators that can be ignored
        if (Cmp <> nil) and (not Allow_Under(Cmp, AllowUnderList)) and
          (Cmp.Layer = Own.Layer) then
        begin
          Rect := Get_Obj_Rect(Cmp);
          Cache_Add_Rect(False, Rect.Left, Rect.Bottom, Rect.Right, Rect.Top);
        end;
      end;
      Obj := Iterator.NextPCBObject;
    end;
    Board.SpatialIterator_Destroy(Iterator);
  end;
  BodyRectCnt := ObsAL.Count;

  // Silkscreen text, tracks & arcs on the same overlay layer
  Iterator := Board.SpatialIterator_Create;
  Iterator.AddFilter_ObjectSet(MkSet(eTextObject, eTrackObject, eArcObject));
  Iterator.AddFilter_LayerSet(MkSet(Slk.Layer));
  Iterator.AddFilter_Area(RegionL, RegionB, RegionR, RegionT);
  Obj := Iterator.FirstPCBObject;
  while Obj <> nil do
  begin
    if not Obj.IsHidden then
    begin
      if Obj.ObjectId = eTextObject then
      begin
        // Skip the designator currently being placed
        if not (Obj.IsDesignator and (Obj.Text = Slk.Text)) then
        begin
          Rect := Get_Obj_Rect(Obj);
          // Silk-to-silk margin baked in (see Read_Clearance_Rules)
          Delta := TextShrink;
          if Obj.IsDesignator then
            Delta := DesigShrink;
          Cache_Add_Rect(True, Rect.Left + Delta, Rect.Bottom + Delta,
            Rect.Right - Delta, Rect.Top - Delta);
        end;
      end
      else
      begin
        Rect := Obj.BoundingRectangle;
        Cache_Add_Rect(False, Rect.Left - SilkLineGrow, Rect.Bottom -
          SilkLineGrow, Rect.Right + SilkLineGrow, Rect.Top + SilkLineGrow);
      end;
    end;
    Obj := Iterator.NextPCBObject;
  end;
  Board.SpatialIterator_Destroy(Iterator);

  // Pads (and optionally vias) on the same side of the board or multilayer
  Iterator := Board.SpatialIterator_Create;
  if AvoidVias then
    Iterator.AddFilter_ObjectSet(MkSet(ePadObject, eViaObject))
  else
    Iterator.AddFilter_ObjectSet(MkSet(ePadObject));
  Iterator.AddFilter_LayerSet(Get_LayerSet(Slk.Layer, ePadObject));
  Iterator.AddFilter_Area(RegionL, RegionB, RegionR, RegionT);
  Obj := Iterator.FirstPCBObject;
  while Obj <> nil do
  begin
    if not Obj.IsHidden then
    begin
      Delta := 0;
      if Obj.ObjectId = ePadObject then
        Delta := PadMargin;
      Rect := Obj.BoundingRectangle;
      Cache_Add_Rect(False, Rect.Left - Delta, Rect.Bottom - Delta,
        Rect.Right + Delta, Rect.Top + Delta);
    end;
    Obj := Iterator.NextPCBObject;
  end;
  Board.SpatialIterator_Destroy(Iterator);
end;

// Pure in-memory test of one candidate rectangle against the board edge and
// the cached obstacles. No API calls except PointInPolygon on odd-shaped boards.
function Candidate_Is_Clear(L: TCoord; B: TCoord; R: TCoord;
  T: TCoord): Boolean;
var
  i: Integer;
  Lb, Bb, Rb, Tb: TCoord;
  Ls, Bs, Rs, Ts: TCoord;
begin
  result := False;

  // Board edge (bounding rectangle), tested on real coordinates
  if (L < BoardRect.Left) or (R > BoardRect.Right) or (B < BoardRect.Bottom) or
    (T > BoardRect.Top) then
    Exit;

  // Obstacle rectangles are stored biased positive (see Cache_Add_Rect), so
  // shift the candidate into the same domain before comparing
  Lb := L + COORD_BIAS;
  Bb := B + COORD_BIAS;
  Rb := R + COORD_BIAS;
  Tb := T + COORD_BIAS;

  // Pads, vias, tracks, arcs & component bodies
  For i := 0 to ObsAL.Count - 1 do
  begin
    if not((Bb > ObsAT.Items[i]) or (Tb < ObsAB.Items[i]) or
      (Lb > ObsAR.Items[i]) or (Rb < ObsAL.Items[i])) then
      Exit;
  end;

  // Other silkscreen text (CandShrink allows the old small overlap)
  Ls := Lb + CandShrink;
  Bs := Bb + CandShrink;
  Rs := Rb - CandShrink;
  Ts := Tb - CandShrink;
  For i := 0 to ObsBL.Count - 1 do
  begin
    if not((Bs > ObsBT.Items[i]) or (Ts < ObsBB.Items[i]) or
      (Ls > ObsBR.Items[i]) or (Rs < ObsBL.Items[i])) then
      Exit;
  end;

  // Non-rectangular board outlines: all four corners must be inside the outline
  if not BoardIsRectangular then
  begin
    if not Board.BoardOutline.PointInPolygon(L, B) then
      Exit;
    if not Board.BoardOutline.PointInPolygon(L, T) then
      Exit;
    if not Board.BoardOutline.PointInPolygon(R, B) then
      Exit;
    if not Board.BoardOutline.PointInPolygon(R, T) then
      Exit;
  end;

  result := True;
end;

// Gap between two rectangles in mils (0 if they touch or overlap). Inputs are
// real signed coordinates, never TList items, so subtraction is safe.
function Rect_Gap_Mils(aL: TCoord; aB: TCoord; aR: TCoord; aT: TCoord;
  bL: TCoord; bB: TCoord; bR: TCoord; bT: TCoord): Float;
var
  gx, gy: Float;
begin
  gx := 0;
  gy := 0;
  if bL > aR then
    gx := (bL - aR) / 10000
  else if aL > bR then
    gx := (aL - bR) / 10000;
  if bB > aT then
    gy := (bB - aT) / 10000
  else if aB > bT then
    gy := (aB - bT) / 10000;
  result := Sqrt((gx * gx) + (gy * gy));
end;

// True if the candidate sits clearly closer to another component than to its
// own one, so a reader would pair the designator with the wrong part
function Is_Ambiguous(L: TCoord; B: TCoord; R: TCoord; T: TCoord): Boolean;
var
  i: Integer;
  OwnGap: Float;
begin
  result := False;
  OwnGap := Rect_Gap_Mils(L, B, R, T, OwnL, OwnB, OwnR, OwnT);
  if OwnGap <= AMBIG_TOL_MILS then
    Exit;
  For i := 0 to NbrL.Count - 1 do
  begin
    if Rect_Gap_Mils(L, B, R, T, StrToInt(NbrL.Get(i)), StrToInt(NbrB.Get(i)),
      StrToInt(NbrR.Get(i)), StrToInt(NbrT.Get(i))) + AMBIG_TOL_MILS < OwnGap
    then
    begin
      result := True;
      Exit;
    end;
  end;
end;

// Extra score for a clear candidate: crowding and ambiguity. Returns -1 if
// the candidate must be rejected.
function Candidate_Penalty(L: TCoord; B: TCoord; R: TCoord; T: TCoord;
  AmbigMode: Integer): Integer;
var
  i: Integer;
  Lb, Bb, Rb, Tb: TCoord;
begin
  result := 0;

  if (AmbigMode <> AMBIG_IGNORE) and AvoidAmbiguous then
  begin
    if Is_Ambiguous(L, B, R, T) then
    begin
      if AmbigMode = AMBIG_REJECT then
      begin
        result := -1;
        Exit;
      end;
      result := AMBIG_PENALTY;
    end;
  end;

  // Crowding: other silkscreen text within CROWD_MARGIN (biased domain)
  Lb := L + COORD_BIAS - CROWD_MARGIN;
  Bb := B + COORD_BIAS - CROWD_MARGIN;
  Rb := R + COORD_BIAS + CROWD_MARGIN;
  Tb := T + COORD_BIAS + CROWD_MARGIN;
  For i := 0 to ObsBL.Count - 1 do
  begin
    if not((Bb > ObsBT.Items[i]) or (Tb < ObsBB.Items[i]) or
      (Lb > ObsBR.Items[i]) or (Rb < ObsBL.Items[i])) then
      result := result + CROWD_PENALTY;
  end;
end;

// Store a designator's original properties (for "Restore Original Position"),
// record it and its component for undo, and park it outside the board
procedure Park_Initial(Slk: IPCB_Text);
var
  Cmp: IPCB_Component;
begin
  TextProperites.Add(Slk.Text + '.Rotation=' + IntToStr(Slk.Rotation));
  TextProperites.Add(Slk.Text + '.Width=' + IntToStr(Slk.Width));
  TextProperites.Add(Slk.Text + '.Size=' + IntToStr(Slk.Size));
  TextProperites.Add(Slk.Text + '.XLocation=' + IntToStr(Slk.XLocation));
  TextProperites.Add(Slk.Text + '.YLocation=' + IntToStr(Slk.YLocation));

  Cmp := Slk.Component;
  Begin_Modify(Cmp);
  Begin_Modify(Slk);
  Cmp.ChangeNameAutoposition := eAutoPos_Manual;
  Slk.MoveToXY(ParkX, ParkY);
  End_Modify(Slk);
  End_Modify(Cmp);
end;

// Turn the Designator display back on so previously hidden designators are
// included in the placement run. Respects the Place Selected filter.
procedure Unhide_All_Designators(OnlySelected: Boolean);
var
  Iterator: IPCB_BoardIterator;
  Cmp: IPCB_Component;
begin
  Iterator := Board.BoardIterator_Create;
  Iterator.AddFilter_ObjectSet(MkSet(eComponentObject));
  Iterator.AddFilter_LayerSet(MkSet(eTopLayer, eBottomLayer));
  Iterator.AddFilter_Method(eProcessAll);

  Cmp := Iterator.FirstPCBObject;
  while Cmp <> nil do
  begin
    if (not Cmp.NameOn) and ((not OnlySelected) or Cmp.Selected) then
    begin
      Begin_Modify(Cmp);
      Cmp.NameOn := True;
      End_Modify(Cmp);
    end;
    Cmp := Iterator.NextPCBObject;
  end;
  Board.BoardIterator_Destroy(Iterator);
end;

// Hide designators that could not be placed. They are centered on their
// component first so they sit in a sensible spot if ever unhidden.
procedure Hide_Designators(SlkList: TObjectList);
var
  Slk: IPCB_Text;
  Cmp: IPCB_Component;
  i: Integer;
begin
  For i := 0 to SlkList.Count - 1 do
  begin
    Slk := SlkList[i];
    Cmp := Slk.Component;

    Begin_Modify(Cmp);
    Begin_Modify(Slk);
    Cmp.ChangeNameAutoposition := eAutoPos_CenterCenter;
    Cmp.NameOn := False;
    End_Modify(Slk);
    End_Modify(Cmp);
  end;
end;

procedure Move_Silk_Over_Comp(SlkList: TObjectList);
var
  Slk: IPCB_Text;
  Cmp: IPCB_Component;
  i: Integer;
begin
  For i := 0 to SlkList.Count - 1 do
  begin
    Slk := SlkList[i];
    Cmp := Slk.Component;

    Begin_Modify(Cmp);
    Begin_Modify(Slk);
    Cmp.ChangeNameAutoposition := eAutoPos_CenterCenter;
    End_Modify(Slk);
    End_Modify(Cmp);
  end;
end;

// Put failed designators back exactly where they were before the run
procedure Restore_Comp(SlkList: TObjectList);
var
  Slk: IPCB_Text;
  i: Integer;
  _Index: Integer;
  X, Y: Integer;
begin
  For i := 0 to SlkList.Count - 1 do
  begin
    Slk := SlkList[i];

    _Index := TextProperites.IndexOfName(Slk.Text + '.Rotation');
    if _Index < 0 then
      Continue; // No stored properties for this designator

    Begin_Modify(Slk);

    Slk.Rotation := StrToInt(TextProperites.ValueFromIndex[_Index]);

    _Index := TextProperites.IndexOfName(Slk.Text + '.Width');
    Slk.Width := StrToInt(TextProperites.ValueFromIndex[_Index]);

    _Index := TextProperites.IndexOfName(Slk.Text + '.Size');
    Slk.Size := StrToInt(TextProperites.ValueFromIndex[_Index]);

    _Index := TextProperites.IndexOfName(Slk.Text + '.XLocation');
    X := StrToInt(TextProperites.ValueFromIndex[_Index]);

    _Index := TextProperites.IndexOfName(Slk.Text + '.YLocation');
    Y := StrToInt(TextProperites.ValueFromIndex[_Index]);

    Slk.MoveToXY(X, Y);

    End_Modify(Slk);
  end;
end;

function StrToAutoPos(iteration: String): Integer;
begin
  Case iteration of
    'CenterRight':
      result := eAutoPos_CenterRight;
    'TopCenter':
      result := eAutoPos_TopCenter;
    'CenterLeft':
      result := eAutoPos_CenterLeft;
    'BottomCenter':
      result := eAutoPos_BottomCenter;
    'TopLeft':
      result := eAutoPos_TopLeft;
    'TopRight':
      result := eAutoPos_TopRight;
    'BottomLeft':
      result := eAutoPos_BottomLeft;
    'BottomRight':
      result := eAutoPos_BottomRight;
  else
    result := -1;
  end;
end;

procedure AutoPosDeltaAdjust(autoPos: Integer; X_offset: Integer;
  Y_offset: Integer; Silk: IPCB_Text; Layer: TPCBString);
var
  dx, dy, d: Integer;
  flipx: Integer;
  R: Integer;
begin
  d := SilkscreenPositionDelta;
  dx := 0;
  dy := 0;
  R := Silk.Rotation;
  flipx := 1; // x Direction flips on the bottom layer
  if Layer = 'Bottom Layer' then
    flipx := -1;

  Case autoPos of
    eAutoPos_CenterRight:
      dx := -d * flipx;
    eAutoPos_TopCenter:
      dy := -d;
    eAutoPos_CenterLeft:
      dx := d * flipx;
    eAutoPos_BottomCenter:
      dy := d;
    eAutoPos_TopLeft:
      dy := -d;
    eAutoPos_TopRight:
      dy := -d;
    eAutoPos_BottomLeft:
      dy := d;
    eAutoPos_BottomRight:
      dy := d;
  end;

  if (R = 90) or (R = 270) then
  begin
    if (autoPos = eAutoPos_TopLeft) or (autoPos = eAutoPos_BottomLeft) then
    begin
      dx := d * flipx;
    end
    else if (autoPos = eAutoPos_TopRight) or (autoPos = eAutoPos_BottomRight)
    then
    begin
      dx := -d * flipx;
    end;
  end;
  Silk.MoveByXY(dx + MilsToCoord(X_offset), dy + MilsToCoord(Y_offset));
end;

// Bottom side test by layer name, which works with old and new layer IDs
function Is_Bottom_Text(Text: IPCB_Text): Boolean;
begin
  result := Layer2String(Text.Layer) = 'Bottom Overlay';
  if not result then
    result := Layer2String(Text.Component.Layer) = 'Bottom Layer';
end;

// Readable angles: top side 0 (horizontal) / 90 (vertical),
// bottom side (mirrored text) 0 / 270
function MirrorBottomRotation(Text: IPCB_Text; Rotation: TAngle): TAngle;
begin
  result := Rotation;
  if Is_Bottom_Text(Text) then
  begin
    result := 360 - Rotation;
    if result >= 360 then
      result := result - 360;
  end;
end;

// Horizontal (0) or vertical (90) text, mirrored correctly on the bottom side
procedure Set_Text_Horizontal(Silk: IPCB_Text; Horizontal: Boolean);
begin
  if Horizontal then
    Silk.Rotation := MirrorBottomRotation(Silk, 0)
  else
    Silk.Rotation := MirrorBottomRotation(Silk, 90);
end;

procedure Rotation_MatchSilk2Comp(Silk: IPCB_Text);
begin
  Set_Text_Horizontal(Silk, Is_Rot_Horizontal(Silk.Component.Rotation));
end;

// Works out from the pad layout whether the designator should follow the
// component rotation (1) or run perpendicular to it (0). Pads are measured in
// the component's own frame with math, so the component is never rotated.
// Mode 0 = Along Pins (longest row/column of pads)
// Mode 1 = KLC Style (where the other pads sit relative to pin 1)
function Get_Pad_Orientation(Component: IPCB_Component; Mode: Integer): Integer;
var
  CompIterator: IPCB_GroupIterator;
  Pad: IPCB_Pad;
  DictionaryX, DictionaryY: TStringList;
  CacheKey, Key: String;
  Indeks, Num, MaxX, MaxY, Count: Integer;
  Ang, c, s, rx, ry, lx, ly: Float;
  PadMinX, PadMaxX, PadMinY, PadMaxY: Float;
  Pad1X, Pad1Y, EPS: Float;
  HasPad1: Boolean;
  Q1, Q2, Q3, Q4: Integer;
  Pass: Integer;
begin
  // Bottom side footprints are mirrored, which matters for the pin 1 method
  CacheKey := Component.Pattern + '|' + IntToStr(Mode) + '|' +
    IntToStr(Component.Layer);
  Indeks := DictionaryCache.IndexOfName(CacheKey);
  if Indeks <> -1 then
  begin
    result := StrToInt(DictionaryCache.ValueFromIndex[Indeks]);
    Exit;
  end;

  Ang := -Component.Rotation * 3.14159265358979 / 180;
  c := Cos(Ang);
  s := Sin(Ang);
  EPS := MMsToCoord(0.01);

  DictionaryX := TStringList.Create;
  DictionaryY := TStringList.Create;
  DictionaryX.NameValueSeparator := '=';
  DictionaryY.NameValueSeparator := '=';

  MaxX := 1;
  MaxY := 1;
  Count := 0;
  HasPad1 := False;
  Q1 := 0;
  Q2 := 0;
  Q3 := 0;
  Q4 := 0;

  // Pass 0 finds pin 1 and the pad extents; pass 1 counts rows/quadrants
  For Pass := 0 to 1 do
  begin
    CompIterator := Component.GroupIterator_Create;
    CompIterator.AddFilter_ObjectSet(MkSet(ePadObject));
    Pad := CompIterator.FirstPCBObject;
    while (Pad <> nil) do
    begin
      rx := Pad.X - Component.X;
      ry := Pad.Y - Component.Y;
      lx := (rx * c) - (ry * s);
      ly := (rx * s) + (ry * c);

      if Pass = 0 then
      begin
        if Count = 0 then
        begin
          PadMinX := lx;
          PadMaxX := lx;
          PadMinY := ly;
          PadMaxY := ly;
        end;
        if lx < PadMinX then
          PadMinX := lx;
        if lx > PadMaxX then
          PadMaxX := lx;
        if ly < PadMinY then
          PadMinY := ly;
        if ly > PadMaxY then
          PadMaxY := ly;
        if Pad.Name = '1' then
        begin
          Pad1X := lx;
          Pad1Y := ly;
          HasPad1 := True;
        end;
        Inc(Count);
      end
      else
      begin
        // Pads sharing an X (a column) / a Y (a row), to 0.01 mm
        Key := IntToStr(Round(lx / EPS));
        Indeks := DictionaryX.IndexOfName(Key);
        if Indeks = -1 then
          DictionaryX.Add(Key + '=1')
        else
        begin
          Num := StrToInt(DictionaryX.ValueFromIndex[Indeks]) + 1;
          if Num > MaxX then
            MaxX := Num;
          DictionaryX.Put(Indeks, Key + '=' + IntToStr(Num));
        end;

        Key := IntToStr(Round(ly / EPS));
        Indeks := DictionaryY.IndexOfName(Key);
        if Indeks = -1 then
          DictionaryY.Add(Key + '=1')
        else
        begin
          Num := StrToInt(DictionaryY.ValueFromIndex[Indeks]) + 1;
          if Num > MaxY then
            MaxY := Num;
          DictionaryY.Put(Indeks, Key + '=' + IntToStr(Num));
        end;

        if HasPad1 and (Pad.Name <> '1') then
        begin
          if (lx - Pad1X < EPS) and (ly - Pad1Y > -EPS) then
            Q1 := Q1 + 1;
          if (lx - Pad1X > -EPS) and (ly - Pad1Y > -EPS) then
            Q2 := Q2 + 1;
          if (lx - Pad1X > -EPS) and (ly - Pad1Y < EPS) then
            Q3 := Q3 + 1;
          if (lx - Pad1X < EPS) and (ly - Pad1Y < EPS) then
            Q4 := Q4 + 1;
        end;
      end;

      Pad := CompIterator.NextPCBObject;
    end;
    Component.GroupIterator_Destroy(CompIterator);
  end;

  DictionaryX.Free;
  DictionaryY.Free;

  // Default: along the longer pad extent (also used for 2-pad parts)
  if Count < 2 then
    result := 1
  else if (PadMaxX - PadMinX) > (PadMaxY - PadMinY) then
    result := 1
  else
    result := 0;

  if (Mode = 0) and (Count >= 2) then
  begin
    if MaxY > MaxX then
      result := 1 // More pads in a row: horizontal part
    else if MaxY < MaxX then
      result := 0; // More pads in a column: vertical part
  end
  else if (Mode = 1) and HasPad1 and (Count > 2) then
  begin
    if (Q1 = 0) and (Q2 > 0) and (Q3 > 0) then
      result := 1;
    if (Q2 = 0) and (Q3 > 0) and (Q4 > 0) then
      result := 0;
    if (Q3 = 0) and (Q1 > 0) and (Q4 > 0) then
      result := 1;
    if (Q4 = 0) and (Q1 > 0) and (Q2 > 0) then
      result := 0;

    if (Q1 < Q4) and (Q2 < Q3) and (Q1 > 0) and (Q2 > 0) then
      result := 1;
    if (Q2 < Q1) and (Q3 < Q4) and (Q2 > 0) and (Q3 > 0) then
      result := 0;
    if (Q3 < Q2) and (Q4 < Q1) and (Q3 > 0) and (Q4 > 0) then
      result := 1;
    if (Q4 < Q3) and (Q1 < Q2) and (Q4 > 0) and (Q1 > 0) then
      result := 0;
  end;

  DictionaryCache.Add(CacheKey + '=' + IntToStr(result));
end;

// Orientation hint for the rotation strategies that look at the pads
function Get_Orientation_Hint(Component: IPCB_Component): Integer;
begin
  if RotationStrategy = 4 then
    result := Get_Pad_Orientation(Component, 0)
  else if RotationStrategy = 5 then
    result := Get_Pad_Orientation(Component, 1)
  else
    result := -1;
end;

// Set the text rotation for one autoposition using the selected strategy.
// Altered = 1 turns the result by 90 degrees.
procedure Rotation_Silk(Silk: IPCB_Text; SilkscreenHor: Integer;
  NameAutoPosition: Integer; Altered: Integer);
var
  Horizontal: Boolean;
  CmpHor: Boolean;
  Rect: TCoordRect;
begin
  CmpHor := Is_Rot_Horizontal(Silk.Component.Rotation);

  if RotationStrategy = 1 then // Horizontal Rotation
    Horizontal := True
  else if RotationStrategy = 2 then // Along Side: vertical left/right of part
    Horizontal := not((NameAutoPosition = eAutoPos_CenterRight) or
      (NameAutoPosition = eAutoPos_CenterLeft))
  else if RotationStrategy = 3 then // Along Axel: along the long side
  begin
    // Bounding box without the designator (it may be parked far away)
    Rect := Get_Obj_Rect(Silk.Component);
    Horizontal := (Rect.Right - Rect.Left) > (Rect.Top - Rect.Bottom);
  end
  else if (RotationStrategy = 4) or (RotationStrategy = 5) then
  begin
    // Along Pins / KLC Style: follow or cross the component rotation
    if SilkscreenHor = 1 then
      Horizontal := CmpHor
    else
      Horizontal := not CmpHor;
  end
  else // 0: Component Rotation
    Horizontal := CmpHor;

  if Altered = 1 then
    Horizontal := not Horizontal;

  Set_Text_Horizontal(Silk, Horizontal);
end;

// Leave an unplaced designator outside the board at its normal size
procedure Park_Failed(Silkscreen: IPCB_Text);
var
  Cmp: IPCB_Component;
begin
  Cmp := Silkscreen.Component;
  Begin_Modify(Cmp);
  Begin_Modify(Silkscreen);

  Apply_Size(Silkscreen, Start_Size(Silkscreen));
  Rotation_MatchSilk2Comp(Silkscreen);
  Cmp.ChangeNameAutoposition := eAutoPos_Manual;
  Silkscreen.MoveToXY(ParkX, ParkY);

  End_Modify(Silkscreen);
  End_Modify(Cmp);
end;

// The placement engine used by every pass.
//   RotFrom..RotTo: 0 = rotation from the strategy, 1 = turned 90 degrees
//   Radius/StepMils: ring grid searched around each enabled autoposition
//   AmbigMode: what to do with spots closer to another component
// For each rotation and (shrinking) text size, all clear candidates are
// scored and the best one is committed. Trial moves are raw; only the final
// position is recorded for undo.
function Place_Designator(Silkscreen: IPCB_Text; RotFrom: Integer;
  RotTo: Integer; Radius: Integer; StepMils: Integer;
  AmbigMode: Integer): Boolean;
var
  Cmp: IPCB_Component;
  NextAutoP: Integer;
  r, xoff, yoff, i, b: Integer;
  Dist2, Score, Penalty: Integer;
  BestScore, BestB, BestXoff, BestYoff: Integer;
  dx, dy: TCoord;
  CandL, CandB, CandR, CandT: TCoord;
  SizeC: TCoord;
  SilkscreenHor: Integer;
  AlteredRotation: Integer;
  Rect: TCoordRect;
  CmpRect: TCoordRect;
  MaxDim, RegionExpansion: TCoord;
  CompLayerName: TPCBString;
begin
  result := False;
  Cmp := Silkscreen.Component;

  SilkscreenHor := Get_Orientation_Hint(Cmp);
  CompLayerName := Layer2String(Cmp.Layer);

  // Largest size first, to measure the search region
  Apply_Size(Silkscreen, Start_Size(Silkscreen));

  // Cache all obstacles that any candidate position could possibly touch
  Rect := Get_Obj_Rect(Silkscreen);
  MaxDim := Rect.Right - Rect.Left;
  if (Rect.Top - Rect.Bottom) > MaxDim then
    MaxDim := Rect.Top - Rect.Bottom;
  RegionExpansion := MaxDim + SilkscreenPositionDelta +
    MilsToCoord((Radius * StepMils) + 20);
  CmpRect := Get_Obj_Rect(Cmp);
  Build_Obstacle_Cache(Silkscreen, CmpRect.Left - RegionExpansion,
    CmpRect.Bottom - RegionExpansion, CmpRect.Right + RegionExpansion,
    CmpRect.Top + RegionExpansion);

  For AlteredRotation := RotFrom to RotTo do
  begin
    SizeC := Start_Size(Silkscreen);

    while True do
    begin
      Apply_Size(Silkscreen, SizeC);

      // Base rectangle/anchor once per enabled autoposition
      BaseL.Clear;
      BaseB.Clear;
      BaseR.Clear;
      BaseT.Clear;
      BaseX.Clear;
      BaseY.Clear;
      BaseIdx.Clear;
      For i := 0 to FormCheckListBox1.Items.Count - 1 do
      begin
        if not FormCheckListBox1.Checked[i] then
          Continue;

        NextAutoP := StrToAutoPos(FormCheckListBox1.Items[i]);

        Rotation_Silk(Silkscreen, SilkscreenHor, NextAutoP, AlteredRotation);
        Cmp.ChangeNameAutoposition := NextAutoP;
        // Again, in case the autoposition changed the rotation
        Rotation_Silk(Silkscreen, SilkscreenHor, NextAutoP, AlteredRotation);
        AutoPosDeltaAdjust(NextAutoP, 0, 0, Silkscreen, CompLayerName);

        Rect := Get_Obj_Rect(Silkscreen);
        BaseIdx.Add(IntToStr(i));
        BaseL.Add(IntToStr(Rect.Left));
        BaseB.Add(IntToStr(Rect.Bottom));
        BaseR.Add(IntToStr(Rect.Right));
        BaseT.Add(IntToStr(Rect.Top));
        BaseX.Add(IntToStr(Silkscreen.XLocation));
        BaseY.Add(IntToStr(Silkscreen.YLocation));
      end;

      // Scan rings outward. Every penalty is >= 0, so once the ring's
      // distance alone is worse than the best score, nothing further out
      // can win and the search stops.
      BestScore := -1;
      BestB := -1;
      BestXoff := 0;
      BestYoff := 0;
      For r := 0 to Radius do
      begin
        if (BestScore >= 0) and ((r * r * StepMils * StepMils) >= BestScore)
        then
          Break;

        For xoff := -r to r do
        begin
          For yoff := -r to r do
          begin
            // Only the perimeter of ring r; inner cells were already tested
            if (Abs(xoff) <> r) and (Abs(yoff) <> r) then
              Continue;

            Dist2 := ((xoff * xoff) + (yoff * yoff)) * StepMils * StepMils;
            if (BestScore >= 0) and (Dist2 >= BestScore) then
              Continue;

            dx := MilsToCoord(xoff * StepMils);
            dy := MilsToCoord(yoff * StepMils);

            For b := 0 to BaseIdx.Count - 1 do
            begin
              Score := Dist2 + (b * ORDER_WEIGHT);
              // Later positions only score worse at the same offset
              if (BestScore >= 0) and (Score >= BestScore) then
                Break;

              // StrToInt returns clean signed integers, safe to add +/- offsets
              CandL := StrToInt(BaseL.Get(b)) + dx;
              CandB := StrToInt(BaseB.Get(b)) + dy;
              CandR := StrToInt(BaseR.Get(b)) + dx;
              CandT := StrToInt(BaseT.Get(b)) + dy;

              if not Candidate_Is_Clear(CandL, CandB, CandR, CandT) then
                Continue;

              Penalty := Candidate_Penalty(CandL, CandB, CandR, CandT,
                AmbigMode);
              if Penalty < 0 then
                Continue;

              Score := Score + Penalty;
              if (BestScore < 0) or (Score < BestScore) then
              begin
                BestScore := Score;
                BestB := b;
                BestXoff := xoff;
                BestYoff := yoff;
              end;
            end;
          end;
        end;
      end;

      if BestB >= 0 then
      begin
        // PLACED: commit the best position, recorded for undo
        NextAutoP := StrToAutoPos(FormCheckListBox1.Items
          [StrToInt(BaseIdx.Get(BestB))]);
        dx := MilsToCoord(BestXoff * StepMils);
        dy := MilsToCoord(BestYoff * StepMils);

        Begin_Modify(Cmp);
        Begin_Modify(Silkscreen);

        Apply_Size(Silkscreen, SizeC);
        Rotation_Silk(Silkscreen, SilkscreenHor, NextAutoP, AlteredRotation);
        Cmp.ChangeNameAutoposition := NextAutoP;
        Rotation_Silk(Silkscreen, SilkscreenHor, NextAutoP, AlteredRotation);
        Silkscreen.MoveToXY(StrToInt(BaseX.Get(BestB)) + dx,
          StrToInt(BaseY.Get(BestB)) + dy);

        End_Modify(Silkscreen);
        End_Modify(Cmp);

        result := True;
        Exit;
      end;

      if SilkscreenIsFixedSize then
        Break;
      if (CoordToMils(SizeC) - SILK_SIZE_DELTA) < ABS_MIN_SILK_SIZE then
        Break;

      // No placement found, try a smaller text size
      SizeC := SizeC - MilsToCoord(SILK_SIZE_DELTA);
    end;
  end;

  // Not placed: reset size and park the designator off the board
  Park_Failed(Silkscreen);
end;

// Second chance for failed designators: on squarish components try the
// turned rotation (if the first pass did not already), then retry anything
// left with a wider offset grid. Designators placed here are NOT added to
// StillFailed, so later steps leave them alone.
function Retry_Failed(SlkList: TObjectList; StillFailed: TObjectList): Integer;
const
  MAX_RATIO = 1.2;
  // Component is almost square, so we are safe to try a different rotation
var
  Slk: IPCB_Text;
  Rect: TCoordRect;
  i, L, w: Integer;
  PlaceCnt: Integer;
  Placed: Boolean;
begin
  PlaceCnt := 0;
  For i := 0 to SlkList.Count - 1 do
  begin
    Slk := SlkList[i];
    Placed := False;

    // Squareness of the component (not the text) decides if rotating is safe
    Rect := Get_Obj_Rect(Slk.Component);
    L := Rect.Right - Rect.Left;
    w := Rect.Top - Rect.Bottom;
    if w < L then
    begin
      w := Rect.Right - Rect.Left;
      L := Rect.Top - Rect.Bottom;
    end;

    // Silk rotations that don't match component rotations don't look right, but
    // this is less of a concern with more square components
    if (TryAlteredRotation = 0) and (L > 0) and ((w / L) <= MAX_RATIO) then
      Placed := Place_Designator(Slk, 1, 1, PASS1_RADIUS, PASS1_STEP,
        AMBIG_REJECT);

    // Still not placed: widen the offset search grid
    if not Placed then
      Placed := Place_Designator(Slk, 0, TryAlteredRotation, RETRY_RADIUS,
        RETRY_STEP, AMBIG_REJECT);

    if Placed then
      Inc(PlaceCnt)
    else
      StillFailed.Add(Slk);
  end;
  result := PlaceCnt;
end;

procedure RunGUI;
begin
  MEM_AllowUnder.Text := TEXTBOXINIT;
  Form_PlaceSilk.ShowModal;
end;

// Writes to the status bar at the bottom of the Altium window
procedure SetStatusBar(StatusText: String);
begin
  Client.GUIManager.StatusBar_SetState(0, StatusText);
end;

procedure AddMessage(MessageClass, MessageText: String);
begin
  // https://www.altium.com/ru/documentation/altium-nexus/wsm-api-types-and-constants/#Image%20Index%20Table
  // [!!!] 66 index for debug info
  GetWorkspace.DM_MessagesManager.BeginUpdate();
  GetWorkspace.DM_MessagesManager.AddMessage(MessageClass, MessageText,
    'Auto Place Silkscreen', GetWorkspace.DM_FocusedDocument.DM_FileName, '',
    '', 75, MessageClass = 'APS Status');
  GetWorkspace.DM_MessagesManager.EndUpdate();
  GetWorkspace.DM_MessagesManager.UpdateWindow();
end;

{ .............................................................................. }
procedure Main(Place_Selected: Boolean; Place_OverComp: Boolean;
  Place_Hide: Boolean; Place_RestoreOriginal: Boolean;
  AllowUnderList: TStringList);
const
  STATUS_INTERVAL = 10; // Update messages panel/progress every N components
var
  Silkscreen: IPCB_Text;
  Slk: IPCB_Text;
  Cmp: IPCB_Component;
  Iterator: IPCB_BoardIterator;
  Count, PlaceCnt, Pass2Cnt, SkippedCnt, i: Integer;
  NotPlaced: TObjectList;
  StillFailed: TObjectList;
  Remaining: TObjectList;
  SortedComps: TStringList;
  CmpRect: TCoordRect;
  SizeKey: Integer;
  Outline: IPCB_BoardOutline;
  vx, vy: TCoord;
  PCBSystemOptions: IPCB_SystemOptions;
  DRCSetting: Boolean;
  StartTime: TDateTime;
begin
  StartTime := Now();

  GetWorkspace.DM_MessagesManager.ClearMessages();
  GetWorkspace.DM_ShowMessageView();

  AddMessage('APS Event', 'Placing Started');
  SetStatusBar('APS: Placing silkscreen designators...');

  // Set cursor to waiting.
  Screen.Cursor := crHourGlass;

  // Everything up to PostProcess is one undo step (Ctrl+Z)
  PCBServer.PreProcess;

  // Disables Online DRC during designator movement to improve speed
  PCBSystemOptions := PCBServer.SystemOptions;

  if PCBSystemOptions <> nil then
  begin
    DRCSetting := PCBSystemOptions.DoOnlineDRC;
    PCBSystemOptions.DoOnlineDRC := False;
  end;

  TextProperites := TStringList.Create;
  TextProperites.NameValueSeparator := '=';

  DictionaryCache := TStringList.Create;
  DictionaryCache.NameValueSeparator := '=';

  // Create the obstacle/candidate caches used by Place_Designator
  ObsAL := TList.Create;
  ObsAB := TList.Create;
  ObsAR := TList.Create;
  ObsAT := TList.Create;
  ObsBL := TList.Create;
  ObsBB := TList.Create;
  ObsBR := TList.Create;
  ObsBT := TList.Create;
  BaseL := TStringList.Create;
  BaseB := TStringList.Create;
  BaseR := TStringList.Create;
  BaseT := TStringList.Create;
  BaseX := TStringList.Create;
  BaseY := TStringList.Create;
  BaseIdx := TStringList.Create;
  NbrL := TStringList.Create;
  NbrB := TStringList.Create;
  NbrR := TStringList.Create;
  NbrT := TStringList.Create;

  // Board outline: candidates are polygon-tested only on non-rectangular boards
  BoardRect := Get_Obj_Rect(Board);
  BoardIsRectangular := True;
  try
    Outline := Board.BoardOutline;
    if Outline.PointCount <> 4 then
      BoardIsRectangular := False
    else
      For i := 0 to Outline.PointCount - 1 do
      begin
        if Outline.Segments[i].Kind <> ePolySegmentLine then
          BoardIsRectangular := False
        else
        begin
          vx := Outline.Segments[i].vx;
          vy := Outline.Segments[i].vy;
          if ((vx <> BoardRect.Left) and (vx <> BoardRect.Right)) or
            ((vy <> BoardRect.Bottom) and (vy <> BoardRect.Top)) then
            BoardIsRectangular := False;
        end;
      end;
  except
    BoardIsRectangular := False;
  end;

  AddMessage('APS Event', Read_Clearance_Rules(0));

  // Park point: 1 inch outside the lower left corner of the board, so parked
  // designators can never block a spot on the board
  ParkX := BoardRect.Left - MilsToCoord(1000);
  ParkY := BoardRect.Bottom - MilsToCoord(1000);

  // Unhide first so previously hidden designators get placed too. The Hide
  // Designator failure option still applies at the end of the run.
  if UnhideAllDesignators then
    Unhide_All_Designators(Place_Selected);

  // Collect components sorted smallest-first: parts in dense clusters have the
  // fewest viable spots, so they get first pick of the free space. Hidden
  // designators are left alone and not counted.
  Iterator := Board.BoardIterator_Create;
  Iterator.AddFilter_ObjectSet(MkSet(eComponentObject));
  Iterator.AddFilter_LayerSet(MkSet(eTopLayer, eBottomLayer));
  Iterator.AddFilter_Method(eProcessAll);

  SkippedCnt := 0;
  SortedComps := TStringList.Create;
  Cmp := Iterator.FirstPCBObject;
  while (Cmp <> nil) do
  begin
    if (Place_Selected and Cmp.Selected) or (not(Place_Selected)) then
    begin
      if (not Cmp.NameOn) or Cmp.Name.IsHidden then
        Inc(SkippedCnt)
      else
      begin
        CmpRect := Get_Obj_Rect(Cmp);
        SizeKey := Round(CoordToMils(CmpRect.Right - CmpRect.Left) +
          CoordToMils(CmpRect.Top - CmpRect.Bottom));
        // Fixed-width numeric key so the alphabetical sort is numeric
        SortedComps.AddObject(IntToStr(100000000 + SizeKey), Cmp);
      end;
    end;
    Cmp := Iterator.NextPCBObject;
  end;
  Board.BoardIterator_Destroy(Iterator);
  SortedComps.Sort;

  // Park every designator in scope outside the board (recorded for undo)
  For i := 0 to SortedComps.Count - 1 do
  begin
    Cmp := SortedComps.Objects[i];
    Park_Initial(Cmp.Name);
  end;

  NotPlaced := TObjectList.Create;
  StillFailed := TObjectList.Create;

  ProgressBar1.Position := 0;
  ProgressBar1.Max := SortedComps.Count;
  ProgressBar1.Update;

  Count := 0;
  PlaceCnt := 0;
  For i := 0 to SortedComps.Count - 1 do
  begin
    Cmp := SortedComps.Objects[i];
    Silkscreen := Cmp.Name;

    if Place_Designator(Silkscreen, 0, TryAlteredRotation, PASS1_RADIUS,
      PASS1_STEP, AMBIG_REJECT) then
      Inc(PlaceCnt)
    else
      NotPlaced.Add(Silkscreen);

    Inc(Count);

    ProgressBar1.Position := Count;
    if (Count mod STATUS_INTERVAL = 0) or (Count = SortedComps.Count) then
    begin
      ProgressBar1.Update;
      AddMessage('APS Status',
        Format('%d of %d silkscreens placed (%f%%) in %d Second(s)',
        [PlaceCnt, Count, PlaceCnt / Count * 100,
        Trunc((Now() - StartTime) * 86400)]));
      SetStatusBar(Format('APS 1st pass: %d of %d placed',
        [PlaceCnt, Count]));
    end;
  end;

  // Retry: rotation flip for squarish components + wider offset search
  if NotPlaced.Count > 0 then
  begin
    SetStatusBar(Format('APS retry: %d unplaced designator(s)...',
      [NotPlaced.Count]));
    PlaceCnt := PlaceCnt + Retry_Failed(NotPlaced, StillFailed);
  end;

  // 2nd pass: best-fit wiggle search around every allowed position, both
  // rotations. Spots closer to another part are allowed here as a last resort.
  if WiggleEnabled and (StillFailed.Count > 0) then
  begin
    AddMessage('APS Event', Format('Running 2nd pass on %d unplaced designator(s)',
      [StillFailed.Count]));
    SetStatusBar(Format('APS 2nd pass: searching wider for %d unplaced designator(s)...',
      [StillFailed.Count]));

    ProgressBar1.Position := 0;
    ProgressBar1.Max := StillFailed.Count;
    ProgressBar1.Update;

    Pass2Cnt := 0;
    Remaining := TObjectList.Create;
    For i := 0 to StillFailed.Count - 1 do
    begin
      Slk := StillFailed[i];

      if Place_Designator(Slk, 0, 1, WIGGLE_RADIUS, WIGGLE_STEP,
        AMBIG_PENALIZE) then
      begin
        Inc(PlaceCnt);
        Inc(Pass2Cnt);
      end
      else
        Remaining.Add(Slk);

      ProgressBar1.Position := i + 1;
      ProgressBar1.Update;
      AddMessage('APS Status',
        Format('2nd pass: %d of %d remaining designators placed in %d Second(s)',
        [Pass2Cnt, i + 1, Trunc((Now() - StartTime) * 86400)]));
      SetStatusBar(Format('APS 2nd pass: %d of %d remaining designators placed',
        [Pass2Cnt, i + 1]));
    end;
    StillFailed := Remaining;
  end;

  // Handle whatever is still unplaced per the selected failure option
  if Place_OverComp then
    Move_Silk_Over_Comp(StillFailed);
  if Place_Hide then
    Hide_Designators(StillFailed);
  if Place_RestoreOriginal then
    Restore_Comp(StillFailed);

  // List what is left so it can be fixed by hand
  For i := 0 to StillFailed.Count - 1 do
  begin
    Slk := StillFailed[i];
    AddMessage('APS Event', 'Not placed: ' + Slk.Text);
  end;

  DictionaryCache.Free;
  TextProperites.Free;
  SortedComps.Free;

  ObsAL.Free;
  ObsAB.Free;
  ObsAR.Free;
  ObsAT.Free;
  ObsBL.Free;
  ObsBB.Free;
  ObsBR.Free;
  ObsBT.Free;
  BaseL.Free;
  BaseB.Free;
  BaseR.Free;
  BaseT.Free;
  BaseX.Free;
  BaseY.Free;
  BaseIdx.Free;
  NbrL.Free;
  NbrB.Free;
  NbrR.Free;
  NbrT.Free;

  // Restore DRC setting
  if PCBSystemOptions <> nil then
  begin
    PCBSystemOptions.DoOnlineDRC := DRCSetting;
  end;

  PCBServer.PostProcess;

  Board.ViewManager_FullUpdate;

  // Restore cursor to normal
  Screen.Cursor := crArrow;

  AddMessage('APS Event',
    Format('Placing finished. Failed to place %d silkscreen(s), skipped %d hidden, in %d Second(s)',
    [Count - PlaceCnt, SkippedCnt, Trunc((Now() - StartTime) * 86400)]));
  SetStatusBar(Format('APS: Finished. %d of %d designators placed',
    [PlaceCnt, Count]));

  if Count > 0 then
    ShowMessage('Script execution complete. ' + IntToStr(PlaceCnt) + ' out of '
      + IntToStr(Count) + ' Placed. ' + FloatToStr(Round((PlaceCnt / Count) *
      100)) + '%' + NEWLINECODE + 'Ctrl+Z undoes the whole run.')
  else
    ShowMessage('Script execution complete. No components found to place.');
end;
{ .............................................................................. }

procedure Split(Delimiter: Char; Text: TPCBString; ListOfStrings: TStrings);
begin
  ListOfStrings.Clear;
  ListOfStrings.Delimiter := Delimiter;
  ListOfStrings.StrictDelimiter := True; // Requires D2006 or newer.
  ListOfStrings.DelimitedText := Text;
end;

// Unfortunately [rfReplaceAll] keeps throwing errors, so I had to write this function
function RemoveNewLines(Text: TPCBString): TPCBString;
var
  strlen: Integer;
  NewStr: TPCBString;
begin
  strlen := length(Text);
  NewStr := StringReplace(Text, NEWLINECODE, ',', rfReplaceAll);
  while length(NewStr) <> strlen do
  begin
    strlen := length(NewStr);
    NewStr := StringReplace(NewStr, NEWLINECODE, ',', rfReplaceAll);
    NewStr := StringReplace(NewStr, ' ', '', rfReplaceAll);
  end;
  result := NewStr;
end;

procedure WriteToIniFile(AFileName: String);
var
  IniFile: TIniFile;
begin
  IniFile := TIniFile.Create(AFileName);

  IniFile.WriteInteger('Window', 'Top', Form_PlaceSilk.Top);
  IniFile.WriteInteger('Window', 'Left', Form_PlaceSilk.Left);
  IniFile.WriteInteger('General', 'FilterOptions', RG_Filter.ItemIndex);
  IniFile.WriteInteger('General', 'FailedPlacementOptions',
    RG_Failures.ItemIndex);
  IniFile.WriteBool('General', 'AvoidVias', chkAvoidVias.Checked);
  IniFile.WriteInteger('General', 'RotationStrategy',
    RotationStrategyCb.ItemIndex);
  IniFile.WriteBool('General', 'TryAlteredRotation',
    TryAlteredRotationChk.Checked);
  IniFile.WriteBool('General', 'FixedSizeEnabled', FixedSizeChk.Checked);
  IniFile.WriteString('General', 'FixedSize', FixedSizeEdt.Text);
  IniFile.WriteBool('General', 'FixedWidthEnabled', FixedWidthChk.Checked);
  IniFile.WriteString('General', 'FixedWidth', FixedWidthEdt.Text);
  IniFile.WriteString('General', 'PositionDelta', PositionDeltaEdt.Text);
  IniFile.WriteBool('General', 'WiggleEnabled', WiggleChk.Checked);
  IniFile.WriteBool('General', 'UnhideAllDesignators', UnhideAllChk.Checked);
  IniFile.WriteBool('General', 'AvoidAmbiguous', AmbigChk.Checked);
  IniFile.WriteBool('General', 'UseClearanceRules', RulesChk.Checked);
  IniFile.WriteString('General', 'OutlineLayer', cbCmpOutlineLayer.Text);

  // I know about loops, but...
  IniFile.WriteBool('General', 'Position1', PositionsClb.Checked[0]);
  IniFile.WriteBool('General', 'Position2', PositionsClb.Checked[1]);
  IniFile.WriteBool('General', 'Position3', PositionsClb.Checked[2]);
  IniFile.WriteBool('General', 'Position4', PositionsClb.Checked[3]);
  IniFile.WriteBool('General', 'Position5', PositionsClb.Checked[4]);
  IniFile.WriteBool('General', 'Position6', PositionsClb.Checked[5]);
  IniFile.WriteBool('General', 'Position7', PositionsClb.Checked[6]);
  IniFile.WriteBool('General', 'Position8', PositionsClb.Checked[7]);

  // Donts have good idea about cbCmpOutlineLayer and MEM_AllowUnder

  IniFile.Free;
end;

procedure ReadFromIniFile(AFileName: String);
var
  IniFile: TIniFile;
  idx: Integer;
begin
  IniFile := TIniFile.Create(AFileName);

  Form_PlaceSilk.Top := IniFile.ReadInteger('Window', 'Top',
    Form_PlaceSilk.Top);
  Form_PlaceSilk.Left := IniFile.ReadInteger('Window', 'Left',
    Form_PlaceSilk.Left);

  RG_Filter.ItemIndex := IniFile.ReadInteger('General', 'FilterOptions',
    RG_Filter.ItemIndex);
  RG_Failures.ItemIndex := IniFile.ReadInteger('General',
    'FailedPlacementOptions', RG_Failures.ItemIndex);
  chkAvoidVias.Checked := IniFile.ReadBool('General', 'AvoidVias',
    chkAvoidVias.Checked);
  RotationStrategyCb.ItemIndex := IniFile.ReadInteger('General',
    'RotationStrategy', RotationStrategyCb.ItemIndex);
  TryAlteredRotationChk.Checked := IniFile.ReadBool('General',
    'TryAlteredRotation', TryAlteredRotationChk.Checked);
  FixedSizeChk.Checked := IniFile.ReadBool('General', 'FixedSizeEnabled',
    FixedSizeChk.Checked);
  FixedSizeEdt.Text := IniFile.ReadString('General', 'FixedSize',
    FixedSizeEdt.Text);
  FixedWidthChk.Checked := IniFile.ReadBool('General', 'FixedWidthEnabled',
    FixedWidthChk.Checked);
  FixedWidthEdt.Text := IniFile.ReadString('General', 'FixedWidth',
    FixedWidthEdt.Text);
  PositionDeltaEdt.Text := IniFile.ReadString('General', 'PositionDelta',
    PositionDeltaEdt.Text);
  WiggleChk.Checked := IniFile.ReadBool('General', 'WiggleEnabled',
    WiggleChk.Checked);
  UnhideAllChk.Checked := IniFile.ReadBool('General', 'UnhideAllDesignators',
    UnhideAllChk.Checked);
  AmbigChk.Checked := IniFile.ReadBool('General', 'AvoidAmbiguous',
    AmbigChk.Checked);
  RulesChk.Checked := IniFile.ReadBool('General', 'UseClearanceRules',
    RulesChk.Checked);
  idx := cbCmpOutlineLayer.Items.IndexOf(IniFile.ReadString('General',
    'OutlineLayer', ''));
  if idx >= 0 then
  begin
    cbCmpOutlineLayer.ItemIndex := idx;
    CmpOutlineLayerID := StrToInt(MechLayerIDList.Get(idx));
  end;

  // I know about loops, but...
  PositionsClb.Checked[0] := IniFile.ReadString('General', 'Position1',
    PositionsClb.Checked[0]);
  PositionsClb.Checked[1] := IniFile.ReadString('General', 'Position2',
    PositionsClb.Checked[1]);
  PositionsClb.Checked[2] := IniFile.ReadString('General', 'Position3',
    PositionsClb.Checked[2]);
  PositionsClb.Checked[3] := IniFile.ReadString('General', 'Position4',
    PositionsClb.Checked[3]);
  PositionsClb.Checked[4] := IniFile.ReadString('General', 'Position5',
    PositionsClb.Checked[4]);
  PositionsClb.Checked[5] := IniFile.ReadString('General', 'Position6',
    PositionsClb.Checked[5]);
  PositionsClb.Checked[6] := IniFile.ReadString('General', 'Position7',
    PositionsClb.Checked[6]);
  PositionsClb.Checked[7] := IniFile.ReadString('General', 'Position8',
    PositionsClb.Checked[7]);

  IniFile.Free;
end;

function ConfigFilename(Dummy: String = ''): String;
begin
  result := ClientAPI_SpecialFolder_AltiumApplicationData +
    '\AutoPlaceSilkscreen.ini'
end;

procedure TForm_PlaceSilk.BTN_RunClick(Sender: TObject);
var
  Place_Selected: Boolean;
  Place_OverComp: Boolean;
  Place_Hide: Boolean;
  Place_RestoreOriginal: Boolean;
  StrNoSpace: TPCBString;
  i: Integer;
begin
  HintLbl.Visible := True;
  HintLbl.Update;

  Place_Selected := RG_Filter.ItemIndex = 1;
  Place_OverComp := RG_Failures.ItemIndex = 0;
  Place_Hide := RG_Failures.ItemIndex = 1;
  Place_RestoreOriginal := RG_Failures.ItemIndex = 2;

  AvoidVias := chkAvoidVias.Checked;

  AllowUnderList := TStringList.Create;
  if MEM_AllowUnder.Text <> TEXTBOXINIT then
  begin
    StrNoSpace := RemoveNewLines(MEM_AllowUnder.Text);
    Split(',', StrNoSpace, AllowUnderList);
  end;

  // Lengths: a bare number means mm; anything unreadable stops the run
  SilkscreenPositionDelta := Parse_Length(PositionDeltaEdt.Text);
  SilkscreenFixedSize := Parse_Length(FixedSizeEdt.Text);
  SilkscreenFixedWidth := Parse_Length(FixedWidthEdt.Text);
  if (SilkscreenPositionDelta < 0) or (FixedSizeChk.Checked and
    (SilkscreenFixedSize <= 0)) or (FixedWidthChk.Checked and
    (SilkscreenFixedWidth <= 0)) then
  begin
    AllowUnderList.Free;
    HintLbl.Visible := False;
    ShowMessage('Could not read Position Delta, Fixed Size or Fixed Width.' +
      NEWLINECODE + 'Use a number in mm (e.g. 0.8) or add a unit (e.g. 30mil).');
    Exit;
  end;

  SilkscreenIsFixedSize := FixedSizeChk.Checked;
  SilkscreenIsFixedWidth := FixedWidthChk.Checked;

  if TryAlteredRotationChk.Checked then
    TryAlteredRotation := 1
  else
    TryAlteredRotation := 0;

  // Pick up strategy changes made in the GUI or loaded from the ini file
  RotationStrategy := RotationStrategyCb.GetItemIndex();

  WiggleEnabled := WiggleChk.Checked;
  UnhideAllDesignators := UnhideAllChk.Checked;
  AvoidAmbiguous := AmbigChk.Checked;
  UseClearanceRules := RulesChk.Checked;

  Main(Place_Selected, Place_OverComp, Place_Hide, Place_RestoreOriginal,
    AllowUnderList);

  AllowUnderList.Free;

  HintLbl.Visible := False;
  HintLbl.Update;

  Close;
end;

// When user first enters textbox, clear it
procedure TForm_PlaceSilk.MEM_AllowUnderEnter(Sender: TObject);
begin
  if MEM_AllowUnder.Text = TEXTBOXINIT then
    MEM_AllowUnder.Text := '';
end;

// New combobox item selected
procedure TForm_PlaceSilk.cbCmpOutlineLayerChange(Sender: TObject);
var
  idx: Integer;
begin
  idx := cbCmpOutlineLayer.GetItemIndex();
  if (idx >= 0) and (idx < MechLayerIDList.Count) then
    CmpOutlineLayerID := StrToInt(MechLayerIDList.Get(idx));
end;

procedure TForm_PlaceSilk.Form_PlaceSilkCreate(Sender: TObject);
var
  MechIterator: IPCB_LayerObjectIterator;
  LayerObj: IPCB_LayerObject;
begin
  // Retrieve the current board
  Board := PCBServer.GetCurrentPCBBoard;
  if Board = nil then
    Exit;

  MechLayerIDList := TStringList.Create;

  // Special choices first; "Any component" is the default because it also
  // covers parts without a 3D body and bodies on either side's layer
  cbCmpOutlineLayer.Items.Clear;
  cbCmpOutlineLayer.Items.Add('<Any component>');
  MechLayerIDList.Add('-2');
  cbCmpOutlineLayer.Items.Add('<3D bodies on any layer>');
  MechLayerIDList.Add('-1');

  MechIterator := Board.MechanicalLayerIterator;
  while MechIterator.Next do
  begin
    LayerObj := MechIterator.LayerObject;
    cbCmpOutlineLayer.Items.Add(LayerObj.Name);
    MechLayerIDList.Add(IntToStr(LayerObj.V6_LayerID));
  end;

  cbCmpOutlineLayer.ItemIndex := 0;
  CmpOutlineLayerID := -2;

  RotationStrategy := RotationStrategyCb.GetItemIndex();

  PositionsClb.Items.Clear;

  PositionsClb.Items.AddObject('TopCenter', eAutoPos_TopCenter);
  PositionsClb.Items.AddObject('CenterRight', eAutoPos_CenterRight);
  PositionsClb.Items.AddObject('BottomCenter', eAutoPos_BottomCenter);
  PositionsClb.Items.AddObject('CenterLeft', eAutoPos_CenterLeft);
  PositionsClb.Items.AddObject('TopLeft', eAutoPos_TopLeft);
  PositionsClb.Items.AddObject('TopRight', eAutoPos_TopRight);
  PositionsClb.Items.AddObject('BottomLeft', eAutoPos_BottomLeft);
  PositionsClb.Items.AddObject('BottomRight', eAutoPos_BottomRight);

  PositionsClb.Checked[0] := True;
  PositionsClb.Checked[1] := True;
  PositionsClb.Checked[2] := True;
  PositionsClb.Checked[3] := True;

  FormCheckListBox1 := PositionsClb;

  HintLbl.Left := (Form_PlaceSilk.ClientWidth - HintLbl.Width) div 2;

  ReadFromIniFile(ConfigFilename);
end;

procedure TForm_PlaceSilk.Form_PlaceSilkClose(Sender: TObject;
  var Action: TCloseAction);
begin
  WriteToIniFile(ConfigFilename);
  if Board <> nil then
    MechLayerIDList.Free;
end;
