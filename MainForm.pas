unit MainForm;

// CMDPlus - native multi-tab terminal (Windows XP compatible, no ConPTY).
//
// Each tab is a separate console-host helper process (see ConHost.pas) launched
// as `CMDPlus.exe --conhost <shm> <guiPid>`. The helper owns its OWN console
// (AllocConsole) and runs cmd.exe in it, mirroring the screen buffer into a
// shared-memory block. This GUI just renders the active tab's shared buffer and
// writes keystrokes into it - it never touches a console, so it avoids the
// cross-process AttachConsole that fails on Windows XP.

interface

uses
  Winapi.Windows, Winapi.Messages, System.SysUtils, System.Classes, System.Math,
  System.Types, System.IniFiles, System.UITypes, System.Win.Registry,
  System.Generics.Collections, System.JSON, System.StrUtils,
  Vcl.Controls, Vcl.Forms, Vcl.Graphics, Vcl.ExtCtrls, Vcl.StdCtrls, Vcl.Clipbrd,
  ConHost;

type
  TCmdTab = class
  public
    HelperPI: TProcessInformation;
    MapH: THandle;
    Shm: PShm;
    Title: string;
    CurLine: string; // command being typed in this tab (for history capture)
    HistPos: Integer; // index into shared history during Up/Down recall (-1 = idle)
    Dirty: Boolean;  // line edited with cmd-side keys -> CurLine no longer reliable
  end;

  TMainFormInstance = class(TForm)
    procedure FormCreate(Sender: TObject);
    procedure FormDestroy(Sender: TObject);
  private
    FTabs: array of TCmdTab;
    FActive: Integer;
    FNextTab: Integer;
    FTimer: TTimer;
    FCols, FRows: Integer;            // render grid (what the helper reports)
    FWantCols, FWantRows: Integer;    // desired grid (from the window size)
    FCellW, FCellH: Integer;
    FCells: array of TCharInfo;
    FPrev: array of TCharInfo;
    FCurX, FCurY: Integer;
    FPrevCurX, FPrevCurY: Integer;
    FCurVisible: Boolean;
    FPad: Integer;
    FBlinkCount: Integer;
    FBlinkOn: Boolean;
    FViewTop: Integer;
    FLiveTop: Integer;
    FFollow: Boolean;
    FForce: Boolean;
    FInPoll: Boolean;
    FSelecting: Boolean;
    FHasSel: Boolean;
    FSelStartRow, FSelStartCol: Integer;
    FSelCurRow, FSelCurCol: Integer;
    FScrollDrag: Boolean;
    FSizing: Boolean;       // a live border-drag resize is in progress
    FPalette: array[0..15] of TColor;
    FFontName: string;
    FFontSize: Integer;
    FSchemeIdx: Integer;
    FHighlightCmd: Boolean;
    FRecallHist: Boolean;
    FCompActive: Boolean;   // a Tab-completion cycle is in progress
    FCompList: TStringList; // current cycle's candidates
    FCompIdx: Integer;      // current candidate
    FCompInsLen: Integer;   // length of the text currently inserted by completion
    FRawInput: Boolean;     // running app reads raw input -> forward keys as-is
    FRawDown: array[0..255] of Boolean; // VKs forwarded down to a raw app, not yet released
    procedure BuildPalette(Idx: Integer);
    procedure ApplyFontMetrics;
    procedure ApplySettings;
    procedure OpenSettings;
    procedure NewTab;
    procedure ActivateTab(Index: Integer);
    procedure CloseTab(Index: Integer);
    procedure FreeTab(tab: TCmdTab);
    procedure CheckExitedTabs;
    procedure PushSize;
    function PushKey(vk, scan, ch, ctrl: Word; down: Boolean): Boolean;
    function TabsRight: Integer;
    function PlusRight: Integer;
    procedure ComputeWantSize;
    procedure RestoreWindowState;
    procedure FormCloseH(Sender: TObject; var Action: TCloseAction);
    procedure Poll(Sender: TObject);
    function SendChar(C: Char): Boolean;
    procedure SendCharPaced(C: Char);
    procedure SendVK(VK: Word);
    procedure ForwardRawKey(VK: Word; Down: Boolean);
    procedure FlushRawHeld;
    function RowContentLen(Row: Integer): Integer;
    function CaptureCmdLine: string;
    procedure RecallReplace(const NewLine: string);
    procedure RecallPrev;
    procedure RecallNext;
    function TryComplete(Backward: Boolean): Boolean;
    procedure PaintGrid(Sender: TObject);
    procedure HighlightCommand;
    procedure DrawChrome;
    procedure KeyPressed(Sender: TObject; var Key: Char);
    procedure KeyDowned(Sender: TObject; var Key: Word; Shift: TShiftState);
    procedure KeyUpped(Sender: TObject; var Key: Word; Shift: TShiftState);
    procedure FormResized(Sender: TObject);
    procedure WheelScrolled(Sender: TObject; Shift: TShiftState;
      WheelDelta: Integer; MousePos: TPoint; var Handled: Boolean);
    procedure ScrollToY(Y: Integer);
    procedure CellAt(X, Y: Integer; out ACol, AAbsRow: Integer);
    procedure GetSelRange(out R0, C0, R1, C1: Integer);
    procedure RowSpan(AAbsRow, R0, C0, R1, C1: Integer; out A, B: Integer);
    procedure ClearSelection;
    procedure CopySelection;
    procedure PasteText;
    procedure MouseDownH(Sender: TObject; Button: TMouseButton;
      Shift: TShiftState; X, Y: Integer);
    procedure MouseMoveH(Sender: TObject; Shift: TShiftState; X, Y: Integer);
    procedure MouseUpH(Sender: TObject; Button: TMouseButton;
      Shift: TShiftState; X, Y: Integer);
  protected
    procedure CreateParams(var Params: TCreateParams); override;
    procedure WMNCCalcSize(var Message: TWMNCCalcSize); message WM_NCCALCSIZE;
    procedure WMNCHitTest(var Message: TWMNCHitTest); message WM_NCHITTEST;
    procedure WMGetMinMaxInfo(var Message: TWMGetMinMaxInfo); message WM_GETMINMAXINFO;
    procedure CMDialogKey(var Msg: TCMDialogKey); message CM_DIALOGKEY;
    procedure WMEnterSizeMove(var Msg: TMessage); message WM_ENTERSIZEMOVE;
    procedure WMExitSizeMove(var Msg: TMessage); message WM_EXITSIZEMOVE;
  public
  end;

var
  MainFormInstance: TMainFormInstance;

implementation

{$R *.dfm}

const
  MIN_COLS = 20;
  MIN_ROWS = 5;
  BAR_H = 34;
  BTN_W = 34;
  SCRW = 12;
  BORDER = 5;
  TAB_W = 124;
  SEL_BG = TColor($A04F26);


function PickFont: string;
const
  Pref: array[0..4] of string = (
    'Cascadia Mono', 'Cascadia Code', 'Consolas', 'Lucida Console', 'Courier New');
var
  I: Integer;
begin
  for I := 0 to High(Pref) do
    if Screen.Fonts.IndexOf(Pref[I]) >= 0 then
      Exit(Pref[I]);
  Result := 'Courier New';
end;

// Per-user data dir for history + settings: %APPDATA%\CMDPlus\ (on XP that is
// C:\Documents and Settings\<user>\Application Data\CMDPlus\). Created if absent.
function AppDataDir: string;
var
  appData: string;
begin
  appData := GetEnvironmentVariable('APPDATA');
  if appData = '' then
    Result := ExtractFilePath(ParamStr(0))
  else
    Result := IncludeTrailingPathDelimiter(appData) + 'CMDPlus\';
  ForceDirectories(Result);
end;

// Ensure cmd's Tab completion is enabled for this user (Windows XP ships it off
// by default). Only written when absent, so an existing preference is kept.
procedure EnsureTabCompletion;
var
  reg: TRegistry;
begin
  reg := TRegistry.Create(KEY_READ or KEY_WRITE);
  try
    reg.RootKey := HKEY_CURRENT_USER;
    try
      if reg.OpenKey('Software\Microsoft\Command Processor', True) then
      begin
        if not reg.ValueExists('CompletionChar') then
          reg.WriteInteger('CompletionChar', 9);      // Tab
        if not reg.ValueExists('PathCompletionChar') then
          reg.WriteInteger('PathCompletionChar', 9);  // Tab
        reg.CloseKey;
      end;
    except
    end;
  finally
    reg.Free;
  end;
end;

// --- Command-aware Tab completion -------------------------------------------
// Per-command specs (subcommands / flags) loaded from %APPDATA%\CMDPlus\
// completions\*.json. A few are shipped on first run; the user can edit them or
// drop in new ones. Completion cycles candidates on Tab; if a command has no
// spec (or no match) we fall back to cmd's own filename completion.
type
  TCompSpec = class
    Options: TStringList;                          // first-arg candidates
    Subs: TObjectDictionary<string, TStringList>;  // per-subcommand candidates
    constructor Create;
    destructor Destroy; override;
  end;

constructor TCompSpec.Create;
begin
  Options := TStringList.Create;
  Subs := TObjectDictionary<string, TStringList>.Create([doOwnsValues]);
end;

destructor TCompSpec.Destroy;
begin
  Options.Free;
  Subs.Free;
  inherited;
end;

var
  GComp: TObjectDictionary<string, TCompSpec> = nil;

const
  DEF_GIT = '{"command":"git","options":["add","branch","checkout","clone",' +
    '"commit","config","diff","fetch","init","log","merge","pull","push",' +
    '"rebase","remote","reset","restore","status","stash","switch","tag"],' +
    '"sub":{"commit":["-m","-a","--amend","--no-edit"],"branch":["-a","-d",' +
    '"-D","-r","--list"],"checkout":["-b","-B","-f"],"remote":["add","remove",' +
    '"rename","set-url","-v","show"],"push":["--force","--tags","-u","origin"],' +
    '"pull":["--rebase","--ff-only","origin"],"reset":["--hard","--soft",' +
    '"--mixed","HEAD"],"stash":["push","pop","list","show","drop","apply",' +
    '"clear"],"log":["--oneline","--graph","--all","--stat"]}}';
  DEF_DOCKER = '{"command":"docker","options":["build","run","ps","images",' +
    '"pull","push","exec","logs","stop","start","restart","rm","rmi",' +
    '"compose","network","volume","inspect","tag","login","system",' +
    '"container","image"],"sub":{"run":["-d","-it","--rm","-p","-v","-e",' +
    '"--name","--network"],"ps":["-a","-q","--all","--filter","--format"],' +
    '"build":["-t","-f","--no-cache","--pull"],"exec":["-it","-i","-t","-u",' +
    '"-w"],"logs":["-f","--tail","--since","-t"],"compose":["up","down",' +
    '"build","logs","ps","restart","-f","-d"],"image":["ls","rm","prune",' +
    '"pull","push","inspect"],"container":["ls","rm","prune","stop","start",' +
    '"inspect"],"system":["prune","df","info"]}}';
  DEF_IPCONFIG = '{"command":"ipconfig","options":["/all","/release","/renew",' +
    '"/flushdns","/displaydns","/registerdns","/release6","/renew6",' +
    '"/showclassid","/setclassid","/?"]}';
  DEF_CURL = '{"command":"curl","options":["-X","-H","-d","--data","--header",' +
    '"-o","-O","-L","-I","-s","-S","-v","-k","-u","-A","-b","-c","-F","--url",' +
    '"--compressed","-G","-T","--retry","--connect-timeout","-x","-e","-w"]}';
  DEF_SSH = '{"command":"ssh","options":["-p","-i","-L","-R","-D","-X","-Y",' +
    '"-A","-C","-v","-N","-f","-T","-o","-J","-l","-q","-4","-6"]}';

