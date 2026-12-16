program ResourceCompiler;
{$mode objfpc}{$H+}
uses Classes, SysUtils, Process;

var
  Root, OutputFile, PythonPath, RealCompiler: string;
  Config: TStringList;
  Child: TProcess;
  I, Code: Integer;
begin
  try
    Root := ExtractFilePath(ExpandFileName(ParamStr(0)));
    Config := TStringList.Create;
    try
      Config.LoadFromFile(Root + 'resource-compiler.paths');
      RealCompiler := Config[0];
      PythonPath := Config[1];
    finally
      Config.Free;
    end;
    Child := TProcess.Create(nil);
    try
      Child.Executable := RealCompiler;
      Child.Options := [poWaitOnExit];
      OutputFile := '';
      for I := 1 to ParamCount do
      begin
        Child.Parameters.Add(ParamStr(I));
        if (I > 1) and (ParamStr(I-1) = '-o') then OutputFile := ParamStr(I);
      end;
      Child.Execute;
      Code := Child.ExitStatus;
      if Code <> 0 then Halt(Code);
      if OutputFile = '' then raise Exception.Create('Missing COFF output argument');
      Child.Executable := PythonPath;
      Child.Parameters.Clear;
      Child.Parameters.Add('-X'); Child.Parameters.Add('utf8'); Child.Parameters.Add('-B');
      Child.Parameters.Add(Root + 'resource_object.py');
      Child.Parameters.Add(OutputFile);
      Child.Execute;
      Code := Child.ExitStatus;
    finally
      Child.Free;
    end;
    Halt(Code);
  except
    on E: Exception do
    begin
      WriteLn(StdErr, '[resource-compile] ', E.Message);
      Halt(1);
    end;
  end;
end.
