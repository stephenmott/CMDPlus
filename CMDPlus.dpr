program CMDPlus;

uses
  Winapi.Windows,
  System.SysUtils,
  Vcl.Forms,
  ConHost in 'ConHost.pas',
  MainForm in 'MainForm.pas' {MainFormInstance};

{$R *.res}

begin
  // Re-launched once per tab as the console-host helper for that tab.
  if (ParamCount >= 1) and SameText(ParamStr(1), '--conhost') then
  begin
    RunConHost;
    Exit;
  end;

  Application.Initialize;
  Application.MainFormOnTaskBar := True; // single taskbar button (the form itself)
  Application.Title := 'CMDPlus';
  Application.CreateForm(TMainFormInstance, MainFormInstance);
  Application.Run;
end.
