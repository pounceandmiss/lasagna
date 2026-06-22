program lasagna;

{$mode objfpc}{$H+}

uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  Interfaces, Forms, MainForm;

begin
  RequireDerivedFormResource := False;   // forms are built in code via CreateNew
  Application.Title := 'Lasagna';
  Application.Initialize;
  Application.CreateForm(TMainFm, MainFm);
  Application.Run;
end.
