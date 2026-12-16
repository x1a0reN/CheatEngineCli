unit CeCliNative;

{$mode delphi}{$H+}

interface

procedure RegisterCeCliNative;
procedure ResetCeCliCancellation;
procedure RequestCeCliCancellation;
function CeCliCancelled: Boolean;
function OpenCeCliProcess(ProcessId: DWORD; ReadOnly: Boolean;
  out ErrorCode: DWORD; out ErrorText: string): Boolean;
function OpenCeCliReadOnlyProcess(ProcessId: DWORD; out ErrorCode: DWORD;
  out ErrorText: string): Boolean;

implementation

uses
  Classes, SysUtils, Windows, LazUTF8, LazFileUtils, lua, lauxlib, LuaHandler,
  ProcessHandlerUnit, symbolhandler, NewKernelHandler, CEFuncProc;

const
  CliReadAccess = PROCESS_QUERY_LIMITED_INFORMATION or PROCESS_VM_READ;
  ImageScnMemExecute = $20000000;
  ImageScnMemRead = $40000000;
  ImageScnMemWrite = $80000000;
  CliSnapModule = $00000008;
  CliSnapModule32 = $00000010;
  InvalidHandle = THandle(-1);

type
  TQueryFullProcessImageNameW = function(Process: THandle; Flags: DWORD;
    Name: PWideChar; var Size: DWORD): BOOL; stdcall;
  TIsWow64Process2 = function(Process: THandle; var ProcessMachine,
    NativeMachine: Word): BOOL; stdcall;

  TCliModuleEntry32W = record
    dwSize, th32ModuleID, th32ProcessID, GlblcntUsage, ProccntUsage: DWORD;
    modBaseAddr: PByte;
    modBaseSize: DWORD;
    hModule: HMODULE;
    szModule: array[0..255] of WideChar;
    szExePath: array[0..MAX_PATH - 1] of WideChar;
  end;

  TCliSection = record
    Name: string;
    Rva, VirtualSize, RawSize, Characteristics: DWORD;
  end;

  TCliModule = record
    Name, Path: string;
    Base: PtrUInt;
    ToolhelpSize, Timestamp, SizeOfImage: DWORD;
    Machine: Word;
    Sections: array of TCliSection;
  end;

var
  CancelRequested: LongInt;
  CancelEvent: THandle;

function CliModule32FirstW(Snapshot: THandle; var Entry: TCliModuleEntry32W): BOOL;
  stdcall; external 'kernel32.dll' name 'Module32FirstW';
function CliModule32NextW(Snapshot: THandle; var Entry: TCliModuleEntry32W): BOOL;
  stdcall; external 'kernel32.dll' name 'Module32NextW';

function PipeIoStage(WriteOperation: Boolean; const Suffix: string): string;
begin
  if WriteOperation then Result := 'PipeWrite' + Suffix
  else Result := 'PipeRead' + Suffix;
end;

function RemainingIoTimeout(StartedAt: QWord; TimeoutMs: DWORD): DWORD;
var
  Elapsed: QWord;
begin
  Elapsed := GetTickCount64 - StartedAt;
  if Elapsed >= TimeoutMs then Exit(0);
  Result := DWORD(QWord(TimeoutMs) - Elapsed);
end;

function TransferPipeFrame(Pipe: THandle; WriteOperation: Boolean;
  Buffer: Pointer; Size: DWORD; StartedAt: QWord; TimeoutMs: DWORD;
  out Stage: string; out ErrorCode: DWORD): Boolean;
var
  Operation: OVERLAPPED;
  OperationEvent: THandle;
  WaitHandles: array[0..1] of THandle;
  WaitResult, WaitMs, Transferred, Completed, Code: DWORD;
  StartedOperation: BOOL;
