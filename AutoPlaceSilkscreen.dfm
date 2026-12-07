object Form_PlaceSilk: TForm_PlaceSilk
  Left = 0
  Top = 0
  BorderIcons = [biSystemMenu]
  BorderStyle = bsSingle
  Caption = 'Silkscreen Auto Placer'
  ClientHeight = 494
  ClientWidth = 473
  Color = clBtnFace
  Font.Charset = DEFAULT_CHARSET
  Font.Color = clWindowText
  Font.Height = -11
  Font.Name = 'Tahoma'
  Font.Style = []
  OldCreateOrder = False
  OnClose = Form_PlaceSilkClose
  OnCreate = Form_PlaceSilkCreate
  PixelsPerInch = 96
  ShowHint = True
  TextHeight = 13
  object lblCmpOutLayer: TLabel
    Left = 16
    Top = 200
    Width = 126
    Height = 13
    Caption = 'Component Outline Layer:'
  end
  object RotationStrategyLbl: TLabel
    Left = 16
    Top = 268
    Width = 90
    Height = 13
    Caption = 'Rotation Strategy:'
  end
  object PositionDeltaLbl: TLabel
    Left = 226
    Top = 348
    Width = 65
    Height = 13
    Caption = 'Position Delta'
  end
  object Label2: TLabel
    Left = 226
    Top = 200
    Width = 41
    Height = 13
    Caption = 'Position:'
  end
  object HintLbl: TLabel
    Left = 136
    Top = 474
    Width = 183
    Height = 13
    Caption = 'HALT EXECUTION: Ctrl + Pause/Break'
    Visible = False
  end
  object RG_Filter: TRadioGroup
    Hint = 'Place Entire Board: place every visible designator. Place Selected: only the components selected before running the script.'
    Left = 16
    Top = 16
    Width = 149
    Height = 72
    Caption = 'Filter Options'
    ItemIndex = 0
    Items.Strings = (
      'Place Entire Board'
      'Place Selected')
    TabOrder = 0
  end
  object RG_Failures: TRadioGroup
    Hint = 'What to do with designators that still have no spot at the end: center them on their component, hide them, or put them back where they were before the run.'
    Left = 16
    Top = 95
    Width = 185
    Height = 93
    Caption = 'Failed Placement Options'
    ItemIndex = 0
    Items.Strings = (
      'Center Over Components'
      'Hide Designator'
      'Restore Original Position')
    TabOrder = 2
  end
  object GB_AllowUnder: TGroupBox
    Left = 224
    Top = 16
    Width = 216
    Height = 172
    Caption = 'Allow Silk Under Specified Components'
    TabOrder = 1
    object MEM_AllowUnder: TMemo
      Hint = 'Designators (one per line or comma separated) of components whose body the silkscreen may overlap, e.g. shields or large connectors.'
      Left = 11
      Top = 27
      Width = 185
      Height = 109
      Lines.Strings = (
        'MEM_AllowUnder')
      TabOrder = 0
      OnEnter = MEM_AllowUnderEnter
    end
  end
  object BTN_Run: TButton
    Left = 367
    Top = 445
    Width = 75
    Height = 25
    Caption = 'Run'
    TabOrder = 3
    OnClick = BTN_RunClick
  end
  object ProgressBar1: TProgressBar
    Left = 12
    Top = 447
    Width = 340
    Height = 22
    TabOrder = 4
  end
  object cbCmpOutlineLayer: TComboBox
    Hint = 'Which components the designators must stay off. Any component: every part on the same side. 3D bodies on any layer: parts with a body on any layer. Or one mechanical layer.'
    Left = 15
    Top = 218
    Width = 193
    Height = 21
    Style = csDropDownList
    TabOrder = 5
    OnChange = cbCmpOutlineLayerChange
  end
  object chkAvoidVias: TCheckBox
    Hint = 'Treat vias as obstacles. Turn off if your vias are tented and silkscreen over them is acceptable.'
    Left = 15
    Top = 246
    Width = 97
    Height = 17
    Caption = 'Avoid VIAs'
    Checked = True
    State = cbChecked
    TabOrder = 6
  end
  object RotationStrategyCb: TComboBox
    Hint = 'How each designator is turned. Component Rotation, Horizontal, Along Side (vertical left/right), Along Axel (long side), Along Pins (pin rows), KLC Style (pin 1 layout).'
    Left = 16
    Top = 286
    Width = 193
    Height = 21
    Style = csDropDownList
    ItemIndex = 5
    TabOrder = 7
    Text = 'KLC Style'
    Items.Strings = (
      'Component Rotation'
      'Horizontal Rotation'
      'Along Side'
      'Along Axel'
      'Along Pins'
      'KLC Style')
  end
  object FixedSizeChk: TCheckBox
    Hint = 'Use this text height for all designators. Off: height scales with component size (30 to 82 mil) and shrinks down to 25 mil when space is tight.'
    Left = 16
    Top = 340
    Width = 64
    Height = 17
    Caption = 'Fixed Size'
    Checked = True
    State = cbChecked
    TabOrder = 8
  end
  object FixedSizeEdt: TEdit
    Hint = 'Text height used when Fixed Size is on. A plain number is mm; add a unit for other units, e.g. 30mil.'
    Left = 96
    Top = 340
    Width = 113
    Height = 21
    TabOrder = 9
    Text = '0.8mm'
  end
  object FixedWidthChk: TCheckBox
    Hint = 'Use this stroke width for all designators. Off: the width is one fifth of the text height.'
    Left = 16
    Top = 364
    Width = 80
    Height = 17
    Caption = 'Fixed Width'
    Checked = True
    State = cbChecked
    TabOrder = 10
  end
  object FixedWidthEdt: TEdit
    Hint = 'Stroke width used when Fixed Width is on. A plain number is mm; add a unit for other units, e.g. 6mil.'
    Left = 96
    Top = 364
    Width = 113
    Height = 21
    TabOrder = 11
    Text = '0.15mm'
  end
  object PositionDeltaEdt: TEdit
    Hint = 'Gap between the component edge and the designator. A plain number is mm.'
    Left = 226
    Top = 364
    Width = 214
    Height = 21
    TabOrder = 12
    Text = '0.42mm'
  end
  object PositionsClb: TCheckListBox
    Hint = 'Positions around the component to try. When several are free, positions higher in the list are preferred.'
    Left = 226
    Top = 216
    Width = 214
    Height = 120
    ItemHeight = 13
    Items.Strings = (
      'TopCenter'
      'CenterRight'
      'BottomCenter'
      'CenterLeft'
      'TopLeft'
      'TopRight'
      'BottomLeft'
      'BottomRight')
    TabOrder = 13
  end
  object TryAlteredRotationChk: TCheckBox
    Hint = 'If a designator does not fit, also try it turned 90 degrees from what the rotation strategy picked.'
    Left = 16
    Top = 316
    Width = 120
    Height = 17
    Caption = 'Try Altered Rotation'
    Checked = True
    State = cbChecked
    TabOrder = 14
  end
  object WiggleChk: TCheckBox
    Hint = 'After the normal search, search up to 100 mil around every position (both rotations) for designators still unplaced, and take the closest free spot.'
    Left = 16
    Top = 394
    Width = 200
    Height = 17
    Caption = 'Run 2nd Pass'
    Checked = True
    State = cbChecked
    TabOrder = 15
  end
  object UnhideAllChk: TCheckBox
    Hint = 'Turn hidden designators back on (within the filter) before placing, so ones hidden by an earlier run are placed too.'
    Left = 226
    Top = 394
    Width = 214
    Height = 17
    Caption = 'Unhide All Designators'
    TabOrder = 16
  end
  object AmbigChk: TCheckBox
    Left = 16
    Top = 418
    Width = 200
    Height = 17
    Hint = 'Reject spots that are closer to another component than to the designator''s own one. The 2nd pass still uses them as a last resort.'
    Caption = 'Avoid Ambiguous Spots'
    Checked = True
    State = cbChecked
    TabOrder = 17
  end
  object RulesChk: TCheckBox
    Left = 226
    Top = 418
    Width = 214
    Height = 17
    Hint = 'Keep the clearances from the Silk To Solder Mask (plus solder mask expansion) and Silk To Silk design rules. Off: 1 mil around pads, designators may overlap 4 mil.'
    Caption = 'Use Clearance Rules'
    Checked = True
    State = cbChecked
    TabOrder = 18
  end
end
