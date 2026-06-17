unit ConHost;

// Console-host helper. CMDPlus.exe is re-launched as `CMDPlus.exe --conhost
// <shmName> <guiPid>` once per tab. The helper process owns its OWN console
// (AllocConsole) and runs cmd.exe inside it, then mirrors the screen buffer
// into a shared-memory block the GUI reads, and applies keystrokes the GUI
// writes. Because the helper reads its OWN console (no AttachConsole), this
// works on Windows XP, where cross-process AttachConsole does not.

interface

uses
  Winapi.Windows;

const
  MAXCOLS = 400;
  MAXROWS = 160;
  MAXCELLS = MAXCOLS * MAXROWS;
  INRING = 4096;             // input ring buffer (Word units; 4 Words per event => cap = INRING div 4 - 1 = 1023 events)
  SHM_MAGIC = $43504C53;     // 'CPLS'

type
  // Shared layout between the GUI (reader/controller) and the helper (writer).
  TShm = packed record
    Magic: Cardinal;
    // helper -> GUI
    Cols, Rows: Integer;
    CurX, CurY: Integer;
    CurVisible: Integer;
    LiveTop: Integer;
    Gen: Integer;
    Exited: Integer;
    RawInput: Integer;        // 1 = console in raw input mode (full-screen app)
    // GUI -> helper
    WantCols, WantRows: Integer;
    WantViewTop: Integer;     // -1 = follow the live bottom
    ResizeGen: Integer;
    Quit: Integer;
    InHead, InTail: Integer;  // input ring indices (Word units)
    InData: array[0..INRING - 1] of Word;
    // helper -> GUI cell mirror
    Cells: array[0..MAXCELLS - 1] of TCharInfo;
  end;
  PShm = ^TShm;

procedure RunConHost;

implementation

uses
  System.SysUtils;

function GetConsoleWindow: HWND; stdcall; external 'kernel32.dll' name 'GetConsoleWindow';

// Raise the system timer resolution so the hide-watcher thread below can poll
// at ~1 ms (the default Sleep granularity on XP is ~15 ms). Balanced by
// timeEndPeriod when the thread exits.
function timeBeginPeriod(uPeriod: UINT): UINT; stdcall; external 'winmm.dll' name 'timeBeginPeriod';
function timeEndPeriod(uPeriod: UINT): UINT; stdcall; external 'winmm.dll' name 'timeEndPeriod';

var
  // The helper's console window, watched by a dedicated thread that keeps it
  // hidden at ~1 ms latency. A full-screen app (notably ZTreeWin) re-shows this
  // normally-hidden window on every redraw while an error prompt is up; the
  // 20 ms mirror-loop re-hide left a visible ~20 ms flash each cycle, so this
  // tight watcher hides it before it can perceptibly paint.
  GHideWnd: HWND = 0;
  GHideQuit: Integer = 0;

function HideWatcherProc(p: Pointer): DWORD; stdcall;
begin
  timeBeginPeriod(1);
  while GHideQuit = 0 do
  begin
    if (GHideWnd <> 0) and IsWindowVisible(GHideWnd) then
    begin
      // Shove it back off-screen (in case the app repositioned it on show),
      // then hide it. Off-screen makes even a frame we lose the race on
      // invisible; the layered alpha-0 style set at startup is a further guard.
      SetWindowPos(GHideWnd, 0, -32000, -32000, 0, 0,
        SWP_NOSIZE or SWP_NOZORDER or SWP_NOACTIVATE);
      ShowWindow(GHideWnd, SW_HIDE);
    end;
    Sleep(1);
  end;
  timeEndPeriod(1);
  Result := 0;
end;

// Diagnostics go to cmdplus_xp.log only when opted in, so a normal release run
// leaves no log behind. Enable by EITHER dropping a file named `cmdplus_debug`
// next to the exe, OR setting the CMDPLUS_DEBUG env var before launching
// CMDPlus (helper processes inherit the GUI's environment). Checked once.
var
  GDbgState: Integer = 0; // 0 = not yet checked, 1 = enabled, 2 = disabled

function DbgEnabled: Boolean;
begin
  if GDbgState = 0 then
  begin
    if FileExists(ExtractFilePath(ParamStr(0)) + 'cmdplus_debug')
      or (System.SysUtils.GetEnvironmentVariable('CMDPLUS_DEBUG') <> '') then
      GDbgState := 1
    else
      GDbgState := 2;
  end;
  Result := GDbgState = 1;
end;

procedure DbgXP(const S: string);
var
  h: THandle;
  a: AnsiString;
  w: DWORD;