begin
  Result := False;
  Completed := 0;
  Stage := '';
  ErrorCode := ERROR_SUCCESS;
  while Completed < Size do
  begin
    if CeCliCancelled then
    begin
      Stage := 'Cancelled';
      ErrorCode := ERROR_OPERATION_ABORTED;
      Exit;
    end;
    OperationEvent := CreateEvent(nil, True, False, nil);
    if OperationEvent = 0 then
    begin
      Stage := PipeIoStage(WriteOperation, '');
      ErrorCode := GetLastError;
      Exit;
    end;
    FillChar(Operation, SizeOf(Operation), 0);
    Operation.hEvent := OperationEvent;
    Transferred := 0;
    if WriteOperation then
      StartedOperation := WriteFile(Pipe, PByte(PtrUInt(Buffer) + Completed)^,
        Size - Completed, Transferred, @Operation)
    else
      StartedOperation := ReadFile(Pipe, PByte(PtrUInt(Buffer) + Completed)^,
        Size - Completed, Transferred, @Operation);
    if not StartedOperation then
    begin
      Code := GetLastError;
      if Code <> ERROR_IO_PENDING then
      begin
        CloseHandle(OperationEvent);
        Stage := PipeIoStage(WriteOperation, '');
        ErrorCode := Code;
        Exit;
      end;
      WaitMs := RemainingIoTimeout(StartedAt, TimeoutMs);
      WaitHandles[0] := CancelEvent;
      WaitHandles[1] := OperationEvent;
      WaitResult := WaitForMultipleObjects(2, @WaitHandles[0], False, WaitMs);
      if (WaitResult = WAIT_OBJECT_0) or (WaitResult = WAIT_TIMEOUT) then
      begin
        CancelIoEx(Pipe, @Operation);
        WaitForSingleObject(OperationEvent, INFINITE);
        CloseHandle(OperationEvent);
        if WaitResult = WAIT_OBJECT_0 then
        begin
          Stage := 'Cancelled';
          ErrorCode := ERROR_OPERATION_ABORTED;
        end
        else
        begin
          Stage := PipeIoStage(WriteOperation, 'Timeout');
          ErrorCode := ERROR_TIMEOUT;
        end;
        Exit;
      end;
      if WaitResult <> WAIT_OBJECT_0 + 1 then
      begin
        if WaitResult = WAIT_FAILED then Code := GetLastError
        else Code := ERROR_GEN_FAILURE;
        CancelIoEx(Pipe, @Operation);
        WaitForSingleObject(OperationEvent, INFINITE);
        CloseHandle(OperationEvent);
        Stage := PipeIoStage(WriteOperation, 'Wait');
        ErrorCode := Code;
        Exit;
      end;
      if not GetOverlappedResult(Pipe, Operation, Transferred, False) then
      begin
        Code := GetLastError;
        CloseHandle(OperationEvent);
        Stage := PipeIoStage(WriteOperation, '');
        ErrorCode := Code;
        Exit;
      end;
    end;
    CloseHandle(OperationEvent);
    if Transferred = 0 then
    begin
      Stage := PipeIoStage(WriteOperation, '');
      ErrorCode := ERROR_BROKEN_PIPE;
      Exit;
    end;
    Inc(Completed, Transferred);
  end;
  Result := True;
end;

procedure PushPipeFailure(L: PLua_State; const Stage: string; ErrorCode: DWORD);
begin
  lua_pushnil(L);
  lua_pushstring(L, PChar(Stage));
  lua_pushinteger(L, ErrorCode);
end;

function LuaPipeWriteFrame(L: PLua_State): Integer; cdecl;
var
  Pipe: THandle;
  Payload: string;
  FrameLength, MaxFrameBytes, TimeoutMs, ErrorCode: DWORD;
  StartedAt: QWord;
  Stage: string;
begin
  Result := 3;
  Pipe := THandle(PtrUInt(lua_tointeger(L, 1)));
  Payload := Lua_ToString(L, 2);
  MaxFrameBytes := DWORD(lua_tointeger(L, 3));
  TimeoutMs := DWORD(lua_tointeger(L, 4));
  if (CancelEvent = 0) or (Pipe = 0) or (Pipe = InvalidHandle) or
    (Payload = '') or (Length(Payload) > MaxFrameBytes) or
    (MaxFrameBytes > 16 * 1024 * 1024) or (TimeoutMs = 0) or
    (TimeoutMs > 10 * 60 * 1000) then
  begin
    PushPipeFailure(L, 'PipeArguments', ERROR_INVALID_PARAMETER);
    Exit;
  end;
  FrameLength := Length(Payload);
  StartedAt := GetTickCount64;
  if not TransferPipeFrame(Pipe, True, @FrameLength, SizeOf(FrameLength),
    StartedAt, TimeoutMs, Stage, ErrorCode) or
    not TransferPipeFrame(Pipe, True, @Payload[1], FrameLength,
    StartedAt, TimeoutMs, Stage, ErrorCode) then
  begin
    PushPipeFailure(L, Stage, ErrorCode);
    Exit;
  end;
  lua_pushboolean(L, True);
  Result := 1;
end;

function LuaPipeReadFrame(L: PLua_State): Integer; cdecl;
var
  Pipe: THandle;
  Payload: string;
  FrameLength, MaxFrameBytes, TimeoutMs, ErrorCode: DWORD;
  StartedAt: QWord;
  Stage: string;
begin
  Result := 3;
  Pipe := THandle(PtrUInt(lua_tointeger(L, 1)));
  MaxFrameBytes := DWORD(lua_tointeger(L, 2));
  TimeoutMs := DWORD(lua_tointeger(L, 3));
  if (CancelEvent = 0) or (Pipe = 0) or (Pipe = InvalidHandle) or
    (MaxFrameBytes = 0) or (MaxFrameBytes > 16 * 1024 * 1024) or
    (TimeoutMs = 0) or (TimeoutMs > 10 * 60 * 1000) then
  begin
    PushPipeFailure(L, 'PipeArguments', ERROR_INVALID_PARAMETER);
    Exit;
  end;
  FrameLength := 0;
  StartedAt := GetTickCount64;
  if not TransferPipeFrame(Pipe, False, @FrameLength, SizeOf(FrameLength),
    StartedAt, TimeoutMs, Stage, ErrorCode) then
  begin
    PushPipeFailure(L, Stage, ErrorCode);
    Exit;
  end;
  if (FrameLength = 0) or (FrameLength > MaxFrameBytes) then
  begin
    PushPipeFailure(L, 'BridgeFrame', ERROR_BAD_LENGTH);
    Exit;
  end;
  SetLength(Payload, FrameLength);
  if not TransferPipeFrame(Pipe, False, @Payload[1], FrameLength,
    StartedAt, TimeoutMs, Stage, ErrorCode) then
  begin
    PushPipeFailure(L, Stage, ErrorCode);
    Exit;
  end;
  lua_pushlstring(L, PChar(Payload), FrameLength);
  Result := 1;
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