procedure WriteCompFile(const path, text: string);
var
  sl: TStringList;
begin
  sl := TStringList.Create;
  try
    sl.Text := text;
    try
      sl.SaveToFile(path);
    except
    end;
  finally
    sl.Free;
  end;
end;

procedure LoadCompletionFile(const path: string);
var
  sl: TStringList;
  jv, cv, sv: TJSONValue;
  jo, jsub: TJSONObject;
  ja: TJSONArray;
  cmd, subname: string;
  spec: TCompSpec;
  sublist: TStringList;
  i, p: Integer;
begin
  sl := TStringList.Create;
  jv := nil;
  try
    try
      sl.LoadFromFile(path);
      jv := TJSONObject.ParseJSONValue(sl.Text);
    except
      jv := nil;
    end;
    if not (jv is TJSONObject) then
      Exit;
    jo := TJSONObject(jv);
    cv := jo.GetValue('command');
    if not (cv is TJSONString) then
      Exit;
    cmd := LowerCase(TJSONString(cv).Value);
    if cmd = '' then
      Exit;
    spec := TCompSpec.Create;
    cv := jo.GetValue('options');
    if cv is TJSONArray then
    begin
      ja := TJSONArray(cv);
      for i := 0 to ja.Count - 1 do
        if ja.Items[i] is TJSONString then
          spec.Options.Add(TJSONString(ja.Items[i]).Value);
    end;
    cv := jo.GetValue('sub');
    if cv is TJSONObject then
    begin
      jsub := TJSONObject(cv);
      for p := 0 to jsub.Count - 1 do
      begin
        subname := LowerCase(jsub.Pairs[p].JsonString.Value);
        sv := jsub.Pairs[p].JsonValue;
        if sv is TJSONArray then
        begin
          sublist := TStringList.Create;
          ja := TJSONArray(sv);
          for i := 0 to ja.Count - 1 do
            if ja.Items[i] is TJSONString then
              sublist.Add(TJSONString(ja.Items[i]).Value);
          spec.Subs.AddOrSetValue(subname, sublist);
        end;
      end;
    end;
    GComp.AddOrSetValue(cmd, spec); // GComp owns the spec
  finally
    jv.Free;
    sl.Free;
  end;
end;

procedure LoadCompletions;
var
  dir: string;
  sr: TSearchRec;
begin
  if GComp = nil then
    GComp := TObjectDictionary<string, TCompSpec>.Create([doOwnsValues]);
  dir := AppDataDir + 'completions\';
  if not DirectoryExists(dir) then
  begin
    ForceDirectories(dir);
    WriteCompFile(dir + 'git.json', DEF_GIT);
    WriteCompFile(dir + 'docker.json', DEF_DOCKER);
    WriteCompFile(dir + 'ipconfig.json', DEF_IPCONFIG);
    WriteCompFile(dir + 'curl.json', DEF_CURL);
    WriteCompFile(dir + 'ssh.json', DEF_SSH);
  end;
  if FindFirst(dir + '*.json', faAnyFile, sr) = 0 then
  try
    repeat
      if (sr.Attr and faDirectory) = 0 then
        LoadCompletionFile(dir + sr.Name);
    until FindNext(sr) <> 0;
  finally
    FindClose(sr);
  end;
end;

type
  TSchemeRGB = array[0..15] of array[0..2] of Byte;

const
  // 16 console colors in attribute-index order (0=black/bg .. 7=white/fg,
  // 8..15 = bright variants). Matches the bit layout cmd writes to CHAR_INFO.
  SchemeNames: array[0..3] of string =
    ('Campbell', 'One Half Dark', 'Solarized Dark', 'Vintage');
  SchemeData: array[0..3] of TSchemeRGB = (
    // Campbell (Windows Terminal default)
    ((12, 12, 12), (0, 55, 218), (19, 161, 14), (58, 150, 221), (197, 15, 31),
     (136, 23, 152), (193, 156, 0), (204, 204, 204), (118, 118, 118),
     (59, 120, 255), (22, 198, 12), (97, 214, 214), (231, 72, 86),
     (180, 0, 158), (249, 241, 165), (242, 242, 242)),
    // One Half Dark
    ((40, 44, 52), (97, 175, 239), (152, 195, 121), (86, 182, 194),
     (224, 108, 117), (198, 120, 221), (229, 192, 123), (220, 223, 228),
     (90, 99, 116), (97, 175, 239), (152, 195, 121), (86, 182, 194),
     (224, 108, 117), (198, 120, 221), (229, 192, 123), (220, 223, 228)),
    // Solarized Dark
    ((0, 43, 54), (38, 139, 210), (133, 153, 0), (42, 161, 152), (220, 50, 47),
     (211, 54, 130), (181, 137, 0), (238, 232, 213), (101, 123, 131),
     (131, 148, 150), (88, 110, 117), (147, 161, 161), (203, 75, 22),
     (108, 113, 196), (253, 246, 227), (253, 246, 227)),
    // Vintage (legacy Windows console)
    ((0, 0, 0), (0, 0, 128), (0, 128, 0), (0, 128, 128), (128, 0, 0),
     (128, 0, 128), (128, 128, 0), (192, 192, 192), (128, 128, 128),
     (0, 0, 255), (0, 255, 0), (0, 255, 255), (255, 0, 0), (255, 0, 255),
     (255, 255, 0), (255, 255, 255)));

function SchemeIndexByName(const AName: string): Integer;
var
  I: Integer;
begin
  Result := 0;
  for I := 0 to High(SchemeNames) do
    if SameText(SchemeNames[I], AName) then
      Exit(I);
end;

procedure SettingsLoad(out AFont: string; out ASize, AScheme: Integer;
  out AHighlight, ARecall: Boolean);
var
  ini: TIniFile;
begin
  ini := TIniFile.Create(AppDataDir + 'settings.ini');
  try
    AFont := ini.ReadString('Appearance', 'Font', '');
    ASize := ini.ReadInteger('Appearance', 'FontSize', 0);
    AScheme := SchemeIndexByName(ini.ReadString('Appearance', 'Scheme', 'Campbell'));
    AHighlight := ini.ReadBool('Appearance', 'HighlightCmd', True);
    ARecall := ini.ReadBool('Appearance', 'RecallHistory', True);
  finally
    ini.Free;
  end;
end;

procedure SettingsSave(const AFont: string; ASize, AScheme: Integer;
  AHighlight, ARecall: Boolean);
var
  ini: TIniFile;
  sName: string;
begin
  if (AScheme >= 0) and (AScheme <= High(SchemeNames)) then
    sName := SchemeNames[AScheme]
  else
    sName := SchemeNames[0];
  ini := TIniFile.Create(AppDataDir + 'settings.ini');
  try
    ini.WriteString('Appearance', 'Font', AFont);
    ini.WriteInteger('Appearance', 'FontSize', ASize);
    ini.WriteString('Appearance', 'Scheme', sName);
    ini.WriteBool('Appearance', 'HighlightCmd', AHighlight);
    ini.WriteBool('Appearance', 'RecallHistory', ARecall);
    ini.UpdateFile;
  finally
    ini.Free;
  end;
end;

// Window geometry persistence ([Window] section of the same settings.ini).
// Kept separate from SettingsLoad/SettingsSave so the appearance call sites are
// untouched. We always store the RESTORED (normal) bounds plus a Maximized
// flag, so a window saved while maximized un-maximizes to a sane size.
procedure WindowStateSave(ALeft, ATop, AWidth, AHeight: Integer; AMaximized: Boolean);
var
  ini: TIniFile;
begin
  ini := TIniFile.Create(AppDataDir + 'settings.ini');
  try
    ini.WriteInteger('Window', 'Left', ALeft);
    ini.WriteInteger('Window', 'Top', ATop);
    ini.WriteInteger('Window', 'Width', AWidth);
    ini.WriteInteger('Window', 'Height', AHeight);
    ini.WriteBool('Window', 'Maximized', AMaximized);
    ini.UpdateFile;
  finally
    ini.Free;
  end;
end;

// Returns False when no [Window] section exists yet (first run) so the caller
// can fall back to the default size.
function WindowStateLoad(out ALeft, ATop, AWidth, AHeight: Integer;
  out AMaximized: Boolean): Boolean;
var
  ini: TIniFile;
begin
  ini := TIniFile.Create(AppDataDir + 'settings.ini');
  try
    Result := ini.SectionExists('Window');
    ALeft := ini.ReadInteger('Window', 'Left', 0);
    ATop := ini.ReadInteger('Window', 'Top', 0);
    AWidth := ini.ReadInteger('Window', 'Width', 0);
    AHeight := ini.ReadInteger('Window', 'Height', 0);
    AMaximized := ini.ReadBool('Window', 'Maximized', False);
  finally
    ini.Free;
  end;
end;

procedure PopulateFontCombo(cb: TComboBox; const Current: string);
const
  Cand: array[0..8] of string = ('Cascadia Mono', 'Cascadia Code', 'Consolas',
    'Lucida Console', 'Courier New', 'Fira Code', 'JetBrains Mono',
    'DejaVu Sans Mono', 'Terminal');
var
  I: Integer;
begin
  for I := 0 to High(Cand) do
    if (Screen.Fonts.IndexOf(Cand[I]) >= 0) and (cb.Items.IndexOf(Cand[I]) < 0) then
      cb.Items.Add(Cand[I]);
  if (Current <> '') and (cb.Items.IndexOf(Current) < 0) then
    cb.Items.Insert(0, Current);