begin
  if not DbgEnabled then
    Exit;
  h := CreateFile(PChar(ExtractFilePath(ParamStr(0)) + 'cmdplus_xp.log'),
    GENERIC_WRITE, FILE_SHARE_READ or FILE_SHARE_WRITE, nil, OPEN_ALWAYS,
    FILE_ATTRIBUTE_NORMAL, 0);
  if h = INVALID_HANDLE_VALUE then
    Exit;
  SetFilePointer(h, 0, nil, FILE_END);
  a := AnsiString(S) + #13#10;
  WriteFile(h, PAnsiChar(a)^, Length(a), w, nil);
  CloseHandle(h);
end;

var
  GBufW: Integer = 0; // high-water console buffer width (never shrink it)

procedure ResizeOwn(hOut: THandle; ACols, ARows: Integer);
var
  sr: TSmallRect;
  sz, largest: TCoord;
  info: TConsoleScreenBufferInfo;
  top, bufW: Integer;
begin
  if ACols < 2 then ACols := 2;
  if ARows < 2 then ARows := 2;
  largest := GetLargestConsoleWindowSize(hOut);
  if (largest.X > 0) and (ACols > largest.X) then ACols := largest.X;
  if (largest.Y > 0) and (ARows > largest.Y) then ARows := largest.Y;
  // The buffer WIDTH is a high-water mark - we never shrink it, only the visible
  // window. The classic XP console truncates (and permanently loses) every line
  // when its buffer width shrinks, so narrowing the window - e.g. un-maximizing -
  // would wipe content. Keeping the buffer wide means a narrower window just
  // clips the right of long lines; widening (re-maximizing) reveals them again.
  if ACols > GBufW then
    GBufW := ACols;
  if (largest.X > 0) and (GBufW > largest.X) then
    GBufW := largest.X;
  bufW := GBufW;
  if bufW < ACols then
    bufW := ACols;
  sr.Left := 0; sr.Top := 0; sr.Right := 0; sr.Bottom := 0;
  SetConsoleWindowInfo(hOut, True, sr);
  sz.X := bufW;
  sz.Y := 1000;
  if sz.Y < ARows then sz.Y := ARows;
  SetConsoleScreenBufferSize(hOut, sz);
  if GetConsoleScreenBufferInfo(hOut, info) then
    top := info.dwCursorPosition.Y - ARows + 1
  else
    top := 0;
  if top < 0 then top := 0;
  sr.Left := 0; sr.Top := top; sr.Right := ACols - 1; sr.Bottom := top + ARows - 1;
  SetConsoleWindowInfo(hOut, True, sr);
end;

// Each input event is 4 Words in the ring: [vk|downbit, scanCode, unicodeChar,
// controlKeyState]. The GUI sends a separate event for every key DOWN and UP
// (so modifiers can be held), with full state, and the helper replays each as
// one console KEY_EVENT. (Bit $8000 of the first word marks key-down.)
procedure DrainInput(shm: PShm; hIn: THandle);
var
  rec: TInputRecord;
  written: DWORD;
  w0, scan, ch, ctrl: Word;
begin
  while shm.InTail <> shm.InHead do
  begin
    w0 := shm.InData[shm.InTail];
    scan := shm.InData[(shm.InTail + 1) mod INRING];
    ch := shm.InData[(shm.InTail + 2) mod INRING];
    ctrl := shm.InData[(shm.InTail + 3) mod INRING];
    shm.InTail := (shm.InTail + 4) mod INRING;
    FillChar(rec, SizeOf(rec), 0);
    rec.EventType := KEY_EVENT;
    rec.Event.KeyEvent.bKeyDown := (w0 and $8000) <> 0;
    rec.Event.KeyEvent.wRepeatCount := 1;
    rec.Event.KeyEvent.wVirtualKeyCode := w0 and $00FF;
    rec.Event.KeyEvent.wVirtualScanCode := scan;
    rec.Event.KeyEvent.UnicodeChar := WideChar(ch);
    rec.Event.KeyEvent.dwControlKeyState := ctrl;
    WriteConsoleInput(hIn, rec, 1, written);
  end;
end;

procedure MirrorBuffer(shm: PShm; hOut: THandle);
const
  MAX_READ_BYTES = 4096;
var
  info: TConsoleScreenBufferInfo;
  ci: TConsoleCursorInfo;
  region: TSmallRect;
  bufSize, bufCoord: TCoord;
  cols, rows, liveTop, vt, ay, h, rowsPerChunk: Integer;
  hAct: THandle;