function JsonQuoteWide(const Value: UnicodeString): string;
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
      32..33, 35..91, 93..126: Result := Result + Chr(Code);
    else
      Result := Result + '\u' + IntToHex(Code, 4);
    end;
  end;
  Result := Result + '"';
end;

function HexAddress(Value: PtrUInt): string;
begin
  Result := '0x' + IntToHex(QWord(Value), 1);
end;

function Win32ErrorJson(const Stage, MessageText, RequestedAccess,
  ProcessText: string; ErrorCode: DWORD): string;
begin
  Result := '{"ok":false,"stage":' + JsonQuote(Stage) + ',"message":' +
    JsonQuote(MessageText) + ',"win32Error":' + UIntToStr(ErrorCode) +
    ',"requestedAccess":' + JsonQuote(RequestedAccess) + ',"process":' +
    JsonQuote(ProcessText) + '}';
end;

procedure PushJson(L: PLua_State; const Value: string);
begin
  lua_pushlstring(L, PChar(Value), Length(Value));
end;

function ReadWordLE(const Data: array of Byte; Offset: Integer): Word;
begin
  Result := Word(Data[Offset]) or (Word(Data[Offset + 1]) shl 8);
end;

function ReadDwordLE(const Data: array of Byte; Offset: Integer): DWORD;
begin
  Result := DWORD(Data[Offset]) or (DWORD(Data[Offset + 1]) shl 8) or
    (DWORD(Data[Offset + 2]) shl 16) or (DWORD(Data[Offset + 3]) shl 24);
end;

function ReadRemote(Process: THandle; Address: PtrUInt; Buffer: Pointer;
  Size: SIZE_T; out ErrorCode: DWORD): Boolean;
var
  ReadCount: SIZE_T;
begin
  ReadCount := 0;
  Result := Windows.ReadProcessMemory(Process, Pointer(Address), Buffer, Size,
    ReadCount) and (ReadCount = Size);
  if Result then
    ErrorCode := ERROR_SUCCESS
  else
    ErrorCode := GetLastError;
end;

function ReadRemotePe(Process: THandle; var ModuleInfo: TCliModule;
  out ErrorCode: DWORD): Boolean;
var
  DosHeader: array[0..63] of Byte;
  NtHeader: array[0..23] of Byte;
  OptionalHeader: array[0..63] of Byte;
  SectionHeader: array[0..39] of Byte;
  NtOffset, SectionOffset: DWORD;
  I, J, SectionCount: Integer;
  SectionName: RawByteString;
begin
  Result := False;
  if not ReadRemote(Process, ModuleInfo.Base, @DosHeader[0], SizeOf(DosHeader),
    ErrorCode) then Exit;
  if (DosHeader[0] <> Ord('M')) or (DosHeader[1] <> Ord('Z')) then
  begin
    ErrorCode := ERROR_BAD_EXE_FORMAT;
    Exit;
  end;
  NtOffset := ReadDwordLE(DosHeader, $3c);
  if (NtOffset < SizeOf(DosHeader)) or (NtOffset > $1000000) then
  begin
    ErrorCode := ERROR_BAD_EXE_FORMAT;
    Exit;
  end;
  if not ReadRemote(Process, ModuleInfo.Base + NtOffset, @NtHeader[0],
    SizeOf(NtHeader), ErrorCode) then Exit;
  if (NtHeader[0] <> Ord('P')) or (NtHeader[1] <> Ord('E')) or
    (NtHeader[2] <> 0) or (NtHeader[3] <> 0) then
  begin
    ErrorCode := ERROR_BAD_EXE_FORMAT;
    Exit;
  end;
  SectionCount := ReadWordLE(NtHeader, 6);
  if (SectionCount < 1) or (SectionCount > 96) or
    (ReadWordLE(NtHeader, 20) < SizeOf(OptionalHeader)) then
  begin
    ErrorCode := ERROR_BAD_EXE_FORMAT;
    Exit;
  end;
  if not ReadRemote(Process, ModuleInfo.Base + NtOffset + 24,
    @OptionalHeader[0], SizeOf(OptionalHeader), ErrorCode) then Exit;

  ModuleInfo.Machine := ReadWordLE(NtHeader, 4);
  ModuleInfo.Timestamp := ReadDwordLE(NtHeader, 8);
  ModuleInfo.SizeOfImage := ReadDwordLE(OptionalHeader, 56);
  SectionOffset := NtOffset + 24 + ReadWordLE(NtHeader, 20);
  SetLength(ModuleInfo.Sections, SectionCount);
  for I := 0 to SectionCount - 1 do
  begin
    if not ReadRemote(Process, ModuleInfo.Base + SectionOffset + DWORD(I * 40),
      @SectionHeader[0], SizeOf(SectionHeader), ErrorCode) then Exit;
    SectionName := '';
    for J := 0 to 7 do
    begin
      if SectionHeader[J] = 0 then Break;
      SectionName := SectionName + AnsiChar(SectionHeader[J]);
    end;
    ModuleInfo.Sections[I].Name := string(SectionName);
    ModuleInfo.Sections[I].VirtualSize := ReadDwordLE(SectionHeader, 8);
    ModuleInfo.Sections[I].Rva := ReadDwordLE(SectionHeader, 12);
    ModuleInfo.Sections[I].RawSize := ReadDwordLE(SectionHeader, 16);
    ModuleInfo.Sections[I].Characteristics := ReadDwordLE(SectionHeader, 36);
  end;
  Result := True;