end;

// Modal appearance editor built in code (no .dfm). Returns True if the user
// pressed OK, with the var params updated.
function EditSettings(var AFont: string; var ASize, AScheme: Integer;
  var AHighlight, ARecall: Boolean): Boolean;
var
  dlg: TForm;
  cbFont, cbSize, cbScheme: TComboBox;
  lbl: TLabel;
  chk, chkR: TCheckBox;
  btnOK, btnCancel: TButton;
  I: Integer;
begin
  Result := False;
  dlg := TForm.Create(nil);
  try
    dlg.Caption := 'CMDPlus Settings';
    dlg.BorderStyle := bsDialog;
    dlg.Position := poScreenCenter;
    dlg.ClientWidth := 330;
    dlg.ClientHeight := 218;

    lbl := TLabel.Create(dlg);
    lbl.Parent := dlg; lbl.SetBounds(20, 22, 90, 16); lbl.Caption := 'Font';
    cbFont := TComboBox.Create(dlg);
    cbFont.Parent := dlg; cbFont.SetBounds(120, 18, 190, 24);
    cbFont.Style := csDropDown;
    PopulateFontCombo(cbFont, AFont);
    cbFont.Text := AFont;

    lbl := TLabel.Create(dlg);
    lbl.Parent := dlg; lbl.SetBounds(20, 58, 90, 16); lbl.Caption := 'Size';
    cbSize := TComboBox.Create(dlg);
    cbSize.Parent := dlg; cbSize.SetBounds(120, 54, 70, 24);
    cbSize.Style := csDropDown;
    for I := 8 to 24 do
      cbSize.Items.Add(IntToStr(I));
    cbSize.Text := IntToStr(ASize);

    lbl := TLabel.Create(dlg);
    lbl.Parent := dlg; lbl.SetBounds(20, 94, 90, 16); lbl.Caption := 'Color scheme';
    cbScheme := TComboBox.Create(dlg);
    cbScheme.Parent := dlg; cbScheme.SetBounds(120, 90, 190, 24);
    cbScheme.Style := csDropDownList;
    for I := 0 to High(SchemeNames) do
      cbScheme.Items.Add(SchemeNames[I]);
    if (AScheme >= 0) and (AScheme <= High(SchemeNames)) then
      cbScheme.ItemIndex := AScheme
    else
      cbScheme.ItemIndex := 0;

    chk := TCheckBox.Create(dlg);
    chk.Parent := dlg; chk.SetBounds(120, 122, 200, 18);
    chk.Caption := 'Highlight commands (red / blue)';
    chk.Checked := AHighlight;

    chkR := TCheckBox.Create(dlg);
    chkR.Parent := dlg; chkR.SetBounds(120, 144, 200, 18);
    chkR.Caption := 'Recall history with Up / Down';
    chkR.Checked := ARecall;

    btnOK := TButton.Create(dlg);
    btnOK.Parent := dlg; btnOK.SetBounds(150, 180, 75, 26);
    btnOK.Caption := 'OK'; btnOK.ModalResult := mrOk; btnOK.Default := True;
    btnCancel := TButton.Create(dlg);
    btnCancel.Parent := dlg; btnCancel.SetBounds(235, 180, 75, 26);
    btnCancel.Caption := 'Cancel'; btnCancel.ModalResult := mrCancel;
    btnCancel.Cancel := True;

    if dlg.ShowModal = mrOk then
    begin
      if Trim(cbFont.Text) <> '' then
        AFont := Trim(cbFont.Text);
      ASize := StrToIntDef(Trim(cbSize.Text), ASize);
      if ASize < 6 then ASize := 6;
      if ASize > 72 then ASize := 72;
      AScheme := cbScheme.ItemIndex;
      if AScheme < 0 then AScheme := 0;
      AHighlight := chk.Checked;
      ARecall := chkR.Checked;
      Result := True;
    end;
  finally
    dlg.Free;
  end;
end;

// Command-validity check for the "highlight valid commands" feature: a token is
// "valid" if it's a cmd built-in or resolves to an executable on PATH (using
// PATHEXT). Results are cached. NOTE: lookups use the GUI's working directory,
// not cmd's live cwd, so an exe only in cmd's current directory isn't seen.
const
  CmdBuiltins =
    ' assoc attrib break call cd chdir cls color copy date del dir echo ' +
    'endlocal erase exit for ftype goto if md mkdir mklink more move path ' +
    'pause popd prompt pushd rd rem ren rename rmdir set setlocal shift ' +
    'start time title type ver verify vol where ';

var
  GCmdCache: TStringList = nil;

function ExeOnPath(const Name: string): Boolean;
var
  buf: array[0..MAX_PATH] of Char;
  part: PChar;
  exts, ext, ext0: string;
  p: Integer;
begin
  Result := False;
  if Name = '' then
    Exit;
  exts := GetEnvironmentVariable('PATHEXT');
  if exts = '' then
    exts := '.COM;.EXE;.BAT;.CMD';
  ext0 := UpperCase(ExtractFileExt(Name));
  if ext0 <> '' then
  begin
    // token already carries an extension: it's a command only if that extension
    // is an executable one (in PATHEXT) and resolves to a real file (not a dir).
    if Pos(';' + ext0 + ';', ';' + UpperCase(exts) + ';') = 0 then
      Exit(False);
    if SearchPath(nil, PChar(Name), nil, MAX_PATH, buf, part) > 0 then
      Result := not DirectoryExists(buf);
    Exit;
  end;
  // extensionless: try each PATHEXT in turn
  exts := exts + ';';
  while exts <> '' do
  begin
    p := Pos(';', exts);
    ext := Trim(Copy(exts, 1, p - 1));
    Delete(exts, 1, p);
    if (ext <> '')
      and (SearchPath(nil, PChar(Name), PChar(ext), MAX_PATH, buf, part) > 0) then
      Exit(True);
  end;
end;

function IsValidCommand(const Name: string): Boolean;
var
  key: string;
  idx: Integer;
begin
  key := LowerCase(Trim(Name));
  if key = '' then
    Exit(False);
  if Pos(' ' + key + ' ', CmdBuiltins) > 0 then
    Exit(True);
  if GCmdCache = nil then
  begin
    GCmdCache := TStringList.Create;
    GCmdCache.CaseSensitive := False;
  end;
  idx := GCmdCache.IndexOfName(key);
  if idx >= 0 then
    Exit(GCmdCache.ValueFromIndex[idx] = '1');
  Result := ExeOnPath(key);
  if GCmdCache.Count > 256 then
    GCmdCache.Clear; // keep the cache bounded
  if Result then
    GCmdCache.Add(key + '=1')
  else
    GCmdCache.Add(key + '=0');
end;

procedure TMainFormInstance.CreateParams(var Params: TCreateParams);
begin
  inherited CreateParams(Params);
  Params.Style := Params.Style or WS_THICKFRAME or WS_MINIMIZEBOX or WS_MAXIMIZEBOX;
  Params.ExStyle := Params.ExStyle or WS_EX_APPWINDOW;
end;

procedure TMainFormInstance.WMNCCalcSize(var Message: TWMNCCalcSize);
begin
  Message.Result := 0;
end;

procedure TMainFormInstance.WMNCHitTest(var Message: TWMNCHitTest);
var
  p: TPoint;
  cw, chh: Integer;
begin
  p := ScreenToClient(Point(Message.XPos, Message.YPos));
  cw := ClientWidth;
  chh := ClientHeight;
  if (p.X < BORDER) and (p.Y < BORDER) then Message.Result := HTTOPLEFT
  else if (p.X >= cw - BORDER) and (p.Y < BORDER) then Message.Result := HTTOPRIGHT
  else if (p.X < BORDER) and (p.Y >= chh - BORDER) then Message.Result := HTBOTTOMLEFT
  else if (p.X >= cw - BORDER) and (p.Y >= chh - BORDER) then Message.Result := HTBOTTOMRIGHT
  else if p.X < BORDER then Message.Result := HTLEFT
  else if p.X >= cw - BORDER then Message.Result := HTRIGHT
  else if p.Y < BORDER then Message.Result := HTTOP
  else if p.Y >= chh - BORDER then Message.Result := HTBOTTOM
  else if p.Y < BAR_H then
  begin
    if (p.X < PlusRight) or (p.X >= cw - 4 * BTN_W) then
      Message.Result := HTCLIENT
    else
      Message.Result := HTCAPTION;
  end
  else
    Message.Result := HTCLIENT;
end;

procedure TMainFormInstance.WMGetMinMaxInfo(var Message: TWMGetMinMaxInfo);
var
  wa: TRect;
begin
  inherited;
  wa := Screen.WorkAreaRect;
  Message.MinMaxInfo^.ptMaxPosition.X := wa.Left;
  Message.MinMaxInfo^.ptMaxPosition.Y := wa.Top;
  Message.MinMaxInfo^.ptMaxSize.X := wa.Right - wa.Left;
  Message.MinMaxInfo^.ptMaxSize.Y := wa.Bottom - wa.Top;
  Message.MinMaxInfo^.ptMaxTrackSize.X := wa.Right - wa.Left;
  Message.MinMaxInfo^.ptMaxTrackSize.Y := wa.Bottom - wa.Top;
end;

procedure TMainFormInstance.BuildPalette(Idx: Integer);
var
  I: Integer;
begin
  if (Idx < 0) or (Idx > High(SchemeData)) then
    Idx := 0;
  for I := 0 to 15 do
    FPalette[I] := RGB(SchemeData[Idx][I][0], SchemeData[Idx][I][1],
      SchemeData[Idx][I][2]);
end;

procedure TMainFormInstance.ApplyFontMetrics;
var
  Measure: TBitmap;
begin
  Measure := TBitmap.Create;
  try
    Measure.Canvas.Font := Font;
    FCellW := Measure.Canvas.TextWidth('M');
    FCellH := Measure.Canvas.TextHeight('Mg') + 3;
  finally
    Measure.Free;
  end;
  if FCellW < 1 then FCellW := 1;
  if FCellH < 1 then FCellH := 1;
  Constraints.MinWidth := MIN_COLS * FCellW + 2 * FPad + SCRW;
  Constraints.MinHeight := MIN_ROWS * FCellH + 2 * FPad + BAR_H;
end;

procedure TMainFormInstance.ApplySettings;
begin
  Font.Name := FFontName;
  Font.Size := FFontSize;
  ApplyFontMetrics;
  BuildPalette(FSchemeIdx);
  ComputeWantSize;
  PushSize;
  FForce := True;
  Invalidate;
end;