begin
  // Mirror the console's CURRENT active screen buffer, not the one opened at
  // startup. Full-screen apps (ZTreeWin, editors, ...) swap in their own buffer
  // with SetConsoleActiveScreenBuffer, so a fixed handle would mirror a stale,
  // empty buffer. Re-opening CONOUT$ each frame always yields the active one.
  hAct := CreateFile('CONOUT$', GENERIC_READ or GENERIC_WRITE,
    FILE_SHARE_READ or FILE_SHARE_WRITE, nil, OPEN_EXISTING, 0, 0);
  if hAct = INVALID_HANDLE_VALUE then
    hAct := hOut;
  try
  if not GetConsoleScreenBufferInfo(hAct, info) then
    Exit;
  liveTop := info.srWindow.Top;
  cols := info.srWindow.Right - info.srWindow.Left + 1;
  rows := info.srWindow.Bottom - info.srWindow.Top + 1;
  if cols < 1 then cols := 1;
  if rows < 1 then rows := 1;
  if cols > MAXCOLS then cols := MAXCOLS;
  if rows > MAXROWS then rows := MAXROWS;

  vt := shm.WantViewTop;
  if vt < 0 then vt := liveTop;
  if vt > liveTop then vt := liveTop;
  if vt < 0 then vt := 0;

  bufSize.X := cols;
  bufSize.Y := rows;
  bufCoord.X := 0;
  rowsPerChunk := MAX_READ_BYTES div (cols * SizeOf(TCharInfo));
  if rowsPerChunk < 1 then rowsPerChunk := 1;
  ay := 0;
  while ay < rows do
  begin
    h := rowsPerChunk;
    if h > rows - ay then h := rows - ay;
    bufCoord.Y := ay;
    region.Left := 0;
    region.Top := vt + ay;
    region.Right := cols - 1;
    region.Bottom := vt + ay + h - 1;
    ReadConsoleOutput(hAct, @shm.Cells[0], bufSize, bufCoord, region);
    Inc(ay, h);
  end;

  shm.LiveTop := liveTop;
  shm.CurX := info.dwCursorPosition.X;
  shm.CurY := info.dwCursorPosition.Y - vt;
  if GetConsoleCursorInfo(hAct, ci) and ci.bVisible
    and ((shm.WantViewTop < 0) or (vt = liveTop)) then
    shm.CurVisible := 1
  else
    shm.CurVisible := 0;
  shm.Cols := cols;
  shm.Rows := rows;
  Inc(shm.Gen);
  finally
    if hAct <> hOut then
      CloseHandle(hAct);
  end;
end;

procedure RunConHost;
var
  mapH, guiH, hOut, hIn: THandle;
  shm: PShm;
  si: TStartupInfo;
  cmdPI: TProcessInformation;
  CmdLine: string;
  lastResizeGen, mirrorLog, nb, k: Integer;
  mode: DWORD;
  hwndCon: HWND;
  hideThread: THandle;
  hideTID: DWORD;