end;

function FindModule(ProcessId: DWORD; Process: THandle; const Query: string;
  out ModuleInfo: TCliModule; out ErrorCode: DWORD): Boolean;
var
  Snapshot: THandle;
  Entry: TModuleEntry32;
  ModuleName, ModulePath, QueryLower: string;
  Found: Boolean;
  SnapshotAttempt: Integer;
begin
  Result := False;
  ErrorCode := ERROR_MOD_NOT_FOUND;
  QueryLower := LowerCase(Query);
  // 模块装卸期间快照可能暂时无效，只在原接口内有界重取。
  for SnapshotAttempt := 1 to 32 do
  begin
    Snapshot := CreateToolhelp32Snapshot(CliSnapModule or CliSnapModule32,
      ProcessId);
    if Snapshot <> InvalidHandle then Break;
    ErrorCode := GetLastError;
    if ErrorCode <> ERROR_BAD_LENGTH then Break;
    if SnapshotAttempt < 32 then Windows.Sleep(1);
  end;
  if Snapshot = InvalidHandle then
  begin
    Exit;
  end;
  try
    FillChar(Entry, SizeOf(Entry), 0);
    Entry.dwSize := SizeOf(Entry);
    Found := Module32First(Snapshot, Entry);
    while Found do
    begin
      ModuleName := SysToUTF8(string(Entry.szModule));
      ModulePath := SysToUTF8(string(Entry.szExePath));
      if (Query = '') or (LowerCase(ModuleName) = QueryLower) or
        (LowerCase(ModulePath) = QueryLower) then
      begin
        ModuleInfo := Default(TCliModule);
        ModuleInfo.Name := ModuleName;
        ModuleInfo.Path := ModulePath;
        ModuleInfo.Base := PtrUInt(Entry.modBaseAddr);
        ModuleInfo.ToolhelpSize := Entry.modBaseSize;
        Exit(ReadRemotePe(Process, ModuleInfo, ErrorCode));
      end;
      Found := Module32Next(Snapshot, Entry);
    end;
  finally
    CloseHandle(Snapshot);
  end;
end;

function ProcessPath(Process: THandle): UnicodeString;
var
  Kernel: HMODULE;
  QueryName: TQueryFullProcessImageNameW;
  Buffer: array[0..32767] of WideChar;
  Size: DWORD;
begin
  Result := '';
  Kernel := GetModuleHandleW('kernel32.dll');
  QueryName := TQueryFullProcessImageNameW(
    GetProcAddress(Kernel, 'QueryFullProcessImageNameW'));
  if not Assigned(QueryName) then Exit;
  Size := Length(Buffer);
  if QueryName(Process, 0, @Buffer[0], Size) then
    SetString(Result, PWideChar(@Buffer[0]), Size);
end;

function WideFileName(const Path: UnicodeString): UnicodeString;
var
  I: Integer;
