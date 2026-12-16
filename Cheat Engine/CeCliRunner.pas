unit CeCliRunner;

{$mode delphi}{$H+}

interface

function RunCli: Integer;
procedure InitializeCliLogging;
procedure ConfigureHeadlessEnvironment;

implementation

uses
  Classes, SysUtils, Forms, ComCtrls, StdCtrls, Windows, ShellApi, LazUTF8,
  LazFileUtils, fpjson, jsonparser, LazLogger, LazLoggerBase, InterfaceBase,
  LuaHandler, lua, lauxlib, CEFuncProc, PointerscanController,
  PointerscanresultReader, pluginexports, ProcessHandlerUnit, symbolhandler,
  CeCliNative, MainUnit, MainUnit2, MemoryBrowserFormUnit, formsettingsunit,
  AdvancedOptionsUnit, CommentsUnit, TypePopup, CeCliKernelBridge;

const
  InvalidHandle = THandle(-1);

type
  TCliDiagnosticLogger = class(TLazLoggerFile)
  protected
    procedure DoDbgOut(S: string; AGroup: PLazLoggerLogGroup = nil); override;
    procedure DoDebugLn(S: string; AGroup: PLazLoggerLogGroup = nil); override;
    procedure DoDebuglnStack(const S: string; AGroup: PLazLoggerLogGroup = nil); override;
  end;

  TCliOutput = class(TStringList)
  public
    Streaming: Boolean;
    function Add(const S: string): Integer; override;
  end;

  TCliInputThread = class(TThread)
  private
    FLines: TStringList;
    FLock: TRTLCriticalSection;
    FFinished: LongInt;
  protected
    procedure Execute; override;
  public
    constructor Create;
    destructor Destroy; override;
    function TryTakeLine(out Line: string): Boolean;
    function InputFinished: Boolean;
  end;

  TCliPointerScanCompletion = class
  public
    Done: Boolean;
    HasError: Boolean;
    ErrorText: string;
    procedure ScanDone(Sender: TObject; AHasError: Boolean;
      AErrorText: string);
  end;

  TCliPointerPath = record
    ModuleName: string;
    ModuleBase: string;
    ModuleOffset: Int64;
    BaseAddress: string;
    PointsTo: string;
    Offsets: array of Integer;
  end;

  TCliPointerPaths = array of TCliPointerPath;

  TCliPointerScanOptions = record
    Address: PtrUInt;
    OutputFile: string;
    MaxLevel: Integer;
    MaxOffset: Integer;
    ThreadCount: Integer;
    ResultLimit: Integer;
    MaxResults: QWord;
    MaxTime: QWord;
    TimeoutMs: QWord;
    StartAddress: PtrUInt;
    StopAddress: PtrUInt;
    BaseStart: PtrUInt;
    BaseStop: PtrUInt;
    ThreadStacks: Integer;
    StackSize: Integer;
    MaxOffsetsPerNode: Integer;
    NegativeOffsets: Boolean;
    Compressed: Boolean;
    NoReadOnly: Boolean;
    ClassPointers: Boolean;
    AcceptNonModuleClasses: Boolean;
    UseStacks: Boolean;
    StacksOnly: Boolean;
    Unaligned: Boolean;
    StaticOnly: Boolean;
    NoLoop: Boolean;
    LimitOffsetsPerNode: Boolean;
    IncludeSystemModules: Boolean;
    MustStartWithBase: Boolean;
    OnlyOneStatic: Boolean;
    ResidentOnly: Boolean;
    UseHeapData: Boolean;
    HeapOnly: Boolean;
  end;

  TCliPointerScanData = record
    OutputFile: string;
    Count: QWord;
    Returned: Integer;
    PathsEvaluated: QWord;
    PointersIndexed: QWord;
    MaxLevel: Integer;
    MaxOffset: Integer;
    Paths: TCliPointerPaths;
  end;

  TCliArguments = array of string;
  TCliWideArgumentArray = array[0..32767] of PWideChar;
  PCliWideArgumentArray = ^TCliWideArgumentArray;

var
  CliArguments: TCliArguments;
  CliReadOnly: Boolean;

function TCliOutput.Add(const S: string): Integer;
begin
  if Streaming then
  begin
    WriteLn(S);
    System.Flush(System.Output);
  end
  else
  begin
    // 结构化命令中的运行时 print 是诊断，只有协议发送器可以写 stdout。
    WriteLn(System.ErrOutput, S);
    System.Flush(System.ErrOutput);
  end;
  Result := 0;
end;

procedure TCliDiagnosticLogger.DoDbgOut(S: string; AGroup: PLazLoggerLogGroup);
begin
  // ErrOutput 是线程局部变量，调试线程不能继承主线程的编码设置。
  SetTextCodePage(System.ErrOutput, CP_UTF8);
  Write(System.ErrOutput, S);
  System.Flush(System.ErrOutput);