procedure TMainFormInstance.OpenSettings;
var
  wasOn: Boolean;
begin
  // Pause Poll while the modal is up: otherwise a backgrounded Poll tick could
  // reap an exited tab (or Close the app) underneath the open dialog.
  wasOn := Assigned(FTimer) and FTimer.Enabled;
  if Assigned(FTimer) then
    FTimer.Enabled := False;
  try
    if EditSettings(FFontName, FFontSize, FSchemeIdx, FHighlightCmd, FRecallHist) then
    begin
      if (FFontName = '') or (Screen.Fonts.IndexOf(FFontName) < 0) then
        FFontName := PickFont;
      SettingsSave(FFontName, FFontSize, FSchemeIdx, FHighlightCmd, FRecallHist);
      if not (csDestroying in ComponentState)
        and (FActive >= 0) and (FActive <= High(FTabs)) then
        ApplySettings;
    end;
  finally
    if Assigned(FTimer) and wasOn and not (csDestroying in ComponentState) then
      FTimer.Enabled := True;
  end;
end;

procedure TMainFormInstance.ComputeWantSize;
begin
  FWantCols := (ClientWidth - SCRW - 2 * FPad) div FCellW;
  FWantRows := (ClientHeight - BAR_H - 2 * FPad) div FCellH;
  if FWantCols < MIN_COLS then FWantCols := MIN_COLS;
  if FWantRows < MIN_ROWS then FWantRows := MIN_ROWS;
  if FWantCols > MAXCOLS then FWantCols := MAXCOLS;
  if FWantRows > MAXROWS then FWantRows := MAXROWS;
end;

procedure TMainFormInstance.PushSize;
begin
  if (FActive >= 0) and (FActive <= High(FTabs)) and (FTabs[FActive].Shm <> nil) then
  begin
    FTabs[FActive].Shm.WantCols := FWantCols;
    FTabs[FActive].Shm.WantRows := FWantRows;
    Inc(FTabs[FActive].Shm.ResizeGen);
  end;
end;

// --- Persistent command history ---------------------------------------------
// Captures literal typed characters per tab (TCmdTab.CurLine) and commits one
// entry per Enter to a single shared history file. Inline editing performed by
// cmd itself (arrow keys, F7/up-arrow recall) is not reflected - only literal
// keystrokes. Stored at %APPDATA%\CMDPlus\history.txt (on XP: Documents and
// Settings\<user>\Application Data\CMDPlus\).
const
  HIST_MAX = 500;
var
  GHistory: TStringList = nil;
  GHistPath: string = '';

procedure HistoryInit;
begin
  if GHistory = nil then
    GHistory := TStringList.Create;
  GHistPath := AppDataDir + 'history.txt';
  if FileExists(GHistPath) then
    try
      GHistory.LoadFromFile(GHistPath);
    except
    end;
end;

procedure HistorySave;
begin
  if (GHistory = nil) or (GHistPath = '') then
    Exit;
  try
    GHistory.SaveToFile(GHistPath);
  except
  end;
end;

procedure HistoryCommit(const Cmd: string);
var
  s: string;
begin
  s := Trim(Cmd);
  if s = '' then
    Exit;
  if GHistory = nil then
    GHistory := TStringList.Create;
  if (GHistory.Count > 0) and (GHistory[GHistory.Count - 1] = s) then
    Exit; // skip consecutive duplicate
  GHistory.Add(s);
  while GHistory.Count > HIST_MAX do
    GHistory.Delete(0);
  HistorySave;
end;

procedure HistoryFeedChar(var Line: string; C: Char);
begin
  case C of
    #13: begin HistoryCommit(Line); Line := ''; end;         // Enter -> commit
    #10: ;                                                   // ignore LF
    #8: if Line <> '' then                                   // Backspace
          SetLength(Line, Length(Line) - 1);
    #27: Line := '';                                         // Esc clears line
  else
    if C >= ' ' then
      Line := Line + C;
  end;
end;

// Push one key event (4 Words: vk|down, scan, char, control-state) to the ring.
function TMainFormInstance.PushKey(vk, scan, ch, ctrl: Word; down: Boolean): Boolean;
var
  shm: PShm;
  nextHead: Integer;
  w0: Word;
begin
  Result := False;
  if (FActive < 0) or (FActive > High(FTabs)) then
    Exit;
  shm := FTabs[FActive].Shm;
  if shm = nil then
    Exit;
  nextHead := (shm.InHead + 4) mod INRING;
  if nextHead = shm.InTail then
    Exit; // ring full; caller decides whether to retry
  w0 := vk;
  if down then
    w0 := w0 or $8000;
  shm.InData[shm.InHead] := w0;
  shm.InData[(shm.InHead + 1) mod INRING] := scan;
  shm.InData[(shm.InHead + 2) mod INRING] := ch;
  shm.InData[(shm.InHead + 3) mod INRING] := ctrl;
  shm.InHead := nextHead;
  Result := True;
end;

procedure TMainFormInstance.NewTab;
var
  tab: TCmdTab;
  shmName, CmdLine: string;
  si: TStartupInfo;
begin
  tab := TCmdTab.Create;
  Inc(FNextTab);
  tab.Title := 'cmd ' + IntToStr(FNextTab);
  tab.HistPos := -1;
  tab.Dirty := False;
  shmName := Format('CMDPlusShm_%u_%d', [GetCurrentProcessId, FNextTab]);
  tab.MapH := CreateFileMapping(THandle($FFFFFFFF), nil, PAGE_READWRITE, 0,
    SizeOf(TShm), PChar(shmName));
  if tab.MapH = 0 then
  begin
    tab.Free;
    Exit;
  end;
  tab.Shm := MapViewOfFile(tab.MapH, FILE_MAP_ALL_ACCESS, 0, 0, SizeOf(TShm));
  if tab.Shm = nil then
  begin
    CloseHandle(tab.MapH);
    tab.Free;
    Exit;
  end;
  FillChar(tab.Shm^, SizeOf(TShm), 0);
  tab.Shm.Magic := SHM_MAGIC;
  tab.Shm.WantCols := FWantCols;
  tab.Shm.WantRows := FWantRows;
  tab.Shm.WantViewTop := -1;
  tab.Shm.ResizeGen := 1;

  FillChar(si, SizeOf(si), 0);
  si.cb := SizeOf(si);
  // Start the helper's AllocConsole window hidden so it never flashes on screen
  // (on XP the alloc-then-hide gap is long enough to paint once, top-left).
  si.dwFlags := STARTF_USESHOWWINDOW;
  si.wShowWindow := SW_HIDE;
  CmdLine := Format('"%s" --conhost %s %u', [ParamStr(0), shmName, GetCurrentProcessId]);
  UniqueString(CmdLine);
  if not CreateProcess(nil, PChar(CmdLine), nil, nil, False, 0, nil, nil, si,
    tab.HelperPI) then
  begin
    UnmapViewOfFile(tab.Shm);
    CloseHandle(tab.MapH);
    tab.Free;
    Exit;
  end;

  SetLength(FTabs, Length(FTabs) + 1);
  FTabs[High(FTabs)] := tab;
  ActivateTab(High(FTabs));
end;

procedure TMainFormInstance.ActivateTab(Index: Integer);
begin
  if (Index < 0) or (Index > High(FTabs)) then
    Exit;
  FlushRawHeld; // release keys still held to the tab we're leaving (raw apps)
  FActive := Index;
  FCompActive := False;
  FFollow := True;
  FViewTop := 0;
  ClearSelection;
  PushSize; // a tab resized while inactive catches up
  if FTabs[FActive].Shm <> nil then
    FTabs[FActive].Shm.WantViewTop := -1;
  FForce := True;
  Invalidate;
end;

procedure TMainFormInstance.FreeTab(tab: TCmdTab);
begin
  if tab.Shm <> nil then
    tab.Shm.Quit := 1; // tell the helper to terminate its cmd and exit
  if tab.HelperPI.hProcess <> 0 then
  begin
    WaitForSingleObject(tab.HelperPI.hProcess, 600);
    TerminateProcess(tab.HelperPI.hProcess, 0); // fallback if it didn't heed Quit
    CloseHandle(tab.HelperPI.hThread);
    CloseHandle(tab.HelperPI.hProcess);
  end;
  if tab.Shm <> nil then
    UnmapViewOfFile(tab.Shm);
  if tab.MapH <> 0 then
    CloseHandle(tab.MapH);
  tab.Free;
end;

procedure TMainFormInstance.CloseTab(Index: Integer);
var
  j: Integer;
  wasActive: Boolean;
begin
  if (Index < 0) or (Index > High(FTabs)) then
    Exit;
  wasActive := Index = FActive;
  FreeTab(FTabs[Index]);
  for j := Index to High(FTabs) - 1 do
    FTabs[j] := FTabs[j + 1];
  SetLength(FTabs, Length(FTabs) - 1);

  if Length(FTabs) = 0 then
  begin
    FActive := -1;
    if Assigned(FTimer) then
      FTimer.Enabled := False;
    Close;
    Exit;
  end;

  if wasActive then
  begin
    FActive := -1;
    ActivateTab(Min(Index, High(FTabs)));
  end
  else
  begin
    if Index < FActive then
      Dec(FActive);
    Invalidate;
  end;
end;

procedure TMainFormInstance.CheckExitedTabs;
var
  i: Integer;
begin
  for i := High(FTabs) downto 0 do
    if (FTabs[i].Shm <> nil) and (FTabs[i].Shm.Exited <> 0) then
    begin
      CloseTab(i);
      Exit;
    end;
end;

function TMainFormInstance.TabsRight: Integer;
begin
  Result := 8 + Length(FTabs) * TAB_W;
end;

function TMainFormInstance.PlusRight: Integer;
begin
  Result := TabsRight + 6 + 24;
end;

procedure TMainFormInstance.RestoreWindowState;
var
  L, T, W, H, minW, minH: Integer;
  maxed: Boolean;
  wa: TRect;