begin
  for I := Length(Path) downto 1 do
    if (Path[I] = '\') or (Path[I] = '/') then
      Exit(Copy(Path, I + 1, Length(Path) - I));
  Result := Path;
end;

function ProcessArchitecture(Process: THandle): string;
var
  Kernel: HMODULE;
  Wow64Process2: TIsWow64Process2;
  ProcessMachine, NativeMachine: Word;
  Wow64: BOOL;
begin
  Result := 'unknown';
  Kernel := GetModuleHandleW('kernel32.dll');
  Wow64Process2 := TIsWow64Process2(GetProcAddress(Kernel, 'IsWow64Process2'));
  if Assigned(Wow64Process2) then
  begin
    ProcessMachine := 0;
    NativeMachine := 0;
    if Wow64Process2(Process, ProcessMachine, NativeMachine) then
    begin
      if ProcessMachine = $014c then Exit('x86');
      case NativeMachine of
        $014c: Exit('x86');
        $8664: Exit('x64');
        $aa64: Exit('arm64');
      end;
    end;
  end;
  Wow64 := False;
  if Windows.IsWow64Process(Process, @Wow64) then
  begin
    if Wow64 then Result := 'x86'
    else Result := 'x64';
  end;
end;

function FileTimeValue(const Value: TFileTime): QWord;
begin
  Result := (QWord(Value.dwHighDateTime) shl 32) or Value.dwLowDateTime;
end;

function FileTimeIso(const Value: TFileTime): string;
var
  SystemTime: TSystemTime;
begin
  if FileTimeToSystemTime(Value, SystemTime) then
    Result := Format('%.4d-%.2d-%.2dT%.2d:%.2d:%.2d.%.3dZ',
      [SystemTime.wYear, SystemTime.wMonth, SystemTime.wDay,
       SystemTime.wHour, SystemTime.wMinute, SystemTime.wSecond,
       SystemTime.wMilliseconds])
  else
    Result := '';
end;

function ReadIdentityFilePe(const Path: UnicodeString; out ModuleInfo: TCliModule;
  out ErrorCode: DWORD): Boolean;
var
  FileHandle: THandle;
  DosHeader: array[0..63] of Byte;
  NtHeader: array[0..23] of Byte;
  OptionalHeader: array[0..63] of Byte;
  NtOffset: DWORD;
begin
  Result := False;
  ErrorCode := ERROR_BAD_EXE_FORMAT;
  FileHandle := Windows.CreateFileW(PWideChar(Path), GENERIC_READ,
    FILE_SHARE_READ or FILE_SHARE_WRITE or FILE_SHARE_DELETE, nil,
    OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, 0);
  if FileHandle = InvalidHandle then
  begin
    ErrorCode := GetLastError;
    Exit;
  end;
  try
    if (FileRead(FileHandle, DosHeader, SizeOf(DosHeader)) <> SizeOf(DosHeader)) or
      (DosHeader[0] <> Ord('M')) or (DosHeader[1] <> Ord('Z')) then Exit;
    NtOffset := ReadDwordLE(DosHeader, $3c);
    if (NtOffset < SizeOf(DosHeader)) or (NtOffset > $1000000) or
      (FileSeek(FileHandle, NtOffset, fsFromBeginning) < 0) or
      (FileRead(FileHandle, NtHeader, SizeOf(NtHeader)) <> SizeOf(NtHeader)) or
      (NtHeader[0] <> Ord('P')) or (NtHeader[1] <> Ord('E')) or
      (NtHeader[2] <> 0) or (NtHeader[3] <> 0) or
      (ReadWordLE(NtHeader, 20) < SizeOf(OptionalHeader)) or
      (FileRead(FileHandle, OptionalHeader, SizeOf(OptionalHeader)) <> SizeOf(OptionalHeader)) then Exit;
    ModuleInfo := Default(TCliModule);
    ModuleInfo.Machine := ReadWordLE(NtHeader, 4);
    ModuleInfo.Timestamp := ReadDwordLE(NtHeader, 8);
    ModuleInfo.SizeOfImage := ReadDwordLE(OptionalHeader, 56);
    Result := ModuleInfo.SizeOfImage > 0;
    if Result then ErrorCode := ERROR_SUCCESS;
  finally
    CloseHandle(FileHandle);
  end;
end;

function IdentityImageBase(ProcessId: DWORD; const Path: UnicodeString): PtrUInt;
var
  Snapshot: THandle;
  Entry: TCliModuleEntry32W;
  Attempt: Integer;
begin
  Result := 0;
  Snapshot := InvalidHandle;
  for Attempt := 1 to 32 do
  begin
    Snapshot := CreateToolhelp32Snapshot(CliSnapModule or CliSnapModule32,
      ProcessId);
    if Snapshot <> InvalidHandle then Break;
    if GetLastError <> ERROR_BAD_LENGTH then Exit;
    Windows.Sleep(1);
  end;
  if Snapshot = InvalidHandle then Exit;
  try
    FillChar(Entry, SizeOf(Entry), 0);
    Entry.dwSize := SizeOf(Entry);
    if CliModule32FirstW(Snapshot, Entry) then
      repeat
        // 身份路径全程使用 Unicode，避免中文目录经过系统代码页丢失。
        if WideCompareText(UnicodeString(PWideChar(@Entry.szExePath[0])), Path) = 0 then
        begin
          Result := PtrUInt(Entry.modBaseAddr);
          Break;
        end;
      until not CliModule32NextW(Snapshot, Entry);
  finally
    CloseHandle(Snapshot);
  end;
end;

function IdentityJson(ProcessId: DWORD; Process: THandle): string;
var
  CreationTime, ExitTime, KernelTime, UserTime: TFileTime;
  Path, Name: UnicodeString;
  CreationIso, CreationValue, ImageBaseValue: string;
  ModuleInfo: TCliModule;
  ImageBase: PtrUInt;
  PeError: DWORD;
  HasTimes, HasPe: Boolean;
begin
  Path := ProcessPath(Process);
  Name := WideFileName(Path);
  HasTimes := GetProcessTimes(Process, CreationTime, ExitTime, KernelTime,
    UserTime);
  if HasTimes then
  begin
    CreationIso := FileTimeIso(CreationTime);
    CreationValue := UIntToStr(FileTimeValue(CreationTime));
  end
  else
  begin
    CreationIso := '';
    CreationValue := '';
  end;
  HasPe := ReadIdentityFilePe(Path, ModuleInfo, PeError);
  ImageBase := IdentityImageBase(ProcessId, Path);
  if ImageBase <> 0 then ImageBaseValue := JsonQuote(HexAddress(ImageBase))
  else ImageBaseValue := 'null';
  Result := '{"ok":true,"pid":' + UIntToStr(ProcessId) + ',"name":' +
    JsonQuoteWide(Name) + ',"path":' + JsonQuoteWide(Path) + ',"architecture":' +
    JsonQuote(ProcessArchitecture(Process)) + ',"creation_time":' +
    JsonQuote(CreationIso) + ',"creation_time_filetime":' +
    JsonQuote(CreationValue);
  if HasPe then
    Result := Result + ',"pe_timestamp":' + UIntToStr(ModuleInfo.Timestamp) +
      ',"size_of_image":' + UIntToStr(ModuleInfo.SizeOfImage) +
      ',"image_base":' + ImageBaseValue
  else
    Result := Result + ',"pe_timestamp":null,"size_of_image":null,' +
      '"image_base":null,"pe_error":' + UIntToStr(PeError);
  Result := Result + '}';
end;

function LuaProcessIdentity(L: PLua_State): Integer; cdecl;
var
  ProcessId: DWORD;
  Process: THandle;
  ErrorCode: DWORD;
begin
  ProcessId := DWORD(lua_tointeger(L, 1));
  // 身份查询只需有限查询权限；PE 身份从已绑定的映像文件读取。
  Process := Windows.OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, False, ProcessId);
  if Process = 0 then
  begin
    ErrorCode := GetLastError;
    PushJson(L, Win32ErrorJson('OpenProcess', 'OpenProcess failed',
      'QUERY_LIMITED_INFORMATION', UIntToStr(ProcessId), ErrorCode));
  end
  else
  begin
    try
      PushJson(L, IdentityJson(ProcessId, Process));
    finally
      CloseHandle(Process);
    end;
  end;
  Result := 1;