end;

procedure TCliDiagnosticLogger.DoDebugLn(S: string; AGroup: PLazLoggerLogGroup);
begin
  DoDbgOut(S + LineEnding, AGroup);
end;

procedure TCliDiagnosticLogger.DoDebuglnStack(const S: string; AGroup: PLazLoggerLogGroup);
begin
  DoDebugLn(S, AGroup);
  Dump_Stack(System.ErrOutput, get_frame);
  System.Flush(System.ErrOutput);
end;

procedure InitializeCliLogging;
begin
  SetTextCodePage(System.ErrOutput, CP_UTF8);
  // 在创建 LCL 窗体前隔离原生日志，不依赖调用方设置环境变量。
  LazLoggerBase.DebugLogger := TCliDiagnosticLogger.Create;
end;

function ClearOwnWindowTitleProc(Wnd: HWND; Param: LPARAM): BOOL; stdcall;
var
  WndPid: DWORD;
begin
  WndPid := 0;
  GetWindowThreadProcessId(Wnd, @WndPid);
  if WndPid = DWORD(Param) then
    SetWindowTextW(Wnd, '');
  Result := True;
end;

procedure ConfigureHeadlessEnvironment;
begin
  // 无头命令行模式不显示图形窗体，统一清空隐藏窗体标题。
  CEnorm := 'CLI Host';
  Application.Title := '';
  if MainForm <> nil then MainForm.Caption := '';
  if MemoryBrowser <> nil then MemoryBrowser.Caption := '';
  if formSettings <> nil then formSettings.Caption := '';
  if AdvancedOptions <> nil then AdvancedOptions.Caption := '';
  if Comments <> nil then Comments.Caption := '';
  if TypeForm <> nil then TypeForm.Caption := '';
  if (WidgetSet <> nil) and (WidgetSet.AppHandle <> 0) then
    SetWindowTextW(WidgetSet.AppHandle, '');
  EnumWindows(@ClearOwnWindowTitleProc, LPARAM(GetCurrentProcessId));
end;

procedure LoadCliArguments;
var
  ArgumentCount, I: LongInt;
  WideArguments: PLPWStr;
begin
  WideArguments := CommandLineToArgvW(GetCommandLineW, @ArgumentCount);
  if WideArguments = nil then
    RaiseLastOSError;
  try
    SetLength(CliArguments, ArgumentCount);
    for I := 0 to ArgumentCount - 1 do
      CliArguments[I] := UTF8Encode(UnicodeString(
        PCliWideArgumentArray(WideArguments)^[I]));
  finally
    LocalFree(HLOCAL(PtrUInt(WideArguments)));
  end;
end;

function CliParamCount: Integer;
begin
  Result := Length(CliArguments) - 1;
end;

function CliParamStr(Index: Integer): string;
begin
  if (Index >= 0) and (Index < Length(CliArguments)) then
    Result := CliArguments[Index]
  else
    Result := '';
end;

procedure TCliPointerScanCompletion.ScanDone(Sender: TObject;
  AHasError: Boolean; AErrorText: string);
begin
  HasError := AHasError;
  ErrorText := AErrorText;
  Done := True;
end;

function HexAddress(Value: PtrUInt): string;
begin
  Result := '0x' + IntToHex(QWord(Value), 1);
end;

procedure PerformPointerScan(const Options: TCliPointerScanOptions;
  out Data: TCliPointerScanData);
var
  Scanner: TPointerscanController;
  Reader: TPointerscanresultReader;
  Completion: TCliPointerScanCompletion;
  Progress: TProgressBar;
  ProgressLabel: TLabel;
  ExistingFiles: TStringList;
  OutputFile, NativeOutputFile, OutputDirectory: string;
  ErrorText: string;
  ModuleBase, BaseAddress, PointsTo: PtrUInt;
  Returned, I, J: Integer;
  TotalCount, PathsEvaluated, PointersIndexed: QWord;
  Paths: TCliPointerPaths;
  PointerResult: PPointerscanResult;
  StartedAt: QWord;
  ScannerStarted, TimedOut, Cancelled, Failed: Boolean;