begin
  if not WindowStateLoad(L, T, W, H, maxed) then
  begin
    // First run / no saved geometry: keep the historical centered default size
    // (FWantCols/FWantRows are 100x30 at this point).
    Position := poScreenCenter;
    ClientWidth := FWantCols * FCellW + 2 * FPad + SCRW;
    ClientHeight := FWantRows * FCellH + 2 * FPad + BAR_H;
    Exit;
  end;

  // Clamp to a sane minimum so a corrupt or zero saved size can't make the
  // window unusable (mirrors the Constraints.Min* set in ApplyFontMetrics).
  minW := MIN_COLS * FCellW + 2 * FPad + SCRW;
  minH := MIN_ROWS * FCellH + 2 * FPad + BAR_H;
  if W < minW then W := minW;
  if H < minH then H := minH;

  // Pull a window saved off-screen (or on a now-absent monitor) back into the
  // visible work area. Single-work-area clamp; multi-monitor exactness is out
  // of scope.
  wa := Screen.WorkAreaRect;
  if W > wa.Right - wa.Left then W := wa.Right - wa.Left;
  if H > wa.Bottom - wa.Top then H := wa.Bottom - wa.Top;
  if L + W > wa.Right then L := wa.Right - W;
  if T + H > wa.Bottom then T := wa.Bottom - H;
  if L < wa.Left then L := wa.Left;
  if T < wa.Top then T := wa.Top;

  Position := poDesigned;   // honor the explicit bounds below, not poScreenCenter
  SetBounds(L, T, W, H);    // the RESTORED (normal) bounds
  if maxed then
    WindowState := wsMaximized; // WMGetMinMaxInfo clamps the maximized extent
end;

procedure TMainFormInstance.FormCloseH(Sender: TObject; var Action: TCloseAction);
var
  wp: TWindowPlacement;
  nr: TRect;
  maxed: Boolean;
begin
  // Persist the normal (restored) bounds + maximized flag. GetWindowPlacement's
  // rcNormalPosition is the restored rectangle even when the window is currently
  // maximized, so un-maximizing next launch returns to the right size.
  maxed := WindowState = wsMaximized;
  FillChar(wp, SizeOf(wp), 0);
  wp.length := SizeOf(wp);
  if HandleAllocated and GetWindowPlacement(Handle, wp) then
    nr := wp.rcNormalPosition
  else
    nr := BoundsRect;
  WindowStateSave(nr.Left, nr.Top, nr.Right - nr.Left, nr.Bottom - nr.Top, maxed);
end;

procedure TMainFormInstance.FormCreate(Sender: TObject);
begin
  Caption := 'CMDPlus';
  Color := TColor(RGB(12, 12, 12));
  BorderStyle := bsNone;
  Position := poScreenCenter;
  KeyPreview := False;
  DoubleBuffered := True;
  OnKeyDown := KeyDowned;
  OnKeyPress := KeyPressed;
  OnKeyUp := KeyUpped;
  OnPaint := PaintGrid;
  OnMouseWheel := WheelScrolled;
  OnMouseDown := MouseDownH;
  OnMouseMove := MouseMoveH;
  OnMouseUp := MouseUpH;
  OnClose := FormCloseH;
  SettingsLoad(FFontName, FFontSize, FSchemeIdx, FHighlightCmd, FRecallHist);
  if (FFontName = '') or (Screen.Fonts.IndexOf(FFontName) < 0) then
    FFontName := PickFont; // fall back if the saved font isn't installed here
  if FFontSize <= 0 then
    FFontSize := 11;
  Font.Name := FFontName;
  Font.Size := FFontSize;
  BuildPalette(FSchemeIdx);
  FActive := -1;
  FFollow := True;
  FBlinkOn := True;
  FPad := 10;

  ApplyFontMetrics;

  FWantCols := 100;
  FWantRows := 30;
  FCols := FWantCols;
  FRows := FWantRows;
  SetLength(FCells, FCols * FRows);
  SetLength(FPrev, FCols * FRows);
  // Restore the saved window bounds/maximized state (or apply the 100x30 default
  // if settings.ini has no [Window] section). Must run BEFORE ComputeWantSize so
  // the grid matches the restored client area, and BEFORE NewTab so the first
  // helper's cmd spawns at the right size (no resize round-trip).
  RestoreWindowState;
  ComputeWantSize;
  OnResize := FormResized; // wire AFTER initial sizing so it can't corrupt FWantRows

  FreeConsole; // in case this GUI inherited a console at launch

  EnsureTabCompletion; // turn on cmd's Tab completion (esp. for XP) before spawning
  HistoryInit;
  FCompList := TStringList.Create;
  LoadCompletions;
  NewTab;

  FTimer := TTimer.Create(Self);
  FTimer.Interval := 30;
  FTimer.OnTimer := Poll;
  FTimer.Enabled := True;
end;

procedure TMainFormInstance.FormDestroy(Sender: TObject);
var
  i: Integer;
begin
  if Assigned(FTimer) then
    FTimer.Enabled := False;
  for i := 0 to High(FTabs) do
    FreeTab(FTabs[i]);
  SetLength(FTabs, 0);
  HistorySave;
  FreeAndNil(GHistory);
  FreeAndNil(GCmdCache);
  FreeAndNil(FCompList);
  FreeAndNil(GComp);
end;

procedure TMainFormInstance.WMEnterSizeMove(var Msg: TMessage);
begin
  inherited;
  FSizing := True;
end;

procedure TMainFormInstance.WMExitSizeMove(var Msg: TMessage);
begin
  inherited;
  FSizing := False;
  if csDestroying in ComponentState then
    Exit;
  ComputeWantSize; // resize the console ONCE, to the final size
  ClearSelection;
  FFollow := True;
  PushSize;
end;

procedure TMainFormInstance.FormResized(Sender: TObject);
begin
  if csDestroying in ComponentState then
    Exit;
  if FSizing then
  begin
    // Mid-drag: do NOT resize the console here. Resizing its buffer through the
    // tiny intermediate drag widths makes the classic XP console truncate (and
    // permanently lose) every line. Just repaint; the real resize happens once
    // when the drag ends (WM_EXITSIZEMOVE).
    FForce := True;
    Invalidate;
    Exit;
  end;
  ComputeWantSize;
  ClearSelection;
  FFollow := True;
  PushSize;
end;

procedure TMainFormInstance.Poll(Sender: TObject);
var
  shm: PShm;
  n: Integer;
begin
  if FInPoll then
    Exit;
  FInPoll := True;
  try
    CheckExitedTabs;
    if (FActive < 0) or (FActive > High(FTabs)) then
      Exit;
    shm := FTabs[FActive].Shm;
    if shm = nil then
      Exit;

    FCols := shm.Cols;
    FRows := shm.Rows;
    if FCols < 1 then FCols := 1;
    if FRows < 1 then FRows := 1;
    if FCols > MAXCOLS then FCols := MAXCOLS;
    if FRows > MAXROWS then FRows := MAXROWS;
    if Length(FCells) <> FCols * FRows then
    begin
      SetLength(FCells, FCols * FRows);
      SetLength(FPrev, FCols * FRows);
      FForce := True;
    end;
    n := FCols * FRows;
    if n > 0 then
      Move(shm.Cells[0], FCells[0], n * SizeOf(TCharInfo));

    FLiveTop := shm.LiveTop;
    FCurX := shm.CurX;
    FCurY := shm.CurY;
    FCurVisible := shm.CurVisible <> 0;
    FRawInput := shm.RawInput <> 0;

    // Drive scrollback by telling the helper which region we want.
    if FFollow then
    begin
      FViewTop := FLiveTop;
      shm.WantViewTop := -1;
    end
    else
    begin
      if FViewTop >= FLiveTop then
      begin
        FViewTop := FLiveTop;
        FFollow := True;
        shm.WantViewTop := -1;
      end
      else
        shm.WantViewTop := FViewTop;
    end;

    Inc(FBlinkCount);
    if FBlinkCount >= 17 then
    begin
      FBlinkCount := 0;
      FBlinkOn := not FBlinkOn;
      FForce := True;
    end;

    if FForce
      or (not CompareMem(@FCells[0], @FPrev[0], n * SizeOf(TCharInfo)))
      or (FCurX <> FPrevCurX) or (FCurY <> FPrevCurY) then
    begin
      if n > 0 then
        Move(FCells[0], FPrev[0], n * SizeOf(TCharInfo));
      FPrevCurX := FCurX;
      FPrevCurY := FCurY;
      FForce := False;
      Invalidate;
    end;
  finally
    FInPoll := False;
  end;
end;

procedure TMainFormInstance.DrawChrome;
var
  cw, cy, g, mcx, xcx, ccx, gcx, tx, ty, i, total, trackTop, trackH, thumbH, thumbY: Integer;
  ga: Double;
begin
  cw := ClientWidth;
  Canvas.Brush.Style := bsSolid;
  Canvas.Brush.Color := TColor(RGB(43, 43, 43));
  Canvas.FillRect(Rect(0, 0, cw, BAR_H));

  Canvas.Font.Name := 'Segoe UI';
  Canvas.Font.Size := 9;
  Canvas.Font.Style := [];
  ty := (BAR_H - Canvas.TextHeight('Hg')) div 2 + 1;
  for i := 0 to High(FTabs) do
  begin
    tx := 8 + i * TAB_W;
    Canvas.Brush.Style := bsSolid;
    if i = FActive then
      Canvas.Brush.Color := FPalette[0]
    else
      Canvas.Brush.Color := TColor(RGB(58, 58, 58));
    Canvas.FillRect(Rect(tx, 5, tx + TAB_W - 3, BAR_H));
    Canvas.Brush.Style := bsClear;
    Canvas.Font.Color := TColor(RGB(97, 214, 214));
    Canvas.TextOut(tx + 10, ty, '>_');
    if i = FActive then
      Canvas.Font.Color := TColor(RGB(242, 242, 242))
    else
      Canvas.Font.Color := TColor(RGB(190, 190, 190));
    Canvas.TextOut(tx + 34, ty, FTabs[i].Title);
    Canvas.Font.Color := TColor(RGB(150, 150, 150));
    Canvas.TextOut(tx + TAB_W - 19, ty, 'x');
  end;

  Canvas.Brush.Style := bsClear;
  Canvas.Font.Color := TColor(RGB(210, 210, 210));
  Canvas.Font.Size := 12;
  Canvas.TextOut(TabsRight + 8, (BAR_H - Canvas.TextHeight('+')) div 2, '+');

  cy := BAR_H div 2;
  g := 5;
  Canvas.Pen.Color := TColor(RGB(210, 210, 210));
  Canvas.Pen.Width := 1;
  mcx := cw - 3 * BTN_W + BTN_W div 2;
  Canvas.MoveTo(mcx - g, cy); Canvas.LineTo(mcx + g + 1, cy);
  xcx := cw - 2 * BTN_W + BTN_W div 2;
  Canvas.Brush.Style := bsClear;
  Canvas.Rectangle(xcx - g, cy - g, xcx + g, cy + g);
  ccx := cw - BTN_W + BTN_W div 2;
  Canvas.MoveTo(ccx - g, cy - g); Canvas.LineTo(ccx + g + 1, cy + g + 1);
  Canvas.MoveTo(ccx + g, cy - g); Canvas.LineTo(ccx - g - 1, cy + g + 1);

  // settings gear, left of the min/max/close buttons
  gcx := cw - 4 * BTN_W + BTN_W div 2;
  Canvas.Brush.Style := bsClear;
  for i := 0 to 7 do
  begin
    ga := i * Pi / 4;
    Canvas.MoveTo(gcx + Round(4 * Cos(ga)), cy + Round(4 * Sin(ga)));
    Canvas.LineTo(gcx + Round(8 * Cos(ga)), cy + Round(8 * Sin(ga)));
  end;
  Canvas.Ellipse(gcx - 4, cy - 4, gcx + 4, cy + 4);

  if FLiveTop > 0 then
  begin
    total := FLiveTop + FRows;
    trackTop := BAR_H;
    trackH := ClientHeight - BAR_H;
    thumbH := Max(24, Round(FRows * trackH / total));
    thumbY := trackTop + Round(FViewTop * trackH / total);
    if thumbY + thumbH > ClientHeight - 2 then
      thumbY := ClientHeight - 2 - thumbH;
    Canvas.Brush.Style := bsSolid;
    Canvas.Brush.Color := TColor(RGB(74, 74, 74));
    Canvas.FillRect(Rect(cw - SCRW + 2, thumbY, cw - 2, thumbY + thumbH));
  end;