end;

function LuaOpenProcess(L: PLua_State): Integer; cdecl;
var
  ProcessId: DWORD;
  ErrorCode: DWORD;
  ErrorText, RequestedAccess: string;
  ReadOnly: Boolean;
begin
  ProcessId := DWORD(lua_tointeger(L, 1));
  ReadOnly := (lua_gettop(L) < 2) or lua_toboolean(L, 2);
  if ReadOnly then RequestedAccess := 'QUERY_LIMITED_INFORMATION|VM_READ'
  else RequestedAccess := 'ALL_ACCESS';
  if not OpenCeCliProcess(ProcessId, ReadOnly, ErrorCode, ErrorText) then
  begin
    PushJson(L, Win32ErrorJson('OpenProcess', ErrorText,
      RequestedAccess, UIntToStr(ProcessId), ErrorCode));
    Exit(1);
  end;
  PushJson(L, IdentityJson(ProcessId,
    ProcessHandlerUnit.processhandler.processhandle));
  Result := 1;
end;

function OpenCeCliReadOnlyProcess(ProcessId: DWORD; out ErrorCode: DWORD;
  out ErrorText: string): Boolean;
begin
  Result := OpenCeCliProcess(ProcessId, True, ErrorCode, ErrorText);
end;

function OpenCeCliProcess(ProcessId: DWORD; ReadOnly: Boolean;
  out ErrorCode: DWORD; out ErrorText: string): Boolean;
var
  Process: THandle;
  Access: DWORD;
begin
  Result := False;
  ErrorCode := ERROR_SUCCESS;
  ErrorText := '';
  if ReadOnly then Access := CliReadAccess else Access := PROCESS_ALL_ACCESS;
  Process := Windows.OpenProcess(Access, False, ProcessId);
  if (Process = 0) and (GetLastError = ERROR_ACCESS_DENIED) and EnsureProcessDebugPrivilege then
    Process := Windows.OpenProcess(Access, False, ProcessId);
  if Process = 0 then
  begin
    ErrorCode := GetLastError;
    ErrorText := 'OpenProcess failed';
    Exit;
  end;
  try
    ProcessHandlerUnit.processhandler.processid := ProcessId;
    ProcessHandlerUnit.processhandler.processhandle := Process;
    Process := 0;
    symhandler.reinitialize(True);
    symhandler.waitforsymbolsloaded;
    Result := True;
  except
    on E: Exception do
    begin
      ErrorCode := GetLastError;
      ErrorText := E.Message;
      ProcessHandlerUnit.processhandler.processhandle := 0;
      ProcessHandlerUnit.processhandler.processid := 0;
    end;
  end;
  if Process <> 0 then CloseHandle(Process);