begin
  hideThread := 0;
  mirrorLog := 0;
  DbgXP('helper: start shm=' + ParamStr(2));
  mapH := OpenFileMapping(FILE_MAP_ALL_ACCESS, False, PChar(ParamStr(2)));
  if mapH = 0 then
  begin
    DbgXP(Format('helper: OpenFileMapping FAILED err=%d', [GetLastError]));
    Exit;
  end;
  shm := MapViewOfFile(mapH, FILE_MAP_ALL_ACCESS, 0, 0, SizeOf(TShm));
  if shm = nil then
  begin
    DbgXP(Format('helper: MapViewOfFile FAILED err=%d', [GetLastError]));
    CloseHandle(mapH);
    Exit;
  end;
  guiH := OpenProcess(SYNCHRONIZE, False, StrToIntDef(ParamStr(3), 0));

  DbgXP(Format('helper: AllocConsole=%d wnd=%d', [Ord(AllocConsole), Int64(GetConsoleWindow)]));
  hwndCon := GetConsoleWindow;
  if hwndCon <> 0 then
  begin
    ShowWindow(hwndCon, SW_HIDE);
    // Drop the console window's Close (X) item. A full-screen app such as
    // ZTreeWin can momentarily re-show this normally-hidden window when it
    // prompts on an error; if the user then closed it, Windows would destroy
    // the console and terminate cmd AND this helper, collapsing the tab (and
    // the whole app, if it was the last tab). We own this console
    // (AllocConsole), so removing SC_CLOSE here is allowed and reliable.
    DeleteMenu(GetSystemMenu(hwndCon, False), SC_CLOSE, MF_BYCOMMAND);
    // Make the window invisible two ways so a full-screen app (ZTreeWin)
    // re-showing it on an error prompt produces NO visible flash:
    //  (a) layered + alpha 0 -> fully transparent even while "shown";
    //  (b) parked far off-screen -> the shown frame lands where it can't be seen.
    // We mirror the screen BUFFER via CONOUT$, so neither affects rendering or
    // input. The hide-watcher thread re-asserts these at ~1 ms as a backstop.
    SetWindowLong(hwndCon, GWL_EXSTYLE,
      GetWindowLong(hwndCon, GWL_EXSTYLE) or WS_EX_LAYERED);
    SetLayeredWindowAttributes(hwndCon, 0, 0, LWA_ALPHA);
    SetWindowPos(hwndCon, 0, -32000, -32000, 0, 0,
      SWP_NOSIZE or SWP_NOZORDER or SWP_NOACTIVATE);
    GHideWnd := hwndCon;
    GHideQuit := 0;
    hideThread := CreateThread(nil, 0, @HideWatcherProc, nil, 0, hideTID);
  end;
  hOut := CreateFile('CONOUT$', GENERIC_READ or GENERIC_WRITE,
    FILE_SHARE_READ or FILE_SHARE_WRITE, nil, OPEN_EXISTING, 0, 0);
  hIn := CreateFile('CONIN$', GENERIC_READ or GENERIC_WRITE,
    FILE_SHARE_READ or FILE_SHARE_WRITE, nil, OPEN_EXISTING, 0, 0);
  DbgXP(Format('helper: hOut=%d hIn=%d err=%d', [Int64(hOut), Int64(hIn), GetLastError]));
  ResizeOwn(hOut, shm.WantCols, shm.WantRows);
  lastResizeGen := shm.ResizeGen;

  FillChar(si, SizeOf(si), 0);
  si.cb := SizeOf(si);
  CmdLine := GetEnvironmentVariable('COMSPEC');
  if CmdLine = '' then
    CmdLine := 'cmd.exe';
  UniqueString(CmdLine);
  // Inherit this helper's console (no CREATE_NEW_CONSOLE): cmd runs in the
  // console we own and mirror.
  if not CreateProcess(nil, PChar(CmdLine), nil, nil, True, 0, nil, nil, si, cmdPI) then
    DbgXP(Format('helper: cmd CreateProcess FAILED err=%d', [GetLastError]))
  else
    DbgXP(Format('helper: cmd pid=%d', [cmdPI.dwProcessId]));

  while True do
  begin
    if (guiH <> 0) and (WaitForSingleObject(guiH, 0) = WAIT_OBJECT_0) then
      Break; // GUI gone -> don't linger as an orphan
    if shm.Quit <> 0 then
      Break;
    if shm.ResizeGen <> lastResizeGen then
    begin
      lastResizeGen := shm.ResizeGen;
      ResizeOwn(hOut, shm.WantCols, shm.WantRows);
    end;
    DrainInput(shm, hIn);
    if (cmdPI.hProcess <> 0)
      and (WaitForSingleObject(cmdPI.hProcess, 0) = WAIT_OBJECT_0) then
    begin
      shm.Exited := 1;
      Break;
    end;
    // Tell the GUI when the running app reads RAW input (no line editing) - a
    // full-screen app like ZTreeWin - so the GUI forwards keys straight through
    // instead of grabbing arrows/Tab for its own recall/completion.
    if GetConsoleMode(hIn, mode) then
      shm.RawInput := Ord((mode and ENABLE_LINE_INPUT) = 0)
    else
      shm.RawInput := 0;
    MirrorBuffer(shm, hOut);
    // Re-assert the hidden state every frame: a full-screen app (notably
    // ZTreeWin on an error prompt) can un-hide our console window. Mirroring
    // reads the screen buffer via CONOUT$ regardless of window visibility, so
    // keeping the window hidden never affects rendering or input. The
    // IsWindowVisible guard means we only call ShowWindow on the rare frame
    // where it actually came back, hiding it again within one ~20 ms tick.
    if (hwndCon <> 0) and IsWindowVisible(hwndCon) then
      ShowWindow(hwndCon, SW_HIDE);
    if mirrorLog < 6 then
    begin
      Inc(mirrorLog);
      nb := 0;
      for k := 0 to shm.Cols * shm.Rows - 1 do
        if (shm.Cells[k].UnicodeChar <> #0) and (shm.Cells[k].UnicodeChar <> ' ') then
          Inc(nb);
      DbgXP(Format('helper: mirror[%d] %dx%d gen=%d nonblank=%d raw=%d',
        [mirrorLog, shm.Cols, shm.Rows, shm.Gen, nb, shm.RawInput]));
    end;
    Sleep(20);
  end;

  // Stop the hide-watcher thread before teardown.
  GHideQuit := 1;
  if hideThread <> 0 then
  begin
    WaitForSingleObject(hideThread, 300);
    CloseHandle(hideThread);
  end;

  if cmdPI.hProcess <> 0 then
  begin
    TerminateProcess(cmdPI.hProcess, 0);
    CloseHandle(cmdPI.hThread);
    CloseHandle(cmdPI.hProcess);
  end;
  shm.Exited := 1;
  if hOut <> 0 then CloseHandle(hOut);
  if hIn <> 0 then CloseHandle(hIn);
  UnmapViewOfFile(shm);
  CloseHandle(mapH);
  if guiH <> 0 then CloseHandle(guiH);
  FreeConsole;
end;

end.