end;

procedure TMainFormInstance.PaintGrid(Sender: TObject);
var
  x, y, runEnd, r0, c0, r1, c1, a, b, absRow, ox, oy: Integer;
  attr: Word;
  s: string;
  ch: Char;
begin
  ox := FPad;
  oy := BAR_H + FPad;
  Canvas.Brush.Color := FPalette[0];
  Canvas.Brush.Style := bsSolid;
  Canvas.FillRect(ClientRect);

  DrawChrome;

  if Length(FCells) < FCols * FRows then
    Exit;

  Canvas.Font := Font;
  for y := 0 to FRows - 1 do
  begin
    x := 0;
    while x < FCols do
    begin
      attr := FCells[y * FCols + x].Attributes;
      s := '';
      runEnd := x;
      while (runEnd < FCols) and (FCells[y * FCols + runEnd].Attributes = attr) do
      begin
        ch := FCells[y * FCols + runEnd].UnicodeChar;
        if ch = #0 then
          ch := ' ';
        s := s + ch;
        Inc(runEnd);
      end;
      Canvas.Brush.Color := FPalette[(attr shr 4) and $0F];
      Canvas.Brush.Style := bsSolid;
      Canvas.FillRect(Rect(ox + x * FCellW, oy + y * FCellH,
        ox + runEnd * FCellW, oy + y * FCellH + FCellH));
      Canvas.Brush.Style := bsClear;
      Canvas.Font.Color := FPalette[attr and $0F];
      Canvas.TextOut(ox + x * FCellW, oy + y * FCellH, s);
      x := runEnd;
    end;
  end;

  HighlightCommand;

  if FSelecting or FHasSel then
  begin
    GetSelRange(r0, c0, r1, c1);
    for y := 0 to FRows - 1 do
    begin
      absRow := FViewTop + y;
      RowSpan(absRow, r0, c0, r1, c1, a, b);
      if b < a then
        Continue;
      Canvas.Brush.Color := SEL_BG;
      Canvas.Brush.Style := bsSolid;
      Canvas.FillRect(Rect(ox + a * FCellW, oy + y * FCellH,
        ox + (b + 1) * FCellW, oy + y * FCellH + FCellH));
      Canvas.Brush.Style := bsClear;
      Canvas.Font.Color := clWhite;
      s := '';
      for x := a to b do
      begin
        ch := FCells[y * FCols + x].UnicodeChar;
        if ch = #0 then
          ch := ' ';
        s := s + ch;
      end;
      Canvas.TextOut(ox + a * FCellW, oy + y * FCellH, s);
    end;
  end;

  if FCurVisible and FBlinkOn and (FCurX >= 0) and (FCurX < FCols)
    and (FCurY >= 0) and (FCurY < FRows) then
  begin
    Canvas.Brush.Color := FPalette[7];
    Canvas.Brush.Style := bsSolid;
    Canvas.FillRect(Rect(ox + FCurX * FCellW, oy + FCurY * FCellH,
      ox + (FCurX + 1) * FCellW, oy + (FCurY + 1) * FCellH));
    ch := FCells[FCurY * FCols + FCurX].UnicodeChar;
    if ch = #0 then
      ch := ' ';
    Canvas.Brush.Style := bsClear;
    Canvas.Font.Color := FPalette[0];
    Canvas.TextOut(ox + FCurX * FCellW, oy + FCurY * FCellH, ch);
  end;
end;

// A typed character = key-down then key-up (cooked input, no modifiers). Returns
// True if it was queued (False = ring full, so callers like paste can retry).
// History is only recorded when the char was actually delivered.
function TMainFormInstance.SendChar(C: Char): Boolean;
var
  vk, scan: Word;
  shm: PShm;
begin
  Result := False;
  if (FActive < 0) or (FActive > High(FTabs)) then
    Exit;
  shm := FTabs[FActive].Shm;
  if shm = nil then
    Exit;
  // The down+up pair must be atomic: only push if the ring has room for BOTH,
  // otherwise a full ring after the down would drop the up and leave a lone
  // key-down queued. Bail (caller retries) if fewer than two event-slots free.
  if (((shm.InHead + 4) mod INRING) = shm.InTail) or
     (((shm.InHead + 8) mod INRING) = shm.InTail) then
    Exit;
  vk := Word(VkKeyScan(C) and $FF);
  scan := Word(MapVirtualKey(vk, 0));
  PushKey(vk, scan, Word(C), 0, True);
  PushKey(vk, scan, Word(C), 0, False);
  Result := True;
  if not FRawInput then
    HistoryFeedChar(FTabs[FActive].CurLine, C);
end;

procedure TMainFormInstance.SendCharPaced(C: Char);
var
  tries: Integer;
begin
  // Send a char, waiting for the helper to drain the ring rather than dropping
  // it when full. Used by paste and history recall, which can burst many chars.
  tries := 0;
  while not SendChar(C) do
  begin
    Inc(tries);
    if tries > 400 then
      Break;
    Sleep(5);
  end;
end;

procedure TMainFormInstance.SendVK(VK: Word);
var
  scan: Word;
begin
  scan := Word(MapVirtualKey(VK, 0));
  PushKey(VK, scan, 0, 0, True);
  PushKey(VK, scan, 0, 0, False);
end;

// Forward a real key transition to a raw-mode app: faithful virtual key, scan
// code, translated character (honouring the live layout + modifiers) and the
// control-key state - so Ctrl/Alt/Shift held + combos reach the app.
procedure TMainFormInstance.ForwardRawKey(VK: Word; Down: Boolean);
var
  kb: TKeyboardState;
  scan, ch, ctrl, outw: Word;
begin
  scan := Word(MapVirtualKey(VK, 0));
  ctrl := 0;
  if GetKeyState(VK_CONTROL) < 0 then ctrl := ctrl or $0008; // LEFT_CTRL_PRESSED
  if GetKeyState(VK_MENU) < 0 then ctrl := ctrl or $0002;    // LEFT_ALT_PRESSED
  if GetKeyState(VK_SHIFT) < 0 then ctrl := ctrl or $0010;   // SHIFT_PRESSED
  ch := 0;
  if Down then // the character belongs to the key-down; the key-up carries none
  begin
    outw := 0;
    if GetKeyboardState(kb) then
      if ToAscii(VK, scan, kb, @outw, 0) = 1 then
        ch := outw and $FF;
  end;
  PushKey(VK, scan, ch, ctrl, Down);
  // Remember what we've forwarded down but not yet released, so the matching
  // key-up can always be delivered (see KeyUpped / FlushRawHeld).
  FRawDown[VK and $FF] := Down;
end;

// Release any keys we forwarded down to the raw app but haven't released yet
// (e.g. a held Ctrl when a GUI shortcut or tab switch steals focus before the
// physical key-up). Without this the raw app sees a stuck modifier.
procedure TMainFormInstance.FlushRawHeld;
var
  i: Integer;
begin
  for i := 0 to 255 do
    if FRawDown[i] then
      ForwardRawKey(Word(i), False); // clears FRawDown[i]
end;

// Replace the active tab's current input line with NewLine by sending the cmd
// the right number of backspaces, then the new text. CurLine stays in sync
// because SendChar feeds HistoryFeedChar.
// Columns used on a mirrored row (index of the last non-blank cell + 1).
function TMainFormInstance.RowContentLen(Row: Integer): Integer;
var
  c, last: Integer;
  ch: Char;