begin
  Data := Default(TCliPointerScanData);
  TotalCount := 0;
  PathsEvaluated := 0;
  PointersIndexed := 0;
  ErrorText := '';
  Failed := False;
  ScannerStarted := False;
  TimedOut := False;
  Cancelled := False;
  Scanner := nil;
  Reader := nil;
  Completion := nil;
  Progress := nil;
  ProgressLabel := nil;
  ExistingFiles := nil;
  try
    OutputFile := Options.OutputFile;
    if CompareText(ExtractFileExt(OutputFile), '.ptr') <> 0 then
      raise Exception.Create('output must use the .ptr extension');
    OutputDirectory := ExtractFileDir(OutputFile);
    if (OutputDirectory = '') or not DirectoryExistsUTF8(OutputDirectory) then
      raise Exception.Create('output directory does not exist: ' + OutputDirectory);
    if FileExistsUTF8(OutputFile) then
      raise Exception.Create('output already exists: ' + OutputFile);

    ExistingFiles := TStringList.Create;
    NativeOutputFile := OutputFile;
    findAllResultFilesForThisPtr(NativeOutputFile, ExistingFiles);
    if ExistingFiles.Count <> 0 then
      raise Exception.Create('related pointer scan result files already exist');

    if (Options.MaxLevel < 1) or (Options.MaxLevel > 32) then
      raise Exception.Create('max_level must be between 1 and 32');
    if Options.MaxOffset < 1 then
      raise Exception.Create('max_offset must be positive');
    if (Options.ThreadCount < 1) or (Options.ThreadCount > 256) then
      raise Exception.Create('thread_count must be between 1 and 256');
    if Options.ResultLimit < 0 then
      raise Exception.Create('result_limit must be nonnegative');
    if Options.MaxResults < 1 then
      raise Exception.Create('max_results must be positive');
    if Options.StartAddress > Options.StopAddress then
      raise Exception.Create('start must not be greater than stop');
    if Options.BaseStart > Options.BaseStop then
      raise Exception.Create('base_start must not be greater than base_stop');

    Progress := TProgressBar.Create(nil);
    Progress.Min := 0;
    Progress.Max := 100;
    ProgressLabel := TLabel.Create(nil);
    Completion := TCliPointerScanCompletion.Create;
    Scanner := TPointerscanController.Create(True);
    Scanner.OnScanDone := Completion.ScanDone;
    Scanner.initializer := True;
    Scanner.filename := NativeOutputFile;
    Scanner.generatePointermapOnly := False;
    Scanner.UseLoadedPointermap := False;
    Scanner.RegionFilename := '';
    Scanner.instantrescan := False;
    Scanner.automatic := True;
    Scanner.automaticaddress := Options.Address;
    Scanner.startaddress := Options.StartAddress;
    Scanner.stopaddress := Options.StopAddress;
    Scanner.sz := Options.MaxOffset;
    Scanner.maxlevel := Options.MaxLevel - 1;
    Scanner.threadcount := Options.ThreadCount;
    Scanner.scannerpriority := tpNormal;
    Scanner.progressbar := Progress;
    Scanner.progressbarLabel := ProgressLabel;
    Scanner.maxResultsToFind := Options.MaxResults;
    Scanner.maxTimeToScan := Options.MaxTime;
    Scanner.negativeOffsets := Options.NegativeOffsets;
    Scanner.compressedptr := Options.Compressed;
    Scanner.noReadOnly := Options.NoReadOnly;
    Scanner.mustBeClassPointers := Options.ClassPointers;
    Scanner.acceptNonModuleClasses := Options.AcceptNonModuleClasses;
    Scanner.useStacks := Options.UseStacks;
    Scanner.stacksAsStaticOnly := Options.StacksOnly;
    Scanner.threadstacks := Options.ThreadStacks;
    Scanner.stacksize := Options.StackSize;
    Scanner.unalligned := Options.Unaligned;
    Scanner.staticonly := Options.StaticOnly;
    Scanner.noLoop := Options.NoLoop;
    Scanner.LimitToMaxOffsetsPerNode := Options.LimitOffsetsPerNode;
    Scanner.MaxOffsetsPerNode := Options.MaxOffsetsPerNode;
    Scanner.includeSystemModules := Options.IncludeSystemModules;
    Scanner.mustStartWithBase := Options.MustStartWithBase;
    Scanner.BaseStart := Options.BaseStart;
    Scanner.BaseStop := Options.BaseStop;
    Scanner.onlyOneStaticInPath := Options.OnlyOneStatic;
    Scanner.scanPagedMemoryOnly := Options.ResidentOnly;
    Scanner.useHeapData := Options.UseHeapData;
    Scanner.useOnlyHeapData := Options.HeapOnly;
    Scanner.mustEndWithSpecificOffset := False;
    Scanner.findValueInsteadOfAddress := False;

    StartedAt := GetTickCount64;
    Scanner.Start;
    ScannerStarted := True;
    while (not Completion.Done) and (not Scanner.Finished) do
    begin
      CheckSynchronize(10);
      Application.ProcessMessages;
      if Scanner.totalpathsevaluated > PathsEvaluated then
        PathsEvaluated := Scanner.totalpathsevaluated;
      if (not Completion.Done) and (not Scanner.Finished) and
        (not TimedOut) and (Options.TimeoutMs > 0) and
        ((GetTickCount64 - StartedAt) >= Options.TimeoutMs) then
      begin
        TimedOut := True;
        Scanner.Terminate;
      end;
      if (not Completion.Done) and (not Scanner.Finished) and
        (not Cancelled) and CeCliCancelled then
      begin
        Cancelled := True;
        Scanner.Terminate;
      end;
      Sleep(10);
    end;
    Scanner.WaitFor;
    if not Completion.Done then
      raise Exception.Create('pointer scanner exited without a completion event');
    if TimedOut then
      raise Exception.CreateFmt('pointer scan timed out after %d ms',
        [Options.TimeoutMs]);
    if Cancelled then
      raise Exception.Create('pointer scan cancelled');
    if Scanner.hasError then
      raise Exception.Create(Scanner.errorString);
    // CE 7.5.1 reports AHasError=True on the normal reverse-scan callback.
    if Completion.HasError and (Completion.ErrorText <> '') then
      raise Exception.Create(Completion.ErrorText);

    Reader := TPointerscanresultReader.Create(UTF8Decode(OutputFile));
    TotalCount := Reader.Count;
    if Scanner.totalpathsevaluated > PathsEvaluated then
      PathsEvaluated := Scanner.totalpathsevaluated;
    PointersIndexed := Scanner.getPointerlistHandlerCount;
    if Reader.Count < QWord(Options.ResultLimit) then
      Returned := Integer(Reader.Count)
    else
      Returned := Options.ResultLimit;

    SetLength(Paths, Returned);
    for I := 0 to Returned - 1 do
    begin
      PointsTo := 0;
      PointerResult := Reader.getPointer(I, PointsTo);
      if PointerResult = nil then
        raise Exception.Create('failed to read pointer result ' + IntToStr(I));
      ModuleBase := Reader.getModuleBase(PointerResult^.modulenr);
      BaseAddress := PtrUInt(Int64(ModuleBase) + PointerResult^.moduleoffset);
      Paths[I].ModuleName := Reader.getModulename(PointerResult^.modulenr);
      Paths[I].ModuleBase := HexAddress(ModuleBase);
      Paths[I].ModuleOffset := PointerResult^.moduleoffset;
      Paths[I].BaseAddress := HexAddress(BaseAddress);
      Paths[I].PointsTo := HexAddress(PointsTo);
      SetLength(Paths[I].Offsets, PointerResult^.offsetcount);
      for J := 0 to PointerResult^.offsetcount - 1 do
        Paths[I].Offsets[J] := PointerResult^.offsets[J];
    end;
  except
    on E: Exception do
    begin
      Failed := True;
      ErrorText := E.Message;
    end;
  end;

  Reader.Free;
  if (Scanner <> nil) and not ScannerStarted then
  begin
    Scanner.Terminate;
    Scanner.Start;
  end;
  Scanner.Free;
  Completion.Free;
  ProgressLabel.Free;
  Progress.Free;
  ExistingFiles.Free;
  if Failed then
  begin
    if ErrorText = '' then
      ErrorText := 'pointer scan failed without an error message';
    raise Exception.Create(ErrorText);
  end
  else
  begin
    Data.OutputFile := OutputFile;
    Data.Count := TotalCount;
    Data.Returned := Returned;
    Data.PathsEvaluated := PathsEvaluated;
    Data.PointersIndexed := PointersIndexed;
    Data.MaxLevel := Options.MaxLevel;
    Data.MaxOffset := Options.MaxOffset;
    Data.Paths := Paths;
  end;