end;

function ModuleJson(const ModuleInfo: TCliModule): string;
var
  I: Integer;
  SectionSize, SectionStart: QWord;
  Characteristics: DWORD;
begin
  Result := '{"ok":true,"module":{"name":' + JsonQuote(ModuleInfo.Name) +
    ',"path":' + JsonQuote(ModuleInfo.Path) + ',"base":' +
    JsonQuote(HexAddress(ModuleInfo.Base)) + ',"size":' +
    UIntToStr(ModuleInfo.SizeOfImage) + ',"toolhelp_size":' +
    UIntToStr(ModuleInfo.ToolhelpSize) + ',"timestamp":' +
    UIntToStr(ModuleInfo.Timestamp) + ',"machine":' +
    JsonQuote('0x' + IntToHex(ModuleInfo.Machine, 4)) + '},"sections":[';
  for I := 0 to Length(ModuleInfo.Sections) - 1 do
  begin
    if I > 0 then Result := Result + ',';
    SectionSize := ModuleInfo.Sections[I].VirtualSize;
    if ModuleInfo.Sections[I].RawSize > SectionSize then
      SectionSize := ModuleInfo.Sections[I].RawSize;
    SectionStart := QWord(ModuleInfo.Base) + ModuleInfo.Sections[I].Rva;
    Characteristics := ModuleInfo.Sections[I].Characteristics;
    Result := Result + '{"name":' + JsonQuote(ModuleInfo.Sections[I].Name) +
      ',"rva":' + JsonQuote(HexAddress(ModuleInfo.Sections[I].Rva)) +
      ',"base":' + JsonQuote(HexAddress(SectionStart)) + ',"end":' +
      JsonQuote(HexAddress(SectionStart + SectionSize)) + ',"virtual_size":' +
      UIntToStr(ModuleInfo.Sections[I].VirtualSize) + ',"raw_size":' +
      UIntToStr(ModuleInfo.Sections[I].RawSize) + ',"size":' +
      UIntToStr(SectionSize) + ',"characteristics":' +
      JsonQuote('0x' + IntToHex(Characteristics, 8)) + ',"readable":' +
      LowerCase(BoolToStr((Characteristics and ImageScnMemRead) <> 0, True)) +
      ',"writable":' + LowerCase(BoolToStr(
      (Characteristics and ImageScnMemWrite) <> 0, True)) + ',"executable":' +
      LowerCase(BoolToStr((Characteristics and ImageScnMemExecute) <> 0,
      True)) + '}';
  end;
  Result := Result + ']}';
end;

function LuaModuleSections(L: PLua_State): Integer; cdecl;
var
  ProcessId: DWORD;
  Query: string;
  ModuleInfo: TCliModule;
  ErrorCode: DWORD;
begin
  ProcessId := DWORD(lua_tointeger(L, 1));
  Query := Lua_ToString(L, 2);
  if (ProcessHandlerUnit.processhandler.processid <> ProcessId) or
    (ProcessHandlerUnit.processhandler.processhandle = 0) then
    PushJson(L, Win32ErrorJson('TargetIdentity', 'target process is not open',
      '', UIntToStr(ProcessId), ERROR_INVALID_HANDLE))
  else if FindModule(ProcessId, ProcessHandlerUnit.processhandler.processhandle,
    Query, ModuleInfo, ErrorCode) then
    PushJson(L, ModuleJson(ModuleInfo))
  else
    PushJson(L, Win32ErrorJson('ReadPE', 'module not found or PE headers are unreadable',
      'QUERY_LIMITED_INFORMATION|VM_READ', Query, ErrorCode));
  Result := 1;
end;

function LuaSnapshotRange(L: PLua_State): Integer; cdecl;
const
  ChunkSize = 1024 * 1024;
var
  Address, Remaining, Offset, Requested: QWord;
  OutputFile, PartialFile, OutputDirectory: string;
  FileHandle: THandle;
  Stream: THandleStream;
  Buffer: Pointer;
  ErrorCode: DWORD;
  Failed: Boolean;
  ErrorText: string;