begin
  Result := 0;
  if (Row < 0) or (Row >= FRows) or (Length(FCells) < FCols * FRows) then
    Exit;
  last := -1;
  for c := 0 to FCols - 1 do
  begin
    ch := FCells[Row * FCols + c].UnicodeChar;
    if (ch <> #0) and (ch <> ' ') then
      last := c;
  end;
  Result := last + 1;
end;

// Read the actual command typed on the cursor row from the mirrored buffer: the
// text after the prompt's '>' (a path can't contain '>', so the first one ends
// the default cmd prompt). Returns '' if no prompt is recognised, so callers
// fall back to the keystroke-tracked CurLine.
function TMainFormInstance.CaptureCmdLine: string;
var
  c, gt, last, base: Integer;
  ch: Char;
begin
  Result := '';
  if (FCurY < 0) or (FCurY >= FRows) or (Length(FCells) < FCols * FRows) then
    Exit;
  base := FCurY * FCols;
  gt := -1;
  for c := 0 to FCols - 1 do
    if FCells[base + c].UnicodeChar = '>' then
    begin
      gt := c;
      Break;
    end;
  if gt < 0 then
    Exit;
  last := -1;
  for c := gt + 1 to FCols - 1 do
  begin
    ch := FCells[base + c].UnicodeChar;
    if (ch <> #0) and (ch <> ' ') then
      last := c;
  end;
  for c := gt + 1 to last do
  begin
    ch := FCells[base + c].UnicodeChar;
    if ch = #0 then
      ch := ' ';
    Result := Result + ch;
  end;
end;

procedure TMainFormInstance.RecallReplace(const NewLine: string);
var
  i, n: Integer;
begin
  if (FActive < 0) or (FActive > High(FTabs)) then
    Exit;
  FFollow := True;
  // Clear the current input line by going to its end and backspacing the ACTUAL
  // on-screen length (so it works no matter where the caret is or whether our
  // tracking matched). Bounded by the row width, so it can't flood cmd's input.
  n := RowContentLen(FCurY) + 2;
  if n < Length(FTabs[FActive].CurLine) + 2 then
    n := Length(FTabs[FActive].CurLine) + 2;
  SendVK(VK_END);
  for i := 1 to n do
    SendCharPaced(#8);
  FTabs[FActive].CurLine := '';
  FTabs[FActive].Dirty := False;
  for i := 1 to Length(NewLine) do
    SendCharPaced(NewLine[i]);
end;

procedure TMainFormInstance.RecallPrev;
var
  tab: TCmdTab;
begin
  if (FActive < 0) or (FActive > High(FTabs)) then
    Exit;
  if (GHistory = nil) or (GHistory.Count = 0) then
    Exit;
  tab := FTabs[FActive];
  if tab.HistPos = -1 then
    tab.HistPos := GHistory.Count; // start at the bottom (newest)
  if tab.HistPos <= 0 then
  begin
    tab.HistPos := 0;
    Exit; // already at the oldest entry
  end;
  Dec(tab.HistPos);
  RecallReplace(GHistory[tab.HistPos]);
end;

procedure TMainFormInstance.RecallNext;
var
  tab: TCmdTab;
begin
  if (FActive < 0) or (FActive > High(FTabs)) then
    Exit;
  if (GHistory = nil) or (GHistory.Count = 0) then
    Exit;
  tab := FTabs[FActive];
  if tab.HistPos = -1 then
    Exit; // not navigating; nothing newer to show
  Inc(tab.HistPos);
  if tab.HistPos >= GHistory.Count then
  begin
    tab.HistPos := -1;
    RecallReplace(''); // past the newest -> clear to an empty input line
  end
  else
    RecallReplace(GHistory[tab.HistPos]);
end;

// Command-aware Tab completion. Returns False (so the caller falls back to cmd's
// own filename completion) when there's no spec for the command or no candidate
// matches what's typed. On consecutive Tabs it cycles the candidate list.
function TMainFormInstance.TryComplete(Backward: Boolean): Boolean;
var
  line, cmd, w: string;
  toks: TArray<string>;
  spec: TCompSpec;
  src, subList: TStringList;
  completeIdx, i, startCol: Integer;
  endsSpace: Boolean;
  ch: Char;
begin
  Result := False;
  if (FActive < 0) or (FActive > High(FTabs)) or (FCompList = nil) then
    Exit;

  // Continue an in-progress cycle (consecutive Tab, nothing typed between).
  if FCompActive and (FCompList.Count > 0) then
  begin
    if Backward then
      FCompIdx := (FCompIdx - 1 + FCompList.Count) mod FCompList.Count
    else
      FCompIdx := (FCompIdx + 1) mod FCompList.Count;
    for i := 1 to FCompInsLen do
      SendChar(#8);
    for i := 1 to Length(FCompList[FCompIdx]) do
      SendChar(FCompList[FCompIdx][i]);
    FCompInsLen := Length(FCompList[FCompIdx]);
    FTabs[FActive].Dirty := True; // let Enter read the real line off the screen
    Exit(True);
  end;

  if GComp = nil then
    Exit;
  line := FTabs[FActive].CurLine;
  if Trim(line) = '' then
    Exit;
  // Only complete at a live cmd prompt with the caret at the END of the typed
  // line: require following (not scrolled), a visible caret, and that CurLine is
  // actually on the caret row ending at the caret. This bails on a mid-line
  // caret (arrow-edited) and on full-screen programs / REPLs, where cmd's own
  // Tab (the fallback) is the right thing.
  if (not FCurVisible) or (not FFollow) then
    Exit;
  if (FCurY < 0) or (FCurY >= FRows) or (Length(FCells) < FCols * FRows) then
    Exit;
  startCol := FCurX - Length(line);
  if (startCol < 0) or (startCol + Length(line) > FCols) then
    Exit;
  for i := 0 to Length(line) - 1 do
  begin
    ch := FCells[FCurY * FCols + startCol + i].UnicodeChar;
    if ch = #0 then
      ch := ' ';
    if ch <> line[i + 1] then
      Exit;
  end;
  endsSpace := line[Length(line)] = ' ';
  toks := line.Split([' '], TStringSplitOptions.ExcludeEmpty);
  if Length(toks) = 0 then
    Exit;
  cmd := LowerCase(toks[0]);
  if not GComp.TryGetValue(cmd, spec) then
    Exit;

  if endsSpace then
  begin
    completeIdx := Length(toks);
    w := '';
  end
  else
  begin
    completeIdx := High(toks);
    w := toks[High(toks)];
  end;
  if completeIdx < 1 then
    Exit; // don't complete the command word itself

  if completeIdx = 1 then
    src := spec.Options
  else if (Length(toks) >= 2) and spec.Subs.TryGetValue(LowerCase(toks[1]), subList) then
    src := subList
  else
    src := spec.Options; // later positions: still offer flags etc.

  FCompList.Clear;
  for i := 0 to src.Count - 1 do
    if StartsText(w, src[i]) then
      FCompList.Add(src[i]);
  if FCompList.Count = 0 then
    Exit;

  if Backward then
    FCompIdx := FCompList.Count - 1
  else
    FCompIdx := 0;
  FCompActive := True;
  for i := 1 to Length(w) do          // remove what the user had typed of the word
    SendChar(#8);
  for i := 1 to Length(FCompList[FCompIdx]) do
    SendChar(FCompList[FCompIdx][i]);
  FCompInsLen := Length(FCompList[FCompIdx]);
  FTabs[FActive].Dirty := True; // let Enter read the real line off the screen
  Result := True;
end;

procedure TMainFormInstance.KeyPressed(Sender: TObject; var Key: Char);
var
  tab: TCmdTab;
  cap: string;
begin
  ClearSelection;
  FFollow := True;
  FBlinkOn := True;
  FBlinkCount := 0;
  if not FRawInput and (FActive >= 0) and (FActive <= High(FTabs)) then
  begin
    tab := FTabs[FActive];
    if Key = #13 then
    begin
      // If the line was edited with cmd-side keys (arrows / Delete / completion)
      // our keystroke-tracked CurLine is scrambled - read the real command off
      // the screen so history records what actually ran.
      if tab.Dirty then
      begin
        cap := CaptureCmdLine;
        if cap <> '' then
          tab.CurLine := cap;
      end;
      tab.Dirty := False;
      tab.HistPos := -1;
    end
    else
      tab.HistPos := -1; // any typed character leaves recall mode
  end;
  // In raw mode the char was already forwarded by KeyDowned -> ForwardRawKey;
  // sending it again here would double every keystroke.
  if not FRawInput then
    SendChar(Key);
  Key := #0;
end;

procedure TMainFormInstance.KeyDowned(Sender: TObject; var Key: Word;
  Shift: TShiftState);
begin
  if Key <> VK_TAB then
    FCompActive := False; // any non-Tab key ends a completion cycle

  if (ssCtrl in Shift) and (Key = $BC) then // Ctrl + comma -> settings
  begin
    if FRawInput then
      FlushRawHeld; // release held Ctrl to the raw app before the modal grabs focus
    OpenSettings;
    Key := 0;
    Exit;
  end;

  if (ssCtrl in Shift) and (ssShift in Shift) then
  begin
    if Key = Ord('T') then begin NewTab; Key := 0; Exit; end;
    if Key = Ord('W') then begin CloseTab(FActive); Key := 0; Exit; end;
  end;

  // Raw-mode app (full-screen): forward every key with full state (modifiers +
  // combos). Tab goes via CMDialogKey; the matching key-up via KeyUpped.
  if FRawInput and (Key <> VK_TAB) then
  begin
    ForwardRawKey(Key, True);
    Key := 0;
    Exit;
  end;

  if ssCtrl in Shift then
  begin
    if Key = Ord('C') then
    begin
      if FHasSel then
      begin
        CopySelection;
        ClearSelection;
        Key := 0;
        Exit;
      end;
    end
    else if Key = Ord('V') then
    begin
      PasteText;
      Key := 0;
      Exit;
    end;
  end;

  // Persistent Up/Down recall over the shared history (when enabled). Replaces
  // cmd's per-session doskey recall so prior runs are reachable on XP too.
  if FRecallHist and not FRawInput and (GHistory <> nil) and (GHistory.Count > 0) then
  begin
    if Key = VK_UP then
    begin
      ClearSelection;
      RecallPrev;
      Key := 0;
      Exit;
    end;
    if Key = VK_DOWN then
    begin
      ClearSelection;
      RecallNext;
      Key := 0;
      Exit;
    end;
  end;

  case Key of
    VK_LEFT, VK_RIGHT, VK_UP, VK_DOWN, VK_HOME, VK_END, VK_PRIOR, VK_NEXT,
    VK_INSERT, VK_DELETE, VK_F1..VK_F12:
      begin
        ClearSelection;
        FFollow := True;
        if (FActive >= 0) and (FActive <= High(FTabs)) then
          FTabs[FActive].Dirty := True; // cmd-side editing -> trust the screen on Enter
        SendVK(Key);
        Key := 0;
      end;
  end;
end;

procedure TMainFormInstance.KeyUpped(Sender: TObject; var Key: Word;
  Shift: TShiftState);
begin
  // Forward the key-up iff we forwarded its key-down to the raw app, so the app
  // sees modifier release (e.g. ZTreeWin's Ctrl menu closes when Ctrl is let
  // go). Latching on FRawDown rather than the current FRawInput keeps each up
  // matched to its down even if the console flipped cooked<->raw in between.
  if FRawDown[Key and $FF] then
  begin
    ForwardRawKey(Key, False);
    Key := 0;
  end;
end;

procedure TMainFormInstance.CMDialogKey(var Msg: TCMDialogKey);
var
  i: Integer;
begin
  // The VCL routes Tab/arrows through CM_DIALOGKEY for focus navigation, which
  // would otherwise swallow Tab before it could reach cmd. Intercept it here.
  if Msg.CharCode = VK_TAB then
  begin
    if GetKeyState(VK_CONTROL) < 0 then
    begin
      // Ctrl+Tab / Ctrl+Shift+Tab -> cycle tabs
      if Length(FTabs) > 1 then
      begin
        if GetKeyState(VK_SHIFT) < 0 then
          i := (FActive - 1 + Length(FTabs)) mod Length(FTabs)
        else
          i := (FActive + 1) mod Length(FTabs);
        ActivateTab(i);
      end;
    end
    else if FRawInput then
      ForwardRawKey(VK_TAB, True) // raw app: real Tab key-down (up via KeyUpped)
    else
    begin
      ClearSelection;
      FFollow := True;
      // Our own command-aware completion first; if it has nothing, fall back to
      // cmd's native filename completion (the Tab char).
      if not TryComplete(GetKeyState(VK_SHIFT) < 0) then
      begin
        if (FActive >= 0) and (FActive <= High(FTabs)) then
          FTabs[FActive].Dirty := True; // cmd rewrites the line behind our back
        SendChar(#9);
      end;
    end;
    Msg.Result := 1; // consume: no VCL focus navigation
    Exit;
  end;
  inherited;
end;

procedure TMainFormInstance.HighlightCommand;
var
  line, tok: string;
  i, lead, startCol, ox, oy, c: Integer;
  ch: Char;
  hc: TColor;
begin
  if not FHighlightCmd or FRawInput then
    Exit;
  if (FActive < 0) or (FActive > High(FTabs)) then
    Exit;
  line := FTabs[FActive].CurLine;
  if line = '' then
    Exit;
  // first token (stop at whitespace or a shell separator)
  lead := 0;
  while (lead < Length(line)) and (line[lead + 1] = ' ') do
    Inc(lead);
  tok := '';
  i := lead + 1;
  while (i <= Length(line))
    and not CharInSet(line[i], [' ', #9, '&', '|', '<', '>', '(']) do
  begin
    tok := tok + line[i];
    Inc(i);
  end;
  if tok = '' then
    Exit;
  // Only colour when the live caret is on the visible page AND we're following
  // the bottom (not scrolled back) - otherwise FCurX/FCurY don't refer to the
  // input row and we could paint over historical scrollback content.
  if (not FCurVisible) or (not FFollow) then
    Exit;
  if (FCurY < 0) or (FCurY >= FRows) then
    Exit;
  // The input occupies the cells ending at the caret (caret-at-end). Verify the
  // WHOLE typed line actually appears there before colouring; if it doesn't
  // (caret moved mid-line, line wrapped, prompt shifted) bail rather than guess.
  startCol := FCurX - Length(line);
  if (startCol < 0) or (startCol + Length(line) > FCols) then
    Exit;
  for c := 0 to Length(line) - 1 do
  begin
    ch := FCells[FCurY * FCols + startCol + c].UnicodeChar;
    if ch = #0 then
      ch := ' ';
    if ch <> line[c + 1] then
      Exit;
  end;
  startCol := startCol + lead; // advance to the first token within the line
  // Clink-style: the command word is BLUE once it's a recognised command, RED
  // until then. Drawn bold so it clearly stands out from the normal text.
  if IsValidCommand(tok) then
    hc := RGB(80, 150, 255)  // valid -> blue
  else
    hc := RGB(255, 95, 95);  // not (yet) valid -> red
  ox := FPad;
  oy := BAR_H + FPad;
  Canvas.Font := Font;
  Canvas.Font.Style := [fsBold];
  for c := 0 to Length(tok) - 1 do
  begin
    Canvas.Brush.Color :=
      FPalette[(FCells[FCurY * FCols + startCol + c].Attributes shr 4) and $0F];
    Canvas.Brush.Style := bsSolid;
    Canvas.FillRect(Rect(ox + (startCol + c) * FCellW, oy + FCurY * FCellH,
      ox + (startCol + c + 1) * FCellW, oy + FCurY * FCellH + FCellH));
    Canvas.Brush.Style := bsClear;
    Canvas.Font.Color := hc;
    Canvas.TextOut(ox + (startCol + c) * FCellW, oy + FCurY * FCellH, tok[c + 1]);
  end;
  Canvas.Font.Style := []; // restore so the cursor/other glyphs aren't bold
end;

procedure TMainFormInstance.WheelScrolled(Sender: TObject; Shift: TShiftState;
  WheelDelta: Integer; MousePos: TPoint; var Handled: Boolean);
begin
  if WheelDelta > 0 then
  begin
    FFollow := False;
    FViewTop := Max(0, FViewTop - 3);
  end
  else
    FViewTop := FViewTop + 3;
  FForce := True;
  Poll(nil);
  Handled := True;
end;

procedure TMainFormInstance.ScrollToY(Y: Integer);
var
  total, trackH: Integer;
begin
  total := FLiveTop + FRows;
  trackH := ClientHeight - BAR_H;
  if (total <= 0) or (trackH <= 0) then
    Exit;
  FViewTop := Round((Y - BAR_H) / trackH * total) - FRows div 2;
  if FViewTop < 0 then
    FViewTop := 0;
  if FViewTop > FLiveTop then
    FViewTop := FLiveTop;
  FFollow := FViewTop >= FLiveTop;
  FForce := True;
  Poll(nil);
end;

procedure TMainFormInstance.CellAt(X, Y: Integer; out ACol, AAbsRow: Integer);
var
  vrow: Integer;
begin
  ACol := (X - FPad) div FCellW;
  if ACol < 0 then ACol := 0;
  if ACol > FCols - 1 then ACol := FCols - 1;
  vrow := (Y - BAR_H - FPad) div FCellH;
  if vrow < 0 then vrow := 0;
  if vrow > FRows - 1 then vrow := FRows - 1;
  AAbsRow := FViewTop + vrow;
end;

procedure TMainFormInstance.GetSelRange(out R0, C0, R1, C1: Integer);
begin
  if (FSelStartRow < FSelCurRow)
    or ((FSelStartRow = FSelCurRow) and (FSelStartCol <= FSelCurCol)) then
  begin
    R0 := FSelStartRow; C0 := FSelStartCol; R1 := FSelCurRow; C1 := FSelCurCol;
  end
  else
  begin
    R0 := FSelCurRow; C0 := FSelCurCol; R1 := FSelStartRow; C1 := FSelStartCol;
  end;
end;

procedure TMainFormInstance.RowSpan(AAbsRow, R0, C0, R1, C1: Integer;
  out A, B: Integer);
begin
  if (AAbsRow < R0) or (AAbsRow > R1) then
  begin
    A := 1; B := 0;
    Exit;
  end;
  if R0 = R1 then
  begin
    A := C0; B := C1;
  end
  else if AAbsRow = R0 then
  begin
    A := C0; B := FCols - 1;
  end
  else if AAbsRow = R1 then
  begin
    A := 0; B := C1;
  end
  else
  begin
    A := 0; B := FCols - 1;
  end;
  if A < 0 then A := 0;
  if B > FCols - 1 then B := FCols - 1;
end;

procedure TMainFormInstance.ClearSelection;
begin
  if FSelecting or FHasSel then
  begin
    FSelecting := False;
    FHasSel := False;
    Invalidate;
  end;
end;

procedure TMainFormInstance.CopySelection;
var
  r0, c0, r1, c1, rr, a, b, c, y: Integer;
  line, res: string;
  ch: Char;
begin
  if not FHasSel then
    Exit;
  GetSelRange(r0, c0, r1, c1);
  res := '';
  for rr := r0 to r1 do
  begin
    RowSpan(rr, r0, c0, r1, c1, a, b);
    line := '';
    y := rr - FViewTop; // selection maps into the visible mirror
    if (y >= 0) and (y < FRows) then
      for c := a to b do
      begin
        ch := FCells[y * FCols + c].UnicodeChar;
        if ch = #0 then
          ch := ' ';
        line := line + ch;
      end;
    res := res + TrimRight(line);
    if rr < r1 then
      res := res + sLineBreak;
  end;
  try
    Clipboard.AsText := res;
  except
  end;
end;

procedure TMainFormInstance.PasteText;
var
  t: string;
  i: Integer;
begin
  FCompActive := False; // a paste ends any in-progress completion cycle
  try
    if not Clipboard.HasFormat(CF_UNICODETEXT) and not Clipboard.HasFormat(CF_TEXT) then
      Exit;
    t := Clipboard.AsText;
  except
    Exit;
  end;
  t := StringReplace(t, #13#10, #13, [rfReplaceAll]);
  t := StringReplace(t, #10, #13, [rfReplaceAll]);
  FFollow := True;
  // Pace large pastes so we don't outrun the helper draining the input ring.
  for i := 1 to Length(t) do
    SendCharPaced(t[i]);
end;

procedure TMainFormInstance.MouseDownH(Sender: TObject; Button: TMouseButton;
  Shift: TShiftState; X, Y: Integer);
var
  idx, i, tx: Integer;
begin
  if Y < BAR_H then
  begin
    if Button <> mbLeft then
      Exit;
    if (X >= ClientWidth - 4 * BTN_W) and (X >= PlusRight) then
    begin
      idx := (ClientWidth - X) div BTN_W;
      case idx of
        0: Close;
        1: if WindowState = wsMaximized then WindowState := wsNormal
           else WindowState := wsMaximized;
        2: ShowWindow(Handle, SW_MINIMIZE);
        3: OpenSettings;
      end;
      Exit;
    end;
    if (X >= TabsRight) and (X < PlusRight) then
    begin
      NewTab;
      Exit;
    end;
    for i := 0 to High(FTabs) do
    begin
      tx := 8 + i * TAB_W;
      if (X >= tx) and (X < tx + TAB_W - 3) then
      begin
        if X >= tx + TAB_W - 22 then
          CloseTab(i)
        else if i <> FActive then
          ActivateTab(i);
        Exit;
      end;
    end;
    Exit;
  end;

  SetFocus;
  if (Button = mbLeft) and (X >= ClientWidth - SCRW) then
  begin
    FScrollDrag := True;
    ScrollToY(Y);
    Exit;
  end;
  if Button = mbLeft then
  begin
    FSelecting := True;
    FHasSel := False;
    CellAt(X, Y, FSelStartCol, FSelStartRow);
    FSelCurCol := FSelStartCol;
    FSelCurRow := FSelStartRow;
    Invalidate;
  end
  else if Button = mbRight then
  begin
    if FHasSel then
    begin
      CopySelection;
      ClearSelection;
    end
    else
      PasteText;
  end;
end;

procedure TMainFormInstance.MouseMoveH(Sender: TObject; Shift: TShiftState;
  X, Y: Integer);
begin
  if FScrollDrag then
  begin
    ScrollToY(Y);
    Exit;
  end;
  if FSelecting then
  begin
    CellAt(X, Y, FSelCurCol, FSelCurRow);
    FHasSel := (FSelCurRow <> FSelStartRow) or (FSelCurCol <> FSelStartCol);
    Invalidate;
  end;
end;

procedure TMainFormInstance.MouseUpH(Sender: TObject; Button: TMouseButton;
  Shift: TShiftState; X, Y: Integer);
begin
  if Button = mbLeft then
  begin
    FSelecting := False;
    FScrollDrag := False;
  end;
end;

end.