end;

function ReadUtf8File(const FileName: string): RawByteString;
var
  Handle: THandle;
  Stream: THandleStream;
begin
  Handle := FileOpenUTF8(FileName, fmOpenRead or fmShareDenyNone);
  if Handle = InvalidHandle then
    raise Exception.CreateFmt('Cannot open Lua file: %s', [FileName]);

  Stream := THandleStream.Create(Handle);
  try
    SetLength(Result, Stream.Size);
    if Stream.Size > 0 then
      Stream.ReadBuffer(Result[1], Stream.Size);
    if (Length(Result) >= 3) and (Byte(Result[1]) = $EF) and
      (Byte(Result[2]) = $BB) and (Byte(Result[3]) = $BF) then
      Delete(Result, 1, 3);
  finally
    Stream.Free;
    FileClose(Handle);
  end;
end;

function LuaQuote(const Value: string): string;
begin
  Result := StringReplace(Value, '\', '\\', [rfReplaceAll]);
  Result := StringReplace(Result, '"', '\"', [rfReplaceAll]);
  Result := StringReplace(Result, #8, '\b', [rfReplaceAll]);
  Result := StringReplace(Result, #12, '\f', [rfReplaceAll]);
  Result := StringReplace(Result, #13, '\r', [rfReplaceAll]);
  Result := StringReplace(Result, #10, '\n', [rfReplaceAll]);
  Result := StringReplace(Result, #9, '\t', [rfReplaceAll]);
  Result := '"' + Result + '"';
end;

function StripUtf8Bom(const Value: string): string;
begin
  Result := Value;
  if (Length(Result) >= 3) and (Byte(Result[1]) = $EF) and
    (Byte(Result[2]) = $BB) and (Byte(Result[3]) = $BF) then
    Delete(Result, 1, 3);
end;

function JsonQuote(const Value: string): string;
var
  I, Code: Integer;
begin
  Result := '"';
  for I := 1 to Length(Value) do
  begin
    Code := Ord(Value[I]);
    case Code of
      8: Result := Result + '\b';
      9: Result := Result + '\t';
      10: Result := Result + '\n';
      12: Result := Result + '\f';
      13: Result := Result + '\r';
      34: Result := Result + '\"';
      92: Result := Result + '\\';
      0..7, 11, 14..31: Result := Result + '\u00' + IntToHex(Code, 2);
    else
      Result := Result + Value[I];
    end;
  end;
  Result := Result + '"';
end;

function CliOption(const Name: string; out Found: Boolean): string;
var
  I: Integer;
  Value, Prefix: string;
begin
  Found := False;
  Result := '';
  Prefix := Name + '=';
  for I := 3 to CliParamCount do
  begin
    Value := CliParamStr(I);
    if Value = Name then
    begin
      Found := True;
      if (I < CliParamCount) and
        (Copy(CliParamStr(I + 1), 1, 2) <> '--') then
        Result := CliParamStr(I + 1);
      Exit;
    end;
    if Copy(Value, 1, Length(Prefix)) = Prefix then
    begin
      Found := True;
      Result := Copy(Value, Length(Prefix) + 1, MaxInt);
      Exit;
    end;
  end;
end;

function RequiredCliOption(const Name: string): string;
var
  Found: Boolean;
begin
  Result := CliOption(Name, Found);
  if (not Found) or (Result = '') then
    raise Exception.Create(Name + ' is required');
end;

function HasCliFlag(const Name: string): Boolean;
var
  I: Integer;
begin
  Result := False;
  for I := 3 to CliParamCount do
    if CliParamStr(I) = Name then
      Exit(True);
end;

function ParseCliInteger(const Value, Name: string; MinValue,
  MaxValue: Int64): Int64;
var
  NumberText: string;
begin
  NumberText := Trim(Value);
  if CompareText(Copy(NumberText, 1, 2), '0x') = 0 then
    NumberText := '$' + Copy(NumberText, 3, MaxInt);
  if not TryStrToInt64(NumberText, Result) then
    raise Exception.Create('invalid integer for ' + Name + ': ' + Value);
  if (Result < MinValue) or (Result > MaxValue) then
    raise Exception.CreateFmt('%s must be between %d and %d',
      [Name, MinValue, MaxValue]);
end;

function CliInteger(const Name: string; DefaultValue, MinValue,
  MaxValue: Int64): Int64;
var
  Found: Boolean;
  Value: string;
begin
  Value := CliOption(Name, Found);
  if not Found then
    Exit(DefaultValue);
  if Value = '' then
    raise Exception.Create(Name + ' is required');
  Result := ParseCliInteger(Value, Name, MinValue, MaxValue);
end;

function ResolveCliAddress(const Value, Name: string): PtrUInt;
var
  HasError: Boolean;
begin
  HasError := False;
  try
    Result := symhandler.getAddressFromName(Value, True, HasError);
  except
    on E: Exception do
      raise Exception.Create('cannot resolve ' + Name + ': ' + Value +
        ' (' + E.Message + ')');
  end;
  if HasError then
    raise Exception.Create('cannot resolve ' + Name + ': ' + Value);
end;

function OptionalCliAddress(const Name: string; DefaultValue: PtrUInt): PtrUInt;
var
  Found: Boolean;
  Value: string;
begin
  Value := CliOption(Name, Found);
  if not Found then
    Exit(DefaultValue);
  if Value = '' then
    raise Exception.Create(Name + ' is required');
  Result := ResolveCliAddress(Value, Name);
end;

function PointerScanJson(const Data: TCliPointerScanData): string;
var
  I, J: Integer;
begin
  Result := '{"ok":true,"data":{"output":' + JsonQuote(Data.OutputFile) +
    ',"count":' + UIntToStr(Data.Count) + ',"returned":' +
    IntToStr(Data.Returned) + ',"paths_evaluated":' +
    UIntToStr(Data.PathsEvaluated) + ',"pointers_indexed":' +
    UIntToStr(Data.PointersIndexed) + ',"max_level":' +
    IntToStr(Data.MaxLevel) + ',"max_offset":' + IntToStr(Data.MaxOffset) +
    ',"results":[';
  for I := 0 to Length(Data.Paths) - 1 do
  begin
    if I > 0 then
      Result := Result + ',';
    Result := Result + '{"module":' + JsonQuote(Data.Paths[I].ModuleName) +
      ',"module_base":' + JsonQuote(Data.Paths[I].ModuleBase) +
      ',"module_offset":' + IntToStr(Data.Paths[I].ModuleOffset) +
      ',"base_address":' + JsonQuote(Data.Paths[I].BaseAddress) +
      ',"points_to":' + JsonQuote(Data.Paths[I].PointsTo) +
      ',"offset_count":' + IntToStr(Length(Data.Paths[I].Offsets)) +
      ',"offsets":[';
    for J := 0 to Length(Data.Paths[I].Offsets) - 1 do
    begin
      if J > 0 then
        Result := Result + ',';
      Result := Result + IntToStr(Data.Paths[I].Offsets[J]);
    end;
    Result := Result + ']}';
  end;
  Result := Result + ']}}';
end;

function RunNativePointerScan(Output: TStrings): Integer;
var
  Options: TCliPointerScanOptions;
  Data: TCliPointerScanData;
  PidValue: Int64;
  Pid: DWORD;
  ProcessName, Value: string;
  HasPid, HasProcess: Boolean;
  OpenError: DWORD;
  OpenErrorText, RequestedAccess: string;
begin
  try
    Options := Default(TCliPointerScanOptions);
    Value := CliOption('--pid', HasPid);
    ProcessName := CliOption('--process', HasProcess);
    if HasPid and HasProcess then
      raise Exception.Create('use either --pid or --process, not both');
    if HasPid then
    begin
      if Value = '' then
        raise Exception.Create('--pid is required');
      PidValue := ParseCliInteger(Value, '--pid', 1, High(DWord));
      Pid := DWORD(PidValue);
    end
    else if HasProcess then
    begin
      if ProcessName = '' then
        raise Exception.Create('--process is required');
      Pid := ce_getProcessIDFromProcessName(PChar(ProcessName));
      if Pid = 0 then
        raise Exception.Create('process not found: ' + ProcessName);
    end
    else
      raise Exception.Create('target required: use --pid <id> or --process <name>');

    if CliReadOnly then RequestedAccess := 'QUERY_LIMITED_INFORMATION|VM_READ'
    else RequestedAccess := 'ALL_ACCESS';
    if not OpenCeCliProcess(Pid, CliReadOnly, OpenError, OpenErrorText) then
    begin
      WriteLn('{"ok":false,"error":' + JsonQuote(OpenErrorText) +
        ',"stage":"OpenProcess","win32Error":' + UIntToStr(OpenError) +
        ',"requestedAccess":' + JsonQuote(RequestedAccess) + ',"process":' +
        JsonQuote(UIntToStr(Pid)) + '}');
      Flush(System.Output);
      Exit(1);
    end;

    Options.Address := ResolveCliAddress(RequiredCliOption('--address'),
      '--address');
    Options.OutputFile := RequiredCliOption('--output');
    Options.MaxLevel := Integer(CliInteger('--max-level', 5, 1, 32));
    Options.MaxOffset := Integer(CliInteger('--max-offset', 2048, 1,
      High(Integer)));
    Options.ResultLimit := Integer(CliInteger('--limit', 100, 0,
      High(Integer)));
    Options.MaxResults := QWord(CliInteger('--max-results', 100000, 1,
      High(Int64)));
    Options.MaxTime := QWord(CliInteger('--max-time', 0, 0, High(Int64)));
    Options.TimeoutMs := QWord(CliInteger('--timeout-ms',
      Int64(Options.MaxTime) * 1000, 0, High(Int64)));
    Options.ThreadCount := Integer(CliInteger('--threads', GetCPUCount, 1, 256));
    Options.ThreadStacks := Integer(CliInteger('--thread-stacks', 0, 0,
      High(Integer)));
    Options.StackSize := Integer(CliInteger('--stack-size', 0, 0,
      High(Integer)));
    Options.MaxOffsetsPerNode := Integer(CliInteger('--max-offsets-per-node',
      3, 1, High(Word)));
    Options.StartAddress := OptionalCliAddress('--start', 0);
    Options.StopAddress := OptionalCliAddress('--stop', PtrUInt(High(Int64)));
    Options.BaseStart := OptionalCliAddress('--base-start', 0);
    Options.BaseStop := OptionalCliAddress('--base-stop', PtrUInt(High(Int64)));
    Options.NegativeOffsets := HasCliFlag('--negative-offsets');
    Options.Compressed := not HasCliFlag('--uncompressed');
    Options.NoReadOnly := HasCliFlag('--no-read-only');
    Options.ClassPointers := HasCliFlag('--class-pointers');
    Options.AcceptNonModuleClasses := HasCliFlag('--accept-non-module-classes');
    Options.UseStacks := HasCliFlag('--use-stacks');
    Options.StacksOnly := HasCliFlag('--stacks-only');
    Options.Unaligned := HasCliFlag('--unaligned');
    Options.StaticOnly := not HasCliFlag('--allow-nonstatic');
    Options.NoLoop := not HasCliFlag('--allow-loops');
    Options.LimitOffsetsPerNode :=
      not HasCliFlag('--unlimited-offsets-per-node');
    Options.IncludeSystemModules := HasCliFlag('--include-system-modules');
    Options.MustStartWithBase := HasCliFlag('--must-start-with-base');
    Options.OnlyOneStatic := HasCliFlag('--only-one-static');
    Options.ResidentOnly := HasCliFlag('--resident-only');
    Options.UseHeapData := HasCliFlag('--use-heap-data');
    Options.HeapOnly := HasCliFlag('--heap-only');

    PerformPointerScan(Options, Data);
    WriteLn(PointerScanJson(Data));
    Flush(System.Output);
    Result := 0;
  except
    on E: Exception do
    begin
      WriteLn('{"ok":false,"error":' + JsonQuote(E.Message) + '}');
      Flush(System.Output);
      Result := 1;
    end;
  end;
end;

function BuildArgTable: string;
var
  I: Integer;
begin
  Result := 'CECLI_ARGV={}' + LineEnding + 'CECLI_READ_ONLY=' +
    LowerCase(BoolToStr(CliReadOnly, True));
  for I := 0 to CliParamCount do
    Result := Result + LineEnding + 'CECLI_ARGV[' + IntToStr(I) + ']=' +
      LuaQuote(CliParamStr(I));
end;

function ExecuteLua(const Script: RawByteString; Output: TStrings): Integer;
var
  ErrorText: string;
begin
  Result := lauxlib.luaL_loadstring(LuaVM, PChar(Script));
  if Result = 0 then
    Result := lua.lua_pcall(LuaVM, 0, LUA_MULTRET, 0);
  if Result <> 0 then
  begin
    ErrorText := Lua_ToString(LuaVM, -1);
    lua_pop(LuaVM, 1);
    WriteLn('{"ok":false,"error":' + JsonQuote(ErrorText) + '}');
    System.Flush(System.Output);
    lua_settop(LuaVM, 0);
    Exit(1);
  end;

  lua_getglobal(LuaVM, 'CECLI_EXIT_CODE');
  if lua_isnumber(LuaVM, -1) then
    Result := lua_tointeger(LuaVM, -1)
  else
    Result := 0;
  lua_pop(LuaVM, 1);
  lua_settop(LuaVM, 0);
end;

procedure EmitOutput(Lines: TStrings);
var
  I: Integer;
begin
  for I := 0 to Lines.Count - 1 do
    WriteLn(Lines[I]);
  System.Flush(System.Output);
  Lines.Clear;
end;

function LuaGlobalBoolean(const Name: PChar): Boolean;
begin
  lua_getglobal(LuaVM, Name);
  Result := lua_toboolean(LuaVM, -1);
  lua_pop(LuaVM, 1);
end;

procedure ReadNormalizedArguments;
var
  I, Count: Integer;
begin
  CliReadOnly := LuaGlobalBoolean('CECLI_READ_ONLY');
  lua_getglobal(LuaVM, 'CECLI_ARGV');
  Count := lua_objlen(LuaVM, -1);
  SetLength(CliArguments, Count + 1);
  for I := 0 to Count do
  begin
    lua_rawgeti(LuaVM, -1, I);
    CliArguments[I] := Lua_ToString(LuaVM, -1);
    lua_pop(LuaVM, 1);
  end;
  lua_pop(LuaVM, 1);
end;

function IsCancelRequest(const Line: string): Boolean;
var
  Value: TJSONData;
begin
  Result := False;
  Value := nil;
  try
    Value := GetJSON(Line);
    if Value.JSONType = jtObject then
      Result := SameText(TJSONObject(Value).Get('op', ''), 'cancel');
  except
    Result := False;
  end;
  Value.Free;
end;

constructor TCliInputThread.Create;
begin
  inherited Create(True);
  FreeOnTerminate := False;
  FLines := TStringList.Create;
  InitCriticalSection(FLock);
  FFinished := 0;
end;

destructor TCliInputThread.Destroy;
begin
  DoneCriticalSection(FLock);
  FLines.Free;
  inherited Destroy;
end;

procedure TCliInputThread.Execute;
var
  Line: string;
begin
  try
    while (not Terminated) and (not EOF(Input)) do
    begin
      ReadLn(Line);
      Line := StripUtf8Bom(Line);
      if Trim(Line) = '' then Continue;
      if IsCancelRequest(Line) then RequestCeCliCancellation;
      EnterCriticalSection(FLock);
      try
        FLines.Add(Line);
      finally
        LeaveCriticalSection(FLock);
      end;
    end;
  finally
    InterlockedExchange(FFinished, 1);
  end;
end;

function TCliInputThread.TryTakeLine(out Line: string): Boolean;
begin
  Result := False;
  Line := '';
  EnterCriticalSection(FLock);
  try
    if FLines.Count > 0 then
    begin
      Line := FLines[0];
      FLines.Delete(0);
      Result := True;
    end;
  finally
    LeaveCriticalSection(FLock);
  end;
end;

function TCliInputThread.InputFinished: Boolean;
begin
  Result := InterlockedCompareExchange(FFinished, 0, 0) <> 0;
end;

function RunSession(Output: TStringList): Integer;
var
  Line: string;
  Script: RawByteString;
  Reader: TCliInputThread;
begin
  Script := 'CECLI_API=dofile(' + LuaQuote(ExtractFilePath(Application.ExeName) +
    'cli' + PathDelim + 'api_protocol.lua') + ')';
  Result := ExecuteLua(Script, Output);
  EmitOutput(Output);
  if Result <> 0 then
    Exit;

  Result := 0;
  Reader := TCliInputThread.Create;
  Reader.Start;
  try
    while True do
    begin
      if Reader.TryTakeLine(Line) then
      begin
        Script := 'CECLI_EXIT_CODE=nil; CECLI_SESSION_HANDLE(' + LuaQuote(Line) + ')';
        Result := ExecuteLua(Script, Output);
        EmitOutput(Output);
        if LuaGlobalBoolean('CECLI_SESSION_CLOSE') then Break;
      end
      else if Reader.InputFinished then Break;
      CheckSynchronize(5);
      Application.ProcessMessages;
    end;
  finally
    Reader.Terminate;
    if Reader.InputFinished then
    begin
      Reader.WaitFor;
      Reader.Free;
    end;
    DetachIfPossible;
  end;
end;

function RunCli: Integer;
var
  Script: RawByteString;
  Output: TCliOutput;
  OldOutput: TStrings;
  Command: string;
begin
  SetTextCodePage(System.Input, CP_UTF8);
  SetTextCodePage(System.Output, CP_UTF8);
  SetTextCodePage(System.ErrOutput, CP_UTF8);
  EnsureKernelBridge;
  LoadCliArguments;
  CliReadOnly := False;
  RegisterCeCliNative;
  Output := TCliOutput.Create;
  OldOutput := lua_oldprintoutput;
  try
    lua_setPrintOutput(Output);
    try
      Result := ExecuteLua(BuildArgTable + LineEnding + 'dofile(' +
        LuaQuote(ExtractFilePath(Application.ExeName) + 'cli' + PathDelim +
        'command_schema.lua') + ').prepare(CECLI_ARGV)', Output);
      if (Result <> 0) or LuaGlobalBoolean('CECLI_ARGUMENTS_DONE') then
      begin
        EmitOutput(Output);
        Exit;
      end;
      ReadNormalizedArguments;
      Script := BuildArgTable + LineEnding;
      if CliParamCount = 0 then
        Script := Script + ReadUtf8File(ExtractFilePath(Application.ExeName) +
          'cli' + PathDelim + 'commands.lua')
      else
      begin
        Command := LowerCase(CliParamStr(1));
        if CliReadOnly and ((Command = 'session') or (Command = 'lua') or
          (Command = 'lua-file') or (Command = 'lua-stdin')) then
          raise Exception.Create('--read-only does not permit persistent sessions or raw Lua commands');
        if Command = 'session' then
        begin
          Result := RunSession(Output);
          Exit;
        end
        else if (Command = 'pointer') and (CliParamCount >= 2) and
          (LowerCase(CliParamStr(2)) = 'scan') then
        begin
          Result := RunNativePointerScan(Output);
          EmitOutput(Output);
          Exit;
        end
        else if Command = 'lua' then
        begin
          Output.Streaming := True;
          if CliParamCount < 2 then
            raise Exception.Create('lua requires an inline script');
          Script := Script + CliParamStr(2);
        end
        else if Command = 'lua-file' then
        begin
          Output.Streaming := True;
          if CliParamCount < 2 then
            raise Exception.Create('lua-file requires a UTF-8 file path');
          Script := Script + ReadUtf8File(CliParamStr(2));
        end
        else if Command = 'lua-stdin' then
        begin
          Output.Streaming := True;
          while not EOF(Input) do
          begin
            ReadLn(Command);
            Command := StripUtf8Bom(Command);
            Script := Script + Command + LineEnding;
          end;
        end
        else
          Script := Script + ReadUtf8File(ExtractFilePath(Application.ExeName) +
            'cli' + PathDelim + 'commands.lua');
      end;

      Result := ExecuteLua(Script, Output);
    except
      on E: Exception do
      begin
        WriteLn('{"ok":false,"error":' + JsonQuote(E.Message) + '}');
        System.Flush(System.Output);
        Result := 1;
      end;
    end;

    EmitOutput(Output);
  finally
    lua_setPrintOutput(OldOutput);
    Output.Free;
  end;
end;

end.