begin
  try
    Address := QWord(lua_tointeger(L, 1));
    Remaining := QWord(lua_tointeger(L, 2));
    OutputFile := Lua_ToString(L, 3);
    OutputDirectory := ExtractFileDir(OutputFile);
    if (OutputFile = '') or (Remaining = 0) then
    begin
      PushJson(L, Win32ErrorJson('SnapshotValidate',
        'output and a positive size are required', '', OutputFile,
        ERROR_INVALID_PARAMETER));
      Exit(1);
    end;
    if (OutputDirectory = '') or not DirectoryExistsUTF8(OutputDirectory) then
    begin
      PushJson(L, Win32ErrorJson('SnapshotValidate',
        'output directory does not exist', '', OutputFile, ERROR_PATH_NOT_FOUND));
      Exit(1);
    end;
    PartialFile := OutputFile + '.partial';
    if FileExistsUTF8(OutputFile) or FileExistsUTF8(PartialFile) then
    begin
      PushJson(L, Win32ErrorJson('SnapshotValidate',
        'output or partial output already exists', '', OutputFile,
        ERROR_FILE_EXISTS));
      Exit(1);
    end;

    FileHandle := FileCreateUTF8(PartialFile);
    if FileHandle = InvalidHandle then
    begin
      PushJson(L, Win32ErrorJson('SnapshotCreate', 'cannot create output file',
        '', OutputFile, GetLastError));
      Exit(1);
    end;
    Stream := nil;
    Buffer := nil;
    Offset := 0;
    Failed := False;
    ErrorText := '';
    try
      Stream := THandleStream.Create(FileHandle);
      GetMem(Buffer, ChunkSize);
      while Remaining > 0 do
      begin
        Requested := Remaining;
        if Requested > ChunkSize then Requested := ChunkSize;
        if not ReadRemote(ProcessHandlerUnit.processhandler.processhandle,
          PtrUInt(Address + Offset), Buffer, Requested, ErrorCode) then
        begin
          Failed := True;
          ErrorText := 'ReadProcessMemory failed; partial snapshot retained';
          Break;
        end;
        Stream.WriteBuffer(Buffer^, Requested);
        Inc(Offset, Requested);
        Dec(Remaining, Requested);
      end;
    finally
      if Buffer <> nil then FreeMem(Buffer);
      Stream.Free;
      FileClose(FileHandle);
    end;
    if Failed then
      PushJson(L, Win32ErrorJson('SnapshotRead', ErrorText,
        'QUERY_LIMITED_INFORMATION|VM_READ', PartialFile, ErrorCode))
    else if not RenameFileUTF8(PartialFile, OutputFile) then
      PushJson(L, Win32ErrorJson('SnapshotCommit',
        'cannot rename partial snapshot to output', '', PartialFile,
        GetLastError))
    else
      PushJson(L, '{"ok":true,"output":' + JsonQuote(OutputFile) +
        ',"address":' + JsonQuote(HexAddress(Address)) + ',"size":' +
        UIntToStr(Offset) + '}');
  except
    on E: Exception do
    begin
      PushJson(L, Win32ErrorJson('SnapshotWrite', E.Message, '', OutputFile,
        GetLastError));
    end;
  end;
  Result := 1;
end;

function ConsoleCtrlHandler(CtrlType: DWORD): BOOL; stdcall;
begin
  Result := CtrlType in [CTRL_C_EVENT, CTRL_BREAK_EVENT];
  if Result then RequestCeCliCancellation;
end;

procedure ResetCeCliCancellation;
begin
  InterlockedExchange(CancelRequested, 0);
  if CancelEvent <> 0 then ResetEvent(CancelEvent);
end;

procedure RequestCeCliCancellation;
begin
  InterlockedExchange(CancelRequested, 1);
  if CancelEvent <> 0 then SetEvent(CancelEvent);
end;

function CeCliCancelled: Boolean;
begin
  Result := InterlockedCompareExchange(CancelRequested, 0, 0) <> 0;
end;

function LuaCancelled(L: PLua_State): Integer; cdecl;
begin
  lua_pushboolean(L, CeCliCancelled);
  Result := 1;
end;

function LuaResetCancelled(L: PLua_State): Integer; cdecl;
begin
  ResetCeCliCancellation;
  Result := 0;
end;

function LuaEmitJsonl(L: PLua_State): Integer; cdecl;
begin
  WriteLn(Lua_ToString(L, 1));
  System.Flush(System.Output);
  Result := 0;
end;

procedure RegisterCeCliNative;
begin
  if CancelEvent = 0 then CancelEvent := CreateEvent(nil, True, False, nil);
  ResetCeCliCancellation;
  SetConsoleCtrlHandler(@ConsoleCtrlHandler, True);
  lua_register(LuaVM, 'cecli_process_identity_json', LuaProcessIdentity);
  lua_register(LuaVM, 'cecli_open_process_json', LuaOpenProcess);
  lua_register(LuaVM, 'cecli_open_read_only_json', LuaOpenProcess);
  lua_register(LuaVM, 'cecli_module_sections_json', LuaModuleSections);
  lua_register(LuaVM, 'cecli_snapshot_range_json', LuaSnapshotRange);
  lua_register(LuaVM, 'cecli_cancelled', LuaCancelled);
  lua_register(LuaVM, 'cecli_reset_cancelled', LuaResetCancelled);
  lua_register(LuaVM, 'cecli_pipe_write_frame', LuaPipeWriteFrame);
  lua_register(LuaVM, 'cecli_pipe_read_frame', LuaPipeReadFrame);
  lua_register(LuaVM, 'cecli_emit_jsonl', LuaEmitJsonl);
end;

finalization
  if CancelEvent <> 0 then CloseHandle(CancelEvent);

end.
